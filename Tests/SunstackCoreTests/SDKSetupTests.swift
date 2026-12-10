import CryptoKit
import Foundation
import XCTest
@testable import SunstackCore

final class SDKSetupTests: XCTestCase {
    func testRepositorySelectsHostAndStablePackages() throws {
        let checksum = String(repeating: "a", count: 40)
        func archive(_ filename: String, os: String? = "macosx", arch: String? = nil) -> String {
            """
            <archive>\(os.map { "<host-os>\($0)</host-os>" } ?? "")
            \(arch.map { "<host-arch>\($0)</host-arch>" } ?? "")
            <complete><size>8</size><checksum>\(checksum)</checksum><url>\(filename)</url></complete></archive>
            """
        }
        func package(_ path: String, revision: Int, preview: Bool = false, archives: String) -> String {
            """
            <remotePackage path="\(path)"><display-name>\(path)</display-name><uses-license ref="license"/>
            <revision><major>\(revision)</major>\(preview ? "<preview>1</preview>" : "")</revision>
            <channelRef ref="channel-0"/><archives>\(archives)</archives></remotePackage>
            """
        }
        func repository(_ packages: [String]) -> Data {
            Data(("<repository><license id=\"license\">SDK terms</license>" +
                  packages.joined() + "</repository>").utf8)
        }
        let tools = repository([
            package("platform-tools", revision: 37, archives: archive("platform.zip")),
            package("emulator", revision: 37, archives:
                archive("intel.zip", arch: "x64") + archive("arm.zip", arch: "aarch64")),
            package("build-tools;38.0.0-rc1", revision: 38, preview: true, archives: archive("preview.zip")),
            package("build-tools;37.0.0", revision: 37, archives: archive("stable.zip"))
        ])
        let images = repository([HostArchitecture.appleSilicon, .intel].map { host in
            package("system-images;android-35;google_apis;\(host.abi)", revision: 9,
                    archives: archive("\(host.abi).zip", os: nil))
        })

        for (host, emulatorArchive) in [(HostArchitecture.appleSilicon, "arm.zip"), (.intel, "intel.zip")] {
            let plan = try SDKRepository.resolve(toolsXML: tools, imagesXML: images, host: host)
            XCTAssertEqual(plan.packages.map(\.url.lastPathComponent),
                           ["platform.zip", emulatorArchive, "stable.zip", "\(host.abi).zip"])
            XCTAssertEqual(plan.packages[3].rootDirectory, host.abi)
            XCTAssertEqual(plan.licenses.map(\.text), ["SDK terms"])
            XCTAssertEqual(plan.totalSize, 32)
        }
    }

    func testFailedDownloadLeavesCompletedPackagesAvailableForRetry() async throws {
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("SunstackSDKTests-\(UUID())")
        let sdk = temporary.appendingPathComponent("sdk")
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }

        let host = HostArchitecture.current
        let components = [
            ("platform-tools", "platform-tools", "adb"),
            ("emulator", "emulator", "emulator"),
            ("build-tools/37.0.0", "tools", "aapt"),
            ("system-images/android-35/google_apis/\(host.abi)", host.abi, "system.img")
        ]
        var packages: [SDKPackage] = []
        var archives: [String: URL] = [:]
        for (index, component) in components.enumerated() {
            let source = temporary.appendingPathComponent("source-\(index)")
            let folder = source.appendingPathComponent(component.1)
            let archive = temporary.appendingPathComponent("archive-\(index).zip")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let executable = folder.appendingPathComponent(component.2)
            try Data("sample".utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"),
                                            ["-c", "-k", "--keepParent", folder.path, archive.path])
            let data = try Data(contentsOf: archive)
            let checksum = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            packages.append(SDKPackage(name: component.1, path: component.0,
                                       url: URL(string: "https://dl.google.com/android/repository/\(archive.lastPathComponent)")!,
                                       size: Int64(data.count), checksum: checksum,
                                       rootDirectory: index == 2 ? "" : component.1))
            archives[component.0] = archive
        }
        let fixtures = archives
        let plan = SDKInstallPlan(host: host, packages: packages, licenses: [])
        let incomplete = sdk.appendingPathComponent("emulator")
        try files.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let marker = incomplete.appendingPathComponent("incomplete")
        try Data().write(to: marker)
        do {
            try await SDKInstaller.install(plan, to: sdk, progress: { _, _ in }) { package, destination, _ in
                let fixture = try XCTUnwrap(fixtures[package.path])
                if package.path == "emulator" {
                    var corrupted = try Data(contentsOf: fixture)
                    corrupted[0] ^= 1
                    try corrupted.write(to: destination)
                } else {
                    try files.copyItem(at: fixture, to: destination)
                }
            }
            XCTFail("The installer accepted a corrupted archive")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("校验失败"), error.localizedDescription)
        }
        XCTAssertTrue(files.isExecutableFile(atPath: SDKLayout(root: sdk).adb.path))
        XCTAssertTrue(files.fileExists(atPath: marker.path))
        XCTAssertFalse(try files.contentsOfDirectory(atPath: sdk.path).contains { $0.hasPrefix(".sunstack-install-") })

        try await SDKInstaller.install(plan, to: sdk, progress: { _, _ in }) { package, destination, _ in
            XCTAssertNotEqual(package.path, "platform-tools", "A verified component should be reused")
            try files.copyItem(at: XCTUnwrap(fixtures[package.path]), to: destination)
        }
        try SDKLayout(root: sdk).validate(for: host)
        XCTAssertFalse(files.fileExists(atPath: marker.path))
    }
}

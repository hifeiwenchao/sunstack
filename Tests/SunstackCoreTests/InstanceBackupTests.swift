import Darwin
import XCTest
@testable import SunstackCore

final class InstanceBackupTests: XCTestCase {
    func testLegacyBackupMemoryDefaultsToFourGiB() throws {
        let legacy = Data(#"{"name":"旧实例","architecture":"appleSilicon","highResolution":false,"lowRefresh":true,"compatibleGraphics":false}"#.utf8)
        let metadata = try JSONDecoder().decode(InstanceBackup.Metadata.self, from: legacy)
        XCTAssertEqual(metadata.memory, .fourGiB)
        XCTAssertTrue(metadata.lowRefresh)
    }

    func testExportRejectsLockedInstance() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("avd/source.avd")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: source.appendingPathComponent("userdata-qemu.img"))
        let lock = try AndroidRuntime.lockAVD(at: source)
        defer { close(lock) }
        let destination = root.appendingPathComponent("archive.sunstackbackup")
        XCTAssertThrowsError(try InstanceBackup.export(from: source, metadata: .init(name: "source", host: .current), to: destination))
        XCTAssertFalse(files.fileExists(atPath: destination.path))
    }

    func testRoundTripUsesNewIdentityAndLocalPathsAndRejectsCorruption() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("source/avd/sunstack_source.avd")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data("安卓 app data".utf8)
        try bytes.write(to: source.appendingPathComponent("userdata-qemu.img"))
        let version = Data("12960925\n".utf8)
        try version.write(to: source.appendingPathComponent("version_num.cache"))
        try Data("2".utf8).write(to: source.appendingPathComponent("qemu-version.txt"))
        try Data("old host config".utf8).write(to: source.appendingPathComponent("hardware-qemu.ini"))
        let backup = root.appendingPathComponent("instance.sunstackbackup")
        let metadata = InstanceBackup.Metadata(name: "雷速", host: .current, highResolution: true, memory: .threeGiB)
        try InstanceBackup.export(from: source, metadata: metadata, to: backup)
        let home = root.appendingPathComponent("new host/avd")
        let restored = home.appendingPathComponent("sunstack_new.avd")
        let sdk = SDKLayout(root: root.appendingPathComponent("new SDK"))
        let result = try InstanceBackup.restore(from: backup, in: home, avdName: "sunstack_new", sdk: sdk)
        XCTAssertEqual(result, metadata)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("userdata-qemu.img")), bytes)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("version_num.cache")), version)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("qemu-version.txt")), Data("2".utf8))
        XCTAssertFalse(files.fileExists(atPath: restored.appendingPathComponent("hardware-qemu.ini").path))
        XCTAssertTrue(try String(contentsOf: home.appendingPathComponent("sunstack_new.ini"), encoding: .utf8).contains("path=\(restored.path)"))
        XCTAssertTrue(try String(contentsOf: restored.appendingPathComponent("config.ini"), encoding: .utf8).contains(sdk.image(for: .current).path))
        XCTAssertTrue(try String(contentsOf: restored.appendingPathComponent("config.ini"), encoding: .utf8).contains("hw.ramSize=3072\n"))
        XCTAssertThrowsError(try InstanceBackup.restore(from: backup, in: home, avdName: "sunstack_new", sdk: sdk))
        var corrupt = try Data(contentsOf: backup)
        corrupt[corrupt.count - 1] ^= 0xff
        try corrupt.write(to: backup)
        XCTAssertThrowsError(try InstanceBackup.restore(from: backup, in: home, avdName: "sunstack_bad", sdk: sdk))
        XCTAssertFalse(files.fileExists(atPath: home.appendingPathComponent("sunstack_bad.avd").path))
    }
}

import Foundation
import AppKit
import SunstackCore

private struct SmokeOptions {
    static let usage = """
        Usage: Sunstack --smoke-test /path/to/app.apk [--sdk /path/to/sdk] [--screenshot /path/to/result.png]
               [--stop-after] [--root /path/to/test-data --port EVEN_PORT]
        Use --root and --port together for a fresh test AVD that stops after the test.
        Choose a free even port from 5554 to 5682, excluding 5582.
        """

    let apk: URL
    let sdk: URL?
    let screenshot: URL?
    let root: URL?
    let port: Int?
    let stopAfter: Bool

    init(_ arguments: ArraySlice<String>) throws {
        guard let apk = arguments.first, !apk.hasPrefix("--") else {
            throw SunstackError("Missing APK path.")
        }
        self.apk = URL(fileURLWithPath: apk)
        var values: [String: String] = [:]
        var stopAfter = false
        var options = arguments.dropFirst()
        while let option = options.popFirst() {
            switch option {
            case "--stop-after" where !stopAfter:
                stopAfter = true
            case "--sdk", "--screenshot", "--root", "--port":
                guard values[option] == nil, let value = options.popFirst(),
                      !value.isEmpty, !value.hasPrefix("--") else {
                    throw SunstackError("Missing or repeated value for \(option).")
                }
                values[option] = value
            default:
                throw SunstackError("Unexpected argument: \(option).")
            }
        }
        sdk = values["--sdk"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        screenshot = values["--screenshot"].map { URL(fileURLWithPath: $0) }
        root = values["--root"].map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        if let portText = values["--port"] {
            guard root != nil, let number = Int(portText), (5554...5682).contains(number),
                  number.isMultiple(of: 2), number != 5582 else {
                throw SunstackError("Provide --root and a free even --port from 5554 to 5682, excluding 5582.")
            }
            port = number
        } else {
            guard root == nil else { throw SunstackError("--root requires --port.") }
            port = nil
        }
        self.stopAfter = stopAfter || root != nil
    }

    func run() async throws {
        guard let sdk = sdk ?? SDKLayout.discover() else {
            throw SunstackError("Android SDK not found. Specify --sdk /path/to/sdk.")
        }
        let avdName = root.map { _ in "sunstack_smoke_\(UUID().uuidString.lowercased())" }
        let runtime = AndroidRuntime(sdk: sdk, root: root, avdName: avdName, port: port ?? 5582)
        try await runtime.validate()
        print("SDK validated")
        let info = try await runtime.inspect(apk)
        print("APK: \(info.label) \(info.version) [\(info.nativeABIs.joined(separator: ","))]")
        try await runtime.start()
        print("Sunstack AVD booted (\(runtime.serial), \(runtime.avdName))")
        do {
            _ = try await runtime.installAndLaunch(apk)
            print("Installed and launched \(info.component ?? info.packageID)")
            if let screenshot {
                try await runtime.capture(to: screenshot)
                print("Screenshot captured")
            }
        } catch {
            if stopAfter {
                do {
                    try await runtime.stop()
                    print("Sunstack AVD stopped")
                } catch {
                    fputs("AVD cleanup failed: \(error.localizedDescription)\n", stderr)
                }
            }
            throw error
        }
        if stopAfter {
            try await runtime.stop()
            print("Sunstack AVD stopped")
        }
    }
}

if let index = CommandLine.arguments.firstIndex(of: "--smoke-test") {
    let arguments = CommandLine.arguments.suffix(from: index + 1)
    if arguments.elementsEqual(["--help"]) {
        print(SmokeOptions.usage)
        exit(0)
    }
    let options: SmokeOptions
    do {
        options = try SmokeOptions(arguments)
    } catch {
        fputs("\(error.localizedDescription)\n\(SmokeOptions.usage)\n", stderr)
        exit(2)
    }
    Task {
        do {
            try await options.run()
            exit(0)
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    dispatchMain()
} else {
    NSApplication.shared.setActivationPolicy(.regular)
    if Bundle.main.bundleURL.pathExtension != "app", let icon = SunstackIcon.image {
        NSApplication.shared.applicationIconImage = icon
    }
    NSApplication.shared.activate(ignoringOtherApps: true)
    SunstackApp.main()
}

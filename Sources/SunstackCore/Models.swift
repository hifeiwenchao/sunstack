import Foundation

public struct SunstackError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum HostArchitecture: String, Sendable {
    case appleSilicon, intel
    public static var current: Self {
        #if arch(arm64)
        return .appleSilicon
        #else
        return .intel
        #endif
    }
    public var abi: String { self == .appleSilicon ? "arm64-v8a" : "x86_64" }
    public var cpu: String { self == .appleSilicon ? "arm64" : "x86_64" }
    public var title: String { self == .appleSilicon ? "Apple Silicon" : "Intel" }
    public var avdName: String { "sunstack_\(cpu)" }
}

public struct APKInfo: Sendable {
    public let packageID: String
    public let activity: String?
    public let label: String
    public let version: String
    public let minimumAPI: Int
    public let nativeABIs: [String]
    public var component: String? { activity.map { "\(packageID)/\($0)" } }

    public static func parse(_ text: String) throws -> Self {
        let lines = text.components(separatedBy: .newlines)
        func line(_ prefix: String) -> String { lines.first { $0.hasPrefix(prefix) } ?? "" }
        func field(_ source: String, _ key: String) -> String? {
            guard let range = source.range(of: key + "'") else { return nil }
            return source[range.upperBound...].split(separator: "'", omittingEmptySubsequences: false).first.map(String.init)
        }
        guard let package = field(line("package:"), "name="),
              package.range(of: "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$", options: .regularExpression) != nil else {
            throw SunstackError("无法读取 APK 包名。请选择有效的 APK。")
        }
        let launchable = line("launchable-activity:")
        let activity = field(launchable, "name=")
        if !launchable.isEmpty {
            guard let activity, activity.range(of: "^[A-Za-z_.][A-Za-z0-9_.$]*$", options: .regularExpression) != nil else {
                throw SunstackError("APK 启动入口无效。")
            }
        }
        let abiParts = line("native-code:").split(separator: "'", omittingEmptySubsequences: false)
        let abis = abiParts.enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        return Self(packageID: package, activity: activity,
                    label: field(line("application-label:"), "application-label:") ?? package,
                    version: field(line("package:"), "versionName=") ?? "未知",
                    minimumAPI: Int(field(line("sdkVersion:"), "sdkVersion:") ?? "1") ?? 1,
                    nativeABIs: abis)
    }
    public func isCompatible(with architecture: HostArchitecture) -> Bool {
        nativeABIs.isEmpty || nativeABIs.contains(architecture.abi)
    }
}

public enum InstanceMemory: Int, CaseIterable, Codable, Sendable {
    case threeGiB = 3
    case fourGiB = 4

    var mebibytes: Int { rawValue * 1024 }
}

public enum AVDConfiguration {
    public static func owns(_ response: String, expected: String) -> Bool {
        response.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) == expected
    }
    public static func render(image: String, architecture: HostArchitecture, avdName: String? = nil,
                              displayName: String? = nil, compactDisplay: Bool = false,
                              memory: InstanceMemory = .fourGiB) throws -> String {
        guard !image.contains("\n"), !image.contains("\r") else { throw SunstackError("SDK 路径不能包含换行符。") }
        let label = displayName?.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return """
        avd.ini.encoding=UTF-8
        AvdId=\(avdName ?? architecture.avdName)
        avd.ini.displayname=\(label.flatMap { $0.isEmpty ? nil : $0 } ?? "Sunstack · 晴叠")
        abi.type=\(architecture.abi)
        hw.cpu.arch=\(architecture.cpu)
        hw.cpu.ncore=4
        hw.ramSize=\(memory.mebibytes)
        hw.lcd.width=\(compactDisplay ? 720 : 1080)
        hw.lcd.height=\(compactDisplay ? 1280 : 1920)
        hw.lcd.density=\(compactDisplay ? 280 : 420)
        hw.keyboard=yes
        hw.gpu.enabled=yes
        hw.gpu.mode=auto
        hw.audioInput=no
        hw.camera.back=none
        hw.camera.front=none
        disk.dataPartition.size=6G
        image.sysdir.1=\(image)
        tag.id=google_apis
        tag.display=Google APIs
        \n
        """
    }
}

public struct SDKLayout: Sendable {
    public let root: URL
    public var adb: URL { root.appendingPathComponent("platform-tools/adb") }
    public var emulator: URL { root.appendingPathComponent("emulator/emulator") }
    public func image(for host: HostArchitecture) -> URL { root.appendingPathComponent("system-images/android-35/google_apis/\(host.abi)") }
    public init(root: URL) { self.root = root.standardizedFileURL }
    public static func discover() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let rawCandidates: [String?] = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"],
                          home.appendingPathComponent("Library/Android/sdk").path,
                          home.appendingPathComponent("android-sdk").path]
        let candidates = rawCandidates.compactMap { $0 }
        return candidates.map { URL(fileURLWithPath: $0) }.first {
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("platform-tools/adb").path)
        }
    }
    public func aapt() throws -> URL {
        let tools = root.appendingPathComponent("build-tools")
        let folders = (try? FileManager.default.contentsOfDirectory(at: tools, includingPropertiesForKeys: nil)) ?? []
        guard let result = folders.sorted(by: { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending })
            .map({ $0.appendingPathComponent("aapt") }).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw SunstackError("SDK 缺少 aapt。请安装 Android SDK Build-Tools。")
        }
        return result
    }
    public func validate(for host: HostArchitecture) throws {
        for tool in [adb, emulator] where !FileManager.default.isExecutableFile(atPath: tool.path) {
            throw SunstackError("缺少可执行工具：\(tool.path)。请选择包含 platform-tools 和 emulator 的 Android SDK。")
        }
        _ = try aapt()
        guard FileManager.default.fileExists(atPath: image(for: host).appendingPathComponent("system.img").path) else {
            throw SunstackError("缺少 Android 35 \(host.abi) 镜像。请通过 SDK Manager 安装 system-images;android-35;google_apis;\(host.abi)。")
        }
    }
}

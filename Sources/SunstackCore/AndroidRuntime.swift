import Foundation
import Darwin
import CoreGraphics

public enum InstanceStatus: Equatable, Sendable {
    case stopped, booting, ready, disconnected
}

public enum AndroidKey: String, Sendable {
    case up = "KEYCODE_DPAD_UP"
    case down = "KEYCODE_DPAD_DOWN"
    case left = "KEYCODE_DPAD_LEFT"
    case right = "KEYCODE_DPAD_RIGHT"
    case enter = "KEYCODE_ENTER"
    case back = "KEYCODE_BACK"
    case home = "KEYCODE_HOME"
    case recents = "KEYCODE_APP_SWITCH"
    case volumeUp = "KEYCODE_VOLUME_UP"
    case volumeDown = "KEYCODE_VOLUME_DOWN"
    case delete = "KEYCODE_DEL"
    case forwardDelete = "KEYCODE_FORWARD_DEL"
}

public actor AndroidRuntime {
    public let sdk: SDKLayout
    public let host: HostArchitecture
    public let root: URL
    public nonisolated let avdName: String
    public nonisolated let port: Int
    public nonisolated var serial: String { "emulator-\(port)" }
    private var displayName: String?
    private let showsEmulatorWindow: Bool
    private let bootTimeout: Duration
    private var emulatorProcess: Process?
    private var logHandle: FileHandle?
    private var transitioning = false
    private var pasting = false
    private var previewMethod = ScreenCaptureMethod.rawShell
    private var nextDirectPreview = ContinuousClock.Instant.now

    public init(sdk: URL, host: HostArchitecture = .current, root: URL? = nil,
                avdName: String? = nil, port: Int = 5582, displayName: String? = nil,
                showsEmulatorWindow: Bool = true) {
        self.init(sdk: sdk, host: host, root: root, avdName: avdName, port: port,
                  displayName: displayName, showsEmulatorWindow: showsEmulatorWindow, bootTimeout: .seconds(120))
    }
    init(sdk: URL, host: HostArchitecture, root: URL?, avdName: String?, port: Int,
         displayName: String?, showsEmulatorWindow: Bool = true, bootTimeout: Duration) {
        self.sdk = SDKLayout(root: sdk)
        self.host = host
        self.root = (root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sunstack")).standardizedFileURL
        self.avdName = avdName ?? host.avdName
        self.port = port
        self.displayName = displayName
        self.showsEmulatorWindow = showsEmulatorWindow
        self.bootTimeout = bootTimeout
    }
    public func validate() throws {
        try validateIdentity()
        try sdk.validate(for: host)
    }
    private func validateIdentity() throws {
        guard avdName.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil else {
            throw SunstackError("安卓实例名称无效。")
        }
        guard Self.isValidPort(port) else {
            throw SunstackError("安卓实例端口必须是 5554 到 5682 之间的偶数。")
        }
    }
    public nonisolated var emulatorLog: URL {
        let filename = avdName == host.avdName && port == 5582 ? "emulator.log" : "emulator-\(avdName).log"
        return root.appendingPathComponent(filename)
    }
    public func rename(to name: String) { displayName = name }

    public func diagnostics() async throws -> EmulatorDiagnostics {
        try await requireOwned()
        let display = try await adb(["shell", "wm", "size"], timeout: 4)
        try Task.checkCancellation()
        let emulator = RunningEmulator.find(avd: avdName, directory: avdDirectory, serialPort: port)
        let pid = emulator.flatMap { $0.belongsToSDK(sdk) ? $0.pid : nil }
        return EmulatorDiagnostics(display: EmulatorDisplay(output: display),
                                   renderer: EmulatorDiagnostics.rendererFromLog(emulatorLog), pid: pid)
    }

    private var avdHome: URL { root.appendingPathComponent("avd") }
    private var avdDirectory: URL { avdHome.appendingPathComponent(avdName + ".avd") }
    private var avdINI: URL { avdHome.appendingPathComponent(avdName + ".ini") }
    private func adb(_ args: [String], timeout: TimeInterval = 30) async throws -> String {
        try validateIdentity()
        return try await CommandRunner.run(sdk.adb, ["-s", serial] + args, timeout: timeout).text
    }
    private func ownsInstance() async -> Bool {
        guard let name = try? await adb(["emu", "avd", "name"], timeout: 4) else { return false }
        return AVDConfiguration.owns(name, expected: avdName)
    }
    private func requireOwned() async throws {
        try Task.checkCancellation()
        guard await ownsInstance() else { throw SunstackError("没有连接到 Sunstack 独立实例。请先启动安卓；不会操作其他模拟器。") }
    }
    public func isRunning() async -> Bool {
        await status() == .ready
    }
    public func status() async -> InstanceStatus {
        guard (try? validateIdentity()) != nil else { return .disconnected }
        if await ownsInstance() {
            guard let booted = try? await bootCompleted() else { return .disconnected }
            return booted ? .ready : .booting
        }
        if emulatorProcess?.isRunning == true { return transitioning ? .booting : .disconnected }
        guard let occupied = try? await isRegisteredWithADB() else { return .disconnected }
        return occupied || !Self.arePortsAvailable(port, includeClipboard: false) ? .disconnected : .stopped
    }
    private func bootCompleted() async throws -> Bool {
        try await adb(["shell", "getprop", "sys.boot_completed"], timeout: 4)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }
    private func isRegisteredWithADB() async throws -> Bool {
        let devices = try await CommandRunner.run(sdk.adb, ["devices"], timeout: 4).text
            .components(separatedBy: .newlines)
        guard devices.contains("List of devices attached") else {
            throw SunstackError("无法确认 ADB 设备列表。")
        }
        return devices.contains { $0.split(whereSeparator: \.isWhitespace).first == Substring(serial) }
    }
    public func inspect(_ apk: URL) async throws -> APKInfo {
        guard apk.pathExtension.lowercased() == "apk", FileManager.default.isReadableFile(atPath: apk.path) else {
            throw SunstackError("请选择可读取的 .apk 文件。")
        }
        let result = try await CommandRunner.run(try sdk.aapt(), ["dump", "badging", apk.path])
        return try APKInfo.parse(result.text)
    }
    public func start(showsEmulatorWindow windowOverride: Bool? = nil, compactDisplay: Bool = false,
                      useHostGPU: Bool = false, memory: InstanceMemory = .fourGiB) async throws {
        guard !transitioning else { throw SunstackError("实例正在启动或停止，请稍后重试。") }
        transitioning = true
        defer { transitioning = false }
        try validate()
        try Task.checkCancellation()
        releaseExitedChild()
        let deadline = ContinuousClock.now + bootTimeout
        if await ownsInstance() {
            try await waitForBoot(until: deadline, watching: emulatorProcess)
            return
        }
        try Task.checkCancellation()
        if let process = emulatorProcess, process.isRunning {
            try await waitForBoot(until: deadline, watching: process)
            return
        }
        if try await isRegisteredWithADB() || !Self.arePortsAvailable(port) {
            throw SunstackError("端口 \(port) 被其他实例占用。请关闭占用该端口的实例后重试。Sunstack 未修改它。")
        }
        try Task.checkCancellation()
        let avd = avdDirectory
        guard !avd.path.contains("\n"), !avd.path.contains("\r") else { throw SunstackError("实例路径包含不支持的换行符。") }
        try prepareData(compactDisplay: compactDisplay, memory: memory)
        let output = try FileHandle(forWritingTo: emulatorLog)
        let process = Process()
        process.executableURL = sdk.emulator
        var arguments = ["-avd", avdName, "-port", String(port), "-no-snapshot", "-no-boot-anim"]
        arguments += ["-grpc", String(clipboardPort), "-grpc-use-token"]
        if useHostGPU { arguments += ["-gpu", "host"] }
        if !(windowOverride ?? showsEmulatorWindow) { arguments.append("-no-window") }
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging([
            "ANDROID_AVD_HOME": avdHome.path, "ANDROID_HOME": sdk.root.path
        ]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        do {
            try Task.checkCancellation()
            try process.run()
        } catch {
            try? output.close()
            throw error
        }
        emulatorProcess = process
        previewMethod = .rawShell
        nextDirectPreview = .now
        try? logHandle?.close()
        logHandle = output
        do {
            try await waitForBoot(until: deadline, watching: process)
        } catch {
            await terminateChild(process)
            releaseExitedChild()
            throw error
        }
    }
    private func prepareData(compactDisplay: Bool, memory: InstanceMemory) throws {
        let fm = FileManager.default
        try requireDataLayout()
        try fm.createDirectory(at: avdDirectory, withIntermediateDirectories: true)
        let lock = try lockAVD()
        defer { close(lock) }
        let ini = "avd.ini.encoding=UTF-8\npath=\(avdDirectory.path)\ntarget=android-35\n"
        try AVDConfiguration.render(image: sdk.image(for: host).path + "/", architecture: host,
                                    avdName: avdName, displayName: displayName, compactDisplay: compactDisplay, memory: memory)
            .write(to: avdDirectory.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        try ini.write(to: avdINI, atomically: true, encoding: .utf8)
        try Data().write(to: emulatorLog, options: .atomic)
    }
    private func waitForBoot(until deadline: ContinuousClock.Instant, watching process: Process?) async throws {
        while true {
            try Task.checkCancellation()
            if let process, !process.isRunning {
                let log = (try? String(contentsOf: emulatorLog, encoding: .utf8)) ?? ""
                let exitStatus = process.terminationStatus
                releaseExitedChild()
                throw SunstackError("安卓进程退出（\(exitStatus)）。\n\(log.suffix(2500))")
            }
            let ready = if await ownsInstance() { (try? await bootCompleted()) == true } else { false }
            try Task.checkCancellation()
            if ready { return }
            guard ContinuousClock.now < deadline else { break }
            try await ContinuousClock().sleep(until: min(deadline, ContinuousClock.now + .seconds(1)))
        }
        throw SunstackError("安卓启动超时，请查看 \(emulatorLog.path)。")
    }
    private func terminateChild(_ process: Process) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if process.isRunning { process.terminate() }
                let deadline = DispatchTime.now() + 1
                while process.isRunning, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.025) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                let killDeadline = DispatchTime.now() + 1
                while process.isRunning, DispatchTime.now() < killDeadline { Thread.sleep(forTimeInterval: 0.025) }
                continuation.resume()
            }
        }
    }
    private func releaseExitedChild() {
        guard let process = emulatorProcess, !process.isRunning else { return }
        emulatorProcess = nil
        try? logHandle?.close()
        logHandle = nil
    }
    public func stop() async throws {
        guard !transitioning else { throw SunstackError("实例正在启动或停止，请稍后重试。") }
        transitioning = true
        defer { transitioning = false }
        try Task.checkCancellation()
        if await ownsInstance() {
            _ = try await adb(["emu", "kill"])
        } else if let process = emulatorProcess, process.isRunning {
            try Task.checkCancellation()
            await terminateChild(process)
            releaseExitedChild()
        } else {
            try Task.checkCancellation()
            throw SunstackError("没有连接到 Sunstack 独立实例。请先启动安卓；不会操作其他模拟器。")
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await status() == .stopped {
                releaseExitedChild()
                return
            }
            try await ContinuousClock().sleep(until: min(deadline, ContinuousClock.now + .milliseconds(500)))
        }
        throw SunstackError("停止指令已发送，但实例尚未退出，请查看运行日志。")
    }
    public func removeData() async throws {
        guard !transitioning else { throw SunstackError("实例正在启动或停止，请稍后重试。") }
        transitioning = true
        defer { transitioning = false }
        try validateIdentity()
        guard avdName.hasPrefix("sunstack_") else { throw SunstackError("只能删除 Sunstack 实例的数据。") }
        guard await status() == .stopped else { throw SunstackError("无法确认实例已停止，未删除数据。") }
        try Task.checkCancellation()
        try requireDataLayout()
        let fm = FileManager.default
        let config = avdDirectory.appendingPathComponent("config.ini")
        let hasAVD = fm.fileExists(atPath: avdDirectory.path)
        if fm.fileExists(atPath: avdINI.path) {
            let paths = try configurationValues(for: "path", at: avdINI)
            guard paths.count == 1, URL(fileURLWithPath: paths[0]).standardizedFileURL.path == avdDirectory.path else {
                throw SunstackError("实例配置指向其他目录，未删除数据。")
            }
        }
        let hasINI = fm.fileExists(atPath: avdINI.path)
        if hasAVD {
            let ids = try fm.fileExists(atPath: config.path) ? configurationValues(for: "AvdId", at: config) : []
            guard ids == [avdName] || (ids.isEmpty && hasINI) else {
                throw SunstackError("无法确认虚拟设备目录属于此实例，未删除数据。")
            }
            let lock = try lockAVD()
            defer { close(lock) }
            try fm.removeItem(at: avdDirectory)
        }
        if hasINI { try fm.removeItem(at: avdINI) }
        if fm.fileExists(atPath: emulatorLog.path) { try fm.removeItem(at: emulatorLog) }
        releaseExitedChild()
    }
    private func configurationValues(for key: String, at file: URL) throws -> [String] {
        let prefix = "\(key)="
        return try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            .filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
    private func requireDataLayout() throws {
        for directory in [root, avdHome, avdDirectory] { try requirePath(directory, mode: S_IFDIR) }
        for file in [avdINI, avdDirectory.appendingPathComponent("config.ini"), emulatorLog] {
            try requirePath(file, mode: S_IFREG)
        }
    }
    private func requirePath(_ url: URL, mode: mode_t) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == mode else { throw SunstackError("实例路径类型无效：\(url.path)") }
        } else if errno != ENOENT {
            throw SunstackError("无法检查实例路径：\(url.path)")
        }
    }
    private func lockAVD() throws -> Int32 { try Self.lockAVD(at: avdDirectory) }

    nonisolated static func lockAVD(at directory: URL) throws -> Int32 {
        // Android Emulator takes a flock on this file, including when it runs on a different port.
        let lock = open(directory.appendingPathComponent("multiinstance.lock").path,
                        O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw SunstackError("无法打开实例锁文件。") }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw SunstackError("实例数据正在被模拟器使用或锁文件无效。")
        }
        return lock
    }
    public nonisolated static func arePortsAvailable(_ port: Int) -> Bool {
        arePortsAvailable(port, includeClipboard: true)
    }
    private static func arePortsAvailable(_ port: Int, includeClipboard: Bool) -> Bool {
        guard isValidPort(port) else { return false }
        let ports = [port, port + 1] + (includeClipboard ? [Self.clipboardPort(for: port)] : [])
        for number in ports {
            let ipv4 = socket(AF_INET, SOCK_STREAM, 0)
            guard ipv4 >= 0 else { return false }
            defer { close(ipv4) }
            var address4 = sockaddr_in()
            address4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address4.sin_family = sa_family_t(AF_INET)
            address4.sin_port = UInt16(number).bigEndian
            guard canBind(ipv4, address: &address4) else { return false }

            let ipv6 = socket(AF_INET6, SOCK_STREAM, 0)
            if ipv6 < 0, errno == EAFNOSUPPORT { continue }
            guard ipv6 >= 0 else { return false }
            defer { close(ipv6) }
            var enabled: Int32 = 1
            guard setsockopt(ipv6, IPPROTO_IPV6, IPV6_V6ONLY, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                return false
            }
            var address6 = sockaddr_in6()
            address6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address6.sin6_family = sa_family_t(AF_INET6)
            address6.sin6_port = UInt16(number).bigEndian
            guard canBind(ipv6, address: &address6) else { return false }
        }
        return true
    }
    private static func isValidPort(_ port: Int) -> Bool {
        (5554...5682).contains(port) && port.isMultiple(of: 2)
    }
    private static func canBind<Address>(_ socket: Int32, address: inout Address) -> Bool {
        var enabled: Int32 = 1
        guard setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<Address>.size)) == 0
            }
        }
    }
    public func installAndLaunch(_ apk: URL) async throws -> APKInfo {
        let info = try await inspect(apk)
        guard info.component != nil else { throw SunstackError("此 APK 没有可直接启动的入口。") }
        try await installAPK(apk, info: info)
        try await launch(info)
        return info
    }
    @discardableResult public func installAPK(_ apk: URL) async throws -> APKInfo {
        let info = try await inspect(apk)
        try await installAPK(apk, info: info)
        return info
    }
    private func installAPK(_ apk: URL, info: APKInfo) async throws {
        guard info.minimumAPI <= 35 else { throw SunstackError("此 APK 要求 Android API \(info.minimumAPI)，当前镜像为 API 35。") }
        guard info.isCompatible(with: host) else {
            throw SunstackError("此 APK 包含 \(info.nativeABIs.joined(separator: ", "))，当前环境为 \(host.abi)。ARM 转译尚未实现/验证，不能在该实例中运行。")
        }
        try await requireOwned()
        let output = try await adb(["install", "-r", apk.path], timeout: 180)
        guard output.components(separatedBy: .newlines).contains("Success") else { throw SunstackError("APK 安装未成功：\n\(output)") }
    }
    public func launch(_ info: APKInfo) async throws {
        guard let component = info.component else { throw SunstackError("此 APK 没有可直接启动的入口。") }
        try await requireOwned()
        let output = try await adb(["shell", "am", "start", "-W", "-n", component], timeout: 60)
        guard output.contains("Status: ok"), !output.contains("Error:") else { throw SunstackError("应用启动失败：\n\(output)") }
    }
    public func isInstalled(_ info: APKInfo) async throws -> Bool {
        try await requireOwned()
        let result = try await adb(["shell", "pm", "list", "packages", "--user", "0", info.packageID], timeout: 4)
        let packages = result.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard packages.allSatisfy({ $0.hasPrefix("package:") }) else {
            throw SunstackError("无法读取已安装的应用。\n\(result)")
        }
        return packages.contains("package:\(info.packageID)")
    }
    public func previewImage() async throws -> CGImage {
        try await capturePreviewFrame().image
    }

    package func capturePreviewFrame() async throws -> PreviewFrame {
        if !transitioning, ContinuousClock.now >= nextDirectPreview {
            do {
                if let frame = try await captureDirectPreview() { return frame }
            } catch {
                try Task.checkCancellation()
            }
            // Retry after rotation settles or a replacement emulator becomes available.
            nextDirectPreview = .now + .seconds(1)
        }
        let methods = [previewMethod] + ScreenCaptureMethod.allCases.filter { $0 != previewMethod }
        var captureError: Error = SunstackError("无法读取安卓画面。")
        for method in methods {
            try await requireOwned()
            do {
                let data = try await captureData(using: method)
                let frame = try method.decodeFrame(data)
                previewMethod = method
                return frame
            } catch {
                try Task.checkCancellation()
                captureError = error
            }
        }
        throw captureError
    }

    private func captureDirectPreview() async throws -> PreviewFrame? {
        let emulator = RunningEmulator.find(avd: avdName, directory: avdDirectory, serialPort: port)
        guard let emulator, emulator.belongsToSDK(sdk), let token = emulator.grpcToken(on: clipboardPort) else { return nil }
        let output = try await adb(["shell", "-T", "getprop ro.boot.qemu.avd_name; dumpsys input | grep 'Viewport INTERNAL: displayId=0,'"], timeout: 1)
        guard AVDConfiguration.owns(output, expected: avdName), let viewport = EmulatorScreenshot.Viewport(output: output),
              !transitioning else { return nil }
        let frame = try await EmulatorScreenshot.capture(port: clipboardPort, token: token, viewport: viewport)
        try Task.checkCancellation()
        return transitioning ? nil : frame
    }

    private func captureData(using method: ScreenCaptureMethod) async throws -> Data {
        try await CommandRunner.runData(sdk.adb, ["-s", serial] + method.arguments, timeout: 4)
    }

    public func previewFrame() async throws -> Data {
        try await requireOwned()
        let frame = try await captureData(using: .png)
        try ScreenCaptureMethod.validatePNG(frame)
        return frame
    }
    public func tap(x: Int, y: Int) async throws {
        guard (0...Int(Int32.max)).contains(x), (0...Int(Int32.max)).contains(y) else {
            throw SunstackError("触控坐标超出范围。")
        }
        try await requireOwned()
        _ = try await adb(["shell", "input", "tap", String(x), String(y)], timeout: 4)
    }
    public func swipe(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMS: Int) async throws {
        let coordinates = [fromX, fromY, toX, toY]
        guard coordinates.allSatisfy({ (0...Int(Int32.max)).contains($0) }) else {
            throw SunstackError("触控坐标超出范围。")
        }
        guard (1...Int(Int32.max)).contains(durationMS) else {
            throw SunstackError("滑动时长超出范围。")
        }
        try await requireOwned()
        let arguments = ["shell", "input", "swipe"] + coordinates.map(String.init) + [String(durationMS)]
        _ = try await adb(arguments, timeout: TimeInterval(durationMS) / 1000 + 4)
    }
    public func press(_ key: AndroidKey) async throws {
        try await requireOwned()
        _ = try await adb(["shell", "input", "keyevent", key.rawValue], timeout: 4)
    }
    public func rotate() async throws {
        try await requireOwned()
        let rotation = try await adb(["shell", "wm", "user-rotation"], timeout: 4)
        let fields = rotation.split(whereSeparator: \.isWhitespace)
        if fields.count == 2, fields[0] == "lock", let angle = Int(fields[1]), (0...3).contains(angle) {
            _ = try await adb(["shell", "wm", "user-rotation", "lock", String((angle + 3) % 4)], timeout: 4)
            return
        }
        let output = try await adb(["emu", "rotate"], timeout: 4)
        guard AVDConfiguration.owns(output, expected: "OK") else {
            throw SunstackError("模拟器无法旋转画面。\n\(output)")
        }
    }
    private static func clipboardPort(for port: Int) -> Int { port + 10_000 }
    private var clipboardPort: Int { Self.clipboardPort(for: port) }
    public func pasteText(_ text: String) async throws {
        guard !text.isEmpty, text.utf8.count <= 65_536 else {
            throw SunstackError("请选择 64 KB 以内的文本。")
        }
        guard !pasting else { throw SunstackError("正在粘贴文本，请稍后重试。") }
        pasting = true
        defer { pasting = false }
        try await requireOwned()
        let token = try EmulatorClipboard.token(for: avdName, directory: avdDirectory, serialPort: port, grpcPort: clipboardPort)
        try await EmulatorClipboard.set(text, port: clipboardPort, token: token)
        try await requireOwned()
        _ = try await adb(["shell", "input", "keyevent", "KEYCODE_PASTE"], timeout: 4)
    }

    private static let sharedFiles = "/sdcard/Download/Sunstack"
    public func importFile(_ file: URL) async throws -> String {
        let name = file.lastPathComponent
        guard file.isFileURL, let metadata = try? file.resourceValues(forKeys: [.isRegularFileKey]),
              metadata.isRegularFile == true, FileManager.default.isReadableFile(atPath: file.path),
              Self.validFileName(name) else { throw SunstackError("请选择可读取的普通文件。") }
        try await requireOwned()
        let destination = Self.sharedFiles + "/" + name
        let staging = Self.sharedFiles + "/.sunstack-transfer-" + UUID().uuidString
        _ = try await adb(["shell", "mkdir -p " + Self.quote(Self.sharedFiles)])
        do {
            _ = try await adb(["push", file.path, staging], timeout: 600)
            try await requireOwned()
            let source = Self.quote(staging)
            let move = "mv -nT \(source) \(Self.quote(destination))"
            let status = try await adb(["shell", "\(move) && if [ -e \(source) ]; then printf duplicate; fi"])
            guard status.trimmingCharacters(in: .whitespacesAndNewlines) != "duplicate" else {
                throw SunstackError("安卓下载目录中已有同名文件。")
            }
        } catch {
            if !Task.isCancelled, await ownsInstance() {
                _ = try? await adb(["shell", "rm -f " + Self.quote(staging)], timeout: 4)
            }
            throw error
        }
        return destination
    }
    public func listFiles() async throws -> [String] {
        try await requireOwned()
        let directory = Self.quote(Self.sharedFiles)
        let command = "if [ -d \(directory) ]; then find \(directory) -mindepth 1 -maxdepth 1 -type f -print0; fi"
        let data = try await CommandRunner.runData(sdk.adb, ["-s", serial, "shell", "-T", command], timeout: 4)
        let prefix = Self.sharedFiles + "/"
        return String(decoding: data, as: UTF8.self).split(separator: "\0").compactMap { path -> String? in
            guard path.hasPrefix(prefix) else { return nil }
            return String(path.dropFirst(prefix.count))
        }.filter(Self.validFileName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public func exportFile(named name: String, to file: URL) async throws {
        guard file.isFileURL, Self.validFileName(name) else { throw SunstackError("文件名称无效。") }
        try await requireOwned()
        let source = Self.sharedFiles + "/" + name
        _ = try await adb(["shell", "test -f \(Self.quote(source)) && test ! -L \(Self.quote(source))"], timeout: 4)
        let staging = file.deletingLastPathComponent().appendingPathComponent(".sunstack-transfer-" + UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: staging) }
        _ = try await adb(["pull", source, staging.path], timeout: 600)
        if manager.fileExists(atPath: file.path) {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw SunstackError("导出位置已存在其他类型的文件。")
            }
            _ = try manager.replaceItemAt(file, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: file)
        }
    }
    private static func validFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".sunstack-transfer-")
            && !name.contains("/") && !name.contains("\0") && !name.contains("\n") && !name.contains("\r")
    }
    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    public func capture(to file: URL) async throws {
        try await previewFrame().write(to: file, options: .atomic)
    }
}

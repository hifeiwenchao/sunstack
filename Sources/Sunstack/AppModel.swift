import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SunstackCore

struct InstanceState {
    var runtimeStatus: InstanceStatus = .stopped
    var isRunning: Bool { runtimeStatus == .ready }
    var notice: String?
    var operation: String?
    var error: String?
    var logs: [String] = []
    fileprivate var revision = 0
}

@MainActor final class AppModel: ObservableObject {
    @Published private(set) var sdkPath: String
    @Published private var catalog: InstanceCatalog
    var instances: [ManagedInstance] { catalog.active }
    var archived: [ManagedInstance] { catalog.archived }
    @Published private(set) var selectedID: UUID
    @Published private(set) var environmentReady = false
    @Published private(set) var busy = false
    @Published private(set) var status = "检查运行环境"
    @Published private(set) var error: String?
    @Published private(set) var environmentError: String?
    @Published private(set) var setupPlan: SDKInstallPlan?
    @Published private(set) var setupProgress: Double?
    @Published private(set) var installingEnvironment = false
    @Published private(set) var cancellingEnvironment = false
    @Published private var states: [UUID: InstanceState] = [:]

    private let defaults: UserDefaults
    let dataRoot: URL
    private var runtimes: [UUID: AndroidRuntime] = [:]
    private let previewFrames = PreviewFrameCache()
    private var bootTasks: [UUID: Task<Void, Never>] = [:]
    private var environmentTask: Task<Void, Never>?
    private var installQueues: [UUID: [URL]] = [:]
    private var timer: Timer?
    private var polling = false
    private var runtimeRevision = 0
    private var appliedSDK: URL?
    let host = HostArchitecture.current

    private var managedSDK: URL { dataRoot.appendingPathComponent("sdk", isDirectory: true) }

    var selectedInstance: ManagedInstance {
        instances.first { $0.id == selectedID } ?? instances[0]
    }

    var canChooseSDK: Bool {
        !busy && !states.values.contains {
            $0.runtimeStatus == .ready || $0.runtimeStatus == .booting || $0.operation != nil
        }
    }

    var canUseManagedSDK: Bool {
        canChooseSDK && sdkPath != managedSDK.path
            && (try? SDKLayout(root: managedSDK).validate(for: host)) != nil
    }

    var canChooseAPK: Bool {
        !busy && environmentReady && state(for: selectedID).isRunning && state(for: selectedID).operation == nil
    }

    init(defaults: UserDefaults = .standard, dataRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sunstack")) {
        self.defaults = defaults
        self.dataRoot = dataRoot
        let managedSDK = dataRoot.appendingPathComponent("sdk", isDirectory: true)
        let catalog = InstanceCatalog.load(from: defaults, avdHome: dataRoot.appendingPathComponent("avd"))
        self.catalog = catalog
        let lastID = defaults.string(forKey: "selectedInstance").flatMap(UUID.init(uuidString:))
        selectedID = catalog.active.first { $0.id == lastID }?.id ?? catalog.active[0].id
        if let savedPath = defaults.string(forKey: "sdkPath") {
            sdkPath = savedPath
        } else if (try? SDKLayout(root: managedSDK).validate(for: HostArchitecture.current)) != nil {
            sdkPath = managedSDK.path
        } else {
            sdkPath = SDKLayout.discover()?.path ?? managedSDK.path
        }
        for instance in instances { states[instance.id] = InstanceState() }

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.pollInstances() }
        }
    }

    deinit { timer?.invalidate() }

    func state(for id: UUID) -> InstanceState {
        states[id] ?? InstanceState()
    }

    func selectInstance(_ id: UUID) {
        guard instances.contains(where: { $0.id == id }) else { return }
        selectedID = id
        defaults.set(id.uuidString, forKey: "selectedInstance")
    }

    func addInstance(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard let port = catalog.availablePort() else {
            error = "没有可用的实例端口。请关闭占用端口的模拟器后重试。"
            return
        }
        let id = UUID()
        let instance = ManagedInstance(id: id, name: name, avdName: "sunstack_\(id.uuidString.lowercased())", port: port)
        do {
            try registerInstance(instance)
        } catch {
            self.error = "无法保存实例配置。\(error.localizedDescription)"
        }
    }

    private func registerInstance(_ instance: ManagedInstance) throws {
        let id = instance.id
        try saveInstances(instances + [instance], archived: archived.filter { $0.id != id })
        states[id] = InstanceState()
        if environmentReady { runtimes[id] = runtime(for: instance) }
        selectInstance(id)
        if !busy && environmentReady { error = nil }
    }

    func renameInstance(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = instances.firstIndex(where: { $0.id == id }),
              !busy, state(for: id).operation == nil else { return }
        do {
            var updated = instances
            updated[index].name = name
            try saveInstances(updated)

            if runtimes[id] != nil {
                perform(id, "正在更新实例名称", requiresReadySDK: false) { runtime in
                    await runtime.rename(to: name)
                }
            }
        } catch {
            states[id]?.error = "无法保存实例名称。\(error.localizedDescription)"
        }
    }

    func canRemoveInstance(_ id: UUID) -> Bool {
        instances.first?.id != id && environmentReady && !busy
            && state(for: id).runtimeStatus == .stopped && state(for: id).operation == nil
    }

    func removeInstance(_ id: UUID, deleteData: Bool) {
        guard canRemoveInstance(id) else { return }
        perform(id, "正在删除实例") { runtime in
            guard await runtime.status() == .stopped else {
                throw SunstackError("请停止此实例后再删除。")
            }
            if deleteData { try await runtime.removeData() }
            let savedArchives = deleteData ? self.archived : self.archived + self.instances.filter { $0.id == id }
            try self.saveInstances(self.instances.filter { $0.id != id }, archived: savedArchives)
            self.runtimes.removeValue(forKey: id)
            self.states.removeValue(forKey: id)
            self.installQueues.removeValue(forKey: id)
            if self.selectedID == id, let first = self.instances.first {
                self.selectInstance(first.id)
            }
        }
    }

    private func saveInstances(_ updated: [ManagedInstance], archived savedArchives: [ManagedInstance]? = nil) throws {
        let updatedCatalog = InstanceCatalog(active: updated, archived: savedArchives ?? archived)
        try updatedCatalog.save(to: defaults)
        catalog = updatedCatalog
    }

    func restoreInstance(_ id: UUID) {
        guard let entry = archived.first(where: { $0.id == id }), !instances.contains(where: { $0.id == id }) else { return }
        var restored = entry
        guard let port = catalog.availablePort(restoring: entry.port) else {
            error = "没有可用端口，暂时无法恢复实例。"
            return
        }
        restored.port = port
        do { try registerInstance(restored) } catch { self.error = error.localizedDescription }
    }

    func performance(for id: UUID) -> InstancePerformance {
        instances.first { $0.id == id }?.tuning ?? InstancePerformance(
            highResolution: defaults.bool(forKey: "highResolutionDisplay"),
            compatibleGraphics: defaults.bool(forKey: "compatibleGraphics"))
    }

    func setPerformance(_ value: InstancePerformance, for id: UUID) {
        guard let index = instances.firstIndex(where: { $0.id == id }) else { return }
        var updated = instances
        updated[index].tuning = value
        do { try saveInstances(updated) } catch { self.error = error.localizedDescription }
    }

    func installFiles(_ urls: [URL], for id: UUID) { enqueueInstalls(urls, for: id) }

    func deviceRuntime(for id: UUID) throws -> AndroidRuntime { try previewRuntime(for: id) }

    func refresh() {
        guard !busy, !states.values.contains(where: { $0.operation != nil }) else { return }
        busy = true
        error = nil
        environmentError = nil
        status = "正在检查安卓运行环境"
        environmentReady = false
        runtimeRevision += 1
        Task {
            defer {
                busy = false
                drainInstallQueues()
            }
            do {
                guard !sdkPath.isEmpty else {
                    throw SunstackError("未找到 Android SDK。请在运行环境中选择 SDK 目录。")
                }
                let sdk = URL(fileURLWithPath: sdkPath).standardizedFileURL
                try SDKLayout(root: sdk).validate(for: host)
                if appliedSDK != sdk {
                    previewFrames.reset()
                    runtimes.removeAll()
                    appliedSDK = sdk
                }
                for instance in instances where runtimes[instance.id] == nil {
                    runtimes[instance.id] = runtime(for: instance)
                }
                environmentReady = true
                status = "安卓运行环境已就绪"
            } catch {
                environmentError = error.localizedDescription
                status = "安卓运行环境待配置"
                return
            }

            await pollInstances(duringRefresh: true)
        }
    }

    func prepareEnvironment() {
        guard canChooseSDK, !environmentReady else { return }
        busy = true
        error = nil
        status = "正在读取 Google 官方组件清单"
        Task {
            defer {
                busy = false
                drainInstallQueues()
            }
            do {
                setupPlan = try await SDKRepository.resolve(host: host)
                status = "等待确认组件许可"
            } catch {
                self.error = error.localizedDescription
                status = "读取组件清单失败"
            }
        }
    }

    func cancelEnvironmentSetup() {
        setupPlan = nil
        if !installingEnvironment { status = "安卓运行环境待配置" }
    }

    func installEnvironment() {
        guard let plan = setupPlan, canChooseSDK else { return }
        setupPlan = nil
        busy = true
        installingEnvironment = true
        setupProgress = nil
        error = nil
        status = "正在准备安卓运行环境"
        environmentTask = Task {
            var installed = false
            defer {
                environmentTask = nil
                installingEnvironment = false
                cancellingEnvironment = false
                busy = false
                setupProgress = nil
                if installed {
                    refresh()
                } else {
                    drainInstallQueues()
                }
            }
            do {
                try await SDKInstaller.install(plan, to: managedSDK) { [weak self] message, fraction in
                    Task { @MainActor in
                        guard let self, self.installingEnvironment, !self.cancellingEnvironment else { return }
                        self.status = message
                        self.setupProgress = fraction
                    }
                }
                try Task.checkCancellation()
                setSDKPath(managedSDK)
                installed = true
            } catch {
                if Task.isCancelled {
                    status = "已取消下载"
                } else {
                    self.error = error.localizedDescription
                    status = "安卓运行环境下载失败"
                }
            }
        }
    }

    func cancelEnvironmentDownload() {
        guard let environmentTask, !cancellingEnvironment else { return }
        cancellingEnvironment = true
        status = "正在取消下载"
        environmentTask.cancel()
    }

    func chooseSDK() {
        guard canChooseSDK else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择包含 emulator、platform-tools、system-images 的 Android SDK 目录"
        if panel.runModal() == .OK, let url = panel.url, canChooseSDK {
            setSDKPath(url)
            refresh()
        }
    }

    func useManagedSDK() {
        guard canUseManagedSDK else { return }
        setSDKPath(managedSDK)
        refresh()
    }

    private func setSDKPath(_ url: URL) {
        sdkPath = url.standardizedFileURL.path
        defaults.set(sdkPath, forKey: "sdkPath")
    }

    func chooseAPK() {
        guard canChooseAPK else { return }
        let id = selectedID
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = true
        panel.prompt = "安装"
        panel.message = "将所选 APK 安装到「\(selectedInstance.name)」。"
        if panel.runModal() == .OK { enqueueInstalls(panel.urls, for: id) }
    }

    func openAPK(_ url: URL) {
        enqueueInstalls([url], for: selectedID)
    }

    private func enqueueInstalls(_ urls: [URL], for id: UUID) {
        guard !urls.isEmpty, states[id] != nil else { return }
        installQueues[id, default: []].append(contentsOf: urls)
        installNext(for: id)
    }

    private func drainInstallQueues() {
        for id in Array(installQueues.keys) { installNext(for: id) }
    }

    private func installNext(for id: UUID) {
        guard !busy, state(for: id).operation == nil,
              let urls = installQueues[id], !urls.isEmpty else { return }
        guard environmentReady, state(for: id).isRunning else {
            installQueues.removeValue(forKey: id)
            states[id]?.error = environmentReady ? "请先启动此实例，再安装 APK。" : "请先配置运行环境并启动实例，再安装 APK。"
            return
        }
        installQueues.removeValue(forKey: id)
        perform(id, "正在安装 APK") { runtime in
            var installed = 0
            var failures: [String] = []
            for (index, url) in urls.enumerated() {
                if urls.count > 1 {
                    self.states[id]?.operation = "正在安装 APK（\(index + 1)/\(urls.count)）"
                }
                do {
                    try await runtime.installAPK(url)
                    installed += 1
                } catch {
                    let reason = urls.count > 1 ? "\(url.lastPathComponent)：\(error.localizedDescription)" : error.localizedDescription
                    failures.append(reason)
                    self.log(reason, for: id)
                }
            }
            if installed > 0 {
                let message = urls.count == 1 ? "APK 安装成功。" : "已成功安装 \(installed) 个 APK。"
                self.states[id]?.notice = message + " 在安卓主页向上拖动可查看所有应用。"
                self.log(message, for: id)
            }
            if !failures.isEmpty {
                self.states[id]?.error = failures.joined(separator: "\n")
                self.states[id]?.runtimeStatus = await runtime.status()
            }
        }
    }

    func start(_ id: UUID) {
        guard state(for: id).runtimeStatus == .stopped else { return }
        bootTasks[id] = perform(id, "正在启动安卓") { runtime in
            self.states[id]?.runtimeStatus = .booting
            try await runtime.start(showsEmulatorWindow: self.defaults.bool(forKey: "useOriginalEmulatorWindow"),
                                    compactDisplay: !self.performance(for: id).highResolution,
                                    useHostGPU: self.host == .appleSilicon && !self.performance(for: id).compatibleGraphics)
            self.states[id]?.runtimeStatus = .ready
            self.log("安卓已就绪。", for: id)
            self.bootTasks.removeValue(forKey: id)
        }
    }

    func canCancelBoot(_ id: UUID) -> Bool {
        bootTasks[id]?.isCancelled == false
    }

    func cancelBoot(_ id: UUID) {
        guard canCancelBoot(id) else { return }
        states[id]?.operation = "正在取消启动"
        bootTasks[id]?.cancel()
    }

    func stop(_ id: UUID) {
        guard [.ready, .booting, .disconnected].contains(state(for: id).runtimeStatus) else { return }
        perform(id, "正在停止安卓", requiresReadySDK: false) { runtime in
            try await runtime.stop()
            self.states[id]?.runtimeStatus = .stopped
            self.log("安卓实例已停止。", for: id)
        }
    }

    func showData() {
        let url = dataRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    func copyActivity(_ id: UUID) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(state(for: id).logs.joined(separator: "\n"), forType: .string)
    }

    func emulatorLog(_ id: UUID) -> URL {
        (runtimes[id] ?? runtime(for: instances.first(where: { $0.id == id }) ?? selectedInstance)).emulatorLog
    }

    func openEmulatorLog(_ id: UUID) {
        if !NSWorkspace.shared.open(emulatorLog(id)) {
            states[id]?.error = "无法打开此实例的运行日志。"
        }
    }

    func previewFrame(for id: UUID) async throws -> CGImage {
        let runtime = try previewRuntime(for: id)
        return try await previewFrames.frame(for: id) { try await runtime.previewImage() }
    }

    func tapPreview(for id: UUID, x: Int, y: Int) async throws {
        try await previewRuntime(for: id).tap(x: x, y: y)
        previewFrames.invalidate(id)
    }

    func swipePreview(for id: UUID, fromX: Int, fromY: Int, toX: Int, toY: Int, durationMS: Int) async throws {
        try await previewRuntime(for: id).swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMS: durationMS)
        previewFrames.invalidate(id)
    }

    func pressPreviewKey(_ key: AndroidKey, for id: UUID) async throws {
        try await previewRuntime(for: id).press(key)
        previewFrames.invalidate(id)
    }

    private func previewRuntime(for id: UUID) throws -> AndroidRuntime {
        try Task.checkCancellation()
        guard environmentReady, state(for: id).isRunning,
              state(for: id).operation == nil, let runtime = runtimes[id] else {
            throw SunstackError("当前实例尚未就绪。")
        }
        return runtime
    }

    private func runtime(for instance: ManagedInstance) -> AndroidRuntime {
        AndroidRuntime(sdk: URL(fileURLWithPath: sdkPath), root: dataRoot, avdName: instance.avdName,
                       port: instance.port, displayName: instance.name)
    }

    @discardableResult
    private func perform(_ id: UUID, _ title: String, requiresReadySDK: Bool = true,
                         operation: @escaping (AndroidRuntime) async throws -> Void) -> Task<Void, Never>? {
        guard !busy, environmentReady || !requiresReadySDK, let runtime = runtimes[id],
              state(for: id).operation == nil else { return nil }
        previewFrames.invalidate(id, cancellingCapture: true)
        states[id]?.notice = nil
        states[id]?.revision += 1
        states[id]?.error = nil
        states[id]?.operation = title
        log(title, for: id)
        return Task {
            defer {
                bootTasks.removeValue(forKey: id)
                states[id]?.operation = nil
                installNext(for: id)
            }
            do {
                try await operation(runtime)
            } catch {
                if Task.isCancelled {
                    log("已取消启动。", for: id)
                } else {
                    states[id]?.error = error.localizedDescription
                    log(error.localizedDescription, for: id)
                }
                states[id]?.runtimeStatus = await Task { await runtime.status() }.value
            }
        }
    }

    private func pollInstances(duringRefresh: Bool = false) async {
        guard !runtimes.isEmpty, duringRefresh || (!busy && !polling) else { return }
        if !duringRefresh { polling = true }
        defer { if !duringRefresh { polling = false } }
        let generation = runtimeRevision
        await withTaskGroup(of: (UUID, Int, InstanceStatus).self) { group in
            for (id, runtime) in runtimes where state(for: id).operation == nil {
                let revision = state(for: id).revision
                group.addTask { (id, revision, await runtime.status()) }
            }
            for await (id, revision, status) in group {
                guard generation == runtimeRevision, let state = states[id],
                      state.revision == revision, state.runtimeStatus != status else { continue }
                states[id]?.runtimeStatus = status
            }
        }
    }

    private func log(_ message: String, for id: UUID) {
        let time = Date().formatted(date: .omitted, time: .standard)
        var logs = state(for: id).logs
        logs.append("\(time)  \(message)")
        states[id]?.logs = Array(logs.suffix(150))
    }
}

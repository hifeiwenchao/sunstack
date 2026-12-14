import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SunstackCore

struct InstanceState {
    var runtimeStatus: InstanceStatus = .stopped
    var isRunning: Bool { runtimeStatus == .ready }
    var installation: APKInstallationResult?
    var notice: String?
    var operation: String?
    var error: String?
    var logs: [String] = []
    var appliedPerformance: InstancePerformance?
    fileprivate var showsEmulatorWindow: Bool?
    fileprivate var revision = 0
}

@MainActor final class AppModel: ObservableObject {
    @Published private(set) var sdkPath: String
    @Published private var catalog: InstanceCatalog
    var instances: [ManagedInstance] { catalog.active }
    var archived: [ManagedInstance] { catalog.archived }
    @Published private(set) var selectedID: UUID?
    @Published private(set) var environmentReady = false
    @Published private(set) var busy = false
    @Published private(set) var status = "检查运行环境"
    @Published private(set) var error: String?
    @Published private(set) var environmentError: String?
    @Published private(set) var setupPlan: SDKInstallPlan?
    @Published private(set) var setupProgress: Double?
    @Published private(set) var installingEnvironment = false
    @Published private(set) var cancellingEnvironment = false
    @Published private(set) var backupProgress: String?
    @Published private(set) var backupResult: String?
    private var exportingBackupID: UUID?
    @Published private var states: [UUID: InstanceState] = [:]

    private let defaults: UserDefaults
    let devicePairs: DevicePairStore
    let dataRoot: URL
    private var runtimes: [UUID: AndroidRuntime] = [:]
    private let previewFrames = PreviewFrameCache<PreviewFrame>()
    private var bootTasks: [UUID: Task<Void, Never>] = [:]
    private var environmentTask: Task<Void, Never>?
    private var installQueues: [UUID: [URL]] = [:]
    private var timer: Timer?
    private var stoppedPolling = StoppedInstancePolling()
    private var polling = false
    private var runtimeRevision = 0
    private var appliedSDK: URL?
    let host = HostArchitecture.current

    private var managedSDK: URL { dataRoot.appendingPathComponent("sdk", isDirectory: true) }

    var selectedInstance: ManagedInstance? {
        instances.first { $0.id == selectedID }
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
        guard let selectedID else { return false }
        return !busy && environmentReady && state(for: selectedID).isRunning && state(for: selectedID).operation == nil
    }

    init(defaults: UserDefaults = .standard, dataRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sunstack")) {
        self.defaults = defaults
        devicePairs = DevicePairStore(defaults: defaults)
        self.dataRoot = dataRoot
        let managedSDK = dataRoot.appendingPathComponent("sdk", isDirectory: true)
        let catalog = InstanceCatalog.load(from: defaults, avdHome: dataRoot.appendingPathComponent("avd"))
        self.catalog = catalog
        let lastID = defaults.string(forKey: "selectedInstance").flatMap(UUID.init(uuidString:))
        selectedID = catalog.active.first { $0.id == lastID }?.id ?? catalog.active.first?.id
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

    func canExportInstanceBackup(_ id: UUID) -> Bool {
        guard !busy, backupProgress == nil,
              let instance = (instances + archived).first(where: { $0.id == id }),
              state(for: id).runtimeStatus == .stopped, state(for: id).operation == nil else { return false }
        let disk = dataRoot.appendingPathComponent("avd/\(instance.avdName).avd/userdata-qemu.img")
        return FileManager.default.fileExists(atPath: disk.path)
    }

    func dismissBackupResult() { backupResult = nil }

    func exportInstanceBackup(_ id: UUID, to destination: URL) {
        guard canExportInstanceBackup(id), let instance = (instances + archived).first(where: { $0.id == id }) else { return }
        let tuning = instance.tuning ?? performance(for: id)
        let metadata = InstanceBackup.Metadata(name: instance.name, host: host, highResolution: tuning.highResolution,
                                               lowRefresh: tuning.lowRefresh, compatibleGraphics: tuning.compatibleGraphics,
                                               memory: tuning.memory)
        let source = dataRoot.appendingPathComponent("avd/\(instance.avdName).avd", isDirectory: true)
        exportingBackupID = id
        backupResult = nil
        backupProgress = "正在导出实例备份…"
        Task {
            defer {
                exportingBackupID = nil
                backupProgress = nil
            }
            do {
                try await Task.detached(priority: .utility) {
                    try InstanceBackup.export(from: source, metadata: metadata, to: destination)
                }.value
                backupResult = "已导出「\(instance.name)」的备份。"
            } catch {
                backupResult = "导出失败。\(error.localizedDescription)"
            }
        }
    }

    func restoreInstanceBackup(from backup: URL) {
        guard !busy, backupProgress == nil else { return }
        guard catalog.availablePort() != nil else {
            backupResult = "没有可用的实例端口。"
            return
        }
        let id = UUID()
        let avdName = "sunstack_\(id.uuidString.lowercased())"
        let home = dataRoot.appendingPathComponent("avd", isDirectory: true)
        let sdk = SDKLayout(root: URL(fileURLWithPath: sdkPath))
        backupResult = nil
        backupProgress = "正在校验并导入实例备份…"
        Task {
            defer { backupProgress = nil }
            do {
                let metadata = try await Task.detached(priority: .utility) {
                    try InstanceBackup.restore(from: backup, in: home, avdName: avdName, sdk: sdk)
                }.value
                do {
                    guard let port = catalog.availablePort() else { throw SunstackError("没有可用的实例端口。") }
                    let known = Set((instances + archived).map(\.name))
                    var name = metadata.name
                    var suffix = 2
                    while known.contains(name) {
                        name = "\(metadata.name)（\(suffix)）"
                        suffix += 1
                    }
                    let tuning = InstancePerformance(highResolution: metadata.highResolution, lowRefresh: metadata.lowRefresh,
                                                     compatibleGraphics: metadata.compatibleGraphics, memory: metadata.memory)
                    try registerInstance(ManagedInstance(id: id, name: name, avdName: avdName, port: port, tuning: tuning))
                    backupResult = "已导入新实例「\(name)」。"
                } catch {
                    try? FileManager.default.removeItem(at: home.appendingPathComponent(avdName + ".ini"))
                    try? FileManager.default.removeItem(at: home.appendingPathComponent(avdName + ".avd"))
                    throw error
                }
            } catch {
                backupResult = "导入失败。\(error.localizedDescription)"
            }
        }
    }

    func renameInstance(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = instances.firstIndex(where: { $0.id == id }),
              !busy, exportingBackupID != id, state(for: id).operation == nil else { return }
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
        instances.contains { $0.id == id } && environmentReady && !busy && exportingBackupID != id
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
            if self.selectedID == id {
                self.selectedID = self.instances.first?.id
                self.defaults.set(self.selectedID?.uuidString, forKey: "selectedInstance")
            }
        }
    }

    private func saveInstances(_ updated: [ManagedInstance], archived savedArchives: [ManagedInstance]? = nil) throws {
        let updatedCatalog = InstanceCatalog(active: updated, archived: savedArchives ?? archived)
        try updatedCatalog.save(to: defaults)
        catalog = updatedCatalog
    }

    func restoreInstance(_ id: UUID) {
        guard exportingBackupID != id else { return }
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
        guard canChooseAPK, let selectedInstance else { return }
        let id = selectedInstance.id
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = true
        panel.prompt = "安装"
        panel.message = "将所选 APK 安装到「\(selectedInstance.name)」。"
        if panel.runModal() == .OK { enqueueInstalls(panel.urls, for: id) }
    }

    func dismissInstallation(for id: UUID) {
        states[id]?.installation = nil
    }

    func openInstalledApp(_ packageID: String, for id: UUID) {
        guard state(for: id).isRunning,
              let app = states[id]?.installation?.apps.last(where: { $0.packageID == packageID && $0.component != nil }) else { return }
        perform(id, "正在打开应用") { runtime in try await runtime.launch(app) }
    }

    func openAPK(_ url: URL) {
        guard let selectedID else { return }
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
            var installed: [APKInfo] = []
            var failures: [String] = []
            for (index, url) in urls.enumerated() {
                if urls.count > 1 {
                    self.states[id]?.operation = "正在安装 APK（\(index + 1)/\(urls.count)）"
                }
                do {
                    installed.append(try await runtime.installAPK(url))
                } catch {
                    let reason = urls.count > 1 ? "\(url.lastPathComponent)：\(error.localizedDescription)" : error.localizedDescription
                    failures.append(reason)
                    self.log(reason, for: id)
                }
            }
            if !installed.isEmpty {
                let result = APKInstallationResult(apps: installed)
                self.states[id]?.installation = result
                self.log(result.summary, for: id)
            }
            if !failures.isEmpty {
                self.states[id]?.error = failures.joined(separator: "\n")
                self.states[id]?.runtimeStatus = await runtime.status()
            }
        }
    }

    func canStartPair(_ pair: DevicePair) -> Bool {
        pairLaunchPlan(pair) != nil
    }

    func startPair(_ pair: DevicePair) -> Bool {
        guard let stopped = pairLaunchPlan(pair) else { return false }
        for id in stopped { start(id, showsEmulatorWindow: false) }
        return true
    }

    private func pairLaunchPlan(_ pair: DevicePair) -> [UUID]? {
        guard environmentReady, !busy else { return nil }
        let booting = Set(pair.instanceIDs.filter(canCancelBoot))
        return pair.instancesToStart(states: states, bootingIDs: booting)
    }

    func start(_ id: UUID, showsEmulatorWindow: Bool? = nil) {
        guard state(for: id).runtimeStatus == .stopped else { return }
        bootTasks[id] = perform(id, "正在启动安卓") { runtime in
            try await self.launch(runtime, for: id, using: self.performance(for: id), showsEmulatorWindow: showsEmulatorWindow)
        }
    }

    func applyPerformance(_ id: UUID) {
        guard state(for: id).isRunning else { return }
        let requested = performance(for: id)
        let showsEmulatorWindow = state(for: id).showsEmulatorWindow
        perform(id, "正在重启并应用性能设置") { runtime in
            try await runtime.stop()
            self.states[id]?.appliedPerformance = nil
            self.states[id]?.showsEmulatorWindow = nil
            try await self.launch(runtime, for: id, using: requested, showsEmulatorWindow: showsEmulatorWindow)
        }
    }

    private func launch(_ runtime: AndroidRuntime, for id: UUID, using requested: InstancePerformance,
                        showsEmulatorWindow: Bool?) async throws {
        let showsWindow = showsEmulatorWindow ?? defaults.bool(forKey: "useOriginalEmulatorWindow")
        states[id]?.runtimeStatus = .booting
        try await runtime.start(showsEmulatorWindow: showsWindow,
                                compactDisplay: !requested.highResolution,
                                useHostGPU: host == .appleSilicon && !requested.compatibleGraphics,
                                memory: requested.memory)
        states[id]?.appliedPerformance = requested
        states[id]?.showsEmulatorWindow = showsWindow
        states[id]?.runtimeStatus = .ready
        log("安卓已就绪。", for: id)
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
            self.states[id]?.appliedPerformance = nil
            self.states[id]?.showsEmulatorWindow = nil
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

    private func emulatorLog(_ id: UUID) -> URL? {
        guard let instance = instances.first(where: { $0.id == id }) else { return nil }
        return (runtimes[id] ?? runtime(for: instance)).emulatorLog
    }

    func hasEmulatorLog(_ id: UUID) -> Bool {
        emulatorLog(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func openEmulatorLog(_ id: UUID) {
        guard let url = emulatorLog(id) else { return }
        if !NSWorkspace.shared.open(url) {
            states[id]?.error = "无法打开此实例的运行日志。"
        }
    }

    func previewFrame(for id: UUID, consumer: UUID) async throws -> PreviewFrame {
        let runtime = try previewRuntime(for: id)
        return try await previewFrames.frame(for: id, consumer: consumer) { try await runtime.capturePreviewFrame() }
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
        guard !busy, exportingBackupID != id, environmentReady || !requiresReadySDK, let runtime = runtimes[id],
              state(for: id).operation == nil else { return nil }
        stoppedPolling.reset(id)
        previewFrames.invalidate(id, cancellingCapture: true)
        states[id]?.installation = nil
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

    func applicationBecameActive() async {
        stoppedPolling = StoppedInstancePolling()
        await pollInstances()
    }

    private func pollInstances(duringRefresh: Bool = false) async {
        guard !runtimes.isEmpty, duringRefresh || (!busy && !polling) else { return }
        if !duringRefresh { polling = true }
        defer { if !duringRefresh { polling = false } }
        let generation = runtimeRevision
        await withTaskGroup(of: (UUID, Int, InstanceStatus).self) { group in
            for (id, runtime) in runtimes where state(for: id).operation == nil {
                guard duringRefresh || stoppedPolling.isDue(id) else { continue }
                let revision = state(for: id).revision
                group.addTask { (id, revision, await runtime.status()) }
            }
            for await (id, revision, status) in group {
                guard generation == runtimeRevision, let state = states[id],
                      state.revision == revision else { continue }
                stoppedPolling.record(status, for: id)
                guard state.runtimeStatus != status else { continue }
                states[id]?.runtimeStatus = status
                if status == .stopped {
                    states[id]?.appliedPerformance = nil
                    states[id]?.showsEmulatorWindow = nil
                }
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

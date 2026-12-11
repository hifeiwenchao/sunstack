import SwiftUI
import SunstackCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var deviceWindows: DeviceWindowLayout
    @State private var showArchives = false
    @AppStorage("compatibleGraphics") private var compatibleGraphics = false
    @AppStorage("highResolutionDisplay") private var highResolutionDisplay = false
    @AppStorage("useOriginalEmulatorWindow") private var useOriginalEmulatorWindow = false
    @State private var showsEnvironment = false
    @State private var showsNewInstance = false
    @State private var newName = ""
    @State private var newInstanceError: String?
    @State private var instanceToRename: ManagedInstance?
    @State private var instanceToRemove: ManagedInstance?
    @State private var showsRemoveConfirmation = false
    @State private var showsActivity = false
    @State private var navigationRequest: AndroidNavigationRequest?
    @FocusState private var isNameFocused: Bool

    private var accent: Color {
        colorScheme == .dark
            ? Color(red: 0.34, green: 0.47, blue: 0.95)
            : Color(red: 0.23, green: 0.34, blue: 0.78)
    }

    private var surface: Color { Color(nsColor: .controlBackgroundColor) }
    private var border: Color { Color(nsColor: .separatorColor).opacity(0.55) }
    private var green: Color { Color(nsColor: .systemGreen) }
    private var orange: Color { Color(nsColor: .systemOrange) }

    var body: some View {
        VStack(spacing: 0) {
            windowHeader
            Divider()
            HStack(spacing: 0) {
                instanceList
                    .frame(width: 228)
                Divider()
                detailPanel
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .sheet(isPresented: $showsNewInstance) { newInstanceSheet }
        .sheet(isPresented: $showArchives) { ArchiveList(model: model) }
        .sheet(item: $instanceToRename) { renameInstanceSheet($0) }
        .confirmationDialog("归档或删除实例", isPresented: $showsRemoveConfirmation, titleVisibility: .visible,
                            presenting: instanceToRemove) { instance in
            Button("归档并保留数据") {
                model.removeInstance(instance.id, deleteData: false)
            }
            Button("删除实例和安卓数据", role: .destructive) {
                model.removeInstance(instance.id, deleteData: true)
            }
            Button("取消", role: .cancel) {}
        } message: { instance in
            Text("归档或删除「\(instance.name)」都会释放它的端口。删除安卓数据会移除其中的应用和文件。")
        }
        .sheet(isPresented: Binding(
            get: { model.setupPlan != nil },
            set: { if !$0 { model.cancelEnvironmentSetup() } }
        )) {
            if let plan = model.setupPlan { environmentLicense(plan) }
        }
    }

    private var windowHeader: some View {
        HStack(spacing: 10) {
            if let icon = SunstackIcon.image {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 35, height: 35)
                    .accessibilityHidden(true)
            }
            Text("晴叠").font(.system(size: 15, weight: .bold))
            Text("Sunstack")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            DevicePairMenu(model: model, store: model.devicePairs, tile: tile)
            Button(action: model.showData) {
                Label("数据目录", systemImage: "folder")
            }
            .buttonStyle(.borderless)
            .help("在访达中打开 Sunstack 数据目录")

            Button {
                showsEnvironment.toggle()
            } label: {
                HStack(spacing: 8) {
                    Label("运行环境", systemImage: "gearshape")
                    statusBadge(
                        model.installingEnvironment ? "下载中" : model.busy ? "检查中" : model.environmentReady ? "已就绪" : "待配置",
                        color: model.busy ? accent : model.environmentReady ? green : orange
                    )
                }
            }
            .buttonStyle(.bordered)
            .popover(isPresented: $showsEnvironment, arrowEdge: .bottom) {
                environmentPanel
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 30)
        .padding(.bottom, 11)
        .background(.bar)
    }

    private var instanceList: some View {
        VStack(spacing: 0) {
            HStack {
                sectionTitle("安卓实例", symbol: "square.stack.3d.up")
                Spacer()
                Button(action: showNewInstance) {
                    Label("新建", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("新建实例")
                .help("新建实例")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(model.instances) { instance in
                        instanceRow(instance, state: model.state(for: instance.id))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            Divider()
            InstanceBackupFeedback(model: model)
            Button {
                InstanceBackupActions.restore(using: model)
            } label: {
                Label("导入实例备份…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || model.backupProgress != nil)
            .padding(.top, 10)
            Button { showArchives = true } label: {
                Label("已归档（\(model.archived.count)）", systemImage: "archivebox")
            }
            .buttonStyle(.borderless)
            .padding(10)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.bar)
    }

    private func instanceRow(_ instance: ManagedInstance, state: InstanceState) -> some View {
        let selected = model.selectedID == instance.id
        let occupied = state.operation != nil
        let statusColor = instanceStatusColor(state)
        let statusText = instanceStatusText(state)

        return HStack(spacing: 4) {
            Button {
                model.selectInstance(instance.id)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "iphone")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(selected ? accent : Color.secondary)
                        .frame(width: 27, height: 32)
                        .background(selected ? accent.opacity(0.10) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(instance.name)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                        Label(statusText, systemImage: "circle.fill")
                            .font(.caption)
                            .foregroundStyle(occupied ? accent : statusColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(instance.name)
            .accessibilityValue(state.operation ?? statusText)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(instance.name)

            if model.canCancelBoot(instance.id) {
                Button { model.cancelBoot(instance.id) } label: {
                    Image(systemName: "xmark").frame(width: 16, height: 16)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("取消启动\(instance.name)")
                .help("取消启动\(instance.name)")
            } else if occupied {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 26)
                    .help(state.operation ?? "")
            } else {
                Button {
                    if state.runtimeStatus == .stopped {
                        startInstance(instance.id)
                    } else {
                        model.stop(instance.id)
                    }
                } label: {
                    Image(systemName: state.runtimeStatus == .stopped ? "play.fill" : "stop.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.bordered)
                .disabled(model.busy || (state.runtimeStatus == .stopped && !model.environmentReady))
                .accessibilityLabel(state.runtimeStatus == .stopped ? "启动\(instance.name)" : "停止\(instance.name)")
                .help(state.runtimeStatus == .stopped ? "启动\(instance.name)" : "停止\(instance.name)")
            }
        }
        .padding(.trailing, 8)
        .background(selected ? accent.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            Button("重命名…") { showRename(instance) }
                .disabled(model.busy || occupied)
            Button("导出实例备份…") { InstanceBackupActions.export(instance, using: model) }
                .disabled(!model.canExportInstanceBackup(instance.id))
            Button("归档或删除…") { showRemove(instance) }
                .disabled(!model.canRemoveInstance(instance.id))
        }
    }

    private func instanceStatusText(_ state: InstanceState) -> String {
        if let operation = state.operation { return operation }
        switch state.runtimeStatus {
        case .stopped: return "已停止"
        case .booting: return "启动中"
        case .ready: return "已就绪"
        case .disconnected: return "连接中断"
        }
    }

    private func instanceStatusColor(_ state: InstanceState) -> Color {
        switch state.runtimeStatus {
        case .stopped: return .secondary
        case .booting: return accent
        case .ready: return green
        case .disconnected: return orange
        }
    }

    private func showRename(_ instance: ManagedInstance) {
        newName = instance.name
        instanceToRename = instance
    }

    private func showNewInstance() {
        newName = ""
        newInstanceError = nil
        showsNewInstance = true
    }

    private func showRemove(_ instance: ManagedInstance) {
        instanceToRemove = instance
        showsRemoveConfirmation = true
    }

    private func renameInstanceSheet(_ instance: ManagedInstance) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名安卓实例").font(.title2.weight(.semibold))
            TextField("实例名称", text: $newName)
                .focused($isNameFocused)
            HStack {
                Spacer()
                Button("取消") { instanceToRename = nil }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    model.renameInstance(instance.id, to: newName)
                    instanceToRename = nil
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 350)
        .onAppear { isNameFocused = true }
    }

    private var newInstanceSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建安卓实例")
                .font(.title2.weight(.semibold))
            TextField("实例名称", text: $newName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("实例名称")
                .focused($isNameFocused)

            if let newInstanceError {
                Text(newInstanceError)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { showsNewInstance = false }
                    .keyboardShortcut(.cancelAction)
                Button("新建") {
                    let count = model.instances.count
                    model.addInstance(named: newName)
                    if model.instances.count > count {
                        showsNewInstance = false
                    } else {
                        newInstanceError = model.error
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 350)
        .onAppear { isNameFocused = true }
    }

    @ViewBuilder
    private var detailPanel: some View {
        if let instance = model.selectedInstance {
            instanceDetail(instance)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                environmentFeedback
                VStack(spacing: 12) {
                    Image(systemName: "iphone").font(.largeTitle).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("还没有安卓实例").font(.headline)
                    Button("新建实例", action: showNewInstance)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(12)
        }
    }

    private func instanceDetail(_ instance: ManagedInstance) -> some View {
        let state = model.state(for: instance.id)

        return VStack(alignment: .leading, spacing: 10) {
            instanceHeader(instance, state: state)
            feedback(state, id: instance.id)
            if state.isRunning {
                AndroidDeviceScreen(model: model, instanceID: instance.id, navigationRequest: navigationRequest)
                    .id(instance.id)
            } else {
                stoppedPanel(instance, state: state)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("实例详情")
        .id(instance.id)
    }

    private func instanceHeader(_ instance: ManagedInstance, state: InstanceState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(instance.name)
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .help(instance.name)
                statusBadge(instanceStatusText(state), color: state.operation != nil ? accent : instanceStatusColor(state))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Menu {
                    Button("重命名…") { showRename(instance) }
                        .disabled(model.busy || state.operation != nil)
                    Button("归档或删除…") { showRemove(instance) }
                        .disabled(!model.canRemoveInstance(instance.id))
                    Divider()
                    Button("活动记录…") { showsActivity = true }
                    Button("打开模拟器日志") { model.openEmulatorLog(instance.id) }
                        .disabled(!model.hasEmulatorLog(instance.id))
                } label: {
                    Image(systemName: "ellipsis.circle").accessibilityLabel("实例管理与日志")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .popover(isPresented: $showsActivity, arrowEdge: .bottom) {
                    activityPanel(instance, state: model.state(for: instance.id))
                }
            }
            HStack(spacing: 8) {
                Button(action: model.chooseAPK) {
                    Label("安装 APK…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canChooseAPK)

                Button { navigationRequest = AndroidNavigationRequest(key: .back) } label: {
                    Label("返回", systemImage: "arrow.uturn.backward")
                }
                .disabled(!model.environmentReady || !state.isRunning || state.operation != nil)
                Button { navigationRequest = AndroidNavigationRequest(key: .home) } label: {
                    Label("主页", systemImage: "house")
                }
                .disabled(!model.environmentReady || !state.isRunning || state.operation != nil)
                Button {
                    openWindow(id: AndroidDeviceWindow.sceneID, value: instance.id)
                } label: {
                    Label("独立窗口", systemImage: "macwindow")
                }
                if model.instances.filter({ model.state(for: $0.id).isRunning }).count >= 2 {
                    if model.state(for: instance.id).isRunning {
                        let others = model.instances.filter { $0.id != instance.id && model.state(for: $0.id).isRunning }
                        if others.count == 1, let other = others.first {
                            Button { tile(instance.id, other.id) } label: {
                                Image(systemName: "rectangle.split.2x1").accessibilityLabel("并排窗口")
                            }.help("并排窗口")
                        } else {
                            Menu("并排") {
                                ForEach(others) { other in Button(other.name) { tile(instance.id, other.id) } }
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
                powerButton(instance, state: state)
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(border).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func powerButton(_ instance: ManagedInstance, state: InstanceState) -> some View {
        if model.canCancelBoot(instance.id) {
            Button { model.cancelBoot(instance.id) } label: {
                Label("取消启动", systemImage: "xmark")
            }
        } else if state.runtimeStatus == .stopped {
            Button { startInstance(instance.id) } label: {
                Label("启动", systemImage: "play.fill")
            }
            .disabled(model.busy || !model.environmentReady || state.operation != nil)
        } else {
            Button { model.stop(instance.id) } label: {
                Label("停止", systemImage: "stop.fill")
            }
            .disabled(model.busy || state.operation != nil)
        }
    }

    private func stoppedPanel(_ instance: ManagedInstance, state: InstanceState) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(instanceStatusText(state)).font(.title3.weight(.medium))
            if state.runtimeStatus == .stopped && state.operation == nil {
                Button { startInstance(instance.id) } label: {
                    Label("启动安卓", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy || !model.environmentReady)
            } else if model.canCancelBoot(instance.id) {
                ProgressView().controlSize(.small)
                Button("取消启动") { model.cancelBoot(instance.id) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func tile(_ left: UUID, _ right: UUID) {
        deviceWindows.tile([left, right]) { openWindow(id: AndroidDeviceWindow.sceneID, value: $0) }
    }

    private func startInstance(_ id: UUID) {
        model.start(id)
        if !useOriginalEmulatorWindow && model.canCancelBoot(id) {
            openWindow(id: AndroidDeviceWindow.sceneID, value: id)
        }
    }

    @ViewBuilder
    private var environmentFeedback: some View {
        if model.installingEnvironment {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(model.status, systemImage: "arrow.down.circle")
                        .font(.callout)
                    Spacer()
                    Button("取消下载", action: model.cancelEnvironmentDownload)
                        .disabled(model.cancellingEnvironment)
                }
                if let fraction = model.setupProgress {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        } else if model.busy {
            notice(model.status, color: accent) {
                ProgressView().controlSize(.small)
            }
        } else if !model.environmentReady {
            VStack(alignment: .leading, spacing: 8) {
                Label(model.error ?? model.environmentError ?? model.status, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if model.status == "已取消下载" { Text(model.status).foregroundStyle(.secondary) }
                environmentActions
            }
            .font(.callout)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        } else if let error = model.error {
            notice(error, color: .red) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func feedback(_ state: InstanceState, id: UUID) -> some View {
        environmentFeedback
        InstallationFeedback(model: model, instanceID: id)

        if let operation = state.operation {
            notice(operation, color: accent) {
                ProgressView().controlSize(.small)
            }
        } else if let error = state.error {
            notice(error, color: .red) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        } else if let text = state.notice {
            notice(text, color: green) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(green)
            }
        }
    }

    private func notice<Icon: View>(_ text: String, color: Color, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(alignment: .center, spacing: 10) {
            icon().accessibilityHidden(true)
            Text(text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(12)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    private var environmentPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("安卓运行环境", symbol: "gearshape")
            Text("所有实例共享运行组件。晴叠可自动从 Google 下载并安装所需组件。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.environmentReady {
                Label("运行组件已就绪", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(green)
                    .font(.callout)
            } else if let error = model.error ?? model.environmentError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(orange)
                    .textSelection(.enabled)
            }

            if model.host == .intel {
                Text("Intel 镜像使用 x86_64。雷速 ARM APK 兼容性尚未通过验证。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(model.sdkPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            environmentActions
            Divider()
            if model.host == .appleSilicon {
                Picker("默认图形渲染", selection: $compatibleGraphics) {
                    Text("Mac GPU").tag(false)
                    Text("模拟器自动选择（兼容模式）").tag(true)
                }
            }
            Picker("默认分辨率", selection: $highResolutionDisplay) {
                Text("720p · 适合多开").tag(false)
                Text("1080p").tag(true)
            }
            Toggle("下次启动使用原版模拟器窗口", isOn: $useOriginalEmulatorWindow)
        }
        .padding(17)
        .frame(width: 360, alignment: .leading)
    }

    private var environmentActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !model.environmentReady {
                    Button("下载运行环境") {
                        showsEnvironment = false
                        model.prepareEnvironment()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canChooseSDK)
                }
                Button("使用已有 SDK…") {
                    showsEnvironment = false
                    model.chooseSDK()
                }
                .disabled(!model.canChooseSDK)
                Button("重新检查", action: model.refresh)
                    .disabled(model.busy || model.instances.contains { model.state(for: $0.id).operation != nil })
            }
            if model.canUseManagedSDK {
                Button("切换到晴叠管理的 SDK", action: model.useManagedSDK)
            }
        }
        .buttonStyle(.bordered)
    }

    private func environmentLicense(_ plan: SDKInstallPlan) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("准备安卓运行环境").font(.title2.weight(.semibold))
            Text("晴叠将下载系统镜像和运行组件，预计下载 \(ByteCountFormatter.string(fromByteCount: plan.totalSize, countStyle: .file))。请阅读 Google 提供的许可条款。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(plan.licenses, id: \.id) { license in
                        Text(license.id).font(.headline)
                        Text(license.text).font(.caption).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(height: 260)
            .background(surface, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("取消", action: model.cancelEnvironmentSetup)
                    .keyboardShortcut(.cancelAction)
                Button("同意并下载", action: model.installEnvironment)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func activityPanel(_ instance: ManagedInstance, state: InstanceState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("活动记录", symbol: "clock")
            HStack {
                Button("复制活动记录") { model.copyActivity(instance.id) }
                    .disabled(state.logs.isEmpty)
                Button("打开模拟器日志") { model.openEmulatorLog(instance.id) }
                    .disabled(!model.hasEmulatorLog(instance.id))
            }
            ScrollView {
                if state.logs.isEmpty {
                    Text("暂无活动").font(.callout)
                } else {
                    Text(state.logs.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .lineSpacing(4)
                        .textSelection(.enabled)
                }
            }
            .frame(maxHeight: 280)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(width: 360)
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 13, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func statusBadge(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(title)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
    }
}

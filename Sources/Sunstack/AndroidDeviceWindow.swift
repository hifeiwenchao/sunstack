import SwiftUI
import UniformTypeIdentifiers

struct AndroidDeviceWindow: View {
    static let sceneID = "android-device"

    @ObservedObject var model: AppModel
    let instanceID: UUID?
    @State private var showsControls = false
    @State private var metrics: AndroidPreviewMetrics?

    var body: some View {
        Group {
            if let instance = model.instances.first(where: { $0.id == instanceID }) {
                let state = model.state(for: instance.id)
                VStack(spacing: 0) {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            if state.isRunning {
                                AndroidDeviceScreen(model: model, instanceID: instance.id, navigationRequest: nil,
                                                    reportMetrics: showsControls ? { metrics = $0 } : nil)
                            } else {
                                unavailable(instance, state: state)
                            }
                            Divider()
                            AndroidDeviceControls(model: model, instanceID: instance.id, showsDetails: showsControls,
                                                  panelWidth: min(280, max(0, geometry.size.width - 45)), metrics: metrics)
                        }
                    }
                    InstallationFeedback(model: model, instanceID: instance.id)
                    if let error = state.error {
                        Text(error)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .padding(12)
                    }
                }
                .navigationTitle(instance.name)
                .onChange(of: state.operation) { _ in metrics = nil }
                .onChange(of: showsControls) { _ in metrics = nil }
                .toolbar {
                    ToolbarItemGroup {
                        Button { showsControls.toggle() } label: {
                            Label("设备工具", systemImage: "sidebar.right")
                        }
                    }
                }
            } else {
                Text("找不到此安卓实例。")
                    .foregroundStyle(.secondary)
                    .navigationTitle("安卓设备")
            }
        }
        .frame(minWidth: 240, minHeight: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unavailable(_ instance: ManagedInstance, state: InstanceState) -> some View {
        VStack(spacing: 12) {
            if let operation = state.operation {
                ProgressView()
                Text(operation).foregroundStyle(.secondary)
                if model.canCancelBoot(instance.id) {
                    Button("取消启动") { model.cancelBoot(instance.id) }
                }
            } else if state.runtimeStatus == .stopped {
                Text("安卓实例已停止。").foregroundStyle(.secondary)
                Button("启动安卓") { model.start(instance.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy || !model.environmentReady)
            } else {
                Text(state.runtimeStatus == .booting ? "安卓正在启动…" : "安卓连接中断。")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AndroidDeviceScreen: View {
    @ObservedObject var model: AppModel
    let instanceID: UUID
    let navigationRequest: AndroidNavigationRequest?
    var reportMetrics: ((AndroidPreviewMetrics) -> Void)? = nil
    @State private var previewConsumer = UUID()
    @State private var dropTargeted = false
    @State private var transferMessage: String?

    var body: some View {
        let state = model.state(for: instanceID)
        AndroidPreview(
            ready: model.environmentReady && state.isRunning && state.operation == nil,
            navigationRequest: navigationRequest,
            capture: { try await model.previewFrame(for: instanceID, consumer: previewConsumer) },
            tap: { x, y in try await model.tapPreview(for: instanceID, x: x, y: y) },
            swipe: { fromX, fromY, toX, toY, durationMS in
                try await model.swipePreview(for: instanceID, fromX: fromX, fromY: fromY,
                                            toX: toX, toY: toY, durationMS: durationMS)
            },
            press: { key in try await model.pressPreviewKey(key, for: instanceID) },
            paste: { text in try await model.deviceRuntime(for: instanceID).pasteText(text) },
            lowRefresh: model.performance(for: instanceID).lowRefresh,
            reportMetrics: reportMetrics
        )
        .id(instanceID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            guard state.isRunning, state.operation == nil, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            receiveFiles(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .allowsHitTesting(false)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let transferMessage {
                HStack {
                    Text(transferMessage).font(.caption).textSelection(.enabled)
                    Button { self.transferMessage = nil } label: {
                        Label("关闭", systemImage: "xmark")
                    }
                    .labelStyle(.iconOnly)
                }
                .padding(6)
                .background(.regularMaterial)
            }
        }
    }

    private func receiveFiles(_ urls: [URL]) {
        let apks = urls.filter { $0.pathExtension.lowercased() == "apk" }
        let files = urls.filter { $0.pathExtension.lowercased() != "apk" }
        guard !files.isEmpty else {
            model.installFiles(apks, for: instanceID)
            return
        }
        Task {
            var outcomes: [String] = []
            for file in files {
                let accessed = file.startAccessingSecurityScopedResource()
                defer { if accessed { file.stopAccessingSecurityScopedResource() } }
                do {
                    let path = try await model.deviceRuntime(for: instanceID).importFile(file)
                    outcomes.append("已导入 \(path)")
                } catch {
                    outcomes.append("\(file.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            transferMessage = outcomes.joined(separator: "\n")
            if !apks.isEmpty { model.installFiles(apks, for: instanceID) }
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers
import SunstackCore

struct AndroidDeviceControls: View {
    @ObservedObject var model: AppModel
    let instanceID: UUID
    let showsDetails: Bool
    let metrics: AndroidPreviewMetrics?
    @State private var files: [String] = []
    @State private var showsFiles = false
    @State private var operation: Task<Void, Never>?
    @State private var message: String?

    private var canOperate: Bool {
        let state = model.state(for: instanceID)
        return model.environmentReady && state.isRunning && state.operation == nil && operation == nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(spacing: 6) {
                    key(.back, "返回", "arrow.uturn.backward")
                    key(.home, "主页", "house")
                    key(.recents, "最近应用", "square.on.square")
                    Divider()
                    key(.volumeDown, "降低音量", "speaker.minus")
                    key(.volumeUp, "提高音量", "speaker.plus")
                    action("旋转屏幕", "rotate.right") { run { try await $0.rotate(); return nil } }
                    action("保存截图…", "camera") { saveScreenshot() }
                }
                .padding(.vertical, 8)
            }
            .frame(width: 44)
            .accessibilityLabel("设备操作")
            if showsDetails {
                Divider()
                ScrollView {
                    details
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 172)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if operation != nil { ProgressView().controlSize(.small) }
        }
        .alert("设备操作", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .background(.regularMaterial)
        .font(.callout)
        .popover(isPresented: $showsFiles) {
            VStack(alignment: .leading, spacing: 8) {
                Text("安卓文件").font(.headline)
                if files.isEmpty {
                    Text("暂无可导出的文件。").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(files, id: \.self) { file in
                                Button {
                                    showsFiles = false
                                    saveFile(file)
                                } label: {
                                    Text(file)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 250)
                }
            }
            .padding(12)
            .frame(width: 260, alignment: .leading)
        }
        .onDisappear {
            operation?.cancel()
            operation = nil
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("文件").font(.headline)
                Button("导入文件…") { chooseFile() }.disabled(!canOperate)
                Button("导出文件…") { loadFiles() }.disabled(!canOperate)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("性能").font(.headline)
                Toggle("高分辨率", isOn: preference(\.highResolution))
                Toggle("低刷新率", isOn: preference(\.lowRefresh))
                Toggle("兼容图形", isOn: preference(\.compatibleGraphics))
                if let metrics, model.state(for: instanceID).isRunning {
                    Text("\(metrics.width) × \(metrics.height) 像素")
                    Text("抓帧 \(metrics.capturesPerSecond, specifier: "%.1f") 次/秒")
                    Text("抓帧耗时 \(metrics.captureMilliseconds, specifier: "%.0f") ms")
                }
                Text("分辨率和图形设置在下次启动时应用。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func preference(_ keyPath: WritableKeyPath<InstancePerformance, Bool>) -> Binding<Bool> {
        Binding {
            model.performance(for: instanceID)[keyPath: keyPath]
        } set: { selected in
            var updated = model.performance(for: instanceID)
            updated[keyPath: keyPath] = selected
            model.setPerformance(updated, for: instanceID)
        }
    }

    private func key(_ key: AndroidKey, _ title: String, _ symbol: String) -> some View {
        action(title, symbol) { run { try await $0.press(key); return nil } }
    }

    private func action(_ title: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly).frame(width: 26, height: 24)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
        .disabled(!canOperate)
    }

    private func run(_ action: @escaping (AndroidRuntime) async throws -> String?) {
        guard canOperate else { return }
        message = nil
        operation = Task {
            defer { if !Task.isCancelled { operation = nil } }
            do {
                let result = try await action(model.deviceRuntime(for: instanceID))
                if !Task.isCancelled { message = result }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let file = panel.url {
            if file.pathExtension.lowercased() == "apk" {
                model.installFiles([file], for: instanceID)
            } else {
                run { runtime in "已导入 \(try await runtime.importFile(file))" }
            }
        }
    }

    private func loadFiles() {
        run { runtime in
            let available = try await runtime.listFiles()
            try Task.checkCancellation()
            files = available
            showsFiles = true
            return nil
        }
    }

    private func saveScreenshot() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sunstack.png"
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        run { runtime in
            try await runtime.capture(to: destination)
            return "已保存 \(destination.lastPathComponent)"
        }
    }

    private func saveFile(_ name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        run { runtime in
            try await runtime.exportFile(named: name, to: destination)
            return "已导出 \(destination.lastPathComponent)"
        }
    }
}

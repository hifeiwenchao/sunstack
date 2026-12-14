import Charts
import SwiftUI
import SunstackCore

struct DevicePerformancePanel: View {
    @ObservedObject var model: AppModel
    let instanceID: UUID
    let metrics: AndroidPreviewMetrics?
    let hasLocalOperation: Bool

    @Environment(\.scenePhase) private var scenePhase
    @State private var diagnostics: EmulatorDiagnostics?
    @State private var diagnosticError: String?
    @State private var points: [Point] = []

    private struct Point: Identifiable {
        let id: ContinuousClock.Instant
        let cpu: Double?
        let memory: Double
    }

    private var instance: InstanceState { model.state(for: instanceID) }
    private var requested: InstancePerformance { model.performance(for: instanceID) }
    private var canSample: Bool { scenePhase == .active && instance.isRunning && instance.operation == nil && model.environmentReady }

    private var settingsPending: Bool {
        guard let applied = instance.appliedPerformance else { return true }
        return applied.highResolution != requested.highResolution
            || applied.memory != requested.memory
            || (model.host == .appleSilicon && applied.compatibleGraphics != requested.compatibleGraphics)
    }

    private func resolution(_ high: Bool) -> String { high ? "1080 × 1920" : "720 × 1280" }

    private func graphics(_ compatible: Bool) -> String {
        model.host == .appleSilicon && !compatible ? "主机图形" : "自动选择图形"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("性能诊断").font(.headline)
            if instance.isRunning {
                metricsSummary
                if let diagnosticError {
                    Text(diagnosticError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("最近 60 秒").font(.caption).foregroundStyle(.secondary)
                trend("CPU", readings: points.map { ($0.id, $0.cpu) }, unit: "%", color: .accentColor)
                trend("内存 RSS", readings: points.map { ($0.id, $0.memory) }, unit: " MiB", color: .teal)
            }
            Divider()
            Text("性能设置").font(.headline)
            if instance.isRunning {
                valueRow("当前", value: appliedSettings)
            }
            valueRow("下次启动", value: settingsDescription(requested))
            Toggle("高分辨率", isOn: preference(\.highResolution))
                .disabled(instance.operation != nil)
            Toggle("兼容图形", isOn: preference(\.compatibleGraphics))
                .disabled(instance.operation != nil || model.host != .appleSilicon)
            Picker("安卓内存", selection: preference(\.memory)) {
                ForEach(InstanceMemory.allCases, id: \.self) { memory in
                    Text("\(memory.rawValue) GiB").tag(memory)
                }
            }
            .disabled(instance.operation != nil)
            Toggle("低刷新率（即时）", isOn: preference(\.lowRefresh))
            if instance.isRunning {
                Button("重启并应用设置") { model.applyPerformance(instanceID) }
                    .disabled(!settingsPending || !model.environmentReady || instance.operation != nil || hasLocalOperation || model.busy)
            }
        }
        .task(id: canSample) {
            diagnostics = nil
            points = []
            diagnosticError = nil
            if canSample { await sample() }
        }
    }

    private var appliedSettings: String {
        if let applied = instance.appliedPerformance {
            return settingsDescription(applied)
        }
        guard let diagnostics else { return "读取中…" }
        return diagnostics.display.physical ?? "—"
    }

    private func settingsDescription(_ settings: InstancePerformance) -> String {
        "\(resolution(settings.highResolution))\n\(graphics(settings.compatibleGraphics))\n\(settings.memory.rawValue) GiB"
    }

    private var metricsSummary: some View {
        Group {
            if let metrics {
                valueRow("实际分辨率", value: "\(metrics.width) × \(metrics.height)")
                valueRow("抓帧", value: metrics.capturesPerSecond.formatted(.number.precision(.fractionLength(1))) + " 次/秒")
                valueRow("单帧耗时", value: metrics.captureMilliseconds.formatted(.number.precision(.fractionLength(0))) + " ms")
            } else {
                valueRow("实际分辨率", value: diagnostics?.display.effective ?? "—")
            }
            valueRow("渲染器", value: diagnostics?.renderer?.replacingOccurrences(of: " · ", with: "\n") ?? "—")
        }
    }

    private func valueRow(_ label: String, value: String, color: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(spacing: 5) {
                Text(label).fixedSize()
                if let color {
                    Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
                }
            }
            .frame(width: 76, alignment: .leading)
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func trend(_ label: String, readings: [(ContinuousClock.Instant, Double?)], unit: String, color: Color) -> some View {
        let last = readings.last?.0 ?? .now
        let displayValue = readings.last?.1.map { $0.formatted(.number.precision(.fractionLength(0))) + unit } ?? "—"
        return VStack(alignment: .leading, spacing: 4) {
            valueRow(label, value: displayValue, color: color)
            Chart {
                ForEach(readings, id: \.0) { timestamp, value in
                    if let value {
                        let offset = timestamp.duration(to: last).components
                        LineMark(x: .value("秒", 60 - Double(offset.seconds) - Double(offset.attoseconds) / 1e18),
                                 y: .value(label, value))
                            .foregroundStyle(color)
                    }
                }
            }
            .chartXScale(domain: 0...60)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 24)
            .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
            .accessibilityLabel("\(label) 最近 60 秒趋势")
            .help(label == "CPU" ? "100% 等于一个 CPU 核心的使用量" : "模拟器进程的常驻内存")
        }
    }

    private func preference<Value>(_ keyPath: WritableKeyPath<InstancePerformance, Value>) -> Binding<Value> {
        Binding {
            model.performance(for: instanceID)[keyPath: keyPath]
        } set: { selected in
            var updated = model.performance(for: instanceID)
            updated[keyPath: keyPath] = selected
            model.setPerformance(updated, for: instanceID)
        }
    }

    private func sample() async {
        var running: EmulatorDiagnostics?
        var previous: EmulatorProcessSample?
        while !Task.isCancelled {
            if running == nil {
                do {
                    running = try await model.deviceRuntime(for: instanceID).diagnostics()
                    try Task.checkCancellation()
                    diagnostics = running
                    diagnosticError = nil
                } catch is CancellationError {
                    return
                } catch {
                    diagnosticError = "暂时无法读取实例诊断。"
                }
            }
            if let current = running?.processSample() {
                let cpu = previous.flatMap { current.cpuPercent(since: $0) }
                points.append(Point(id: current.timestamp, cpu: cpu, memory: Double(current.residentBytes) / 1_048_576))
                points.removeAll { $0.id < current.timestamp - .seconds(60) }
                previous = current
            } else {
                points = []
                previous = nil
                running = nil
            }
            do { try await Task.sleep(for: running == nil ? .seconds(5) : .seconds(2)) }
            catch { return }
        }
    }
}

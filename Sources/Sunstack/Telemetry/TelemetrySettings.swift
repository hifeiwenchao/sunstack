import SwiftUI

struct DiagnosticConsentPrompt: ViewModifier {
    @ObservedObject var telemetry: TelemetryController

    func body(content: Content) -> some View {
        content.alert("允许晴叠发送崩溃与卡顿诊断吗？", isPresented: $telemetry.showsDiagnosticPrompt) {
            Button("不允许", role: .cancel) {
                Task { await telemetry.setDiagnosticsEnabled(false) }
            }
            Button("允许发送") {
                Task { await telemetry.setDiagnosticsEnabled(true) }
            }
        } message: {
            Text("本机有待发送的诊断。允许后，晴叠会发送近 7 天及今后的诊断，包括随机安装标识、版本、异常类型和代码位置，用于排查意外退出和无响应问题。\n\n选择「不允许」会清除当前待发诊断，30 天内不再询问。你可以随时在设置中更改。")
        }
    }
}

struct TelemetrySettings: View {
    @ObservedObject var telemetry: TelemetryController

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { telemetry.diagnosticsEnabled },
                    set: { enabled in Task { await telemetry.setDiagnosticsEnabled(enabled) } }
                )) {
                    Text("允许发送崩溃与卡顿诊断")
                    Text("用于排查意外退出和无响应问题。诊断包含构建号、异常类型、错误码、信号和晴叠代码中的调用位置。")
                }
                .disabled(telemetry.saving)
            } header: {
                Label("隐私与诊断", systemImage: "hand.raised")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("本机最多暂存 20 条诊断，保留 7 天。开启后会补发有效诊断。关闭会清除当前待发诊断，30 天内不再询问。")
                    if telemetry.storageError {
                        Text("无法读写诊断设置，请检查数据目录权限后重试。").foregroundStyle(.red)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            Section("启动统计与数据保留") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("晴叠每次启动时自动发送一次启动事件，用于统计安装量、启动次数和活跃情况。")
                    Text("启动和诊断事件会向 api.feiwenchao.com 发送随机安装标识、事件编号、发生时间、应用版本、macOS 版本和处理器架构。")
                    Text("服务器保留事件明细 30 天，长期保留安装记录、每日活跃数据和异常汇总。")
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(width: 500, height: 355)
    }
}

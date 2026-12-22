import SwiftUI

struct TelemetrySettings: View {
    @ObservedObject var telemetry: TelemetryController

    var body: some View {
        Form {
            Section {
                Toggle(isOn: selection(.startup)) {
                    Text("分享启动统计")
                    Text("从下次启动起，每次启动晴叠时发送一次，用于统计安装量、启动次数和活跃情况。")
                }
                Toggle(isOn: selection(.diagnostics)) {
                    Text("分享崩溃与卡顿诊断")
                    Text("通过 macOS 诊断定位意外退出和无响应问题。分享构建号、异常类型、错误码、信号和晴叠代码中的调用位置。")
                }
            } header: {
                Label("隐私与诊断", systemImage: "hand.raised")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("两项均向 api.feiwenchao.com 发送晴叠的随机安装标识、事件编号、时间、应用版本、macOS 版本和处理器架构。")
                    Text("服务器保留事件明细 30 天，长期保留安装记录、每日活跃数据和异常汇总。本机最多暂存 20 条待发诊断，保留 7 天。")
                    Text("随时关闭任一开关即可停止发送并清除对应的待发数据。")
                    if telemetry.storageError {
                        Text("无法读写诊断设置，请检查数据目录权限后重试。").foregroundStyle(.red)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(width: 500, height: 330)
        .disabled(telemetry.saving)
    }

    private func selection(_ category: TelemetryController.Category) -> Binding<Bool> {
        Binding {
            category == .startup ? telemetry.startupEnabled : telemetry.diagnosticsEnabled
        } set: { value in
            Task { await telemetry.set(category, enabled: value) }
        }
    }
}

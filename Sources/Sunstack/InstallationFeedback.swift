import SwiftUI
import SunstackCore

struct APKInstallationResult {
    let apps: [APKInfo]

    var summary: String {
        let installed = apps.count == 1 ? "APK 安装成功。" : "已安装 \(apps.count) 个 APK。"
        let missing = apps.filter { $0.component == nil }.map(\.label)
        return missing.isEmpty ? installed : installed + " 无桌面启动入口：" + missing.joined(separator: "、")
    }

    var launchable: [APKInfo] {
        var seen = Set<String>()
        return apps.reversed().filter { seen.insert($0.packageID).inserted && $0.component != nil }.reversed()
    }
}

struct InstallationFeedback: View {
    @ObservedObject var model: AppModel
    let instanceID: UUID

    var body: some View {
        if let result = model.state(for: instanceID).installation {
            HStack {
                Text(result.summary).font(.callout)
                Spacer()
                if let app = result.launchable.first {
                    if result.launchable.count == 1 {
                        Button("在安卓中打开") { model.openInstalledApp(app.packageID, for: instanceID) }
                    } else {
                        Menu("在安卓中打开") {
                            ForEach(result.launchable, id: \.packageID) { app in
                                Button(app.label) { model.openInstalledApp(app.packageID, for: instanceID) }
                            }
                        }
                    }
                }
                Button { model.dismissInstallation(for: instanceID) } label: {
                    Image(systemName: "xmark").accessibilityLabel("关闭安装结果")
                }.buttonStyle(.borderless)
            }.padding(8)
        }
    }
}

import SwiftUI
import AppKit
import SunstackCore

enum SunstackIcon {
    static let image: NSImage? = {
        let url: URL?
        if Bundle.main.bundleURL.pathExtension == "app" {
            url = Bundle.main.url(forResource: "SunstackIcon", withExtension: "icns")
        } else {
            url = Bundle.module.url(forResource: "SunstackIcon", withExtension: "png")
        }
        return url.flatMap(NSImage.init(contentsOf:))
    }()
}

struct SunstackApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = AppModel()
    @StateObject private var deviceWindows = DeviceWindowLayout()
    var body: some Scene {
        WindowGroup("晴叠 Sunstack") {
            ContentView(model: model)
                .environmentObject(deviceWindows)
                .frame(minWidth: 720, minHeight: 540)
                .onOpenURL { model.openAPK($0) }
        }
        .onChange(of: phase) { phase in
            if phase == .active { Task { await model.applicationBecameActive() } }
        }
        .defaultSize(width: 900, height: 680)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("安装 APK…") { model.chooseAPK() }
                    .keyboardShortcut("o")
                    .disabled(model.busy || !model.canChooseAPK)
            }
        }

        WindowGroup("安卓设备", id: AndroidDeviceWindow.sceneID, for: UUID.self) { $instanceID in
            AndroidDeviceWindow(model: model, instanceID: instanceID)
                .background {
                    if let instanceID {
                        DeviceWindowRegistration(layout: deviceWindows, instanceID: instanceID)
                            .id(instanceID)
                    }
                }
        }
        .defaultSize(width: 420, height: 760)
        .commandsRemoved()
    }
}

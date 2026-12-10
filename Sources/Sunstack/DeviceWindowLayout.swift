import AppKit
import SwiftUI

@MainActor final class DeviceWindowLayout: ObservableObject {
    private struct Placement: Codable {
        let screenID: String?
        let frame: CGRect
    }

    private final class WindowReference {
        weak var window: NSWindow?

        init(_ window: NSWindow) { self.window = window }
    }

    private let defaults: UserDefaults
    private let storageKey = "deviceWindowPlacements"
    private var placements: [String: Placement]
    private var windows: [UUID: WindowReference] = [:]
    private var pendingTiles: [UUID: CGRect] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        placements = defaults.data(forKey: storageKey).flatMap {
            try? JSONDecoder().decode([String: Placement].self, from: $0)
        } ?? [:]
    }

    func tile(_ instances: [UUID], open: (UUID) -> Void) {
        guard instances.count == 2, Set(instances).count == 2,
              let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let gap: CGFloat = 12
        let width = floor((area.width - gap) / 2)
        guard width > 0 else { return }
        pendingTiles = [
            instances[0]: CGRect(x: area.minX, y: area.minY, width: width, height: area.height),
            instances[1]: CGRect(x: area.minX + width + gap, y: area.minY,
                                 width: area.width - width - gap, height: area.height)
        ]
        for id in instances {
            if let window = windows[id]?.window {
                applyTile(window, id: id)
                window.orderFront(nil)
            } else {
                open(id)
            }
        }
    }

    func register(_ window: NSWindow, id: UUID) {
        guard windows[id]?.window !== window else { return }
        windows[id] = WindowReference(window)
        if pendingTiles[id] != nil {
            applyTile(window, id: id)
        } else if let placement = placements[id.uuidString],
                  let screen = NSScreen.screens.first(where: { screenID($0) == placement.screenID })
                        ?? window.screen ?? NSScreen.main {
            let area = screen.visibleFrame
            let frame = placement.frame.offsetBy(dx: area.minX, dy: area.minY)
            window.setFrame(clamp(frame, to: area), display: true)
        }
    }

    func unregister(_ window: NSWindow, id: UUID) {
        guard windows[id]?.window === window else { return }
        windows.removeValue(forKey: id)
    }

    func save(_ window: NSWindow, id: UUID) {
        guard windows[id]?.window === window, !window.styleMask.contains(.fullScreen),
              !window.isMiniaturized, let screen = window.screen else { return }
        let area = screen.visibleFrame
        let idString = id.uuidString
        let frame = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        let screenID = screenID(screen)
        guard placements[idString]?.screenID != screenID || placements[idString]?.frame != frame else { return }
        placements[idString] = Placement(screenID: screenID, frame: frame)
        if let data = try? JSONEncoder().encode(placements) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func applyTile(_ window: NSWindow, id: UUID) {
        guard !window.styleMask.contains(.fullScreen) else {
            window.toggleFullScreen(nil)
            return
        }
        guard let frame = pendingTiles.removeValue(forKey: id) else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.setFrame(frame, display: true)
        save(window, id: id)
    }

    func didExitFullScreen(_ window: NSWindow, id: UUID) {
        if pendingTiles[id] != nil {
            applyTile(window, id: id)
        } else {
            save(window, id: id)
        }
    }

    private func clamp(_ frame: CGRect, to area: CGRect) -> CGRect {
        let width = min(frame.width, area.width)
        let height = min(frame.height, area.height)
        return CGRect(x: min(max(frame.minX, area.minX), area.maxX - width),
                      y: min(max(frame.minY, area.minY), area.maxY - height),
                      width: width, height: height)
    }

    private func screenID(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let id = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, id) as String
    }
}

struct DeviceWindowRegistration: NSViewRepresentable {
    let layout: DeviceWindowLayout
    let instanceID: UUID

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(layout: layout, instanceID: instanceID)
    }

    func updateNSView(_ nsView: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        private let layout: DeviceWindowLayout
        private let instanceID: UUID
        private weak var registeredWindow: NSWindow?

        init(layout: DeviceWindowLayout, instanceID: UUID) {
            self.layout = layout
            self.instanceID = instanceID
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            if let previous = registeredWindow {
                notifications.removeObserver(self, name: nil, object: previous)
                layout.unregister(previous, id: instanceID)
            }
            registeredWindow = window
            guard let window else { return }
            // Let SwiftUI's initial scene size settle before applying the remembered frame.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.layout.register(window, id: self.instanceID)
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                             NSWindow.didEndLiveResizeNotification] {
                    notifications.addObserver(self, selector: #selector(self.frameChanged), name: name, object: window)
                }
                notifications.addObserver(self, selector: #selector(self.exitedFullScreen),
                                          name: NSWindow.didExitFullScreenNotification, object: window)
                notifications.addObserver(self, selector: #selector(self.closing),
                                          name: NSWindow.willCloseNotification, object: window)
            }
        }

        @objc private func frameChanged(_ notification: Notification) {
            guard let window = notification.object as? NSWindow,
                  notification.name == NSWindow.didEndLiveResizeNotification || !window.inLiveResize else { return }
            layout.save(window, id: instanceID)
        }

        @objc private func exitedFullScreen(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            layout.didExitFullScreen(window, id: instanceID)
        }

        @objc private func closing(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            layout.save(window, id: instanceID)
            layout.unregister(window, id: instanceID)
        }
    }
}

import AppKit
import Carbon.HIToolbox
import SwiftUI
import SunstackCore

struct AndroidPreview: View {
    let ready: Bool
    let navigationRequest: AndroidNavigationRequest?
    let capture: () async throws -> CGImage
    let tap: (Int, Int) async throws -> Void
    let swipe: (Int, Int, Int, Int, Int) async throws -> Void
    let press: (AndroidKey) async throws -> Void
    let paste: (String) async throws -> Void
    let lowRefresh: Bool
    let reportMetrics: ((AndroidPreviewMetrics) -> Void)?

    @Environment(\.scenePhase) private var scenePhase
    @State private var frame: CGImage?
    @State private var captureError: String?
    @State private var inputError: String?
    @State private var inputTask: Task<Void, Never>?
    @State private var windowActivity: PreviewWindowActivity = .hidden
    @State private var inputRevision = 0
    @State private var refreshAfterInputUntil: ContinuousClock.Instant?
    @State private var refreshDelay: Task<Void, Error>?
    @State private var inputQueue: [DeviceInput] = []

    private enum DeviceInput {
        case text(String)
        case key(AndroidKey)
        case pointer(() async throws -> Void)
    }

    private var shouldRefresh: Bool { refreshMode != .hidden }

    private var refreshMode: PreviewCadence.Mode {
        guard ready, windowActivity != .hidden, scenePhase == .active else { return .hidden }
        if lowRefresh { return .lowRefresh }
        return windowActivity == .key ? .key : .visible
    }

    var body: some View {
        VStack(spacing: 6) {
            screen
            if let inputError {
                Text(inputError).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .task(id: RefreshSettings(active: shouldRefresh, lowRefresh: lowRefresh, samplesMetrics: reportMetrics != nil)) {
            guard shouldRefresh else {
                captureError = nil
                clearInput()
                return
            }
            await refreshFrames()
        }
        .onChange(of: navigationRequest) { request in
            if let request { enqueueKey(request.key) }
        }
        .onDisappear {
            refreshDelay?.cancel()
            clearInput()
        }
    }

    private var screen: some View {
        ZStack {
            AndroidPreviewSurface(
                frame: frame,
                activityChanged: { activity in
                    windowActivity = activity
                    if activity == .key { refreshDelay?.cancel() }
                },
                tap: { x, y in enqueue(.pointer { try await tap(x, y) }) },
                swipe: { fromX, fromY, toX, toY, durationMS in
                    enqueue(.pointer { try await swipe(fromX, fromY, toX, toY, durationMS) })
                },
                press: enqueueKey,
                insertText: enqueueText
            )
            if frame == nil {
                placeholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var placeholder: some View {
        if let captureError {
            Text(captureError)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(16)
        } else if scenePhase != .active {
            Text("切回晴叠后继续预览。").foregroundStyle(.secondary)
        } else if !ready {
            Text("正在处理实例…").foregroundStyle(.secondary)
        } else {
            ProgressView().accessibilityLabel("正在获取安卓画面")
        }
    }

    private func refreshFrames() async {
        var previousPixels: CFData?
        var unchangedFrames = 0
        var sampleStart = ContinuousClock.now
        var sampleCaptures = 0
        while shouldRefresh && !Task.isCancelled {
            let capturedRevision = inputRevision
            let pause: Duration
            do {
                let captureStart = ContinuousClock.now
                let image = try await capture()
                guard shouldRefresh, !Task.isCancelled else { return }
                if let reportMetrics {
                    let capturedAt = ContinuousClock.now
                    sampleCaptures += 1
                    let elapsed = sampleStart.duration(to: capturedAt).secondsValue
                    if elapsed >= 1 {
                        reportMetrics(AndroidPreviewMetrics(width: image.width, height: image.height,
                            capturesPerSecond: Double(sampleCaptures) / elapsed,
                            captureMilliseconds: captureStart.duration(to: capturedAt).secondsValue * 1000))
                        sampleStart = capturedAt
                        sampleCaptures = 0
                    }
                }
                let matchesPrevious: Bool
                if image === frame {
                    matchesPrevious = true
                } else {
                    let comparison = await Self.compareFrame(image, to: frame, previousPixels: previousPixels)
                    guard shouldRefresh, !Task.isCancelled else { return }
                    matchesPrevious = comparison.matches
                    previousPixels = comparison.pixels
                }
                if matchesPrevious {
                    unchangedFrames = min(unchangedFrames + 1, PreviewCadence.staticFrameThreshold)
                } else {
                    frame = image
                    unchangedFrames = 0
                }
                captureError = nil
                let now = ContinuousClock.now
                let recentlyInteracted = refreshAfterInputUntil.map { now < $0 } ?? false
                guard let delay = PreviewCadence.delay(mode: refreshMode, unchangedFrames: unchangedFrames,
                                                      recentlyInteracted: recentlyInteracted, work: captureStart.duration(to: now)) else { return }
                pause = delay
            } catch {
                guard shouldRefresh, !Task.isCancelled else { return }
                frame = nil
                previousPixels = nil
                unchangedFrames = 0
                captureError = error.localizedDescription
                pause = .milliseconds(1500)
            }
            // A successful input supersedes a capture that was already underway.
            guard inputRevision == capturedRevision else { continue }
            let delay = Task { try await Task.sleep(for: pause) }
            refreshDelay = delay
            _ = await withTaskCancellationHandler {
                await delay.result
            } onCancel: {
                delay.cancel()
            }
        }
    }

    private nonisolated static func compareFrame(_ image: CGImage, to previous: CGImage?, previousPixels: CFData?)
    async -> (matches: Bool, pixels: CFData?) {
        // Limit copying to the standard-size bitmap frames used by the Android screen.
        guard !image.isMask, image.decode == nil, image.utType == nil,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.height > 0, image.bytesPerRow <= 16_777_216 / image.height,
              let pixels = image.dataProvider?.data else { return (false, nil) }
        guard let previous, let previousPixels,
              image.width == previous.width, image.height == previous.height,
              image.bytesPerRow == previous.bytesPerRow, image.bitmapInfo == previous.bitmapInfo,
              image.colorSpace == previous.colorSpace, image.renderingIntent == previous.renderingIntent,
              image.shouldInterpolate == previous.shouldInterpolate else { return (false, pixels) }
        return (CFEqual(pixels, previousPixels), pixels)
    }

    private func sendInput(_ action: @escaping () async throws -> Void) {
        wakePreviewForInput()
        inputTask = Task {
            do {
                try await action()
                try Task.checkCancellation()
                wakePreviewForInput()
            } catch {
                if !Task.isCancelled { inputError = error.localizedDescription }
            }
            if !Task.isCancelled { inputTask = nil }
            if !Task.isCancelled { sendPendingInput() }
        }
    }

    private func wakePreviewForInput() {
        inputRevision += 1
        refreshAfterInputUntil = ContinuousClock.now + PreviewCadence.inputBoost
        refreshDelay?.cancel()
    }

    private func enqueueText(_ text: String) {
        guard shouldRefresh, !text.isEmpty else { return }
        if case let .text(previous)? = inputQueue.last, previous.utf8.count + text.utf8.count <= 65_536 {
            inputQueue[inputQueue.count - 1] = .text(previous + text)
        } else {
            enqueue(.text(text))
        }
    }

    private func enqueueKey(_ key: AndroidKey) {
        enqueue(.key(key))
    }

    private func enqueue(_ input: DeviceInput) {
        guard shouldRefresh else { return }
        if inputTask == nil { inputError = nil }
        inputQueue.append(input)
        sendPendingInput()
    }

    private func sendPendingInput() {
        guard shouldRefresh, inputTask == nil, !inputQueue.isEmpty else { return }
        switch inputQueue.removeFirst() {
        case let .text(text):
            sendInput { try await paste(text) }
        case let .key(key):
            sendInput { try await press(key) }
        case let .pointer(action):
            sendInput(action)
        }
    }

    private func clearInput() {
        inputTask?.cancel()
        inputTask = nil
        inputError = nil
        refreshAfterInputUntil = nil
        inputQueue.removeAll()
    }
}

private struct RefreshSettings: Equatable {
    let active: Bool
    let lowRefresh: Bool
    let samplesMetrics: Bool
}

struct AndroidNavigationRequest: Equatable {
    let key: AndroidKey
    let id = UUID()

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

struct AndroidPreviewMetrics {
    let width: Int
    let height: Int
    let capturesPerSecond: Double
    let captureMilliseconds: Double
}

private extension Duration {
    var secondsValue: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

private enum PreviewWindowActivity {
    case hidden, visible, key
}

private struct AndroidPreviewSurface: NSViewRepresentable {
    let frame: CGImage?
    let activityChanged: (PreviewWindowActivity) -> Void
    let tap: (Int, Int) -> Void
    let swipe: (Int, Int, Int, Int, Int) -> Void
    let press: (AndroidKey) -> Void
    let insertText: (String) -> Void

    func makeNSView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel("安卓画面")
        view.activityChanged = activityChanged
        return view
    }

    func updateNSView(_ view: PreviewView, context: Context) {
        if view.image !== frame {
            view.image = frame
            view.needsDisplay = true
        }
        view.tap = tap
        view.swipe = swipe
        view.press = press
        view.commitText = insertText
    }
}

private final class PreviewView: NSView, NSTextInputClient {
    var image: CGImage?
    var tap: ((Int, Int) -> Void)?
    var swipe: ((Int, Int, Int, Int, Int) -> Void)?
    var press: ((AndroidKey) -> Void)?
    var commitText: ((String) -> Void)?
    private var composition = NSAttributedString(string: "")
    private var compositionSelection = NSRange(location: NSNotFound, length: 0)
    private var lastTouchPoint: CGPoint?
    var activityChanged: ((PreviewWindowActivity) -> Void)?
    private var touch: Touch?
    private var closingWindow = false
    private var reportedActivity: PreviewWindowActivity = .hidden

    private struct Touch {
        let point: CGPoint
        let rect: CGRect
        let width: Int
        let height: Int
        let timestamp: TimeInterval

        func guestPoint(_ point: CGPoint) -> (Int, Int) {
            let x = min(max((point.x - rect.minX) / rect.width, 0), 1)
            let y = min(max((point.y - rect.minY) / rect.height, 0), 1)
            return (min(Int(x * CGFloat(width)), width - 1),
                    min(Int(y * CGFloat(height)), height - 1))
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        closingWindow = false
        if let window {
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification,
                         NSWindow.didBecomeKeyNotification,
                         NSWindow.didResignKeyNotification,
                         NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification,
                         NSWindow.willCloseNotification] {
                center.addObserver(self, selector: #selector(windowVisibilityChanged(_:)), name: name, object: window)
            }
        }
        reportVisibility()
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        if notification.name == NSWindow.willCloseNotification { closingWindow = true }
        if notification.name == NSWindow.didBecomeKeyNotification { closingWindow = false }
        reportVisibility()
    }

    private func reportVisibility() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let activity: PreviewWindowActivity
            if let window = self.window, !self.closingWindow, window.isVisible, !window.isMiniaturized,
               window.occlusionState.contains(.visible) {
                activity = window.isKeyWindow ? .key : .visible
            } else {
                activity = .hidden
            }
            guard self.reportedActivity != activity else { return }
            self.reportedActivity = activity
            self.activityChanged?(activity)
        }
    }

    private func imageRect(for image: CGImage) -> CGRect {
        let canvas = bounds.insetBy(dx: 4, dy: 4)
        let imageSize = CGSize(width: image.width, height: image.height)
        let scale = min(canvas.width / imageSize.width, canvas.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: canvas.midX - width / 2, y: canvas.midY - height / 2, width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let rect = imageRect(for: image)
        guard !rect.isEmpty else { return }
        NSImage(cgImage: image, size: .zero)
            .draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        if window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let outline = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
            outline.lineWidth = 2
            outline.stroke()
        }
        if hasMarkedText() {
            let (text, bubble) = compositionIndicator(in: rect)
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: bubble, xRadius: 5, yRadius: 5).fill()
            NSColor.separatorColor.setStroke()
            NSBezierPath(roundedRect: bubble, xRadius: 5, yRadius: 5).stroke()
            text.draw(in: bubble.insetBy(dx: 6, dy: 3))
        }
    }

    private func compositionIndicator(in canvas: CGRect) -> (NSAttributedString, CGRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: composition.string, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .paragraphStyle: paragraph
        ])
        let measured = text.size()
        let width = min(ceil(measured.width) + 12, canvas.width)
        let height = min(ceil(measured.height) + 6, canvas.height)
        let anchor = lastTouchPoint ?? CGPoint(x: canvas.midX, y: canvas.midY)
        let x = min(max(anchor.x, canvas.minX), canvas.maxX - width)
        let y = min(max(anchor.y - height, canvas.minY), canvas.maxY - height)
        return (text, CGRect(x: x, y: y, width: width, height: height))
    }

    override func mouseDown(with event: NSEvent) {
        touch = nil
        guard let image else { return }
        let rect = imageRect(for: image)
        let point = convert(event.locationInWindow, from: nil)
        guard !rect.isEmpty, rect.contains(point) else { return }
        window?.makeFirstResponder(self)
        lastTouchPoint = point
        touch = Touch(point: point, rect: rect, width: image.width, height: image.height, timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        guard let touch else { return }
        self.touch = nil
        guard let image, image.width == touch.width, image.height == touch.height,
              imageRect(for: image) == touch.rect else { return }
        let point = convert(event.locationInWindow, from: nil)
        let distance = hypot(point.x - touch.point.x, point.y - touch.point.y)
        let (fromX, fromY) = touch.guestPoint(touch.point)
        if distance < 6 {
            if touch.rect.contains(point) { tap?(fromX, fromY) }
        } else {
            let (toX, toY) = touch.guestPoint(point)
            let durationMS = Int(min(max((event.timestamp - touch.timestamp) * 1000, 120), 1500))
            swipe?(fromX, fromY, toX, toY, durationMS)
        }
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        inputContext?.discardMarkedText()
        unmarkText()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            interpretKeyEvents([event])
            return
        }
        guard event.modifierFlags.intersection([.control, .option, .command]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        let key: AndroidKey
        switch Int(event.keyCode) {
        case kVK_LeftArrow: key = .left
        case kVK_UpArrow: key = .up
        case kVK_DownArrow: key = .down
        case kVK_RightArrow: key = .right
        case kVK_Return, kVK_ANSI_KeypadEnter: key = .enter
        case kVK_Delete: key = .delete
        case kVK_ForwardDelete: key = .forwardDelete
        case kVK_Escape: key = .back
        case kVK_Home: key = .home
        default:
            interpretKeyEvents([event])
            return
        }
        press?(key)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "v" {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { commitText?(text) }
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        unmarkText()
        if let text = string as? String { commitText?(text) }
        if let attributed = string as? NSAttributedString { commitText?(attributed.string) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition = (string as? NSAttributedString) ?? NSAttributedString(string: string as? String ?? "")
        compositionSelection = selectedRange
        needsDisplay = true
    }

    func unmarkText() {
        composition = NSAttributedString(string: "")
        compositionSelection = NSRange(location: NSNotFound, length: 0)
        needsDisplay = true
    }

    func hasMarkedText() -> Bool { composition.length > 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.length) }
    func selectedRange() -> NSRange { compositionSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location != NSNotFound else { return nil }
        let valid = NSIntersectionRange(range, markedRange())
        guard valid.length > 0 else { return nil }
        actualRange?.pointee = valid
        return composition.attributedSubstring(from: valid)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = markedRange()
        guard let window else { return .zero }
        let canvas = image.map(imageRect(for:)) ?? bounds
        guard !canvas.isEmpty else { return .zero }
        let indicator = compositionIndicator(in: canvas).1
        return window.convertToScreen(convert(indicator, to: nil))
    }
}

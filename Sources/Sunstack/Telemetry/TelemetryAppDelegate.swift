import AppKit
import MetricKit

@MainActor
final class TelemetryAppDelegate: NSObject, NSApplicationDelegate {
    let telemetry = TelemetryController()
    private var subscriber: DiagnosticSubscriber?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let process = ProcessInfo.processInfo
        guard process.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1",
              !process.arguments.contains("--health-check") else { return }
        telemetry.observeDiagnostics = { [weak self] in self?.subscribe(since: $0) }
        Task { await telemetry.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        telemetry.stop()
    }

    private func subscribe(since: Date?) {
        if let subscriber { MXMetricManager.shared.remove(subscriber) }
        subscriber = nil
        guard let since else { return }
        let observer = DiagnosticSubscriber(since: since) { [weak telemetry] events in
            await telemetry?.record(events, since: since)
        }
        subscriber = observer
        MXMetricManager.shared.add(observer)
    }
}

/// MetricKit can deliver a previous launch's diagnostics after an upgrade.
final class DiagnosticSubscriber: NSObject, MXMetricManagerSubscriber {
    private let since: Date
    private let receive: @MainActor @Sendable ([TelemetryEvent]) async -> Void

    init(since: Date, receive: @escaping @MainActor @Sendable ([TelemetryEvent]) async -> Void) {
        self.since = since
        self.receive = receive
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var events: [TelemetryEvent] = []
        // Exclude entire intervals overlapping a period without consent.
        for payload in payloads where payload.timeStampBegin >= since {
            for crash in payload.crashDiagnostics ?? [] {
                let kind = TelemetryEvent.Kind.crash(type: crash.exceptionType?.intValue,
                                                      code: crash.exceptionCode?.int64Value, signal: crash.signal?.intValue)
                if let event = Self.event(kind, crash, crash.callStackTree, at: payload.timeStampEnd) {
                    events.append(event)
                }
            }
            for hang in payload.hangDiagnostics ?? [] {
                if let event = Self.event(.hang, hang, hang.callStackTree, at: payload.timeStampEnd) {
                    events.append(event)
                }
            }
        }
        if !events.isEmpty { Task { [events, receive] in await receive(events) } }
    }

    private static func event(_ kind: TelemetryEvent.Kind, _ diagnostic: MXDiagnostic,
                              _ stack: MXCallStackTree, at date: Date) -> TelemetryEvent? {
        let metadata = diagnostic.metaData
        let os = metadata.osVersion.split(separator: " ").first { $0.first?.isNumber == true }
        return TelemetryEvent(kind: kind, date: date, version: diagnostic.applicationVersion,
                              build: metadata.applicationBuildVersion, osVersion: os.map(String.init),
                              arch: TelemetryEvent.Architecture(metadata.platformArchitecture),
                              imageOffsets: offsets(in: stack.jsonRepresentation()))
    }

    /// Retain only offsets in our own executable. Never store the raw tree, binary IDs or addresses.
    static func offsets(in data: Data) -> [UInt64] {
        struct Frame: Decodable {
            let binaryName: String?
            let offsetIntoBinaryTextSegment: UInt64?
            let subFrames: [Frame]?
        }
        struct Stack: Decodable {
            let threadAttributed: Bool?
            let callStackRootFrames: [Frame]
        }
        struct Tree: Decodable {
            let callStacks: [Stack]
        }
        guard let tree = try? JSONDecoder().decode(Tree.self, from: data) else { return [] }
        let stack = tree.callStacks.first { $0.threadAttributed == true } ?? tree.callStacks.first
        var frame = stack?.callStackRootFrames.first
        var offsets: [UInt64] = []
        while let current = frame, offsets.count < 32 {
            if current.binaryName == "Sunstack", let offset = current.offsetIntoBinaryTextSegment {
                offsets.append(offset)
            }
            frame = current.subFrames?.first
        }
        return offsets
    }
}

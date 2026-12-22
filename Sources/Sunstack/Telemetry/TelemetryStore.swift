import Darwin
import Foundation

actor TelemetryStore {
    struct State: Codable, Equatable, Sendable {
        private struct DiagnosticScope: Codable, Equatable, Sendable {
            let appID: String
            let installationID: UUID
        }

        private(set) var installationID = UUID()
        private var diagnosticScope: DiagnosticScope?
        // Retain the existing opt-in across upgrades. Its date no longer limits backfill.
        private var diagnosticsSince: Date?
        private(set) var declinedAt: Date?
        private(set) var pending: [TelemetryEvent] = []
        var retryAfter: Date?

        private var currentScope: DiagnosticScope {
            DiagnosticScope(appID: TelemetryHTTP.appID, installationID: installationID)
        }

        var diagnosticsEnabled: Bool {
            diagnosticScope == currentScope && diagnosticsSince != nil
        }

        func shouldAskForDiagnostics(at date: Date) -> Bool {
            guard !diagnosticsEnabled, !pending.isEmpty else { return false }
            guard let declinedAt else { return true }
            return date.timeIntervalSince(declinedAt) >= 30 * 86_400
        }

        mutating func prepareForLaunch(at date: Date) {
            // Legacy state lived in Sunstack's own directory with the installation ID.
            if let diagnosticScope, diagnosticScope != currentScope {
                diagnosticsSince = nil
                declinedAt = nil
                pending.removeAll()
                retryAfter = nil
            }
            diagnosticScope = currentScope
            enqueue([], at: date)
        }

        mutating func setDiagnosticsEnabled(_ enabled: Bool, at date: Date) {
            diagnosticScope = currentScope
            if enabled {
                diagnosticsSince = date
                enqueue([], at: date)
            } else {
                diagnosticsSince = nil
                declinedAt = date
                pending.removeAll()
                retryAfter = nil
            }
        }

        mutating func enqueue(_ events: [TelemetryEvent], at date: Date) {
            // A delayed MetricKit callback must not restore logs cleared on refusal.
            let clearedThrough = declinedAt.map { Int64($0.timeIntervalSince1970) } ?? -1
            var ids = Set<UUID>()
            pending = (pending + events).filter {
                $0.kind != .startup && $0.timestamp > clearedThrough && $0.valid(at: date) && ids.insert($0.id).inserted
            }
            pending.sort { $0.timestamp < $1.timestamp }
            if pending.count > 20 { pending.removeFirst(pending.count - 20) }
            if let retryAfter, retryAfter <= date { self.retryAfter = nil }
        }

        mutating func remove(_ event: TelemetryEvent) {
            pending.removeAll { $0.id == event.id }
        }
    }

    private let directory: URL
    private let file: URL

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Sunstack/Telemetry", isDirectory: true)) {
        self.directory = directory
        file = directory.appendingPathComponent("state.json")
    }

    func read() throws -> State? {
        do {
            let data = try Data(contentsOf: file)
            let state = try JSONDecoder().decode(State.self, from: data)
            guard state.installationID.isVersion4 else { throw CocoaError(.fileReadCorruptFile) }
            return state
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Lock a separate inode so replacing the state file is atomic across app processes.
    @discardableResult
    func update(create: Bool = false, installationID: UUID? = nil,
                _ change: @Sendable (inout State) -> Void) throws -> State {
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let lock = open(directory.appendingPathComponent("state.lock").path,
                        O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        let previous = try read()
        guard previous != nil || create else { throw CocoaError(.fileNoSuchFile) }
        var state = previous ?? State()
        if let installationID, installationID != state.installationID { throw CocoaError(.fileReadCorruptFile) }
        change(&state)
        if state != previous {
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
        }
        return state
    }
}

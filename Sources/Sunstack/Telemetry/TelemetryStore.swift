import Darwin
import Foundation

actor TelemetryStore {
    struct State: Codable, Equatable, Sendable {
        private(set) var installationID = UUID()
        var startupEnabled = false
        var diagnosticsSince: Date?
        var pending: [TelemetryEvent] = []
        var retryAfter: Date?

        mutating func enqueue(_ events: [TelemetryEvent], at date: Date) {
            guard let since = diagnosticsSince else {
                pending.removeAll()
                retryAfter = nil
                return
            }
            let firstSecond = Int64(since.timeIntervalSince1970)
            var ids = Set<UUID>()
            pending = (pending + events).filter {
                $0.kind != .startup && $0.timestamp >= firstSecond && $0.valid(at: date) && ids.insert($0.id).inserted
            }
            pending.sort { $0.timestamp < $1.timestamp }
            if pending.count > 20 { pending.removeFirst(pending.count - 20) }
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
    func update(create: Bool = false, _ change: @Sendable (inout State) -> Void) throws -> State {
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
        change(&state)
        if state != previous {
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
        }
        return state
    }
}

import Foundation
import SunstackCore

/// The timer still checks running or reconnecting devices every eight seconds.
struct StoppedInstancePolling {
    private struct Entry {
        let delay: Int
        let nextCheck: ContinuousClock.Instant
    }
    private var entries: [UUID: Entry] = [:]

    func isDue(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        entries[id].map { now >= $0.nextCheck } ?? true
    }

    mutating func record(_ status: InstanceStatus, for id: UUID, now: ContinuousClock.Instant = .now) {
        guard status == .stopped else {
            entries.removeValue(forKey: id)
            return
        }
        let delay = min((entries[id]?.delay ?? 4) * 2, 64)
        entries[id] = Entry(delay: delay, nextCheck: now + .seconds(delay))
    }

    mutating func reset(_ id: UUID) { entries.removeValue(forKey: id) }
}

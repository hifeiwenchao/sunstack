import CoreGraphics
import Foundation

/// Shares an in-flight capture between views of the same device. Once delivered,
/// only views displaying the frame need to keep its pixel buffer alive.
@MainActor
final class PreviewFrameCache {
    private final class Entry {
        var consumers = Set<UUID>()
        var capture: Task<CGImage, Error>?
        weak var image: CGImage?
        var expires: ContinuousClock.Instant = .now
    }

    private var entries: [UUID: Entry] = [:]

    func frame(for id: UUID, consumer: UUID, capture: @escaping () async throws -> CGImage) async throws -> CGImage {
        if let entry = entries[id] {
            if let pending = entry.capture {
                entry.consumers.insert(consumer)
                return try await pending.value
            }
            if entry.expires > .now, let image = entry.image, entry.consumers.insert(consumer).inserted {
                return image
            }
        }

        let entry = Entry()
        entry.consumers.insert(consumer)
        let task = Task { try await capture() }
        entry.capture = task
        entries[id] = entry
        defer { entry.capture = nil }
        do {
            let image = try await task.value
            entry.image = image
            entry.expires = .now + .milliseconds(100)
            return image
        } catch {
            if entries[id] === entry { entries.removeValue(forKey: id) }
            throw error
        }
    }

    func invalidate(_ id: UUID, cancellingCapture: Bool = false) {
        let entry = entries.removeValue(forKey: id)
        if cancellingCapture { entry?.capture?.cancel() }
    }

    func reset() {
        for entry in entries.values { entry.capture?.cancel() }
        entries.removeAll()
    }
}

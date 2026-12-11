import Foundation
import SwiftUI

struct DevicePair: Codable, Identifiable {
    let id: UUID
    let name: String
    let left: UUID
    let right: UUID

    var instanceIDs: [UUID] { [left, right] }

    func instancesToStart(states: [UUID: InstanceState], bootingIDs: Set<UUID>) -> [UUID]? {
        guard left != right else { return nil }
        var stopped: [UUID] = []
        for id in instanceIDs {
            guard let state = states[id] else { return nil }
            if bootingIDs.contains(id) { continue }
            guard state.operation == nil else { return nil }
            switch state.runtimeStatus {
            case .stopped: stopped.append(id)
            case .booting, .ready: break
            case .disconnected: return nil
            }
        }
        return stopped
    }
}

@MainActor final class DevicePairStore: ObservableObject {
    @Published private(set) var pairs: [DevicePair]
    private let defaults: UserDefaults
    private let key = "savedDevicePairs"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pairs = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([DevicePair].self, from: $0) } ?? []
    }

    @discardableResult
    func save(id: UUID?, name: String, left: UUID, right: UUID) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, left != right else { return false }
        let pair = DevicePair(id: id ?? UUID(), name: name, left: left, right: right)
        var updated = pairs
        if let id {
            guard let index = updated.firstIndex(where: { $0.id == id }) else { return false }
            updated[index] = pair
        } else {
            updated.append(pair)
        }
        return persist(updated)
    }

    func remove(_ id: UUID) {
        persist(pairs.filter { $0.id != id })
    }

    @discardableResult
    private func persist(_ updated: [DevicePair]) -> Bool {
        guard let data = try? JSONEncoder().encode(updated) else { return false }
        defaults.set(data, forKey: key)
        pairs = updated
        return true
    }
}

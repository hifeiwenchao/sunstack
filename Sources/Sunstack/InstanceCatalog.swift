import Foundation
import SunstackCore

struct ManagedInstance: Codable, Identifiable {
    let id: UUID
    var name: String
    let avdName: String
    var port: Int
    var tuning: InstancePerformance?
}

struct InstancePerformance: Codable, Equatable {
    var highResolution = false
    var lowRefresh = false
    var compatibleGraphics = false
    private var selectedMemory: InstanceMemory?

    var memory: InstanceMemory {
        get { selectedMemory ?? .fourGiB }
        set { selectedMemory = newValue == .fourGiB ? nil : newValue }
    }

    init(highResolution: Bool = false, lowRefresh: Bool = false, compatibleGraphics: Bool = false,
         memory: InstanceMemory = .fourGiB) {
        self.highResolution = highResolution
        self.lowRefresh = lowRefresh
        self.compatibleGraphics = compatibleGraphics
        self.memory = memory
    }
}

struct InstanceCatalog: Codable {
    let active: [ManagedInstance]
    let archived: [ManagedInstance]

    private static let storageKey = "instanceCatalog"
    private static let defaultID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    static func load(from defaults: UserDefaults, avdHome: URL) -> Self {
        let saved = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        let active: [ManagedInstance]
        if let saved {
            active = saved.active
        } else {
            let primary = ManagedInstance(id: defaultID, name: defaults.string(forKey: "defaultInstanceName") ?? "默认实例",
                                          avdName: HostArchitecture.current.avdName, port: 5582)
            let extras = defaults.data(forKey: "managedInstances").flatMap {
                try? JSONDecoder().decode([ManagedInstance].self, from: $0)
            } ?? []
            active = [primary] + extras
        }
        let archived = saved?.archived ?? []
        let known = Set((active + archived).map(\.id))
        return Self(active: active, archived: archived + RetainedInstanceDiscovery.find(in: avdHome, excluding: known))
    }

    func save(to defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.storageKey)
    }

    func availablePort(restoring preferredPort: Int? = nil) -> Int? {
        let candidates: [Int]
        if let preferredPort {
            candidates = [preferredPort] + stride(from: 5554, through: 5682, by: 2).filter { $0 != preferredPort }
        } else {
            candidates = Array(stride(from: 5584, through: 5682, by: 2)) + Array(stride(from: 5554, to: 5582, by: 2))
        }
        let assigned = Set(active.map(\.port))
        return candidates.first { !assigned.contains($0) && AndroidRuntime.arePortsAvailable($0) }
    }
}

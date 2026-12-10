import Foundation

enum RetainedInstanceDiscovery {
    static func find(in avdHome: URL, excluding known: Set<UUID>) -> [ManagedInstance] {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: avdHome, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return [] }
        return entries.compactMap { ini in
            let name = ini.deletingPathExtension().lastPathComponent
            guard ini.pathExtension == "ini", name.hasPrefix("sunstack_"),
                  let id = UUID(uuidString: String(name.dropFirst("sunstack_".count))), !known.contains(id),
                  (try? ini.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
            let directory = avdHome.appendingPathComponent(name + ".avd", isDirectory: true)
            let config = directory.appendingPathComponent("config.ini")
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  (try? config.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let metadata = try? String(contentsOf: ini, encoding: .utf8),
                  metadata.components(separatedBy: .newlines).contains("path=" + directory.path),
                  let settings = try? String(contentsOf: config, encoding: .utf8) else { return nil }
            let lines = settings.components(separatedBy: .newlines)
            guard lines.contains("AvdId=" + name) else { return nil }
            let prefix = "avd.ini.displayname="
            let label = lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } ?? ""
            return ManagedInstance(id: id, name: label.isEmpty ? name : label, avdName: name, port: 5584)
        }
    }
}

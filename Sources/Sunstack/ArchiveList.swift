import SwiftUI

struct ArchiveList: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var sizes: [UUID: Int64] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已归档实例").font(.title2)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if model.archived.isEmpty {
                Text("暂无归档实例。").foregroundStyle(.secondary)
            } else {
                List(model.archived) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            if let size = sizes[item.id] {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("导出备份…") { InstanceBackupActions.export(item, using: model) }
                            .disabled(!model.canExportInstanceBackup(item.id))
                        Button("恢复") {
                            model.restoreInstance(item.id)
                            if model.selectedID == item.id { dismiss() }
                        }
                    }
                }
            }
            InstanceBackupFeedback(model: model)
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .padding(20).frame(width: 400, height: 300)
        .task(id: model.archived.map(\.id), priority: .utility) {
            let root = model.dataRoot.appendingPathComponent("avd")
            for instance in model.archived {
                let size = await Self.diskUsage(instance, in: root)
                guard !Task.isCancelled else { return }
                sizes[instance.id] = size
            }
        }
    }

    private nonisolated static func diskUsage(_ instance: ManagedInstance, in root: URL) async -> Int64? {
        let files = FileManager.default
        let directory = root.appendingPathComponent(instance.avdName + ".avd")
        guard !Task.isCancelled, directory.standardizedFileURL.deletingLastPathComponent().path == root.path,
              let items = files.enumerator(at: directory, includingPropertiesForKeys: [.fileAllocatedSizeKey, .isRegularFileKey]) else { return nil }
        var bytes: Int64 = 0
        while let file = items.nextObject() as? URL {
            guard !Task.isCancelled else { return nil }
            if let values = try? file.resourceValues(forKeys: [.fileAllocatedSizeKey, .isRegularFileKey]),
               values.isRegularFile == true { bytes += Int64(values.fileAllocatedSize ?? 0) }
        }
        return bytes
    }
}

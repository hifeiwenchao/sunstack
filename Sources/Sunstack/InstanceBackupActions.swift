import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor enum InstanceBackupActions {
    private static let fileType = UTType(filenameExtension: "sunstackbackup") ?? .data

    static func export(_ instance: ManagedInstance, using model: AppModel) {
        let panel = NSSavePanel()
        panel.title = "导出实例备份"
        panel.allowedContentTypes = [fileType]
        let name = instance.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        panel.nameFieldStringValue = name + ".sunstackbackup"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        model.exportInstanceBackup(instance.id, to: destination)
    }

    static func restore(using model: AppModel) {
        let panel = NSOpenPanel()
        panel.title = "从备份导入新实例"
        panel.allowedContentTypes = [fileType]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let backup = panel.url else { return }
        model.restoreInstanceBackup(from: backup)
    }
}

struct InstanceBackupFeedback: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let progress = model.backupProgress {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress).foregroundStyle(.secondary)
            }
            .padding(10)
        } else if let result = model.backupResult {
            HStack(alignment: .top, spacing: 8) {
                Text(result).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button(action: model.dismissBackupResult) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("关闭备份结果")
            }
            .padding(10)
        }
    }
}

import SwiftUI

struct DevicePairMenu: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: DevicePairStore
    let tile: (UUID, UUID) -> Void
    @State private var managing = false

    var body: some View {
        Menu {
            ForEach(store.pairs) { pair in
                Button(pair.name) {
                    if model.startPair(pair) { tile(pair.left, pair.right) }
                }
                .disabled(!model.canStartPair(pair))
            }
            if !store.pairs.isEmpty { Divider() }
            Button("管理组合…") { managing = true }
        } label: {
            Label("双开组合", systemImage: "rectangle.on.rectangle")
        }
        .fixedSize()
        .sheet(isPresented: $managing) {
            DevicePairManager(model: model, store: store)
        }
    }
}

private struct DevicePairManager: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: DevicePairStore
    @Environment(\.dismiss) private var dismiss
    @State private var editingID: UUID?
    @State private var name = ""
    @State private var left: UUID?
    @State private var right: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("双开组合").font(.title2.weight(.semibold))
            if store.pairs.isEmpty {
                Text("还没有保存的组合").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(store.pairs) { pair in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(pair.name)
                                    Text("\(instanceName(pair.left)) / \(instanceName(pair.right))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("编辑") { edit(pair) }
                                Button(role: .destructive) {
                                    store.remove(pair.id)
                                    if editingID == pair.id { edit(nil) }
                                } label: {
                                    Image(systemName: "trash").accessibilityLabel("删除组合 \(pair.name)")
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 185)
            }
            Divider()
            Text(editingID == nil ? "新建组合" : "编辑组合").font(.headline)
            TextField("组合名称", text: $name)
            HStack(spacing: 12) {
                instancePicker("左侧实例", selection: $left)
                instancePicker("右侧实例", selection: $right)
            }
            if model.instances.count < 2 {
                Text("请先新建或恢复第二台实例。").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if editingID != nil {
                    Button("新建组合") { edit(nil) }
                }
                Button("保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(validPair == nil)
            }
        }
        .padding(20)
        .frame(width: 490)
        .onAppear { edit(nil) }
    }

    private var validPair: (UUID, UUID)? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let left, let right, left != right,
              model.instances.contains(where: { $0.id == left }),
              model.instances.contains(where: { $0.id == right }) else { return nil }
        return (left, right)
    }

    private func instancePicker(_ title: String, selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text("选择实例").tag(nil as UUID?)
            ForEach(model.instances) { instance in
                Text(instance.name).tag(Optional(instance.id))
            }
        }
    }

    private func instanceName(_ id: UUID) -> String {
        if let instance = model.instances.first(where: { $0.id == id }) { return instance.name }
        if let instance = model.archived.first(where: { $0.id == id }) { return "\(instance.name)（已归档）" }
        return "实例已删除"
    }

    private func edit(_ pair: DevicePair?) {
        editingID = pair?.id
        name = pair?.name ?? ""
        if let pair {
            left = model.instances.contains(where: { $0.id == pair.left }) ? pair.left : nil
            right = model.instances.contains(where: { $0.id == pair.right }) ? pair.right : nil
        } else {
            left = model.selectedInstance?.id
            right = model.instances.first { $0.id != left }?.id
        }
    }

    private func save() {
        guard let (left, right) = validPair,
              store.save(id: editingID, name: name, left: left, right: right) else { return }
        edit(nil)
    }
}

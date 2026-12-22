import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FeedbackView: View {
    static let sceneID = "feedback"
    @ObservedObject var model: FeedbackModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var editing: ScreenshotUpload.Image?
    @State private var copied = false

    var body: some View {
        ZStack {
            if let receipt = model.receipt {
                confirmation(receipt)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    form.disabled(model.phase != nil || model.locked)
                    status
                    Divider()
                    controls
                }
            }
        }
        .padding(22)
        .frame(width: 540, height: 515)
        .onDisappear { model.close() }
        .sheet(item: $editing) { image in
            ScreenshotEditor(screenshot: image) { masks in model.redact(image, masks: masks) }
        }
        .alert("确认上传截图并提交反馈？", isPresented: $confirming) {
            Button("返回检查", role: .cancel) {}
            Button("确认并提交") { model.submit(confirmedImages: true) }
        } message: {
            Text("截图将通过公开链接展示，拿到链接的人无需登录即可查看。请先遮挡账号、密钥和个人信息。邮箱选填，仅用于联系。反馈和截图保留 90 天，已保存的副本无法收回。")
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("反馈类型", selection: $model.draft.category) {
                ForEach(FeedbackDraft.Category.allCases, id: \.self) { category in
                    Text(category.title).tag(category)
                }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("反馈内容")
                    Spacer()
                    Text("\(model.draft.length) / 2000")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(model.draft.length > 2000 ? Color.red : .secondary)
                }
                TextEditor(text: $model.draft.content)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(7)
                    .frame(minHeight: 90)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(.separator))
                    .accessibilityLabel("反馈内容")
            }
            HStack {
                Text("联系邮箱")
                TextField("选填，仅用于联系", text: $model.draft.email)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("联系邮箱，选填")
            }
            HStack(spacing: 12) {
                Button(action: chooseImages) {
                    Label("添加截图…", systemImage: "photo.badge.plus")
                }
                .disabled(model.draft.images.count == 3)
                Text(model.draft.images.isEmpty ? "可单独提交文字或截图。最多 3 张静态 PNG、JPEG 或 WebP。" : "点按截图可遮挡敏感信息。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.draft.images.isEmpty {
                HStack(spacing: 16) {
                    ForEach(model.draft.images) { image in
                        thumbnail(image)
                    }
                }
                .padding(.top, 2)
            }
            Text("反馈和截图保留 90 天。截图会通过公开链接展示，任何拿到链接的人都能查看。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func thumbnail(_ image: ScreenshotUpload.Image) -> some View {
        Button { editing = image } label: {
            ScreenshotThumbnail(screenshot: image)
                .frame(width: 96, height: 60)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看并遮挡截图")
        .overlay(alignment: .topTrailing) {
            Button { model.removeImage(image.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.8))
                    .font(.system(size: 17))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除截图")
            .offset(x: 6, y: -6)
        }
    }

    @ViewBuilder
    private var status: some View {
        if let phase = model.phase {
            HStack {
                ProgressView().controlSize(.small)
                switch phase {
                case .preparing: Text("正在处理截图…")
                case .uploading: Text("正在上传截图…")
                case .submitting: Text("正在提交反馈…")
                case .waiting(let date): Text("\(date, style: .timer) 后重试…")
                }
            }
        } else if let error = model.draft.validationError ?? model.message {
            Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var controls: some View {
        HStack {
            if model.locked && model.phase == nil {
                Button("新建反馈") { model.reset() }
            }
            Spacer()
            if model.phase != nil {
                Button("取消") { model.cancel() }.keyboardShortcut(.cancelAction)
            } else {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if !model.conflict {
                    Button(model.locked ? "重试获取回执" : "提交反馈") {
                        if !model.locked && !model.draft.images.isEmpty {
                            confirming = true
                        } else {
                            model.submit()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canSubmit)
                }
            }
        }
    }

    private func confirmation(_ receipt: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 42)).foregroundStyle(.green)
            Text("已收到反馈").font(.title2.weight(.semibold))
            VStack(spacing: 8) {
                Text("回执号").foregroundStyle(.secondary)
                Text(receipt).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(receipt, forType: .string)
                } label: {
                    Label(copied ? "已复制" : "复制回执号", systemImage: copied ? "checkmark" : "doc.on.doc")
                }.buttonStyle(.borderless)
            }
            HStack {
                Button("新建反馈") {
                    copied = false
                    model.reset()
                }
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.top, 10)
        }
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        panel.allowsMultipleSelection = model.draft.images.count < 2
        panel.canChooseDirectories = false
        panel.prompt = "添加截图"
        panel.message = "请选择已遮挡敏感信息的静态截图，最多再添加 \(3 - model.draft.images.count) 张。"
        if panel.runModal() == .OK { model.addImages(panel.urls) }
    }
}

private struct ScreenshotThumbnail: View {
    let screenshot: ScreenshotUpload.Image
    @State private var preview: CGImage?

    var body: some View {
        ZStack {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFit()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: screenshot.id) {
            preview = await screenshot.preview(maxPixelSize: 192)
        }
    }
}

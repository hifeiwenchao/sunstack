import SwiftUI

struct ScreenshotEditor: View {
    let screenshot: ScreenshotUpload.Image
    let save: ([CGRect]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var masks: [CGRect] = []
    @State private var preview: CGImage?
    @GestureState private var selection: CGRect?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("拖动鼠标，用黑色方块遮挡账号、密钥和个人信息。")
            if let preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .overlay {
                        GeometryReader { geometry in
                            ZStack {
                                ForEach(masks.indices, id: \.self) { index in
                                    mask(masks[index], size: geometry.size)
                                }
                                if let selection { mask(selection, size: geometry.size) }
                            }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .local)
                                .updating($selection) { value, selection, _ in
                                    selection = normalized(value, in: geometry.size)
                                }
                                .onEnded { value in
                                    let rect = normalized(value, in: geometry.size)
                                    if !rect.isEmpty { masks.append(rect) }
                                })
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("撤销遮挡") { masks.removeLast() }.disabled(masks.isEmpty)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") {
                    save(masks)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520, height: 540)
        .task(id: screenshot.id) {
            preview = await screenshot.preview(maxPixelSize: 1024)
        }
    }

    private func normalized(_ gesture: DragGesture.Value, in size: CGSize) -> CGRect {
        let start = gesture.startLocation
        let end = gesture.location
        let rect = CGRect(x: start.x / size.width, y: start.y / size.height,
                          width: (end.x - start.x) / size.width, height: (end.y - start.y) / size.height)
        return rect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func mask(_ rect: CGRect, size: CGSize) -> some View {
        Rectangle().fill(.black)
            .frame(width: rect.width * size.width, height: rect.height * size.height)
            .position(x: rect.midX * size.width, y: rect.midY * size.height)
    }
}

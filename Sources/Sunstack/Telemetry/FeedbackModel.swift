import Foundation
import Combine

struct FeedbackDraft {
    enum Category: String, CaseIterable {
        case bug, suggestion, other

        var title: String {
            switch self {
            case .bug: return "问题"
            case .suggestion: return "建议"
            case .other: return "其他"
            }
        }
    }

    var category = Category.other
    var content = ""
    var email = ""
    var images: [ScreenshotUpload.Image] = []

    var hasText: Bool { !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var length: Int { content.unicodeScalars.count }

    var validationError: String? {
        if length > 2_000 { return "反馈内容最多 2000 个字符。" }
        if content.unicodeScalars.contains(where: { ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127 }) {
            return "请移除正文中的特殊控制字符。"
        }
        if !email.isEmpty {
            let pattern = #"\A[^\s@<>,;:]+@[^\s@<>,;:.]+(?:\.[^\s@<>,;:.]+)+\z"#
            guard email.unicodeScalars.count <= 254,
                  email.range(of: pattern, options: .regularExpression) != nil,
                  email.rangeOfCharacter(from: .controlCharacters) == nil else {
                return "请填写单个有效邮箱，或留空。"
            }
        }
        return nil
    }

    func request(requestID: String, uploadIDs: [String]) throws -> URLRequest {
        guard validationError == nil, hasText || !images.isEmpty, uploadIDs.count == images.count,
              Set(uploadIDs).count == uploadIDs.count else { throw TelemetryHTTP.Failure.rejected }
        var body: [String: Any] = ["app_id": TelemetryHTTP.appID, "request_id": requestID]
        if category != .other { body["category"] = category.rawValue }
        if hasText { body["content"] = content }
        if !email.isEmpty { body["email"] = email }
        if !uploadIDs.isEmpty { body["upload_ids"] = uploadIDs }
        let data = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return try TelemetryHTTP.Endpoint.feedback.request(body: data)
    }
}

@MainActor
final class FeedbackModel: ObservableObject {
    enum Phase {
        case preparing, uploading, submitting
        case waiting(Date)
    }

    @Published var draft = FeedbackDraft()
    @Published private(set) var phase: Phase?
    @Published private(set) var message: String?
    @Published private(set) var receipt: String?
    @Published private(set) var conflict = false
    private var task: Task<Void, Never>?
    private var discardOnCancel = false
    private var upload = ScreenshotUpload()
    private var pending: URLRequest?
    private var uploadAllowedAt = Date.distantPast
    private var submitAllowedAt = Date.distantPast
    private let http: TelemetryHTTP
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    init(http: TelemetryHTTP = TelemetryHTTP(),
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.http = http
        self.sleep = sleep
    }

    var locked: Bool { pending != nil || conflict }
    var canSubmit: Bool {
        phase == nil && receipt == nil && !conflict && draft.validationError == nil && (draft.hasText || !draft.images.isEmpty)
    }

    func reset() {
        guard task == nil else { return }
        upload = ScreenshotUpload()
        pending = nil
        conflict = false
        message = nil
        receipt = nil
        draft = FeedbackDraft()
    }

    func cancel() { task?.cancel() }

    func close() {
        if task == nil {
            if !locked { reset() }
        } else {
            discardOnCancel = !locked
            cancel()
        }
    }

    private func finish() {
        task = nil
        phase = nil
        if discardOnCancel && !locked { reset() }
        discardOnCancel = false
    }

    func addImages(_ urls: [URL]) {
        guard !locked, task == nil, !urls.isEmpty else { return }
        guard draft.images.count + urls.count <= 3 else {
            message = "每条反馈最多添加 3 张截图。"
            return
        }
        prepare {
            let images = try await ScreenshotUpload.Image.prepare(urls)
            try Task.checkCancellation()
            self.draft.images.append(contentsOf: images)
        }
    }

    func removeImage(_ id: UUID) {
        guard !locked, task == nil else { return }
        draft.images.removeAll { $0.id == id }
        message = nil
    }

    func redact(_ image: ScreenshotUpload.Image, masks: [CGRect]) {
        guard !locked, task == nil, !masks.isEmpty,
              let index = draft.images.firstIndex(where: { $0.id == image.id }) else { return }
        prepare {
            let replacement = try await image.redacting(masks)
            try Task.checkCancellation()
            self.draft.images[index] = replacement
        }
    }

    private func prepare(_ operation: @escaping @MainActor () async throws -> Void) {
        message = nil
        phase = .preparing
        task = Task {
            defer { finish() }
            do { try await operation() }
            catch let error as ScreenshotUpload.Image.Issue { message = error.rawValue }
            catch { if !Task.isCancelled { message = "无法处理图片，请重新选择。" } }
        }
    }

    @discardableResult
    func submit(confirmedImages: Bool = false) -> Task<Void, Never>? {
        guard canSubmit, pending != nil || draft.images.isEmpty || confirmedImages else { return nil }
        message = nil
        phase = .submitting
        task = Task {
            defer { finish() }
            do {
                let id = try await send()
                pending = nil
                draft = FeedbackDraft()
                receipt = id
            } catch {
                await handle(error)
            }
        }
        return task
    }

    private func stageImages() async throws -> [String] {
        guard !draft.images.isEmpty else { return [] }
        try await wait(until: uploadAllowedAt)
        phase = .uploading
        do {
            return try await upload.stage(draft.images, using: http).map(\.uploadID)
        } catch TelemetryHTTP.Failure.transient(let delay) {
            uploadAllowedAt = Date().addingTimeInterval(delay)
            throw TelemetryHTTP.Failure.transient(retryAfter: delay)
        }
    }

    private func send() async throws -> String {
        struct Response: Decodable {
            struct Data: Decodable { let feedback_id: String }
            let data: Data
        }
        let deadline = Date().addingTimeInterval(86_400)
        for attempt in 0...2 {
            guard submitAllowedAt < deadline else { throw TelemetryHTTP.Failure.rejected }
            try await wait(until: submitAllowedAt)
            try Task.checkCancellation()
            guard Date() < deadline else { throw TelemetryHTTP.Failure.rejected }
            // Only lock the draft when a submission might have reached the server.
            // Replay the exact request even after the attachment binding window closes.
            let request: URLRequest
            if let pending {
                request = pending
            } else {
                let ids = try await stageImages()
                try Task.checkCancellation()
                request = try draft.request(requestID: upload.requestID, uploadIDs: ids)
                pending = request
            }
            phase = .submitting
            do {
                let data = try await http.post(request)
                let receipt = try JSONDecoder().decode(Response.self, from: data).data.feedback_id
                guard let id = UUID(uuidString: receipt), id.isVersion4, receipt == id.uuidString.lowercased() else {
                    throw TelemetryHTTP.Failure.rejected
                }
                return receipt
            } catch TelemetryHTTP.Failure.transient(let retryAfter) {
                let delay = max(retryAfter, (attempt == 0 ? 5 : 30) + Double.random(in: 0...1))
                submitAllowedAt = Date().addingTimeInterval(delay)
            }
        }
        throw TelemetryHTTP.Failure.rejected
    }

    private func wait(until date: Date) async throws {
        let delay = date.timeIntervalSinceNow
        guard delay > 0 else { return }
        guard delay <= 86_400 else { throw TelemetryHTTP.Failure.rejected }
        phase = .waiting(date)
        try await sleep(delay)
        try Task.checkCancellation()
    }

    private func handle(_ error: Error) async {
        if Task.isCancelled {
            message = pending == nil ? "已取消。" : "已停止发送。提交结果待确认，可原样重试获取回执。"
            return
        }
        if case TelemetryHTTP.Failure.response(let status, let code) = error {
            if status == 409 || code == 10409 {
                conflict = true
                message = "这条反馈的编号已被使用。要提交其他内容，请新建反馈。"
                return
            }
            if status == 403 || code == 10403 {
                await upload.invalidate()
                message = pending == nil ? "截图服务暂未开放，可移除截图后提交文字。" : "反馈服务暂未开放。"
                pending = nil
                return
            }
            if pending != nil && (400...499).contains(status) {
                pending = nil
                if status == 422 && !draft.images.isEmpty {
                    await upload.invalidate()
                    message = "请检查内容和截图，重新提交时会再次上传截图。"
                } else {
                    message = "提交被拒绝，请检查内容和邮箱后重试。"
                }
                return
            }
        }
        if pending != nil {
            message = "尚未取得回执，请原样重试以确认提交结果。"
        } else if submitAllowedAt > Date() {
            message = "提交过于频繁，请稍后重试。"
        } else if uploadAllowedAt > Date() {
            message = "截图上传受限，请稍后重试，或移除截图后提交文字。"
        } else {
            message = "截图上传失败。可以重试，或移除截图后提交文字。"
        }
    }
}

import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Sunstack

final class ScreenshotUploadTests: XCTestCase {
    private let image = ScreenshotUpload.Image(format: .png, data: Data([137, 80, 78, 71]))

    func testStagingUsesMetadataOnlyAndRetriesOnlyUnconfirmedFiles() async throws {
        let first = UUID(), second = UUID(), replacement = UUID()
        let stub = TelemetryStub([
            .init(200, try signedForms([first, second])), .init(201), .init(403),
            .init(200, try signedForms([replacement])), .init(201)
        ])
        let upload = ScreenshotUpload()
        let images = [image, ScreenshotUpload.Image(format: .png, data: image.data)]
        do {
            _ = try await upload.stage(images, using: stub.http)
            XCTFail("A failed OSS upload produced a receipt")
        } catch TelemetryHTTP.Failure.rejected {}
        let receipts = try await upload.stage(images, using: stub.http)
        XCTAssertEqual(receipts.map(\.uploadID), [first, replacement].map { $0.uuidString.lowercased() })
        let repeated = try await upload.stage(images, using: stub.http)
        XCTAssertEqual(repeated.map(\.uploadID), receipts.map(\.uploadID))
        let requests = await stub.requests
        XCTAssertEqual(requests.count, 5)
        for (index, expectedCount) in [(0, 2), (3, 1)] {
            let token = requests[index]
            XCTAssertEqual(token.url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/oss_token")
            let body = try XCTUnwrap(token.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(Set(payload.keys), ["app_id", "request_id", "scene", "files"])
            XCTAssertEqual(payload["app_id"] as? String, "sunstack")
            XCTAssertEqual(payload["scene"] as? String, "feedback_screenshot")
            XCTAssertEqual(payload["request_id"] as? String, upload.requestID)
            let files = try XCTUnwrap(payload["files"] as? [[String: Any]])
            XCTAssertEqual(files.count, expectedCount)
            for file in files {
                XCTAssertEqual(Set(file.keys), ["content_type", "size"])
                XCTAssertEqual(file["size"] as? Int, image.data.count)
                XCTAssertEqual(file["content_type"] as? String, "image/png")
            }
        }
        for index in [1, 2, 4] {
            let request = requests[index]
            XCTAssertEqual(request.url?.absoluteString, "https://sunstack.oss-cn-shanghai.aliyuncs.com")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            let contentType = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            let boundary = try XCTUnwrap(contentType.components(separatedBy: "boundary=").last)
            let data = try XCTUnwrap(request.httpBody)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("name=\"x-oss-security-token\""))
            var ending = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"screenshot\"\r\nContent-Type: image/png\r\n\r\n".utf8)
            ending.append(image.data)
            ending.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            XCTAssertTrue(data.suffix(ending.count).elementsEqual(ending))
        }
    }

    func testDirectUploadRetriesTransientOSSFailureWithoutRequestingAnotherForm() async throws {
        let uploadID = UUID()
        let stub = TelemetryStub([
            .init(200, try signedForms([uploadID])), .init(0), .init(201)
        ])
        let upload = ScreenshotUpload()
        let receipts = try await upload.stage([image], using: stub.http, sleep: { _ in })
        XCTAssertEqual(receipts.map(\.uploadID), [uploadID.uuidString.lowercased()])
        let requests = await stub.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].url?.lastPathComponent, "oss_token")
        XCTAssertEqual(requests[1].url?.absoluteString, "https://sunstack.oss-cn-shanghai.aliyuncs.com")
        XCTAssertEqual(requests[2].url?.absoluteString, requests[1].url?.absoluteString)
    }

    func testInvalidBatchesAndInsecureDestinationsAreRejected() async throws {
        let upload = ScreenshotUpload()
        let empty = TelemetryStub()
        let invalid: [[ScreenshotUpload.Image]] = [
            [], Array(repeating: image, count: 4), [.init(format: .jpeg, data: Data())],
            [.init(format: .webp, data: Data(count: 5_242_881))]
        ]
        for batch in invalid {
            do {
                _ = try await upload.stage(batch, using: empty.http)
                XCTFail("Invalid images reached upload")
            } catch TelemetryHTTP.Failure.rejected {}
        }
        let calls = await empty.requests
        XCTAssertTrue(calls.isEmpty)
        for data in [try signedForms([UUID()], url: "http://sunstack.oss-cn-shanghai.aliyuncs.com"),
                     try signedForms([UUID()], url: "https://api.feiwenchao.com"),
                     try signedForms([UUID()], url: "https://127.0.0.1"),
                     try signedForms([UUID()], url: "https://bucket.localhost"),
                     try signedForms([UUID()], url: "https://user@sunstack.oss-cn-shanghai.aliyuncs.com"),
                     try signedForms([UUID()], url: "https://sunstack.oss-cn-shanghai.aliyuncs.com/?key=value"),
                     try signedForms([UUID()], url: "https://sunstack.oss-cn-shanghai.aliyuncs.com:8080"),
                     try signedForms([UUID()], expiry: .distantPast), try signedForms([])] {
            let stub = TelemetryStub([.init(200, data)])
            do {
                _ = try await upload.stage([image], using: stub.http)
                XCTFail("Invalid form reached upload")
            } catch {}
            let requests = await stub.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    @MainActor
    func testFeedbackRequiresConfirmationAndRetriesSubmitWithoutReuploading() async throws {
        let upload = UUID()
        let receipt = UUID().uuidString.lowercased()
        let response = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["feedback_id": receipt]])
        let stub = TelemetryStub([.init(200, try signedForms([upload])), .init(201),
                                  .init(0), .init(503), .init(429, retryAfter: 60), .init(200, response)])
        let model = FeedbackModel(http: stub.http, sleep: { _ in })
        model.draft.images = [image]
        XCTAssertNil(model.submit())
        let initial = await stub.requests
        XCTAssertTrue(initial.isEmpty)
        let task = try XCTUnwrap(model.submit(confirmedImages: true))
        XCTAssertNil(model.submit(confirmedImages: true))
        await task.value
        XCTAssertNil(model.receipt)
        XCTAssertTrue(model.locked)
        model.removeImage(image.id)
        XCTAssertEqual(model.draft.images.count, 1)
        await model.submit()?.value
        XCTAssertEqual(model.receipt, receipt)
        let calls = await stub.requests
        XCTAssertEqual(calls.map { $0.url?.lastPathComponent }, ["oss_token", "", "submit", "submit", "submit", "submit"])
        let token = try body(calls[0])
        let submissions = calls.dropFirst(2)
        XCTAssertEqual(Set(submissions.compactMap(\.httpBody)).count, 1)
        let feedback = try body(calls[2])
        XCTAssertEqual(Set(feedback.keys), ["app_id", "request_id", "upload_ids"])
        XCTAssertEqual(feedback["upload_ids"] as? [String], [upload.uuidString.lowercased()])
        XCTAssertEqual(feedback["request_id"] as? String, token["request_id"] as? String)
        XCTAssertTrue(model.draft.images.isEmpty)
    }

    @MainActor
    func testTextFeedbackAndReceiptHaveIndependentIDsAndNoTelemetryFields() async throws {
        let receipt = UUID().uuidString.lowercased()
        let bodyData = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["feedback_id": receipt]])
        let stub = TelemetryStub([.init(200, bodyData), .init(200, bodyData)])
        let model = FeedbackModel(http: stub.http)
        XCTAssertNil(model.submit())
        model.draft.content = " \n\t"
        XCTAssertNil(model.submit())
        model.draft.content = "请改善滚动\n第二行"
        model.draft.email = "someone@example.com"
        await model.submit()?.value
        XCTAssertEqual(model.receipt, receipt)
        XCTAssertTrue(model.draft.email.isEmpty)
        model.reset()
        model.draft.content = "第二条"
        await model.submit()?.value
        let calls = await stub.requests
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/feedback/submit")
        let first = try body(calls[0]), second = try body(calls[1])
        XCTAssertEqual(Set(first.keys), ["app_id", "request_id", "content", "email"])
        XCTAssertEqual(first["app_id"] as? String, "sunstack")
        XCTAssertEqual(first["content"] as? String, "请改善滚动\n第二行")
        XCTAssertEqual(first["email"] as? String, "someone@example.com")
        XCTAssertEqual(Set(second.keys), ["app_id", "request_id", "content"])
        XCTAssertNotEqual(first["request_id"] as? String, second["request_id"] as? String)
    }

    @MainActor
    func testFieldCorrectionAfter422ReusesValidUploadsAndConflictRequiresNewRequest() async throws {
        let initial = UUID()
        let stub = TelemetryStub([.init(200, try signedForms([initial])), .init(201),
                                  .init(422, Data(#"{"code":10422}"#.utf8)),
                                  .init(409, Data(#"{"code":10409}"#.utf8))])
        let model = FeedbackModel(http: stub.http)
        model.draft.content = "图文问题"
        model.draft.images = [image]
        model.draft.email = "user@example.invalid"
        await model.submit(confirmedImages: true)?.value
        XCTAssertFalse(model.locked)
        XCTAssertNil(model.submit())
        model.draft.email = ""
        await model.submit(confirmedImages: true)?.value
        XCTAssertTrue(model.conflict)
        XCTAssertNil(model.submit(confirmedImages: true))
        let calls = await stub.requests
        XCTAssertEqual(calls.map { $0.url?.lastPathComponent }, ["oss_token", "", "submit", "submit"])
        let first = try body(calls[2]), second = try body(calls[3])
        XCTAssertEqual(Set(first.keys), ["app_id", "request_id", "content", "email", "upload_ids"])
        XCTAssertEqual(Set(second.keys), ["app_id", "request_id", "content", "upload_ids"])
        XCTAssertEqual(first["request_id"] as? String, second["request_id"] as? String)
        XCTAssertEqual(second["content"] as? String, "图文问题")
        XCTAssertEqual(second["upload_ids"] as? [String], [initial.uuidString.lowercased()])
        model.reset()
        XCTAssertFalse(model.conflict)
    }

    @MainActor
    func testScreenshotServiceUnavailableKeepsImagesUntilUserRemovesThem() async throws {
        let receipt = UUID().uuidString.lowercased()
        let response = try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["feedback_id": receipt]])
        let stub = TelemetryStub([.init(403, Data(#"{"code":10403}"#.utf8)), .init(200, response)])
        let model = FeedbackModel(http: stub.http)
        model.draft.content = "文字反馈"
        model.draft.images = [image]
        await model.submit(confirmedImages: true)?.value
        XCTAssertEqual(model.draft.images.map(\.id), [image.id])
        XCTAssertFalse(model.locked)
        XCTAssertNil(model.receipt)
        let beforeRemoval = await stub.requests
        XCTAssertEqual(beforeRemoval.map { $0.url?.lastPathComponent }, ["oss_token"])
        model.removeImage(image.id)
        await model.submit()?.value
        XCTAssertEqual(model.receipt, receipt)
        let calls = await stub.requests
        XCTAssertEqual(calls.count, 2)
        XCTAssertNil(try body(calls[1])["upload_ids"])
    }

    @MainActor
    func testCancellingBeforeSubmitKeepsDraftEditableButAfterSendPreservesRequest() async throws {
        let stub = TelemetryStub([.init(429, retryAfter: 60)])
        let model = FeedbackModel(http: stub.http)
        func cancelWhileWaiting() async throws {
            let task = try XCTUnwrap(model.submit())
            let deadline = ContinuousClock.now + .seconds(3)
            while true {
                if case .waiting = model.phase { break }
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(5))
            }
            model.cancel()
            await task.value
        }
        model.draft.content = "第一次提交"
        try await cancelWhileWaiting()
        XCTAssertTrue(model.locked)
        model.close()
        XCTAssertTrue(model.locked)
        model.reset()
        model.draft.content = "稍后再发"
        try await cancelWhileWaiting()
        XCTAssertFalse(model.locked)
        XCTAssertEqual(model.draft.content, "稍后再发")
        model.close()
        XCTAssertTrue(model.draft.content.isEmpty)
        let calls = await stub.requests
        XCTAssertEqual(calls.count, 1)
    }

    func testValidatesUnicodeLengthEmailAndControlCharacters() throws {
        var draft = FeedbackDraft()
        draft.content = String(repeating: "👩‍💻", count: 667)
        XCTAssertEqual(draft.length, 2001)
        XCTAssertNotNil(draft.validationError)
        draft.content = String(repeating: "😃", count: 2000)
        XCTAssertNil(draft.validationError)
        draft.content = "x\u{7f}"
        XCTAssertNotNil(draft.validationError)
        draft.content = "x\t\r\ny"
        for email in ["name <someone@example.org>", "x@y.org\n", "someone", "a@b.com,b@c.com",
                      String(repeating: "a", count: 250) + "@b.com"] {
            draft.email = email
            XCTAssertNotNil(draft.validationError)
        }
        draft.email = ""
        XCTAssertNil(draft.validationError)
    }

    func testLocalPreparationStripsMetadataAndRedactsTheTopLeftPixels() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 160,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        let metadata = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGComment: "sensitive-example"]]
        CGImageDestinationAddImage(file, try XCTUnwrap(bitmap.makeImage()), metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        let original = try Data(contentsOf: url)
        XCTAssertNotNil(original.range(of: Data("sensitive-example".utf8)))
        let prepared = try await ScreenshotUpload.Image.prepare([url])
        let image = try XCTUnwrap(prepared.first)
        XCTAssertNil(image.data.range(of: Data("sensitive-example".utf8)))
        let masked = try await image.redacting([CGRect(x: 0, y: 0, width: 0.5, height: 0.5)])
        XCTAssertNotEqual(masked.id, image.id)
        let preview = await masked.preview(maxPixelSize: 12)
        XCTAssertEqual(preview?.width, 12)
        XCTAssertEqual(preview?.height, 6)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(masked.data as CFData, nil))
        let output = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        bitmap.draw(output, in: CGRect(x: 0, y: 0, width: 40, height: 20))
        let bytes = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(bytes[0], 0)
        XCTAssertEqual(bytes[39 * 4], 255)
        XCTAssertEqual(bytes[19 * 160], 255)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func signedForms(_ ids: [UUID], url: String = "https://sunstack.oss-cn-shanghai.aliyuncs.com",
                             expiry: Date = Date().addingTimeInterval(300)) throws -> Data {
        let date = ISO8601DateFormatter()
        let uploads: [[String: Any]] = ids.map { id in
            ["upload_id": id.uuidString.lowercased(), "upload_url": url,
             "expires_at": date.string(from: expiry), "bind_expires_at": date.string(from: expiry.addingTimeInterval(1800)),
             "fields": ["Content-Type": "image/png", "key": "incoming/screenshot.png", "Cache-Control": "no-store",
                        "success_action_status": "201", "x-oss-forbid-overwrite": "true",
                        "x-oss-signature-version": "OSS4-HMAC-SHA256", "x-oss-credential": "test",
                        "x-oss-date": "20261221T000000Z", "policy": "test", "x-oss-signature": "example"]]
        }
        return try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["uploads": uploads]])
    }
}

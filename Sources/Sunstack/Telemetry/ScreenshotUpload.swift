import Foundation

/// One operation spans form issuance, partial uploads and the final feedback receipt.
actor ScreenshotUpload {
    struct Image: Identifiable, Sendable {
        enum Format: String {
            case png = "image/png"
            case jpeg = "image/jpeg"
            case webp = "image/webp"
        }

        let id = UUID()
        let format: Format
        let data: Data
    }

    struct Receipt {
        let uploadID: String
        let bindExpiresAt: Date
    }

    private struct Form: Decodable {
        let upload_id: String
        let upload_url: URL
        let expires_at: Date
        let bind_expires_at: Date
        let fields: [String: String]
    }

    private struct Response: Decodable {
        struct Payload: Decodable { let uploads: [Form] }
        let data: Payload
    }

    nonisolated let requestID = UUID().uuidString.lowercased()
    private var receipts: [UUID: Receipt] = [:]

    func invalidate() {
        receipts.removeAll()
    }

    /// Keep confirmed uploads when retrying a partially completed batch.
    func stage(_ images: [Image], using http: TelemetryHTTP,
               now: @Sendable () -> Date = { Date() },
               sleep: @Sendable (TimeInterval) async throws -> Void = {
                   try await Task.sleep(for: .seconds($0))
               }) async throws -> [Receipt] {
        let selected = Set(images.map(\.id))
        guard (1...3).contains(images.count), selected.count == images.count,
              images.allSatisfy({ (1...5_242_880).contains($0.data.count) }) else {
            throw TelemetryHTTP.Failure.rejected
        }

        // Allow for 45 seconds of server-side verification plus transit and binding.
        // An older batch can cross this cutoff while the remaining files are uploading.
        var refreshed = Set<UUID>()
        while true {
            try Task.checkCancellation()
            let cutoff = now().addingTimeInterval(TelemetryHTTP.Endpoint.feedback.timeout)
            receipts = receipts.filter { selected.contains($0.key) && $0.value.bindExpiresAt > cutoff }
            let missing = images.filter { receipts[$0.id] == nil }
            if missing.isEmpty { return images.compactMap { receipts[$0.id] } }
            let ids = missing.map(\.id)
            guard refreshed.isDisjoint(with: ids) else { throw TelemetryHTTP.Failure.rejected }
            refreshed.formUnion(ids)
            try await upload(missing, using: http, now: now, sleep: sleep)
        }
    }

    private func upload(_ images: [Image], using http: TelemetryHTTP,
                        now: @Sendable () -> Date,
                        sleep: @Sendable (TimeInterval) async throws -> Void) async throws {
        let files: [[String: Any]] = images.map {
            ["content_type": $0.format.rawValue, "size": $0.data.count]
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "app_id": TelemetryHTTP.appID, "request_id": requestID, "scene": "feedback_screenshot", "files": files
        ])
        let data = try await http.post(TelemetryHTTP.Endpoint.upload.request(body: body))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let forms = try decoder.decode(Response.self, from: data).data.uploads
        let allIDs = forms.map(\.upload_id) + receipts.values.map(\.uploadID)
        guard forms.count == images.count, Set(allIDs).count == allIDs.count else {
            throw TelemetryHTTP.Failure.rejected
        }
        for (image, form) in zip(images, forms) {
            try Task.checkCancellation()
            let request = try Self.multipart(image, form: form, now: now())
            var attempt = 0
            while true {
                guard now() < form.expires_at else {
                    throw TelemetryHTTP.Failure.transient(retryAfter: 0)
                }
                do {
                    let (_, response) = try await http.perform(request)
                    guard response.statusCode == 201 else { throw TelemetryHTTP.Failure.rejected }
                    break
                } catch TelemetryHTTP.Failure.transient(let retryAfter) {
                    guard attempt < 2, now() < form.expires_at else { throw TelemetryHTTP.Failure.transient(retryAfter: retryAfter) }
                    let delay = TelemetryHTTP.retryDelay(after: attempt, minimum: retryAfter)
                    attempt += 1
                    try await sleep(delay)
                }
            }
            receipts[image.id] = Receipt(uploadID: form.upload_id, bindExpiresAt: form.bind_expires_at)
        }
    }

    private static func multipart(_ image: Image, form: Form, now: Date) throws -> URLRequest {
        let url = form.upload_url
        // Validate the app's public OSS endpoint but use the server's original URL and region.
        let prefix = TelemetryHTTP.appID + "."
        let publicOSS = #"\Aoss-[a-z][a-z0-9]*(?:-[a-z0-9]+)+\.aliyuncs\.com\z"#
        guard url.scheme == "https", let host = url.host?.lowercased(), host.hasPrefix(prefix),
              !host.hasSuffix("-internal.aliyuncs.com"),
              host.dropFirst(prefix.count).range(of: publicOSS, options: .regularExpression) != nil,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.port == nil || url.port == 443,
              url.path.isEmpty || url.path == "/",
              let id = UUID(uuidString: form.upload_id), id.isVersion4, id.uuidString.lowercased() == form.upload_id,
              form.expires_at > now, form.bind_expires_at > form.expires_at,
              form.fields["Content-Type"] == image.format.rawValue, form.fields["success_action_status"] == "201",
              form.fields["x-oss-signature-version"] == "OSS4-HMAC-SHA256",
              ["key", "policy", "x-oss-credential", "x-oss-date", "x-oss-signature"].allSatisfy({ form.fields[$0]?.isEmpty == false }),
              form.fields["Cache-Control"] == "no-store", form.fields["x-oss-forbid-overwrite"] == "true" else {
            throw TelemetryHTTP.Failure.rejected
        }
        let boundary = "Sunstack-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in form.fields {
            guard name.lowercased() != "file",
                  name.range(of: #"\A[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil else {
                throw TelemetryHTTP.Failure.rejected
            }
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"screenshot\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: \(image.format.rawValue)\r\n\r\n".utf8)
        body.append(image.data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}

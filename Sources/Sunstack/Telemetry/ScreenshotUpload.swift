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
    func stage(_ images: [Image], using http: TelemetryHTTP) async throws -> [Receipt] {
        guard (1...3).contains(images.count), Set(images.map(\.id)).count == images.count,
              images.allSatisfy({ (1...5_242_880).contains($0.data.count) }) else {
            throw TelemetryHTTP.Failure.rejected
        }
        receipts = receipts.filter { id, receipt in
            images.contains { $0.id == id } && receipt.bindExpiresAt > Date()
        }
        let missing = images.filter { receipts[$0.id] == nil }
        if !missing.isEmpty {
            let files: [[String: Any]] = missing.map {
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
            guard forms.count == missing.count, Set(allIDs).count == images.count else {
                throw TelemetryHTTP.Failure.rejected
            }
            for (image, form) in zip(missing, forms) {
                try Task.checkCancellation()
                let request = try Self.multipart(image, form: form)
                let (_, response) = try await http.send(request)
                guard response.statusCode == 201 else { throw TelemetryHTTP.Failure.rejected }
                receipts[image.id] = Receipt(uploadID: form.upload_id, bindExpiresAt: form.bind_expires_at)
            }
        }
        return try images.map { image in
            guard let receipt = receipts[image.id], receipt.bindExpiresAt > Date() else {
                throw TelemetryHTTP.Failure.rejected
            }
            return receipt
        }
    }

    private static func multipart(_ image: Image, form: Form) throws -> URLRequest {
        let url = form.upload_url
        // The service may return an OSS endpoint or a dedicated inbox CNAME.
        let dnsName = #"\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}\z"#
        guard url.scheme == "https", let host = url.host?.lowercased(),
              host.range(of: dnsName, options: .regularExpression) != nil,
              host != TelemetryHTTP.host, !host.hasSuffix(".localhost"), !host.hasSuffix(".local"),
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.port == nil || url.port == 443,
              url.path.isEmpty || url.path == "/",
              let id = UUID(uuidString: form.upload_id), id.isVersion4, id.uuidString.lowercased() == form.upload_id,
              form.expires_at > Date(), form.bind_expires_at > form.expires_at,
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

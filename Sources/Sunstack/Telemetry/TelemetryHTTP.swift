import Foundation

struct TelemetryHTTP: Sendable {
    static let appID = "sunstack"
    static let host = "api.feiwenchao.com"

    enum Endpoint: String {
        case startup = "report"
        case diagnostic = "crash"
        case upload = "oss_token"
        case feedback = "feedback/submit"

        var byteLimit: Int {
            switch self {
            case .startup: return 4_096
            case .diagnostic: return 262_144
            case .upload, .feedback: return 32_768
            }
        }

        var timeout: TimeInterval {
            switch self {
            case .startup: return 2
            case .diagnostic, .upload: return 10
            case .feedback: return 60
            }
        }

        func request(body: Data) throws -> URLRequest {
            guard body.count <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
            let url = URL(string: "https://\(TelemetryHTTP.host)/api/telemetry/v1/\(rawValue)")!
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            return request
        }
    }

    enum Failure: Error, Equatable {
        case rejected
        case response(status: Int, code: Int?)
        case transient(retryAfter: TimeInterval)
    }

    private struct Response: Decodable {
        let code: Int
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw Failure.rejected }
        return (data, http)
    }

    static func retryDelay(after retries: Int, minimum: TimeInterval) -> TimeInterval {
        let backoff: TimeInterval = retries == 0 ? 5 : 30
        return max(minimum, backoff + Double.random(in: 0...1))
    }

    /// Classify transport failures for both the API and OSS before checking their distinct success responses.
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await send(request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled:
                throw CancellationError()
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                 .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable:
                throw Failure.transient(retryAfter: 0)
            default:
                throw Failure.rejected
            }
        }
        try Task.checkCancellation()
        if response.statusCode == 429 || (500...599).contains(response.statusCode) {
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(UInt64.init) ?? 0
            throw Failure.transient(retryAfter: TimeInterval(seconds))
        }
        return (data, response)
    }

    @discardableResult
    func post(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await perform(request)
        let code = try? JSONDecoder().decode(Response.self, from: data).code
        guard response.statusCode == 200, code == 0 else {
            throw Failure.response(status: response.statusCode, code: code)
        }
        return data
    }
}

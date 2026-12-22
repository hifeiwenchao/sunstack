import Foundation

struct TelemetrySender: Sendable {
    enum Result {
        case accepted, rejected, deferred
    }

    let store: TelemetryStore
    var http = TelemetryHTTP()
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    func deliver(_ event: TelemetryEvent, installationID: UUID) async throws -> Result {
        let request = try event.request(installationID: installationID)
        let startup = event.kind == .startup
        var retries = 0
        while true {
            try Task.checkCancellation()
            guard let state = try await store.read(), state.installationID == installationID,
                  event.valid(at: now()) else { return .rejected }
            if startup {
                guard state.startupEnabled else { return .rejected }
            } else {
                guard state.diagnosticsSince != nil, state.pending.contains(event) else { return .rejected }
                if let deadline = state.retryAfter, deadline > now() {
                    guard deadline.timeIntervalSince1970 <= Double(event.expires) else { return .deferred }
                    try await sleep(max(0, deadline.timeIntervalSince(now())))
                    continue
                }
            }
            do {
                try await http.post(request)
                return .accepted
            } catch TelemetryHTTP.Failure.rejected, TelemetryHTTP.Failure.response {
                return .rejected
            } catch TelemetryHTTP.Failure.transient(let retryAfter) {
                try Task.checkCancellation()
                let backoff: TimeInterval = retries == 0 ? 5 : 30
                let delay = max(retryAfter, backoff + Double.random(in: 0...1))
                let resume = now().addingTimeInterval(delay)
                if !startup {
                    try await store.update { state in
                        guard state.pending.contains(event) else { return }
                        state.retryAfter = max(state.retryAfter ?? .distantPast, resume)
                    }
                }
                guard retries < 2, resume.timeIntervalSince1970 <= Double(event.expires) else {
                    return .deferred
                }
                retries += 1
                if startup { try await sleep(delay) }
            }
        }
    }
}

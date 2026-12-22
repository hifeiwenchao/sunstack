import Foundation
import XCTest
@testable import Sunstack

actor TelemetryStub {
    struct Response {
        let status: Int
        let data: Data
        let retryAfter: Int?

        init(_ status: Int = 200, _ data: Data = Data(#"{"code":0,"message":"ok","data":null}"#.utf8),
             retryAfter: Int? = nil) {
            self.status = status
            self.data = data
            self.retryAfter = retryAfter
        }
    }

    private var replies: [Response]
    private(set) var requests: [URLRequest] = []

    var diagnostics: [URLRequest] {
        requests.filter { $0.url?.lastPathComponent == "crash" }
    }

    init(_ responses: [Response] = []) {
        replies = responses
    }

    nonisolated var http: TelemetryHTTP {
        TelemetryHTTP { request in try await self.handle(request) }
    }

    private func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let reply = replies.isEmpty ? Response() : replies.removeFirst()
        if reply.status == 0 { throw URLError(.timedOut) }
        let headers = reply.retryAfter.map { ["Retry-After": String($0)] }
        return (reply.data, HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                            httpVersion: nil, headerFields: headers)!)
    }
}

final class TelemetryTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    func testEveryLaunchAutomaticallyReportsOnceAndReusesInstallation() async throws {
        let store = TelemetryStore(directory: directory)
        let transport = TelemetryStub()
        let sender = TelemetrySender(store: store, http: transport.http)
        for count in 1...2 {
            let app = TelemetryController(sender: sender)
            await app.start()
            await app.start()
            XCTAssertFalse(app.diagnosticsEnabled)
            XCTAssertFalse(app.showsDiagnosticPrompt)
            let saved = try await store.read()
            XCTAssertNotNil(saved?.installationID)
            try await waitUntil { await transport.requests.count >= count }
            app.stop()
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        let payloads = try requests.map(decode)
        let firstID = try XCTUnwrap(payloads.first?["installation_id"] as? String)
        XCTAssertEqual(firstID, payloads.last?["installation_id"] as? String)
        XCTAssertNotEqual(payloads.first?["event_id"] as? String, payloads.last?["event_id"] as? String)
        for (request, payload) in zip(requests, payloads) {
            XCTAssertEqual(request.url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/report")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.timeoutInterval, 2)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.allHTTPHeaderFields, ["Content-Type": "application/json"])
            XCTAssertEqual(Set(payload.keys), ["app_id", "installation_id", "event_id", "timestamp", "event", "version",
                                               "os", "os_version", "arch"])
            XCTAssertEqual(payload["app_id"] as? String, "sunstack")
            XCTAssertEqual(payload["event"] as? String, "startup")
            XCTAssertEqual(payload["os"] as? String, "macos")
            XCTAssertTrue(["arm64", "amd64"].contains(payload["arch"] as? String ?? ""))
            for key in ["installation_id", "event_id"] {
                let value = try XCTUnwrap(payload[key] as? String)
                let uuid = try XCTUnwrap(UUID(uuidString: value))
                XCTAssertTrue(uuid.isVersion4)
                XCTAssertEqual(value, uuid.uuidString.lowercased())
            }
        }
    }

    func testConcurrentFirstLaunchUsesOneDurableIDAndPreservesConsent() async throws {
        let root = directory
        let ids = try await withThrowingTaskGroup(of: UUID.self) { group in
            for i in 0..<10 {
                group.addTask {
                    let store = TelemetryStore(directory: root)
                    let state = try await store.update(create: true) {
                        $0.prepareForLaunch(at: Date())
                        if i == 0 { $0.setDiagnosticsEnabled(true, at: Date()) }
                    }
                    return state.installationID
                }
            }
            var ids = Set<UUID>()
            for try await id in group { ids.insert(id) }
            return ids
        }
        let state = try await TelemetryStore(directory: directory).read()
        XCTAssertEqual(ids, [try XCTUnwrap(state?.installationID)])
        XCTAssertEqual(state?.diagnosticsEnabled, true)
    }

    @MainActor
    func testPersistenceFailureDoesNotEnableOrSend() async throws {
        try Data([0]).write(to: directory)
        let transport = TelemetryStub()
        let app = TelemetryController(sender: TelemetrySender(store: TelemetryStore(directory: directory), http: transport.http))
        await app.start()
        await app.setDiagnosticsEnabled(true)
        XCTAssertTrue(app.storageError)
        XCTAssertFalse(app.diagnosticsEnabled)
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testStartupRetriesOriginalBodyOnlyTwiceAndRespectsServerDelay() async throws {
        let store = TelemetryStore(directory: directory)
        let state = try await store.update(create: true) { _ in }
        let event = try XCTUnwrap(TelemetryEvent(kind: .startup, date: date, version: "1.0+rc.2"))
        let clock = TestClock(date)
        let transport = TelemetryStub([.init(0), .init(429, Data(), retryAfter: 60), .init(503)])
        let sender = TelemetrySender(store: store, http: transport.http, now: { clock.now },
                                     sleep: { clock.advance($0) })
        let result = try await sender.deliver(event, installationID: state.installationID)
        XCTAssertEqual(result, .deferred)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Set(requests.compactMap(\.httpBody)).count, 1)
        XCTAssertTrue((5...6).contains(clock.delays[0]))
        XCTAssertEqual(clock.delays[1], 60)
        XCTAssertEqual(try decode(requests[0])["timestamp"] as? Int, 1_800_000_000)
        let saved = try await store.read()
        XCTAssertEqual(saved?.pending, [])
        XCTAssertNil(saved?.retryAfter)
    }

    func testBusinessErrorsAndPermanentFailuresAreNotRetried() async throws {
        let store = TelemetryStore(directory: directory)
        let state = try await store.update(create: true) { _ in }
        let event = try XCTUnwrap(TelemetryEvent.startup(at: Date()))
        let replies: [TelemetryStub.Response] = [
            .init(200, Data(#"{"code":10422}"#.utf8)), .init(200, Data("bad".utf8)), .init(201), .init(302),
            .init(400), .init(403), .init(413), .init(415), .init(422)
        ]
        let transport = TelemetryStub(replies)
        let sender = TelemetrySender(store: store, http: transport.http, sleep: { _ in XCTFail("Unexpected retry") })
        for _ in replies {
            let result = try await sender.deliver(event, installationID: state.installationID)
            XCTAssertEqual(result, .rejected)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, replies.count)
        for code in [URLError.Code.badURL, .serverCertificateUntrusted, .userAuthenticationRequired] {
            let http = TelemetryHTTP { _ in throw URLError(code) }
            let client = TelemetrySender(store: store, http: http, sleep: { _ in XCTFail("Unexpected retry") })
            let result = try await client.deliver(event, installationID: state.installationID)
            XCTAssertEqual(result, .rejected)
        }
    }

    func testValidationAndTimeWindows() throws {
        XCTAssertNil(TelemetryEvent(kind: .hang, date: date, version: "/Users/example/secret"))
        XCTAssertNil(TelemetryEvent(kind: .hang, date: date, version: String(repeating: "x", count: 65)))
        XCTAssertEqual(TelemetryEvent.Architecture("x86_64"), .amd64)
        XCTAssertEqual(TelemetryEvent.Architecture("aarch64"), .arm64)
        let startup = try XCTUnwrap(TelemetryEvent(kind: .startup, date: date, version: "1"))
        let hang = try XCTUnwrap(TelemetryEvent(kind: .hang, date: date, version: "1"))
        XCTAssertTrue(startup.valid(at: date.addingTimeInterval(86_400)))
        XCTAssertFalse(startup.valid(at: date.addingTimeInterval(86_401)))
        XCTAssertTrue(hang.valid(at: date.addingTimeInterval(604_800)))
        XCTAssertFalse(hang.valid(at: date.addingTimeInterval(604_801)))
        XCTAssertTrue(hang.valid(at: date.addingTimeInterval(-300)))
        XCTAssertFalse(hang.valid(at: date.addingTimeInterval(-301)))
        for endpoint in [TelemetryHTTP.Endpoint.startup, .diagnostic, .upload, .feedback] {
            XCTAssertNoThrow(try endpoint.request(body: Data(count: endpoint.byteLimit)))
            XCTAssertThrowsError(try endpoint.request(body: Data(count: endpoint.byteLimit + 1)))
        }
    }

    @MainActor
    func testUpgradePreservesInstallationAndExplicitDiagnosticConsent() async throws {
        struct LegacyState: Encodable {
            let installationID = UUID()
            let startupEnabled = false
            let diagnosticsSince: Date
            let pending: [TelemetryEvent]
        }
        let event = try XCTUnwrap(TelemetryEvent(kind: .hang, date: date, version: "0.1.0"))
        let legacy = LegacyState(diagnosticsSince: date, pending: [event])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("state.json")
        try JSONEncoder().encode(legacy).write(to: path)
        let store = TelemetryStore(directory: directory)
        let transport = TelemetryStub()
        let now = date.addingTimeInterval(100)
        let app = TelemetryController(sender: TelemetrySender(store: store, http: transport.http, now: { now }))
        await app.start()
        defer { app.stop() }
        XCTAssertTrue(app.diagnosticsEnabled)
        XCTAssertFalse(app.showsDiagnosticPrompt)
        try await waitUntil { await transport.requests.count == 2 }
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        let requests = await transport.requests
        XCTAssertEqual(Set(requests.compactMap { $0.url?.lastPathComponent }), ["report", "crash"])
        for request in requests {
            let body = try decode(request)
            XCTAssertEqual(body["installation_id"] as? String, legacy.installationID.uuidString.lowercased())
            XCTAssertNil(body["diagnosticScope"])
            XCTAssertNil(body["diagnosticsSince"])
            XCTAssertNil(body["declinedAt"])
        }
        XCTAssertFalse(try String(contentsOf: path, encoding: .utf8).contains("startupEnabled"))
    }

    @MainActor
    func testFirstPendingDiagnosticsRequireConsentAndLaterLaunchBackfillsAutomatically() async throws {
        let store = TelemetryStore(directory: directory)
        let transport = TelemetryStub()
        let clock = TestClock(date)
        let sender = TelemetrySender(store: store, http: transport.http, now: { clock.now })
        let first = TelemetryController(sender: sender)
        await first.start()
        XCTAssertFalse(first.showsDiagnosticPrompt)
        clock.advance(60)
        let event = try XCTUnwrap(TelemetryEvent(kind: .hang, date: clock.now, version: "1"))
        await first.record([event])
        XCTAssertFalse(first.showsDiagnosticPrompt)
        try await waitUntil { await transport.requests.count == 1 }
        first.stop()

        clock.advance(60)
        let second = TelemetryController(sender: sender)
        await second.start()
        XCTAssertTrue(second.showsDiagnosticPrompt)
        XCTAssertFalse(second.diagnosticsEnabled)
        let pending = try await store.read()
        XCTAssertEqual(pending?.pending, [event])
        let denied = try await sender.deliver(event, installationID: XCTUnwrap(pending?.installationID))
        XCTAssertEqual(denied, .rejected)
        let before = await transport.diagnostics
        XCTAssertTrue(before.isEmpty)
        await second.setDiagnosticsEnabled(true)
        XCTAssertFalse(second.showsDiagnosticPrompt)
        let saved = try await store.read()
        XCTAssertEqual(saved?.diagnosticsEnabled, true)
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        second.stop()

        let crash = try XCTUnwrap(TelemetryEvent(kind: .crash(type: nil, code: nil, signal: nil),
                                                 date: clock.now, version: "2"))
        try await store.update { $0.enqueue([crash], at: clock.now) }
        let third = TelemetryController(sender: sender)
        await third.start()
        defer { third.stop() }
        XCTAssertTrue(third.diagnosticsEnabled)
        XCTAssertFalse(third.showsDiagnosticPrompt)
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        let reports = await transport.diagnostics
        XCTAssertEqual(try reports.map { try decode($0)["event_id"] as? String },
                       [event, crash].map { $0.id.uuidString.lowercased() })
    }

    @MainActor
    func testRefusalClearsCurrentLogsAndManualConsentSendsOnlyNewValidLogsDuringCooldown() async throws {
        let store = TelemetryStore(directory: directory)
        let clock = TestClock(date)
        let transport = TelemetryStub()
        let sender = TelemetrySender(store: store, http: transport.http, now: { clock.now })
        let first = TelemetryController(sender: sender)
        await first.start()
        let previous = try XCTUnwrap(TelemetryEvent(kind: .hang, date: date.addingTimeInterval(-60), version: "1"))
        await first.record([previous])
        XCTAssertTrue(first.showsDiagnosticPrompt)
        await first.setDiagnosticsEnabled(false)
        let declined = try await store.read()
        XCTAssertEqual(declined?.declinedAt, date)
        XCTAssertEqual(declined?.pending, [])
        XCTAssertFalse(first.showsDiagnosticPrompt)
        clock.advance(60)
        let newEvent = try XCTUnwrap(TelemetryEvent(kind: .hang, date: clock.now, version: "2"))
        await first.record([previous, newEvent])
        try await waitUntil { await transport.requests.count == 1 }
        first.stop()

        clock.advance(86_400)
        let second = TelemetryController(sender: sender)
        await second.start()
        defer { second.stop() }
        XCTAssertFalse(second.showsDiagnosticPrompt)
        XCTAssertFalse(second.diagnosticsEnabled)
        try await waitUntil { await transport.requests.count == 2 }
        let startupRequests = await transport.requests
        XCTAssertTrue(startupRequests.allSatisfy { $0.url?.lastPathComponent == "report" })
        let retained = try await store.read()
        XCTAssertEqual(retained?.pending, [newEvent])
        await second.setDiagnosticsEnabled(true)
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        let requests = await transport.diagnostics
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(try decode(XCTUnwrap(requests.first))["event_id"] as? String, newEvent.id.uuidString.lowercased())
    }

    @MainActor
    func testCooldownBoundaryPrunesExpiredLogsBeforePromptAndResetsOnRepeatedRefusal() async throws {
        let store = TelemetryStore(directory: directory)
        let clock = TestClock(date)
        let transport = TelemetryStub()
        let sender = TelemetrySender(store: store, http: transport.http, now: { clock.now })
        let refused = clock.now
        let old = try XCTUnwrap(TelemetryEvent(kind: .hang, date: refused.addingTimeInterval(1), version: "1"))
        try await store.update(create: true) {
            $0.setDiagnosticsEnabled(false, at: refused)
            $0.enqueue([old], at: refused)
        }
        clock.advance(30 * 86_400)
        let expiredOnly = TelemetryController(sender: sender)
        await expiredOnly.start()
        XCTAssertFalse(expiredOnly.showsDiagnosticPrompt)
        let cleared = try await store.read()
        XCTAssertEqual(cleared?.pending, [])
        expiredOnly.stop()

        let valid = try XCTUnwrap(TelemetryEvent(kind: .hang, date: clock.now.addingTimeInterval(-60), version: "2"))
        try await store.update { $0.enqueue([valid], at: clock.now) }
        clock.advance(-1)
        let early = TelemetryController(sender: sender)
        await early.start()
        XCTAssertFalse(early.showsDiagnosticPrompt)
        XCTAssertFalse(early.diagnosticsEnabled)
        early.stop()
        clock.advance(1)
        let due = TelemetryController(sender: sender)
        await due.start()
        XCTAssertTrue(due.showsDiagnosticPrompt)
        XCTAssertFalse(due.diagnosticsEnabled)
        await due.setDiagnosticsEnabled(false)
        due.stop()
        let latest = try await store.read()
        XCTAssertEqual(latest?.declinedAt, clock.now)
        XCTAssertEqual(latest?.pending, [])
        clock.advance(60)
        let next = try XCTUnwrap(TelemetryEvent(kind: .hang, date: clock.now, version: "3"))
        try await store.update { $0.enqueue([next], at: clock.now) }
        let again = TelemetryController(sender: sender)
        await again.start()
        defer { again.stop() }
        XCTAssertFalse(again.showsDiagnosticPrompt)
        let diagnostics = await transport.diagnostics
        XCTAssertTrue(diagnostics.isEmpty)
    }

    @MainActor
    func testCrashWithoutStartupSurvivesFailureAndReplaysExactOccurrence() async throws {
        let store = TelemetryStore(directory: directory)
        let clock = TestClock(date)
        let transport = TelemetryStub([.init(503), .init(0), .init(429, retryAfter: 70)])
        let http = TelemetryHTTP { request in
            if request.url?.lastPathComponent == "report" {
                throw URLError(.serverCertificateUntrusted)
            }
            return try await transport.http.send(request)
        }
        let sender = TelemetrySender(store: store, http: http, now: { clock.now }, sleep: { clock.advance($0) })
        let app = TelemetryController(sender: sender)
        await app.start()
        await app.setDiagnosticsEnabled(true)
        let event = try XCTUnwrap(TelemetryEvent(kind: .crash(type: 1, code: 5, signal: 11), date: date,
            version: "1.2.3", build: "4", osVersion: "15.1", arch: .amd64, imageOffsets: [900, 404]))
        await app.record([event])
        try await waitUntil { try await store.read()?.retryAfter == clock.now.addingTimeInterval(70) }
        app.stop()
        let waiting = try await store.read()
        XCTAssertEqual(waiting?.pending, [event])
        XCTAssertEqual(clock.delays.count, 2)
        XCTAssertTrue((5...6).contains(clock.delays[0]))
        XCTAssertTrue((30...31).contains(clock.delays[1]))
        let next = TelemetryController(sender: sender)
        await next.start()
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        XCTAssertEqual(clock.delays.last, 70)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(Set(requests.compactMap(\.httpBody)).count, 1)
        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/crash")
        let body = try decode(request)
        XCTAssertNil(body["event"])
        XCTAssertEqual(body["level"] as? String, "fatal")
        XCTAssertEqual(body["event_id"] as? String, event.id.uuidString.lowercased())
        XCTAssertEqual(body["version"] as? String, "1.2.3")
        XCTAssertEqual(body["build"] as? String, "4")
        XCTAssertEqual(body["timestamp"] as? Int, 1_800_000_000)
        XCTAssertEqual(body["arch"] as? String, "amd64")
        let exception = try XCTUnwrap(body["exception"] as? [String: String])
        XCTAssertEqual(exception["type"], "MachException1")
        XCTAssertEqual(exception["signal"], "11")
        XCTAssertEqual(exception["code"], "5")
        XCTAssertEqual(exception["stack_trace"], "Sunstack + 900\nSunstack + 404")
        next.stop()
    }

    @MainActor
    func testLimitsQueueAndBackfillAndIgnoresDelayedPreRefusalLogs() async throws {
        let store = TelemetryStore(directory: directory)
        let transport = TelemetryStub()
        let clock = TestClock(date)
        let since = date.addingTimeInterval(-60)
        let events = (1...25).compactMap { TelemetryEvent(kind: .hang, date: since.addingTimeInterval(Double($0)), version: "2") }
        let earlier = try XCTUnwrap(TelemetryEvent(kind: .hang, date: since.addingTimeInterval(-604_800), version: "2"))
        let start = date
        let state = try await store.update(create: true) {
            $0.setDiagnosticsEnabled(true, at: since)
            $0.enqueue([earlier] + events + events, at: start)
        }
        XCTAssertEqual(state.pending, Array(events.suffix(20)))
        let app = TelemetryController(sender: TelemetrySender(store: store, http: transport.http, now: { clock.now }))
        await app.start()
        try await waitUntil { try await store.read()?.pending.count == 15 }
        let requests = await transport.diagnostics
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(try decode(requests[0])["level"] as? String, "error")
        await app.setDiagnosticsEnabled(false)
        let disabled = try await store.read()
        XCTAssertEqual(disabled?.pending, [])
        XCTAssertEqual(disabled?.diagnosticsEnabled, false)
        XCTAssertEqual(disabled?.declinedAt, date)
        await app.setDiagnosticsEnabled(true)
        await app.record(events)
        let again = try await store.read()
        XCTAssertEqual(again?.pending, [])
        app.stop()
    }

    func testOnlyOwnImageOffsetsSurviveSanitization() throws {
        let stack = Data(#"""
        {"callStacks":[
          {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"Sunstack","offsetIntoBinaryTextSegment":1}]},
          {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"/Users/test/example","address":13456,
            "offsetIntoBinaryTextSegment":2,"subFrames":[{"binaryName":"Sunstack","offsetIntoBinaryTextSegment":3,
            "symbolName":"token=test","binaryUUID":"private"}]}]}
        ]}
        """#.utf8)
        XCTAssertEqual(DiagnosticSubscriber.offsets(in: stack), [3])
        XCTAssertTrue(DiagnosticSubscriber.offsets(in: Data()).isEmpty)
    }

    @MainActor
    func testOptOutCancelsInFlightRequestsIndependently() async throws {
        let store = TelemetryStore(directory: directory)
        let since = Date()
        let event = try XCTUnwrap(TelemetryEvent(kind: .hang, date: since, version: "1"))
        try await store.update(create: true) {
            $0.setDiagnosticsEnabled(true, at: since)
            $0.enqueue([event], at: since)
        }
        let gate = RequestGate()
        let http = TelemetryHTTP { request in
            try await gate.hold(request.url!.lastPathComponent)
            throw URLError(.timedOut)
        }
        let app = TelemetryController(sender: TelemetrySender(store: store, http: http))
        await app.start()
        try await waitUntil { await gate.started == ["report", "crash"] }
        await app.setDiagnosticsEnabled(false)
        try await waitUntil { await gate.cancelled == ["crash"] }
        let state = try await store.read()
        XCTAssertEqual(state?.pending, [])
        XCTAssertEqual(state?.diagnosticsEnabled, false)
        XCTAssertNotNil(state?.declinedAt)
        app.stop()
        try await waitUntil { await gate.cancelled == ["crash", "report"] }
    }

    @MainActor
    func testExitCancelsStartupBackoffAndLeavesDiagnosticsForNextLaunch() async throws {
        let store = TelemetryStore(directory: directory)
        let since = Date()
        let event = try XCTUnwrap(TelemetryEvent(kind: .hang, date: since, version: "1"))
        try await store.update(create: true) {
            $0.setDiagnosticsEnabled(true, at: since)
            $0.enqueue([event], at: since)
        }
        let gate = RequestGate()
        let http = TelemetryHTTP { request in
            if request.url?.lastPathComponent == "crash" {
                try await gate.hold("crash")
            }
            throw URLError(.networkConnectionLost)
        }
        let app = TelemetryController(sender: TelemetrySender(store: store, http: http, sleep: { _ in
            try await gate.hold("backoff")
        }))
        await app.start()
        try await waitUntil { await gate.started == ["backoff", "crash"] }
        app.stop()
        try await waitUntil { await gate.cancelled == ["backoff", "crash"] }
        let state = try await store.read()
        XCTAssertEqual(state?.pending, [event])
        XCTAssertEqual(state?.diagnosticsEnabled, true)
    }

    @MainActor
    func testExpiredDiagnosticIsRemovedBeforeDelivery() async throws {
        let store = TelemetryStore(directory: directory)
        let stub = TelemetryStub()
        let since = Date().addingTimeInterval(-604_801)
        let event = try XCTUnwrap(TelemetryEvent(kind: .hang, date: since, version: "1"))
        try await store.update(create: true) {
            $0.setDiagnosticsEnabled(true, at: since)
            $0.enqueue([event], at: since)
        }
        let app = TelemetryController(sender: TelemetrySender(store: store, http: stub.http))
        await app.start()
        let state = try await store.read()
        XCTAssertEqual(state?.pending, [])
        XCTAssertFalse(app.showsDiagnosticPrompt)
        try await waitUntil { await stub.requests.count == 1 }
        let requests = await stub.requests
        XCTAssertEqual(requests.first?.url?.lastPathComponent, "report")
        app.stop()
    }

    @MainActor
    func testRemainingDiagnosticsExpireDuringALongRunningSession() async throws {
        let store = TelemetryStore(directory: directory)
        let since = date
        let events = (0..<6).compactMap { _ in TelemetryEvent(kind: .hang, date: since, version: "1") }
        try await store.update(create: true) {
            $0.setDiagnosticsEnabled(true, at: since)
            $0.enqueue(events, at: since)
        }
        let clock = TestClock(since.addingTimeInterval(604_800.8))
        let transport = TelemetryStub()
        let sender = TelemetrySender(store: store, http: transport.http, now: { clock.now })
        let app = TelemetryController(sender: sender)
        await app.start()
        defer { app.stop() }
        try await waitUntil { try await store.read()?.pending.count == 1 }
        clock.advance(1)
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        let requests = await transport.diagnostics
        XCTAssertEqual(requests.count, 5)
    }

    @MainActor
    func testConcurrentDiagnosticCallbacksShareTheSameDrain() async throws {
        let store = TelemetryStore(directory: directory)
        let since = date
        let events = (0..<5).compactMap { _ in TelemetryEvent(kind: .hang, date: since, version: "1") }
        let transport = TelemetryStub()
        let app = TelemetryController(sender: TelemetrySender(store: store, http: transport.http, now: { since }))
        await app.start()
        defer { app.stop() }
        await app.setDiagnosticsEnabled(true)
        await withTaskGroup(of: Void.self) { group in
            for event in events {
                group.addTask { await app.record([event]) }
            }
        }
        try await waitUntil { try await store.read()?.pending.isEmpty == true }
        let requests = await transport.diagnostics
        XCTAssertEqual(requests.count, events.count)
        let ids = try requests.map { try decode($0)["event_id"] as? String }
        XCTAssertEqual(Set(ids.compactMap { $0 }), Set(events.map { $0.id.uuidString.lowercased() }))
    }

    private actor RequestGate {
        private(set) var started: Set<String> = []
        private(set) var cancelled: Set<String> = []

        func hold(_ step: String) async throws {
            started.insert(step)
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                cancelled.insert(step)
                throw error
            }
        }
    }

    private func decode(_ request: URLRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Date
        private var intervals: [TimeInterval] = []
        var now: Date { lock.withLock { time } }
        var delays: [TimeInterval] { lock.withLock { intervals } }

        init(_ date: Date) { time = date }

        func advance(_ seconds: TimeInterval) {
            lock.withLock {
                intervals.append(seconds)
                time.addTimeInterval(seconds)
            }
        }
    }
}

import Foundation
import Combine

@MainActor
final class TelemetryController: ObservableObject {
    enum Category { case startup, diagnostics }

    @Published private(set) var startupEnabled = false
    @Published private(set) var diagnosticsEnabled = false
    @Published private(set) var saving = true
    @Published private(set) var storageError = false

    private let sender: TelemetrySender
    private var launched = false
    private var terminated = false
    private var startupTask: Task<Void, Never>?
    private var diagnosticTask: Task<Void, Never>?
    private var expirationTask: Task<Void, Never>?
    private var diagnosticsAdded = false
    private var remainingDiagnostics = 5
    var observeDiagnostics: ((Date?) -> Void)?

    init(sender: TelemetrySender = TelemetrySender(store: TelemetryStore())) {
        self.sender = sender
    }

    func start() async {
        guard !launched, !terminated else { return }
        launched = true
        let launchDate = sender.now()
        defer { saving = false }
        do {
            guard let state = try await sender.store.read(), !terminated else { return }
            startupEnabled = state.startupEnabled
            diagnosticsEnabled = state.diagnosticsSince != nil
            if startupEnabled, let event = TelemetryEvent.startup(at: launchDate) {
                startupTask = Task {
                    _ = try? await sender.deliver(event, installationID: state.installationID)
                }
            }
            if let since = state.diagnosticsSince {
                observeDiagnostics?(since)
                await record([], since: since)
            }
        } catch {
            storageError = true
        }
    }

    func stop() {
        terminated = true
        startupTask?.cancel()
        stopDiagnostics()
    }

    private func stopDiagnostics() {
        observeDiagnostics?(nil)
        diagnosticTask?.cancel()
        diagnosticTask = nil
        expirationTask?.cancel()
        expirationTask = nil
        diagnosticsAdded = false
    }

    func set(_ category: Category, enabled: Bool) async {
        guard !saving, !terminated else { return }
        saving = true
        defer { saving = false }
        let date = sender.now()
        if !enabled {
            switch category {
            case .startup:
                startupTask?.cancel()
                startupEnabled = false
            case .diagnostics:
                stopDiagnostics()
                diagnosticsEnabled = false
            }
        }
        do {
            let state = try await sender.store.update(create: enabled) { state in
                switch category {
                case .startup:
                    state.startupEnabled = enabled
                case .diagnostics:
                    state.diagnosticsSince = enabled ? state.diagnosticsSince ?? date : nil
                    state.enqueue([], at: date)
                }
            }
            storageError = false
            guard !terminated else { return }
            startupEnabled = state.startupEnabled
            diagnosticsEnabled = state.diagnosticsSince != nil
            if category == .diagnostics && enabled { observeDiagnostics?(state.diagnosticsSince) }
        } catch {
            storageError = true
        }
    }

    func record(_ events: [TelemetryEvent], since: Date) async {
        guard diagnosticsEnabled, !terminated else { return }
        let date = sender.now()
        do {
            let state = try await sender.store.update { state in
                guard state.diagnosticsSince == since else { return }
                state.enqueue(events, at: date)
            }
            guard diagnosticsEnabled, !terminated, state.diagnosticsSince == since else { return }
            scheduleExpiration(for: state)
            guard !state.pending.isEmpty, remainingDiagnostics > 0 else { return }
            if diagnosticTask != nil {
                diagnosticsAdded = true
                return
            }
            diagnosticTask = Task {
                defer { if !Task.isCancelled { diagnosticTask = nil } }
                do {
                    try await drain(state)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { storageError = true }
                }
            }
        } catch {
            storageError = true
        }
    }

    private func drain(_ initial: TelemetryStore.State) async throws {
        var state = initial
        while remainingDiagnostics > 0 {
            try Task.checkCancellation()
            guard let event = state.pending.first else {
                // A MetricKit callback can finish enqueuing while the last removal is in flight.
                guard diagnosticsAdded else {
                    expirationTask?.cancel()
                    return
                }
                diagnosticsAdded = false
                guard let latest = try await sender.store.read() else { return }
                state = latest
                continue
            }
            remainingDiagnostics -= 1
            let result = try await sender.deliver(event, installationID: state.installationID)
            try Task.checkCancellation()
            guard result != .deferred else {
                remainingDiagnostics = 0
                return
            }
            state = try await sender.store.update { current in
                current.pending.removeAll { $0.id == event.id }
            }
        }
    }

    private func scheduleExpiration(for state: TelemetryStore.State) {
        expirationTask?.cancel()
        guard let event = state.pending.first, let since = state.diagnosticsSince else { return }
        let delay = max(0, Double(event.expires + 1) - sender.now().timeIntervalSince1970)
        expirationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.record([], since: since)
        }
    }
}

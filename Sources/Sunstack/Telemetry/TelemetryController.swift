import Foundation
import Combine

@MainActor
final class TelemetryController: ObservableObject {
    @Published private(set) var diagnosticsEnabled = false
    @Published var showsDiagnosticPrompt = false
    @Published private(set) var saving = true
    @Published private(set) var storageError = false

    private let sender: TelemetrySender
    private var launchDate: Date?
    private var installationID: UUID?
    private var terminated = false
    private var startupTask: Task<Void, Never>?
    private var diagnosticTask: Task<Void, Never>?
    private var expirationTask: Task<Void, Never>?
    private var diagnosticsAdded = false
    private var remainingDiagnostics = 5

    init(sender: TelemetrySender = TelemetrySender(store: TelemetryStore())) {
        self.sender = sender
    }

    func start() async {
        guard launchDate == nil, !terminated else { return }
        let date = sender.now()
        launchDate = date
        defer { saving = false }
        do {
            let state = try await sender.store.update(create: true) { $0.prepareForLaunch(at: date) }
            guard !terminated else { return }
            installationID = state.installationID
            if let event = TelemetryEvent.startup(at: date) {
                startupTask = Task {
                    _ = try? await sender.deliver(event, installationID: state.installationID)
                }
            }
            processDiagnostics(state, atLaunch: true)
        } catch {
            storageError = true
        }
    }

    func stop() {
        terminated = true
        startupTask?.cancel()
        cancelDiagnostics()
    }

    private func cancelDiagnostics() {
        showsDiagnosticPrompt = false
        diagnosticTask?.cancel()
        diagnosticTask = nil
        expirationTask?.cancel()
        expirationTask = nil
        diagnosticsAdded = false
    }

    func setDiagnosticsEnabled(_ enabled: Bool) async {
        guard !saving, !terminated, let installationID else { return }
        saving = true
        defer { saving = false }
        showsDiagnosticPrompt = false
        if !enabled {
            diagnosticsEnabled = false
            cancelDiagnostics()
        }
        let date = sender.now()
        do {
            let state = try await sender.store.update(installationID: installationID) {
                $0.setDiagnosticsEnabled(enabled, at: date)
            }
            guard !terminated else { return }
            storageError = false
            processDiagnostics(state)
        } catch {
            storageError = true
        }
    }

    func record(_ events: [TelemetryEvent]) async {
        guard !terminated, let installationID else { return }
        let date = sender.now()
        do {
            let state = try await sender.store.update(installationID: installationID) {
                $0.enqueue(events, at: date)
            }
            guard !terminated, !saving, !storageError else { return }
            processDiagnostics(state)
        } catch {
            storageError = true
        }
    }

    private func processDiagnostics(_ state: TelemetryStore.State, atLaunch: Bool = false) {
        diagnosticsEnabled = state.diagnosticsEnabled
        scheduleExpiration(for: state)
        guard let first = state.pending.first, let launchDate else {
            showsDiagnosticPrompt = false
            return
        }
        guard diagnosticsEnabled else {
            // MetricKit may deliver the previous session's diagnostics asynchronously after launch.
            if atLaunch || first.timestamp < Int64(launchDate.timeIntervalSince1970) {
                showsDiagnosticPrompt = state.shouldAskForDiagnostics(at: launchDate)
            }
            return
        }
        showsDiagnosticPrompt = false
        guard remainingDiagnostics > 0 else { return }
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
    }

    private func drain(_ initial: TelemetryStore.State) async throws {
        var state = initial
        while remainingDiagnostics > 0, state.diagnosticsEnabled {
            try Task.checkCancellation()
            guard let event = state.pending.first else {
                // A MetricKit callback can finish enqueuing while the last removal is in flight.
                guard diagnosticsAdded else {
                    expirationTask?.cancel()
                    return
                }
                diagnosticsAdded = false
                guard let latest = try await sender.store.read(), latest.installationID == initial.installationID else { return }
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
            state = try await sender.store.update(installationID: initial.installationID) { $0.remove(event) }
        }
    }

    private func scheduleExpiration(for state: TelemetryStore.State) {
        expirationTask?.cancel()
        guard let event = state.pending.first else { return }
        let delay = max(0, Double(event.expires + 1) - sender.now().timeIntervalSince1970)
        expirationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.record([])
        }
    }
}

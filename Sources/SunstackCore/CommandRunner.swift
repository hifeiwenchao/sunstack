import Foundation
import Darwin

public struct CommandResult: Sendable { public let text: String }

public enum CommandRunner {
    /// File-backed output avoids pipe buffer deadlocks; arguments never pass through a shell.
    public static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 30,
                           environment: [String: String] = [:]) async throws -> CommandResult {
        let data = try await runData(executable, arguments, timeout: timeout, environment: environment, mergeErrors: true)
        return CommandResult(text: String(decoding: data, as: UTF8.self))
    }

    public static func runData(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 30,
                               environment: [String: String] = [:]) async throws -> Data {
        try await runData(executable, arguments, timeout: timeout, environment: environment, mergeErrors: false)
    }

    private static func runData(_ executable: URL, _ arguments: [String], timeout: TimeInterval,
                                environment: [String: String], mergeErrors: Bool) async throws -> Data {
        let events = ProcessEvents()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try execute(executable, arguments, timeout, environment,
                                                                    mergeErrors, events))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            events.cancel()
        }
    }

    private static func execute(_ executable: URL, _ arguments: [String], _ timeout: TimeInterval,
                                _ environment: [String: String], _ mergeErrors: Bool,
                                _ events: ProcessEvents) throws -> Data {
        if events.isCancelled { throw CancellationError() }
        let files = FileManager.default
        let path = files.temporaryDirectory.appendingPathComponent("sunstack-\(UUID().uuidString).log")
        let errorPath = mergeErrors ? path : path.appendingPathExtension("stderr")
        defer {
            try? files.removeItem(at: path)
            if !mergeErrors { try? files.removeItem(at: errorPath) }
        }
        files.createFile(atPath: path.path, contents: nil)
        if !mergeErrors { files.createFile(atPath: errorPath.path, contents: nil) }
        let output = try FileHandle(forWritingTo: path)
        defer { try? output.close() }
        let errors = mergeErrors ? output : try FileHandle(forWritingTo: errorPath)
        defer { if !mergeErrors { try? errors.close() } }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { _ in events.didExit() }
        if events.isCancelled { throw CancellationError() }
        try process.run()
        let deadline = DispatchTime.now() + timeout
        let completed = events.wake.wait(timeout: deadline) == .success && !events.isCancelled
        if !completed {
            if process.isRunning { process.terminate() }
            if events.exited.wait(timeout: .now() + 0.2) == .timedOut {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = events.exited.wait(timeout: .now() + 2)
            }
        }
        if events.isCancelled { throw CancellationError() }
        if !completed {
            let text = (try? String(contentsOf: errorPath, encoding: .utf8)) ?? ""
            throw SunstackError("\(executable.lastPathComponent) 超时（\(timeout) 秒）。\n\(text.suffix(2000))")
        }
        guard process.terminationStatus == 0 else {
            let text = (try? String(contentsOf: errorPath, encoding: .utf8)) ?? ""
            throw SunstackError("\(executable.lastPathComponent) 退出码 \(process.terminationStatus)：\n\(text.suffix(4000))")
        }
        return try Data(contentsOf: path)
    }

    private final class ProcessEvents: @unchecked Sendable {
        let wake = DispatchSemaphore(value: 0)
        // Cleanup must wait for a confirmed exit, even when cancellation triggered the wakeup.
        let exited = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            wake.signal()
        }

        func didExit() {
            exited.signal()
            wake.signal()
        }
    }
}

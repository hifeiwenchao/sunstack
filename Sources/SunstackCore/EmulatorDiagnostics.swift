import Darwin
import Foundation

public struct EmulatorProcessSample: Sendable {
    let startedAt: UInt64
    public let timestamp: ContinuousClock.Instant
    let cpuNanoseconds: UInt64
    public let residentBytes: UInt64

    public func cpuPercent(since previous: Self) -> Double? {
        let elapsed = previous.timestamp.duration(to: timestamp).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard startedAt == previous.startedAt, cpuNanoseconds >= previous.cpuNanoseconds, seconds > 0 else { return nil }
        return Double(cpuNanoseconds - previous.cpuNanoseconds) / 1e7 / seconds
    }
}

public struct EmulatorDisplay: Sendable {
    public let physical: String?
    public let effective: String?

    init(output: String) {
        func size(label: String) -> String? {
            guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(label) }) else { return nil }
            let dimensions = line.dropFirst(label.count).trimmingCharacters(in: .whitespaces).split(separator: "x")
            guard dimensions.count == 2, let width = Int(dimensions[0]), let height = Int(dimensions[1]),
                  width > 0, height > 0 else { return nil }
            return "\(width) × \(height)"
        }
        let physicalSize = size(label: "Physical size:")
        physical = physicalSize
        effective = size(label: "Override size:") ?? physicalSize
    }
}

public struct EmulatorDiagnostics: Sendable {
    public let display: EmulatorDisplay
    public let renderer: String?
    let pid: pid_t?
    private let initialProcess: EmulatorProcessSample?

    init(display: EmulatorDisplay, renderer: String?, pid: pid_t?) {
        self.display = display
        self.renderer = renderer
        self.pid = pid
        initialProcess = pid.flatMap(Self.readProcess)
    }

    public func processSample() -> EmulatorProcessSample? {
        guard let pid, let initialProcess, let sample = Self.readProcess(pid),
              sample.startedAt == initialProcess.startedAt else { return nil }
        return sample
    }

    private static func readProcess(_ pid: pid_t) -> EmulatorProcessSample? {
        var information = proc_taskallinfo()
        let size = Int32(MemoryLayout.size(ofValue: information))
        guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &information, size) == size,
              information.pbsd.pbi_uid == getuid() else { return nil }
        let startedAt = information.pbsd.pbi_start_tvsec * 1_000_000 + information.pbsd.pbi_start_tvusec
        return EmulatorProcessSample(startedAt: startedAt, timestamp: .now,
                                     cpuNanoseconds: information.ptinfo.pti_total_user + information.ptinfo.pti_total_system,
                                     residentBytes: information.ptinfo.pti_resident_size)
    }

    static func renderer(in log: String) -> String? {
        var rendererModes: [String] = []
        for (prefix, name) in [("gles_mode_selected:", "OpenGL ES"), ("vulkan_mode_selected:", "Vulkan")] {
            guard let range = log.range(of: prefix),
                  let mode = log[range.upperBound...].split(whereSeparator: \.isWhitespace).first else { continue }
            rendererModes.append("\(name) \(mode)")
        }
        return rendererModes.isEmpty ? nil : rendererModes.joined(separator: " · ")
    }

    static func rendererFromLog(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 32_768) else { return nil }
        return renderer(in: String(decoding: data, as: UTF8.self))
    }
}

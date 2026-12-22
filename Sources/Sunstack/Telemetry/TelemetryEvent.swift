import Foundation
import SunstackCore

/// Only fixed event types, numbers and version labels can enter the local queue.
struct TelemetryEvent: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case startup
        case crash(type: Int?, code: Int64?, signal: Int?)
        case hang
    }

    enum Architecture: String, Codable {
        case arm64, amd64

        init?(_ value: String) {
            switch value {
            case "arm64", "arm64e", "aarch64": self = .arm64
            case "x86_64", "amd64": self = .amd64
            default: return nil
            }
        }
    }

    let id: UUID
    let timestamp: Int64
    let kind: Kind
    let version: String
    let build: String?
    let osVersion: String?
    let arch: Architecture?
    let imageOffsets: [UInt64]

    init?(kind: Kind, date: Date, version: String, build: String? = nil,
          osVersion: String? = nil, arch: Architecture? = nil, imageOffsets: [UInt64] = []) {
        guard Self.isVersion(version) else { return nil }
        self.id = UUID()
        self.kind = kind
        self.timestamp = Int64(date.timeIntervalSince1970)
        self.version = version
        self.build = build.flatMap { Self.isVersion($0) ? $0 : nil }
        self.osVersion = osVersion.flatMap { Self.isVersion($0) ? $0 : nil }
        self.arch = arch
        self.imageOffsets = Array(imageOffsets.prefix(32))
    }

    static func startup(at date: Date, bundle: Bundle = .main) -> Self? {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return Self(kind: .startup, date: date, version: version,
                    osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                    arch: Architecture(HostArchitecture.current.cpu))
    }

    private static func isVersion(_ input: String) -> Bool {
        input.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\z"#, options: .regularExpression) != nil
    }

    var expires: Int64 { timestamp + (kind == .startup ? 86_400 : 7 * 86_400) }

    func valid(at date: Date) -> Bool {
        let now = Int64(date.timeIntervalSince1970)
        return timestamp >= 0 && timestamp <= now + 300 && now <= expires
            && id.isVersion4 && Self.isVersion(version) && build.map(Self.isVersion) != false
            && osVersion.map(Self.isVersion) != false && imageOffsets.count <= 32
    }

    func request(installationID: UUID) throws -> URLRequest {
        var body: [String: Any] = [
            "app_id": TelemetryHTTP.appID,
            "installation_id": installationID.uuidString.lowercased(),
            "event_id": id.uuidString.lowercased(),
            "timestamp": timestamp,
            "version": version,
            "os": "macos"
        ]
        body["os_version"] = osVersion
        body["arch"] = arch?.rawValue
        let endpoint: TelemetryHTTP.Endpoint
        if kind == .startup {
            endpoint = .startup
            body["event"] = "startup"
        } else {
            endpoint = .diagnostic
            body["build"] = build
            var exception: [String: String]
            if case let .crash(type, code, signal) = kind {
                body["level"] = "fatal"
                exception = ["type": type.map { "MachException\($0)" } ?? "ApplicationCrash",
                             "message": "晴叠意外退出"]
                exception["code"] = code.map(String.init)
                exception["signal"] = signal.map(String.init)
            } else {
                body["level"] = "error"
                exception = ["type": "ApplicationHang", "message": "晴叠暂时无响应"]
            }
            if !imageOffsets.isEmpty {
                exception["stack_trace"] = imageOffsets.map { "Sunstack + \($0)" }.joined(separator: "\n")
            }
            body["exception"] = exception
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return try endpoint.request(body: data)
    }
}

extension UUID {
    var isVersion4: Bool { uuid.6 >> 4 == 4 && uuid.8 >> 6 == 2 }
}

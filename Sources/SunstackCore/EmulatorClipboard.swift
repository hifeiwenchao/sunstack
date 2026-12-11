import Foundation

enum EmulatorClipboard {
    static func token(for avd: String, directory: URL, serialPort: Int, grpcPort: Int) throws -> String {
        guard let emulator = RunningEmulator.find(avd: avd, directory: directory, serialPort: serialPort),
              emulator.values["grpc.port"] == String(grpcPort),
              let token = emulator.values["grpc.token"], !token.isEmpty,
              token.range(of: #"\A[A-Za-z0-9._~+/-]+=*\z"#, options: .regularExpression) != nil else {
            throw SunstackError("无法连接此实例的剪贴板。请重启安卓实例后重试。")
        }
        return token
    }

    static func set(_ text: String, port: Int, token: String) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("sunstack-clipboard-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let configuration = folder.appendingPathComponent("curl.conf")
        let request = folder.appendingPathComponent("request")
        let headers = folder.appendingPathComponent("headers")
        let response = folder.appendingPathComponent("response")
        try "header = \"authorization: Bearer \(token)\"\n".write(to: configuration, atomically: true, encoding: .utf8)
        try encode(text).write(to: request)
        let endpoint = "http://127.0.0.1:\(port)/android.emulation.control.EmulatorController/setClipboard"
        _ = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/curl"), [
            "--disable", "--config", configuration.path, "--noproxy", "*", "--http2-prior-knowledge",
            "--silent", "--show-error", "--fail", "--dump-header", headers.path, "--output", response.path,
            "--header", "content-type: application/grpc", "--header", "te: trailers",
            "--data-binary", "@" + request.path, endpoint
        ], timeout: 4)
        let resultHeaders = try String(contentsOf: headers, encoding: .utf8)
        guard resultHeaders.split(whereSeparator: \.isNewline).contains("grpc-status: 0"),
              try Data(contentsOf: response) == Data(repeating: 0, count: 5) else {
            throw SunstackError("安卓剪贴板未接受文本。")
        }
    }

    static func encode(_ text: String) -> Data {
        let utf8 = Data(text.utf8)
        var payload = Data([0x0A]) // ClipData.text, protobuf length-delimited field 1.
        var length = utf8.count
        while length >= 128 {
            payload.append(UInt8(length & 0x7F) | 0x80)
            length >>= 7
        }
        payload.append(UInt8(length))
        payload.append(utf8)
        var framed = Data([0]) // gRPC's uncompressed flag and big-endian message length.
        var size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &size) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }
}

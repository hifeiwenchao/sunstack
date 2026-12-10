import Foundation
import Darwin

enum EmulatorClipboard {
    static func token(for avd: String, directory: URL, serialPort: Int, grpcPort: Int) throws -> String {
        let manager = FileManager.default
        let discovery = manager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true)
        let files = (try? manager.contentsOfDirectory(at: discovery, includingPropertiesForKeys: nil)) ?? []
        let expectedPath = directory.resolvingSymlinksInPath().path
        let tokens = files.compactMap { file -> String? in
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "ini", name.hasPrefix("pid_"),
                  let pid = pid_t(name.dropFirst(4)), pid > 0, kill(pid, 0) == 0,
                  let attributes = try? manager.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let size = (attributes[.size] as? NSNumber)?.intValue, size <= 65_536,
                  let contents = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            var values: [String: String] = [:]
            for line in contents.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                guard values.updateValue(String(parts[1]), forKey: String(parts[0])) == nil else { return nil }
            }
            guard values["avd.id"] == avd, values["port.serial"] == String(serialPort),
                  values["port.adb"] == String(serialPort + 1), values["grpc.port"] == String(grpcPort),
                  let path = values["avd.dir"], URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expectedPath,
                  let token = values["grpc.token"], !token.isEmpty,
                  token.range(of: #"\A[A-Za-z0-9._~+/-]+=*\z"#, options: .regularExpression) != nil else { return nil }
            return token
        }
        guard tokens.count == 1 else {
            throw SunstackError("无法连接此实例的剪贴板。请重启安卓实例后重试。")
        }
        return tokens[0]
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

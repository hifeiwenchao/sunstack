import Darwin
import Foundation

struct RunningEmulator {
    let pid: pid_t
    let values: [String: String]

    func grpcToken(on port: Int) -> String? {
        guard values["grpc.port"] == String(port), let token = values["grpc.token"], !token.isEmpty,
              token.range(of: #"\A[A-Za-z0-9._~+/-]+=*\z"#, options: .regularExpression) != nil else { return nil }
        return token
    }

    static func find(avd: String, directory: URL, serialPort: Int) -> Self? {
        let manager = FileManager.default
        let discovery = manager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true)
        let files = (try? manager.contentsOfDirectory(at: discovery, includingPropertiesForKeys: nil)) ?? []
        let expectedPath = directory.resolvingSymlinksInPath().path
        let candidates = files.compactMap { file -> Self? in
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
                  values["port.adb"] == String(serialPort + 1), let path = values["avd.dir"],
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expectedPath else { return nil }
            return Self(pid: pid, values: values)
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    func belongsToSDK(_ sdk: SDKLayout) -> Bool {
        var executable = [CChar](repeating: 0, count: Int(PATH_MAX) * 4)
        guard proc_pidpath(pid, &executable, UInt32(executable.count)) > 0 else { return false }
        let path = URL(fileURLWithPath: String(cString: executable)).resolvingSymlinksInPath().path
        let launcherDirectory = sdk.emulator.deletingLastPathComponent().resolvingSymlinksInPath().path
        return path == sdk.emulator.resolvingSymlinksInPath().path || path.hasPrefix(launcherDirectory + "/qemu/")
    }
}

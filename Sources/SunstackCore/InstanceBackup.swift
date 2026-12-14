import CryptoKit
import Darwin
import Foundation

public enum InstanceBackup {
    public struct Metadata: Codable, Equatable, Sendable {
        public let name: String
        public let architecture: String
        public let highResolution: Bool
        public let lowRefresh: Bool
        public let compatibleGraphics: Bool
        private let selectedMemory: InstanceMemory?
        public var memory: InstanceMemory { selectedMemory ?? .fourGiB }

        public init(name: String, host: HostArchitecture, highResolution: Bool = false,
                    lowRefresh: Bool = false, compatibleGraphics: Bool = false, memory: InstanceMemory = .fourGiB) {
            self.name = name
            architecture = host.rawValue
            self.highResolution = highResolution
            self.lowRefresh = lowRefresh
            self.compatibleGraphics = compatibleGraphics
            selectedMemory = memory == .fourGiB ? nil : memory
        }
    }

    private struct Entry: Codable {
        let name: String
        let size: UInt64
    }

    private struct Manifest: Codable {
        let metadata: Metadata
        let disks: [Entry]
    }

    private static let magic = Data("SUNSTACK-BACKUP-1\n".utf8)
    // The emulator uses both version markers to decide whether existing disk overlays can be reused.
    private static let versionMarkers: Set<String> = ["qemu-version.txt", "version_num.cache"]
    private static let backupFiles = ["userdata-qemu.img", "userdata-qemu.img.qcow2", "encryptionkey.img",
                                "encryptionkey.img.qcow2", "sdcard.img", "sdcard.img.qcow2",
                                "cache.img", "cache.img.qcow2", "qemu-version.txt", "version_num.cache"]
    private static let invalid = SunstackError("实例备份格式无效或校验失败。")
    private static let files = FileManager.default

    public static func export(from source: URL, metadata: Metadata, to destination: URL) throws {
        guard source.isFileURL, destination.isFileURL else { throw invalid }
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let avdHome = source.deletingLastPathComponent().resolvingSymlinksInPath()
        guard parent.path != avdHome.path, !parent.path.hasPrefix(avdHome.path + "/") else {
            throw SunstackError("请选择安卓实例目录之外的备份位置。")
        }
        var info = stat()
        guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw SunstackError("此实例尚无可备份的安卓数据。")
        }
        let lock = try AndroidRuntime.lockAVD(at: source)
        defer { close(lock) }
        let names = Set(backupFiles.filter { files.fileExists(atPath: source.appendingPathComponent($0).path) })
        let entries = try backupFiles.compactMap { name -> Entry? in
            let path = source.appendingPathComponent(name)
            var info = stat()
            if lstat(path.path, &info) == -1, errno == ENOENT { return nil }
            let input = try inputFile(path)
            defer { try? input.close() }
            let size = try input.seekToEnd()
            try input.seek(toOffset: 0)
            try validateFile(input, named: name, available: names)
            return Entry(name: name, size: size)
        }
        let manifest = Manifest(metadata: metadata, disks: entries)
        try validate(manifest)
        let encoded = try JSONEncoder().encode(manifest)
        let staging = try temporaryDirectory(in: destination.deletingLastPathComponent())
        defer { try? files.removeItem(at: staging) }
        let file = staging.appendingPathComponent("backup")
        let output = try outputFile(file)
        defer { try? output.close() }
        try output.write(contentsOf: magic)
        var size = UInt32(encoded.count).bigEndian
        try withUnsafeBytes(of: &size) { try output.write(contentsOf: $0) }
        try output.write(contentsOf: encoded)
        var digest = SHA256()
        digest.update(data: encoded)
        for entry in entries {
            let input = try inputFile(source.appendingPathComponent(entry.name))
            defer { try? input.close() }
            try transfer(entry.size, from: input, to: output, digest: &digest)
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw invalid }
        }
        try output.write(contentsOf: Data(digest.finalize()))
        try output.synchronize()
        try output.close()
        var destinationInfo = stat()
        if lstat(destination.path, &destinationInfo) == 0, destinationInfo.st_mode & S_IFMT != S_IFREG {
            throw SunstackError("备份目标必须是普通文件。")
        }
        guard rename(file.path, destination.path) == 0 else { throw fileError() }
    }

    public static func restore(from backup: URL, in home: URL, avdName: String, sdk: SDKLayout,
                               host: HostArchitecture = .current) throws -> Metadata {
        guard backup.isFileURL, home.isFileURL, avdName.hasPrefix("sunstack_"),
              avdName.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil,
              !home.path.contains(where: \.isNewline), !sdk.root.path.contains(where: \.isNewline) else { throw invalid }
        let input = try inputFile(backup)
        defer { try? input.close() }
        let length = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard try read(magic.count, from: input) == magic else { throw invalid }
        let manifestSize = Int(try read(4, from: input).integer(0, as: UInt32.self))
        guard (1...65_536).contains(manifestSize) else { throw invalid }
        let encoded = try read(manifestSize, from: input)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: encoded) else { throw invalid }
        try validate(manifest)
        guard manifest.metadata.architecture == host.rawValue else {
            throw SunstackError("此备份需要同架构 Mac 上的 Android 15 运行环境。")
        }
        let expectedLength = UInt64(magic.count + 4 + manifestSize + 32) + manifest.disks.reduce(0) { $0 + $1.size }
        guard expectedLength == length else { throw invalid }

        try files.createDirectory(at: home, withIntermediateDirectories: true)
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw invalid }
        let staging = try temporaryDirectory(in: home)
        defer { try? files.removeItem(at: staging) }
        let stagedAVD = staging.appendingPathComponent("device", isDirectory: true)
        try files.createDirectory(at: stagedAVD, withIntermediateDirectories: false)
        var digest = SHA256()
        digest.update(data: encoded)
        let available = Set(manifest.disks.map(\.name))
        for entry in manifest.disks {
            let image = stagedAVD.appendingPathComponent(entry.name)
            let output = try outputFile(image)
            defer { try? output.close() }
            try transfer(entry.size, from: input, to: output, digest: &digest)
            try output.close()
            let imageInput = try inputFile(image)
            defer { try? imageInput.close() }
            try validateFile(imageInput, named: entry.name, available: available)
        }
        guard try read(32, from: input) == Data(digest.finalize()),
              try input.read(upToCount: 1)?.isEmpty != false else { throw invalid }
        let destination = home.appendingPathComponent(avdName + ".avd")
        let ini = home.appendingPathComponent(avdName + ".ini")
        let localConfig = try AVDConfiguration.render(image: sdk.image(for: host).path + "/", architecture: host,
                                                       avdName: avdName, displayName: manifest.metadata.name,
                                                       compactDisplay: !manifest.metadata.highResolution,
                                                       memory: manifest.metadata.memory)
        try localConfig.write(to: stagedAVD.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        let stagedINI = staging.appendingPathComponent("instance.ini")
        try "avd.ini.encoding=UTF-8\npath=\(destination.path)\ntarget=android-35\n"
            .write(to: stagedINI, atomically: true, encoding: .utf8)
        try Task.checkCancellation()
        try moveExclusively(stagedAVD, to: destination)
        do { try moveExclusively(stagedINI, to: ini) }
        catch {
            try? files.removeItem(at: destination)
            throw error
        }
        return manifest.metadata
    }

    private static func validate(_ manifest: Manifest) throws {
        let names = Set(manifest.disks.map(\.name))
        let name = manifest.metadata.name
        guard names.contains("userdata-qemu.img"), names.count == manifest.disks.count,
              names.isSubset(of: Set(backupFiles)), manifest.disks.allSatisfy({ (1...(64 << 30)).contains($0.size) }),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 4096,
              !name.contains(where: \.isNewline), !name.contains("\0") else { throw invalid }
        if names.contains("userdata-qemu.img.qcow2"), !versionMarkers.isSubset(of: names) {
            throw SunstackError("安卓磁盘缺少版本记录，模拟器可能在启动时重新创建磁盘。")
        }
    }

    private static func validateFile(_ input: FileHandle, named name: String, available: Set<String>) throws {
        let header = try input.read(upToCount: 104) ?? Data()
        if versionMarkers.contains(name) {
            guard let version = String(data: header, encoding: .utf8), version.utf8.count < 32,
                  UInt64(version.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else { throw invalid }
            return
        }
        let isQCOW = header.starts(with: [0x51, 0x46, 0x49, 0xfb])
        guard isQCOW else {
            if name.hasSuffix(".qcow2") { throw invalid }
            return
        }
        guard header.count >= 72 else { throw invalid }
        let version = header.integer(4, as: UInt32.self)
        guard version == 2 || (version == 3 && header.count >= 104 && header.integer(72, as: UInt64.self) == 0) else {
            throw invalid
        }
        let backingOffset = header.integer(8, as: UInt64.self)
        let backingLength = Int(header.integer(16, as: UInt32.self))
        if backingOffset == 0, backingLength == 0 { return }
        // Emulator overlays refer only to their backing disk in the same instance directory.
        let companion = String(name.dropLast(".qcow2".count))
        guard name.hasSuffix(".qcow2"), available.contains(companion),
              (72...65_536).contains(backingOffset), backingLength == companion.utf8.count else { throw invalid }
        try input.seek(toOffset: backingOffset)
        guard try read(backingLength, from: input) == Data(companion.utf8) else { throw invalid }
    }

    private static func inputFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw fileError() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw invalid
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func outputFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw fileError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func temporaryDirectory(in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(".sunstack-backup-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    private static func read(_ count: Int, from file: FileHandle) throws -> Data {
        guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
        return data
    }

    private static func transfer(_ count: UInt64, from input: FileHandle, to output: FileHandle,
                                 digest: inout SHA256) throws {
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try read(Int(min(remaining, 1 << 20)), from: input)
            digest.update(data: data)
            try output.write(contentsOf: data)
            remaining -= UInt64(data.count)
        }
    }

    private static func moveExclusively(_ from: URL, to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else { throw fileError() }
    }

    private static func fileError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private extension Data {
    func integer<T: FixedWidthInteger>(_ offset: Int, as _: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

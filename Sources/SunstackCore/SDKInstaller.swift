import Foundation
import CryptoKit
import Darwin

public enum SDKInstaller {
    public static func install(
        _ plan: SDKInstallPlan, to root: URL,
        progress: @escaping @Sendable (String, Double?) -> Void
    ) async throws {
        try await install(plan, to: root, progress: progress, downloading: download)
    }

    static func install(
        _ plan: SDKInstallPlan, to root: URL,
        progress: @escaping @Sendable (String, Double?) -> Void,
        downloading: (SDKPackage, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void
    ) async throws {
        let files = FileManager.default
        let root = root.standardizedFileURL
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let lockPath = root.appendingPathComponent(".sunstack-install.lock").path
        let lock = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw SunstackError("无法锁定 SDK 安装目录：\(root.path)。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw SunstackError("另一个晴叠进程正在安装 SDK，请等待安装完成后重试。")
        }
        try Task.checkCancellation()
        if (try? SDKLayout(root: root).validate(for: plan.host)) != nil {
            progress("Android SDK 已就绪", 1)
            return
        }

        let staging = root.appendingPathComponent(".sunstack-install-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }

        var completed: Int64 = 0
        for package in plan.packages {
            try Task.checkCancellation()
            let components = try relativeComponents(package.path)
            let destination = components.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            try ensureDestination(root: root, components: components)
            if packageReady(package, at: destination) {
                completed += package.size
                continue
            }
            let work = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: work, withIntermediateDirectories: false)
            let archive = work.appendingPathComponent("download.zip")
            let extracted = work.appendingPathComponent("extracted", isDirectory: true)
            let previousBytes = completed
            let totalBytes = plan.totalSize
            try await downloading(package, archive) { downloaded in
                let fraction = min(1, Double(previousBytes + min(downloaded, package.size)) / Double(max(1, totalBytes)))
                progress("正在下载 \(package.name)", fraction)
            }
            progress("正在校验 \(package.name)", Double(completed + package.size) / Double(max(1, plan.totalSize)))
            try verify(archive, package: package)
            try Task.checkCancellation()
            progress("正在解压 \(package.name)", nil)
            try files.createDirectory(at: extracted, withIntermediateDirectories: false)
            let entries = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-Z", "-1", archive.path], timeout: 120)
            for entry in entries.text.split(separator: "\n") {
                let path = entry.hasSuffix("/") ? String(entry.dropLast()) : String(entry)
                guard !entry.hasPrefix("/"), !entry.contains("\\") else {
                    throw SunstackError("SDK 压缩包包含无效路径。")
                }
                _ = try relativeComponents(path)
            }
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, extracted.path], timeout: 1800)
            let source = try extractedPackage(package, in: extracted)
            guard packageReady(package, at: source) else {
                throw SunstackError("\(package.name) 解压后缺少必要文件。")
            }
            try Task.checkCancellation()
            let parent = destination.deletingLastPathComponent()
            try ensureDestination(root: root, components: Array(components.dropLast()))
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            if files.fileExists(atPath: destination.path) {
                guard renamex_np(source.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                try files.moveItem(at: source, to: destination)
            }
            try files.removeItem(at: work)
            completed += package.size
            progress("已安装 \(package.name)", Double(completed) / Double(max(1, plan.totalSize)))
        }

        try SDKLayout(root: root).validate(for: plan.host)
        progress("Android SDK 安装完成", 1)
    }

    private static func relativeComponents(_ path: String) throws -> [String] {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0")
        }) else { throw SunstackError("SDK 压缩包或安装目录包含无效路径。") }
        return components
    }

    private static func ensureDestination(root: URL, components: [String]) throws {
        var path = root
        for component in components {
            path.appendPathComponent(component)
            if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw SunstackError("SDK 安装目录不能通过符号链接指向其它目录。")
            }
        }
    }

    private static func extractedPackage(_ package: SDKPackage, in root: URL) throws -> URL {
        if !package.rootDirectory.isEmpty {
            _ = try relativeComponents(package.rootDirectory)
            let source = root.appendingPathComponent(package.rootDirectory)
            guard packageReady(package, at: source) else {
                throw SunstackError("\(package.name) 压缩包缺少安装目录。")
            }
            return source
        }
        if packageReady(package, at: root) { return root }
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        let candidates = children.filter { packageReady(package, at: $0) }
        guard candidates.count == 1, let source = candidates.first else {
            throw SunstackError("无法确定 \(package.name) 压缩包中的安装目录。")
        }
        return source
    }

    private static func packageReady(_ package: SDKPackage, at root: URL) -> Bool {
        let files = FileManager.default
        if (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return false
        }
        switch package.path {
        case "platform-tools":
            return files.isExecutableFile(atPath: root.appendingPathComponent("adb").path)
        case "emulator":
            return files.isExecutableFile(atPath: root.appendingPathComponent("emulator").path)
        default:
            if package.path.hasPrefix("build-tools/") {
                return files.isExecutableFile(atPath: root.appendingPathComponent("aapt").path)
            }
            if package.path.hasPrefix("system-images/") {
                return files.fileExists(atPath: root.appendingPathComponent("system.img").path)
            }
            return false
        }
    }

    private static func download(
        _ package: SDKPackage, to destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        guard SDKRepository.isOfficialURL(package.url), package.size > 0 else {
            throw SunstackError("SDK 下载来源无效。")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 7200
        var lastError: Error?
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let cancellation = DownloadCancellation()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        let delegate = SDKDownload(destination: destination, progress: progress, continuation: continuation)
                        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                        cancellation.start(session.downloadTask(with: package.url))
                    }
                } onCancel: {
                    cancellation.cancel()
                }
                try Task.checkCancellation()
                return
            } catch {
                try Task.checkCancellation()
                lastError = error
                if attempt < 3 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            }
        }
        throw lastError ?? SunstackError("SDK 下载失败。")
    }

    private static func verify(_ archive: URL, package: SDKPackage) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: archive.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == package.size else {
            throw SunstackError("\(package.name) 下载文件大小不匹配。")
        }
        let expected = package.checksum.lowercased()
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }

        let digest: String
        if expected.count == 40 {
            var hash = Insecure.SHA1()
            while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        } else if expected.count == 64 {
            var hash = SHA256()
            while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        } else {
            throw SunstackError("SDK 下载校验算法无效。")
        }
        guard expected == digest else { throw SunstackError("\(package.name) 下载校验失败。") }
    }
}

private final class SDKDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private let continuation: CheckedContinuation<Void, Error>
    // URLSession calls these delegates on its serial delegate queue.
    private var result: Result<Void, Error>?

    init(destination: URL, progress: @escaping @Sendable (Int64) -> Void,
         continuation: CheckedContinuation<Void, Error>) {
        self.destination = destination
        self.progress = progress
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        result = Result {
            guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
                  let url = http.url, SDKRepository.isOfficialURL(url) else {
                throw SunstackError("SDK 下载服务器返回错误。")
            }
            try FileManager.default.moveItem(at: location, to: destination)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(with: result ?? .failure(SunstackError("SDK 下载未生成文件。")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(SDKRepository.isOfficialURL) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }
}

private final class DownloadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false

    func start(_ task: URLSessionDownloadTask) {
        lock.withLock {
            self.task = task
            if cancelled {
                task.cancel()
            } else {
                task.resume()
            }
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            task?.cancel()
        }
    }
}

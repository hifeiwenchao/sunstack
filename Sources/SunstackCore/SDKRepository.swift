import Foundation

public struct SDKLicense: Sendable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct SDKPackage: Sendable {
    public let name: String
    public let path: String
    public let url: URL
    public let size: Int64
    public let checksum: String
    /// An empty root indicates a build-tools archive whose root contains aapt.
    public let rootDirectory: String

    public init(name: String, path: String, url: URL, size: Int64, checksum: String, rootDirectory: String) {
        self.name = name
        self.path = path
        self.url = url
        self.size = size
        self.checksum = checksum
        self.rootDirectory = rootDirectory
    }
}

public struct SDKInstallPlan: Sendable {
    public let host: HostArchitecture
    public let packages: [SDKPackage]
    public let licenses: [SDKLicense]
    public var totalSize: Int64 { packages.reduce(0) { $0 + $1.size } }

    public init(host: HostArchitecture = .current, packages: [SDKPackage], licenses: [SDKLicense]) {
        self.host = host
        self.packages = packages
        self.licenses = licenses
    }
}

public enum SDKRepository {
    private static let toolsURL = URL(string: "https://dl.google.com/android/repository/repository2-3.xml")!
    private static let imagesURL = URL(string: "https://dl.google.com/android/repository/sys-img/google_apis/sys-img2-3.xml")!

    public static func isOfficialURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "dl.google.com" &&
            url.user == nil && url.password == nil && url.port == nil &&
            url.path.hasPrefix("/android/repository/")
    }

    public static func resolve(host: HostArchitecture = .current) async throws -> SDKInstallPlan {
        let session = URLSession(configuration: .ephemeral, delegate: RepositoryRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        async let tools = fetch(toolsURL, session: session)
        async let images = fetch(imagesURL, session: session)
        return try await resolve(toolsXML: tools, imagesXML: images, host: host)
    }

    private static func fetch(_ url: URL, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let resultURL = http.url, isOfficialURL(resultURL) else {
            throw SunstackError("无法读取 Google SDK 官方仓库。")
        }
        return data
    }

    public static func resolve(toolsXML: Data, imagesXML: Data, host: HostArchitecture) throws -> SDKInstallPlan {
        let tools = try XMLDocument(data: toolsXML, options: [.nodeLoadExternalEntitiesNever])
        let images = try XMLDocument(data: imagesXML, options: [.nodeLoadExternalEntitiesNever])
        var packages: [SDKPackage] = []
        var licenses: [SDKLicense] = []

        func add(document: XMLDocument, base: URL, path: String, prefix: Bool = false,
                 rootDirectory: String, architecture: String? = nil, macOS: Bool = false) throws {
            let candidates = try document.nodes(forXPath: "/*/remotePackage").compactMap { $0 as? XMLElement }.filter { element in
                let packagePath = element.attribute(forName: "path")?.stringValue ?? ""
                let matches = prefix ? packagePath.hasPrefix(path) : packagePath == path
                return matches && child(element, "channelRef")?.attribute(forName: "ref")?.stringValue == "channel-0" &&
                    child(element, "revision").flatMap { child($0, "preview") } == nil
            }.sorted { revision($1).lexicographicallyPrecedes(revision($0)) }

            for element in candidates {
                let archives = child(element, "archives")?.elements(forName: "archive") ?? []
                guard let archive = archives.first(where: {
                    let os = child($0, "host-os")?.stringValue
                    let arch = child($0, "host-arch")?.stringValue
                    return (macOS ? os == "macosx" : os == nil) && (architecture == nil || arch == architecture)
                }), let complete = child(archive, "complete"),
                    let filename = child(complete, "url")?.stringValue,
                    let url = URL(string: filename, relativeTo: base)?.absoluteURL,
                    isOfficialURL(url), url.pathExtension == "zip",
                    let sizeText = child(complete, "size")?.stringValue, let size = Int64(sizeText), size > 0,
                    let checksumElement = child(complete, "checksum"), let checksum = checksumElement.stringValue,
                    checksumElement.attribute(forName: "type")?.stringValue ?? "sha1" == "sha1",
                    checksum.range(of: "^[a-fA-F0-9]{40}$", options: .regularExpression) != nil,
                    let packagePath = element.attribute(forName: "path")?.stringValue,
                    let name = child(element, "display-name")?.stringValue,
                    let licenseID = child(element, "uses-license")?.attribute(forName: "ref")?.stringValue
                else { continue }

                let licenseElements = try document.nodes(forXPath: "/*/license").compactMap { $0 as? XMLElement }
                guard let license = licenseElements.first(where: { $0.attribute(forName: "id")?.stringValue == licenseID }),
                      let licenseText = license.stringValue, !licenseText.isEmpty else {
                    throw SunstackError("SDK 仓库缺少许可协议：\(licenseID)。")
                }
                if !licenses.contains(where: { $0.id == licenseID && $0.text == licenseText }) {
                    licenses.append(SDKLicense(id: licenseID, text: licenseText))
                }

                packages.append(SDKPackage(name: name, path: packagePath.replacingOccurrences(of: ";", with: "/"),
                                           url: url, size: size, checksum: checksum.lowercased(), rootDirectory: rootDirectory))
                return
            }
            throw SunstackError("Google SDK 官方仓库缺少适用于此 Mac 的组件：\(path)。")
        }

        try add(document: tools, base: toolsURL, path: "platform-tools", rootDirectory: "platform-tools", macOS: true)
        try add(document: tools, base: toolsURL, path: "emulator", rootDirectory: "emulator",
                architecture: host == .appleSilicon ? "aarch64" : "x64", macOS: true)
        try add(document: tools, base: toolsURL, path: "build-tools;", prefix: true, rootDirectory: "", macOS: true)
        try add(document: images, base: imagesURL, path: "system-images;android-35;google_apis;\(host.abi)",
                rootDirectory: host.abi)
        return SDKInstallPlan(host: host, packages: packages, licenses: licenses)
    }

    private static func child(_ element: XMLElement, _ name: String) -> XMLElement? {
        element.elements(forName: name).first
    }

    private static func revision(_ element: XMLElement) -> [Int] {
        let revision = child(element, "revision")
        return ["major", "minor", "micro"].map { name in
            revision.flatMap { child($0, name)?.stringValue }.flatMap(Int.init) ?? 0
        }
    }
}

private final class RepositoryRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(SDKRepository.isOfficialURL) == true ? request : nil)
    }
}

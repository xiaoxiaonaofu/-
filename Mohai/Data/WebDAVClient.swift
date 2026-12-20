import Foundation

/// WebDAV 备份：配置、手动/每日自动备份、历史版本列表、合并/覆盖恢复。
/// 密码存 Keychain，不进 UserDefaults 明文。
struct WebDAVConfig: Codable, Sendable {
    var address: String = ""       // 如 https://dav.example.com/dav/mohai/
    var username: String = ""
    var autoDaily: Bool = false

    static func load() -> WebDAVConfig {
        guard let data = UserDefaults.standard.data(forKey: "webdav.config"),
              let config = try? JSONDecoder().decode(WebDAVConfig.self, from: data)
        else { return WebDAVConfig() }
        return config
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "webdav.config")
        }
    }

    var password: String {
        get { Keychain.read(account: "webdav") ?? "" }
        nonmutating set { Keychain.write(account: "webdav", value: newValue) }
    }
}

enum Keychain {
    static func write(account: String, value: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: "com.mohai.reader",
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: "com.mohai.reader",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

struct WebDAVFile: Identifiable {
    var id: String { name }
    var name: String
    var size: Int
    var modified: Date?
}

enum WebDAVError: Error, LocalizedError {
    case badAddress, insecureAddress, http(Int, String)
    var errorDescription: String? {
        switch self {
        case .badAddress: return "WebDAV 地址不对，检查一下"
        case .insecureAddress:
            return "WebDAV 地址必须用 https，明文 http 会泄露账号密码；"
                + "只有本机/局域网地址才允许 http（仍有被同网段窃听的风险）"
        case .http(let code, let what): return "WebDAV \(what) 失败：HTTP \(code)"
        }
    }
}

struct WebDAVClient: Sendable {
    var config: WebDAVConfig

    func makeRequestForTest() throws -> URLRequest {
        try request(method: "GET")
    }

    private func request(method: String, path: String = "",
                         body: Data? = nil) throws -> URLRequest {
        var base = config.address.trimmingCharacters(in: .whitespaces)
        if !base.hasSuffix("/") { base += "/" }
        guard let url = URL(string: base + path) else {
            throw WebDAVError.badAddress
        }
        if url.scheme?.lowercased() != "https" {
            let host = url.host?.lowercased() ?? ""
            let isLocal = host == "localhost" || host.hasSuffix(".local")
                || host.hasPrefix("192.168.") || host.hasPrefix("10.")
                || host.hasPrefix("172.16.") || host.hasPrefix("172.17.")
                || host.hasPrefix("172.18.") || host.hasPrefix("172.19.")
                || host.hasPrefix("172.2") || host.hasPrefix("172.30.")
                || host.hasPrefix("172.31.") || host == "127.0.0.1"
            guard isLocal else { throw WebDAVError.insecureAddress }
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        let credentials = "\(config.username):\(config.password)"
        if let data = credentials.data(using: .utf8) {
            request.setValue("Basic " + data.base64EncodedString(),
                             forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send(_ request: URLRequest, what: String) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) || code == 207 else {
            throw WebDAVError.http(code, what)
        }
        return data
    }

    /// 上传一份备份，文件名带时间戳。目录不存在时先 MKCOL。
    func uploadBackup(_ data: Data) async throws -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "mohai-backup-\(formatter.string(from: .now)).zip"
        do {
            _ = try await send(request(method: "PUT", path: name, body: data),
                               what: "上传")
        } catch WebDAVError.http(let code, _) where code == 404 || code == 409 {
            _ = try? await send(request(method: "MKCOL"), what: "建目录")
            _ = try await send(request(method: "PUT", path: name, body: data),
                               what: "上传")
        }
        UserDefaults.standard.set(Date.now, forKey: "webdav.lastBackupAt")
        return name
    }

    /// 历史版本：PROPFIND 列目录，按时间倒序，带大小。
    func listBackups() async throws -> [WebDAVFile] {
        var req = try request(method: "PROPFIND")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
            <?xml version="1.0"?>
            <d:propfind xmlns:d="DAV:"><d:prop>
            <d:displayname/><d:getcontentlength/><d:getlastmodified/>
            </d:prop></d:propfind>
            """.utf8)
        let data = try await send(req, what: "列目录")
        let parser = PropfindParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.files
            .filter { $0.name.hasSuffix(".zip") }
            .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    func download(_ file: WebDAVFile) async throws -> Data {
        let encoded = file.name.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? file.name
        return try await send(request(method: "GET", path: encoded), what: "下载")
    }

    var lastBackupAt: Date? {
        UserDefaults.standard.object(forKey: "webdav.lastBackupAt") as? Date
    }
}

private final class PropfindParser: NSObject, XMLParserDelegate {
    var files: [WebDAVFile] = []
    private var currentName = ""
    private var currentSize = 0
    private var currentModified: Date?
    private var text = ""
    private var inResponse = false

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        text = ""
        if elementName.hasSuffix("response") {
            inResponse = true
            currentName = ""; currentSize = 0; currentModified = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if elementName.hasSuffix("displayname"), !value.isEmpty {
            currentName = value
        } else if elementName.hasSuffix("href"), currentName.isEmpty {
            currentName = (value.removingPercentEncoding ?? value)
                .split(separator: "/").last.map(String.init) ?? value
        } else if elementName.hasSuffix("getcontentlength") {
            currentSize = Int(value) ?? 0
        } else if elementName.hasSuffix("getlastmodified") {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            currentModified = formatter.date(from: value)
        } else if elementName.hasSuffix("response"), inResponse {
            if !currentName.isEmpty {
                files.append(WebDAVFile(name: currentName, size: currentSize,
                                        modified: currentModified))
            }
            inResponse = false
        }
        text = ""
    }
}

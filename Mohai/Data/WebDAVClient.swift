import Foundation
import CryptoKit
import Security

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
        get {
            if let v = Keychain.read(account: "webdav"), !v.isEmpty { return v }
            return UserDefaults.standard.string(forKey: "webdav.password.fallback") ?? ""
        }
        nonmutating set {
            Keychain.write(account: "webdav", value: newValue)
            // v3.2 未签名侧载钥匙串可能写不进（密码框回空/401）：
            // 写后读回验证，失败才落本地兜底，保证能连。
            if Keychain.read(account: "webdav") != newValue {
                UserDefaults.standard.set(newValue, forKey: "webdav.password.fallback")
            } else {
                UserDefaults.standard.removeObject(forKey: "webdav.password.fallback")
            }
        }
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
    /// v2.9 自签/无效证书：等用户确认信任该 host 的证书指纹。
    /// changed=true 表示以前信任过但证书换了（更要警惕）。
    case untrustedCertificate(host: String, fingerprint: String, changed: Bool)
    var errorDescription: String? {
        switch self {
        case .badAddress: return "WebDAV 地址不对，检查一下"
        case .insecureAddress:
            return "WebDAV 地址必须用 https，明文 http 会泄露账号密码；"
                + "只有本机/局域网地址才允许 http（仍有被同网段窃听的风险）"
        case .http(let code, let what):
            return code == 401
                ? "WebDAV \(what) 失败：账号或密码不对（HTTP 401），重新输入密码再试"
                : "WebDAV \(what) 失败：HTTP \(code)"
        case .untrustedCertificate(let host, _, let changed):
            return changed
                ? "\(host) 的证书和上次信任的不一样，已拒绝连接"
                : "\(host) 的证书无效（自签证书常见），尚未信任"
        }
    }
}

/// v2.9 证书指纹钉扎：用户确认后把该 host 叶子证书 SHA-256 指纹
/// 存 Keychain；之后只有指纹一致才放行，证书被换立刻拒绝并再问。
enum WebDAVTrust {
    static func fingerprint(for host: String) -> String? {
        Keychain.read(account: "webdav.trust.\(host.lowercased())")
    }
    static func trust(host: String, fingerprint: String) {
        Keychain.write(account: "webdav.trust.\(host.lowercased())",
                       value: fingerprint)
    }
    static func revoke(host: String) {
        Keychain.write(account: "webdav.trust.\(host.lowercased())", value: "")
    }
    /// 显示用短指纹：AB:CD:… 前 8 字节。
    static func short(_ fingerprint: String) -> String {
        stride(from: 0, to: min(16, fingerprint.count), by: 2).map {
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: $0)
            let end = fingerprint.index(start, offsetBy: 2)
            return String(fingerprint[start..<end]).uppercased()
        }.joined(separator: ":") + "…"
    }
}

private final class WebDAVSessionDelegate: NSObject,
    URLSessionDelegate, @unchecked Sendable {
    var username = ""
    var password = ""
    private let lock = NSLock()
    private var _pending: (host: String, fingerprint: String, changed: Bool)?
    var pending: (host: String, fingerprint: String, changed: Bool)? {
        lock.lock(); defer { lock.unlock() }; return _pending
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (
                        URLSession.AuthChallengeDisposition,
                        URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        // v3.2 fnOS WebDAV 走 Digest 挑战：只发 Basic 头会被 401，
        // 必须在挑战里交账号密码让系统算 Digest。
        if space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest
            || space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic {
            if challenge.previousFailureCount == 0, !username.isEmpty {
                completionHandler(.useCredential,
                    URLCredential(user: username, password: password,
                                  persistence: .none))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        guard space.authenticationMethod
                == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust),
              CFArrayGetCount(chain) > 0 else {
            completionHandler(.performDefaultHandling, nil); return
        }
        let leaf = unsafeBitCast(CFArrayGetValueAtIndex(chain, 0),
                                 to: SecCertificate.self)
        let der = SecCertificateCopyData(leaf) as Data
        var hasher = CryptoKit.SHA256()
        hasher.update(data: der)
        let fingerprint = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
        let host = space.host.lowercased()
        if let pinned = WebDAVTrust.fingerprint(for: host) {
            if pinned == fingerprint {
                // v3.2 指纹已对上仍 TLS 失败：自签叶子作锚点+基本X509策略
                // （绕主机名不匹配），仅指纹一致时走，不全局关校验。
                SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
                SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
                var err: CFError?
                _ = SecTrustEvaluateWithError(trust, &err)
                completionHandler(.useCredential,
                                  URLCredential(trust: trust))
            } else {
                lock.lock()
                _pending = (host, fingerprint, true); lock.unlock()
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        // 没钉扎过：系统验证通过就正常走；不通过（自签等）拒绝并上报，
        // 等用户在界面上确认信任后再重试，绝不静默放行。
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            completionHandler(.performDefaultHandling, nil)
        } else {
            lock.lock()
            _pending = (host, fingerprint, false); lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil)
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
        let encodedBase = base.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.urlFragmentAllowed
                .union(CharacterSet(charactersIn: ":/?#[]@!$&'()*+,;=%"))) ?? base
        guard let url = URL(string: encodedBase + path) else {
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
        // v2.9 带证书钉扎 delegate 的 session，不再用 shared
        let delegate = WebDAVSessionDelegate()
        delegate.username = config.username
        delegate.password = config.password
        let session = URLSession(configuration: .ephemeral,
                                 delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if let pending = delegate.pending {
                throw WebDAVError.untrustedCertificate(
                    host: pending.host, fingerprint: pending.fingerprint,
                    changed: pending.changed)
            }
            throw error
        }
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

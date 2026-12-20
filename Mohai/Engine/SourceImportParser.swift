import Foundation

/// 二维码/链接书源导入解析：JSON 直解、legado:// 取 src、http 下载。
enum SourceImportParser {
    enum ImportError: LocalizedError {
        case downloadFailed, invalidJSON, unrecognized, tooLarge
        var errorDescription: String? {
            switch self {
            case .downloadFailed: return "链接下载失败"
            case .invalidJSON: return "不是有效的书源 JSON"
            case .unrecognized: return "二维码内容无法识别"
            case .tooLarge: return "文件超过 30MB，已中止下载"
            }
        }
    }

    static func parse(_ raw: String) async throws -> [LegadoSource] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{") || text.hasPrefix("[") {
            return try decode(text)
        }
        if let url = URL(string: text),
           let scheme = url.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems ?? []
            guard let src = items.first(where: {
                $0.name == "src" || $0.name == "url"
            })?.value, !src.isEmpty else { throw ImportError.unrecognized }
            return try await download(src)
        }
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            return try await download(text)
        }
        throw ImportError.unrecognized
    }

    /// 流式下载：请求超时 30s、资源超时 180s，超过 30MB 中止。
    /// 旧版 2MB 上限会把 21MB 的 3907 条大包直接判失败。
    static func downloadData(_ link: String,
                             onProgress: (@Sendable (Int64, Int64) -> Void)? = nil)
        async throws -> Data {
        guard let url = URL(string: link) else {
            throw ImportError.downloadFailed
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw ImportError.downloadFailed
        }
        let expected = response.expectedContentLength
        var data = Data()
        if expected > 0 { data.reserveCapacity(Int(min(expected, 30 * 1024 * 1024))) }
        for try await byte in bytes {
            data.append(byte)
            if data.count > 30 * 1024 * 1024 {
                throw ImportError.tooLarge
            }
            if data.count % 262144 == 0 {
                onProgress?(Int64(data.count), expected)
            }
        }
        onProgress?(Int64(data.count), expected)
        return data
    }

    private static func download(_ link: String) async throws -> [LegadoSource] {
        let data = try await downloadData(link)
        let text = String(data: data, encoding: .utf8)
            ?? LegadoEngine.decode(data)
        return try decode(text)
    }

    /// 容错：rule 字典 / 已知字符串字段里的非字符串值（数字、布尔、
    /// 对象、数组）转成 JSON 字符串，不再整条丢弃。
    static func sanitize(_ item: Any) -> Any {
        guard var dict = item as? [String: Any] else { return item }
        let stringFields = ["bookSourceUrl", "bookSourceName", "bookSourceGroup",
                            "searchUrl", "exploreUrl", "header", "loginUrl", "jsLib"]
        for key in stringFields {
            if let v = dict[key], !(v is String), !(v is NSNull) {
                dict[key] = jsonString(v)
            }
        }
        for key in ["ruleSearch", "ruleBookInfo", "ruleToc",
                    "ruleContent", "ruleExplore"] {
            if var rule = dict[key] as? [String: Any] {
                for (k, v) in rule where !(v is String) && !(v is NSNull) {
                    rule[k] = jsonString(v)
                }
                dict[key] = rule
            } else if let v = dict[key], !(v is NSNull) {
                dict[key] = [String: String]()
                _ = v
            }
        }
        return dict
    }

    private static func jsonString(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        if let data = try? JSONSerialization.data(withJSONObject: value),
           let s = String(data: data, encoding: .utf8) { return s }
        return String(describing: value)
    }

    struct ParsedItem: Sendable {
        let source: LegadoSource
        let raw: String
        /// B40：兼容性检查在 parseData（后台）内算好，
        /// 写入阶段主线程只落库，不再逐条扫规则。
        let compatibility: String
        let compatibilityReport: String
    }
    struct ParseOutcome: Sendable {
        var items: [ParsedItem] = []
        var skipped = 0
        var duplicates = 0
    }

    /// 批量解析（调用方放 Task.detached 跑，不占主线程）。
    static func parseData(_ data: Data) throws -> ParseOutcome {
        let text = String(data: data, encoding: .utf8)
            ?? LegadoEngine.decode(data)
        guard let jsonData = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: jsonData)
        else { throw ImportError.invalidJSON }
        var rawItems: [Any] = []
        if let array = obj as? [Any] {
            rawItems = array
        } else if let dict = obj as? [String: Any] {
            rawItems = (dict["bookSources"] as? [Any]) ?? [dict]
        }
        var outcome = ParseOutcome()
        var seen = Set<String>()
        for item in rawItems {
            let sanitized = sanitize(item)
            guard let itemData = try? JSONSerialization.data(
                    withJSONObject: sanitized),
                  let source = try? JSONDecoder().decode(
                    LegadoSource.self, from: itemData),
                  !source.bookSourceUrl.isEmpty else {
                outcome.skipped += 1
                continue
            }
            guard seen.insert(source.bookSourceUrl).inserted else {
                outcome.duplicates += 1
                continue
            }
            let issues = CompatibilityChecker.check(source)
            outcome.items.append(ParsedItem(
                source: source,
                raw: String(data: itemData, encoding: .utf8) ?? "{}",
                compatibility: issues.isEmpty ? "full" : "partial",
                compatibilityReport: issues
                    .map { "\($0.field)：\($0.reason)" }
                    .joined(separator: "\n")))
        }
        if outcome.items.isEmpty { throw ImportError.invalidJSON }
        return outcome
    }

    static func decode(_ text: String) throws -> [LegadoSource] {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            throw ImportError.invalidJSON
        }
        var items: [Any] = []
        if let array = obj as? [Any] {
            items = array
        } else if let dict = obj as? [String: Any] {
            if let wrapped = dict["bookSources"] as? [Any] {
                items = wrapped
            } else {
                items = [dict]
            }
        }
        var seen = Set<String>()
        var result: [LegadoSource] = []
        for item in items {
            let sanitized = sanitize(item)
            guard let itemData = try? JSONSerialization.data(
                    withJSONObject: sanitized),
                  let source = try? JSONDecoder().decode(
                    LegadoSource.self, from: itemData) else {
                print("[SourceImport] skip undecodable item")
                continue
            }
            guard (source.bookSourceType ?? 0) == 0,
                  !source.bookSourceUrl.isEmpty,
                  seen.insert(source.bookSourceUrl).inserted else { continue }
            result.append(source)
        }
        if result.isEmpty { throw ImportError.invalidJSON }
        return result
    }
}

extension LegadoSource {
    enum CompatibilityLevel: String {
        case standard = "标准", js = "需JS", xpath = "需XPath"
    }
    var compatibilityLevel: CompatibilityLevel {
        let all = [searchUrl, exploreUrl, header, jsLib,
                   ruleSearch?.values.joined(),
                   ruleBookInfo?.values.joined(),
                   ruleToc?.values.joined(),
                   ruleContent?.values.joined()]
            .compactMap { $0 }.joined(separator: " ")
        if all.contains("@js:") || all.contains("<js>") { return .js }
        if all.contains("@xpath:") { return .xpath }
        return .standard
    }
}

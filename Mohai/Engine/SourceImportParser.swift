import Foundation

/// 二维码/链接书源导入解析：JSON 直解、legado:// 取 src、http 下载。
enum SourceImportParser {
    enum ImportError: LocalizedError {
        case downloadFailed, invalidJSON, unrecognized
        var errorDescription: String? {
            switch self {
            case .downloadFailed: return "链接下载失败"
            case .invalidJSON: return "不是有效的书源 JSON"
            case .unrecognized: return "二维码内容无法识别"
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

    private static func download(_ link: String) async throws -> [LegadoSource] {
        guard let url = URL(string: link) else {
            throw ImportError.downloadFailed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true,
              data.count <= 2 * 1024 * 1024 else {
            throw ImportError.downloadFailed
        }
        let text = String(data: data, encoding: .utf8)
            ?? LegadoEngine.decode(data)
        return try decode(text)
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
            guard let itemData = try? JSONSerialization.data(
                    withJSONObject: item),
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

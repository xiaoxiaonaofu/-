import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

/// 已支持的 java.* 桥接 API。兼容性检查与运行时共用这一份名单：
/// 名单外的 java.* 调用不崩溃，记 CompatibilityIssue 并标「部分兼容」。
enum JavaBridge {
    static let supported: Set<String> = [
        "ajax", "ajaxAll", "base64Encode", "base64Decode",
        "md5Encode", "timeFormat", "log",
        "connect", "get", "post", "base64", "encodeURI", "md5",
        "put", "getString", "getInt",
    ]
}

/// 纯 Swift MD5（跨平台，Linux 上也能测）。
enum MD5 {
    static func hex(_ string: String) -> String {
        let digest = hash(Array(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ input: [UInt8]) -> [UInt8] {
        let s: [UInt32] = [
            7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
            5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
            4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
            6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
        ]
        let k: [UInt32] = (0..<64).map {
            UInt32(floor(abs(sin(Double($0 + 1))) * 4294967296.0))
        }
        var message = input
        let bitLength = UInt64(input.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 {
            message.append(UInt8((bitLength >> UInt64(i * 8)) & 0xff))
        }
        var a0: UInt32 = 0x67452301, b0: UInt32 = 0xefcdab89
        var c0: UInt32 = 0x98badcfe, d0: UInt32 = 0x10325476
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                m[i] = UInt32(message[j]) | UInt32(message[j + 1]) << 8
                    | UInt32(message[j + 2]) << 16 | UInt32(message[j + 3]) << 24
            }
            var (a, b, c, d) = (a0, b0, c0, d0)
            for i in 0..<64 {
                let (f, g): (UInt32, Int)
                switch i / 16 {
                case 0: f = (b & c) | (~b & d); g = i
                case 1: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
                case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
                default: f = c ^ (b | ~d); g = (7 * i) % 16
                }
                let tmp = d
                d = c
                c = b
                let sum = a &+ f &+ k[i] &+ m[g]
                b = b &+ ((sum << s[i]) | (sum >> (32 - s[i])))
                a = tmp
            }
            a0 &+= a; b0 &+= b; c0 &+= c; d0 &+= d
        }
        return [a0, b0, c0, d0].flatMap { value in
            (0..<4).map { UInt8((value >> UInt32($0 * 8)) & 0xff) }
        }
    }
}

/// 登录 Cookie 持久化：按书源地址存 Cookie 头，请求时自动带上。
enum CookieStore {
    static func save(cookieHeader: String, for sourceId: String) {
        UserDefaults.standard.set(cookieHeader, forKey: "cookies.\(sourceId)")
    }

    static func cookieHeader(for sourceId: String) -> String? {
        UserDefaults.standard.string(forKey: "cookies.\(sourceId)")
    }
}

#if canImport(JavaScriptCore)
/// JavaScriptCore 运行时：一个书源一个上下文，jsLib 预加载一次。
/// 注入 java.* 桥接与 result / baseUrl / book / chapter / source。
/// 不支持的 java.* 经 Proxy 抛错，捕获后记 issue 并返回 nil，绝不崩溃。
final class JSEngine {
    /// 按 bookSourceUrl 缓存 JSContext + jsLib 已执行状态，最多 20 个源。
    private nonisolated(unsafe) static let contextCache: NSCache<NSString, JSContext> = {
        let cache = NSCache<NSString, JSContext>()
        cache.countLimit = 20
        return cache
    }()
    private let context: JSContext
    private var collector: IssueCollector
    private var ajaxHandler: (String) -> String
    private var lastException: String?

    /// ajaxHandler: 同步取 URL 内容（Legado 的 java.ajax 是同步语义）。
    init(source: LegadoSource, collector: IssueCollector,
         ajaxHandler: @escaping (String) -> String) {
        self.collector = collector
        self.ajaxHandler = ajaxHandler
        if let cached = Self.contextCache.object(
            forKey: source.bookSourceUrl as NSString) {
            // 复用已跑过 jsLib 的上下文，只更新桥接指向
            self.context = cached
            context.exceptionHandler = { [weak self] _, exception in
                self?.lastException = exception?.toString()
            }
            let ajax: @convention(block) (String) -> String = { [weak self] url in
                self?.ajaxHandler(url) ?? ""
            }
            context.setObject(ajax, forKeyedSubscript: "__ajax" as NSString)
            context.evaluateScript("java.ajax = __ajax;")
            return
        }
        self.context = JSContext()!
        context.exceptionHandler = { [weak self] _, exception in
            self?.lastException = exception?.toString()
        }

        let ajax: @convention(block) (String) -> String = { [weak self] url in
            self?.ajaxHandler(url) ?? ""
        }
        let ajaxAll: @convention(block) ([String]) -> [String] = { urls in
            // 并发取，保序返回
            var results = [String](repeating: "", count: urls.count)
            let group = DispatchGroup()
            let lock = NSLock()
            for (index, url) in urls.enumerated() {
                group.enter()
                DispatchQueue.global().async {
                    let text = ajaxHandler(url)
                    lock.lock(); results[index] = text; lock.unlock()
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + 30)
            return results
        }
        let base64Encode: @convention(block) (String) -> String = {
            Data($0.utf8).base64EncodedString()
        }
        let base64Decode: @convention(block) (String) -> String = { text in
            guard let data = Data(base64Encoded: text) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        let md5Encode: @convention(block) (String) -> String = { MD5.hex($0) }
        let timeFormat: @convention(block) (JSValue, JSValue) -> String = { time, format in
            let millis = time.toDouble()
            let seconds = millis > 1e12 ? millis / 1000 : millis
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = (format.isUndefined || format.isNull)
                ? "yyyy-MM-dd HH:mm:ss"
                : Self.javaDatePattern(format.toString() ?? "")
            return formatter.string(from: Date(timeIntervalSince1970: seconds))
        }
        let log: @convention(block) (String) -> Void = { message in
            print("[墨海 JS] \(message)")
        }

        context.setObject(ajax, forKeyedSubscript: "__ajax" as NSString)
        context.setObject(ajaxAll, forKeyedSubscript: "__ajaxAll" as NSString)
        context.setObject(base64Encode, forKeyedSubscript: "__base64Encode" as NSString)
        context.setObject(base64Decode, forKeyedSubscript: "__base64Decode" as NSString)
        context.setObject(md5Encode, forKeyedSubscript: "__md5Encode" as NSString)
        context.setObject(timeFormat, forKeyedSubscript: "__timeFormat" as NSString)
        context.setObject(log, forKeyedSubscript: "__log" as NSString)

        // java 经 Proxy：名单外 API 抛带名字的错，Swift 侧捕获记 issue。
        context.evaluateScript("""
        var java = new Proxy({
          ajax: __ajax, ajaxAll: __ajaxAll,
          base64Encode: __base64Encode, base64Decode: __base64Decode,
          md5Encode: __md5Encode, timeFormat: __timeFormat, log: __log,
          connect: function(url) { return __ajax(String(url)); },
          get: function(url) { return __ajax(String(url)); },
          post: function(url, body) {
            return __ajax(String(url) + ',{"method":"POST","body":'
              + JSON.stringify(String(body || '')) + '}');
          },
          base64: __base64Encode,
          encodeURI: function(s) { return encodeURIComponent(String(s)); },
          md5: __md5Encode,
          _store: {},
          put: function(k, v) { this._store[String(k)] = v; return v; },
          getString: function(k) {
            var v = this._store[String(k)];
            return v === undefined ? '' : String(v);
          },
          getInt: function(k) {
            var v = parseInt(this._store[String(k)], 10);
            return isNaN(v) ? 0 : v;
          }
        }, {
          get: function(target, prop) {
            if (prop in target) return target[prop];
            return function() {
              throw new Error('UNSUPPORTED_JAVA_API:' + String(prop));
            };
          }
        });
        """)
        context.setObject(source.bookSourceUrl, forKeyedSubscript: "baseUrl" as NSString)
        context.setObject([
            "bookSourceUrl": source.bookSourceUrl,
            "bookSourceName": source.bookSourceName,
            "bookSourceGroup": source.bookSourceGroup ?? "",
        ] as NSDictionary, forKeyedSubscript: "source" as NSString)

        if let jsLib = source.jsLib, !jsLib.isEmpty {
            _ = run(script: jsLib, result: "", field: "jsLib",
                    book: [:], chapter: [:], isPreload: true)
        }
        Self.contextCache.setObject(context,
                                    forKey: source.bookSourceUrl as NSString)
    }

    /// Java 的 yyyy-MM-dd HH:mm:ss 与 iOS 基本一致，个别符号转换。
    private static func javaDatePattern(_ pattern: String) -> String {
        pattern
            .replacingOccurrences(of: "YYYY", with: "yyyy")
            .replacingOccurrences(of: "DD", with: "dd")
    }

    /// 执行脚本，返回 String。异常/不支持 API 时记 issue 并返回 nil。
    func run(script: String, result: String, field: String,
             book: [String: Any], chapter: [String: Any],
             isPreload: Bool = false, currentURL: String? = nil) -> String? {
        lastException = nil
        if let currentURL {
            context.setObject(currentURL, forKeyedSubscript: "baseUrl" as NSString)
        }
        context.setObject(result, forKeyedSubscript: "result" as NSString)
        context.setObject(book as NSDictionary, forKeyedSubscript: "book" as NSString)
        context.setObject(chapter as NSDictionary, forKeyedSubscript: "chapter" as NSString)
        let value = context.evaluateScript(script)
        if let exception = lastException {
            if let range = exception.range(of: "UNSUPPORTED_JAVA_API:") {
                let api = String(exception[range.upperBound...])
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
                    .first.map(String.init) ?? "未知"
                collector.add(field: field,
                              reason: "不支持的 java.\(api) API，该源部分兼容")
            } else {
                collector.add(field: field, reason: "JS 执行出错：\(exception)")
            }
            return nil
        }
        if isPreload { return "" }
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }
}
#else
/// 非 Apple 平台（本地 Linux 测试）无 JavaScriptCore：明确记 issue，不崩溃。
final class JSEngine {
    private let collector: IssueCollector
    init(source: LegadoSource, collector: IssueCollector,
         ajaxHandler: @escaping (String) -> String) {
        self.collector = collector
    }
    func run(script: String, result: String, field: String,
             book: [String: Any], chapter: [String: Any],
             isPreload: Bool = false, currentURL: String? = nil) -> String? {
        collector.add(field: field, reason: "当前平台无 JavaScriptCore，@js 规则未执行")
        return nil
    }
}
#endif

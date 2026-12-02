// Import: reads the web pages linked in the user's own chat messages, so Claude can pick out facts
// about the user from them (their site, a project they built, a team they're on).
//
// Safety limits: only http(s); never this Mac or the local network (checked again on every
// redirect); no cookies or logins; nothing with a token, key or password in the address; GET only;
// 10 seconds and 2 MB per page; text pages only; at most `maxLinks` pages. Page text is untrusted:
// it only ever goes to Claude as data.
import Foundation

struct LinkedPage: Sendable {
    var url: URL
    var title: String
    var text: String
}

enum LinkReader {
    static let maxLinks = 40
    static let maxBytes = 2_000_000
    static let perPageChars = 4_000

    // MARK: Finding links

    private static let urlPattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`\]\)\}]+"#, options: [.caseInsensitive])

    /// Links in a piece of text, in order, cleaned of trailing punctuation.
    static func links(in text: String) -> [URL] {
        let ns = text as NSString
        return urlPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var s = ns.substring(with: m.range)
            while let last = s.last, ".,;:!?*".contains(last) { s.removeLast() }
            return URL(string: s)
        }
    }

    /// Keeps the links worth opening: allowed, no duplicates, newest first, at most `maxLinks`.
    static func pick(_ urls: [URL]) -> [URL] {
        var seen = Set<String>(), out: [URL] = []
        for u in urls where allowedShape(u) {
            var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
            c?.fragment = nil
            guard let clean = c?.url, seen.insert(clean.absoluteString.lowercased()).inserted else { continue }
            out.append(clean)
            if out.count == maxLinks { break }
        }
        return out
    }

    /// Checks that don't need the network.
    static func allowedShape(_ u: URL) -> Bool {
        guard let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = u.host()?.lowercased(), host.contains("."), u.user == nil, u.password == nil,
              u.port == nil || u.port == 80 || u.port == 443 else { return false }
        let local = ["localhost", ".local", ".localhost", ".internal", ".lan", ".home", ".arpa", ".test", ".invalid"]
        if local.contains(where: { host == $0 || host.hasSuffix($0) }) { return false }
        if let ip = IPAddress(host), !ip.isPublic { return false }
        // An address that carries a secret or a one-time code could act on someone's account.
        let lower = u.absoluteString.lowercased()
        let risky = ["token", "key=", "apikey", "api_key", "secret", "password", "passwd", "sig=", "signature",
                     "x-amz-", "code=", "oauth", "/auth", "auth=", "sessionid", "session_id", "otp=", "unsubscribe",
                     "logout", "confirm", "verify", "reset", "invite", "magic"]
        if risky.contains(where: { lower.contains($0) }) { return false }
        let skipped = ["mailto:", ".zip", ".dmg", ".exe", ".pkg", ".mp4", ".mov", ".mp3", ".png", ".jpg", ".jpeg",
                       ".gif", ".webp", ".pdf", ".iso", ".tar", ".gz"]
        return !skipped.contains(where: { u.path.lowercased().hasSuffix($0) })
    }

    /// Resolves the host and refuses it if any address is on this Mac or a private network.
    static func resolvesPublic(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(first) }
        var any = false
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: buf).split(separator: "%").first.map(String.init) ?? ""
                guard let ip = IPAddress(s), ip.isPublic else { return false }
                any = true
            }
            p = a.pointee.ai_next
        }
        return any
    }

    // MARK: Reading pages

    static func read(_ urls: [URL], progress: @escaping @Sendable (Int) async -> Void) async -> [LinkedPage] {
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.httpCookieAcceptPolicy = .never
            c.httpShouldSetCookies = false
            c.urlCache = nil
            c.timeoutIntervalForRequest = 10
            c.timeoutIntervalForResource = 15
            c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) Brain-Import", "Accept": "text/html,text/plain;q=0.9"]
            return c
        }(), delegate: RedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var pages: [LinkedPage?] = Array(repeating: nil, count: urls.count)
        var done = 0
        await withTaskGroup(of: (Int, LinkedPage?).self) { group in
            var next = 0
            func add() {
                guard next < urls.count else { return }
                let i = next, u = urls[i]
                next += 1
                group.addTask { (i, await fetch(u, session: session)) }
            }
            for _ in 0..<4 { add() }
            for await (i, page) in group {
                pages[i] = page
                done += 1
                await progress(done)
                if Task.isCancelled { group.cancelAll() } else { add() }
            }
        }
        return pages.compactMap { $0 }
    }

    private static func fetch(_ url: URL, session: URLSession) async -> LinkedPage? {
        guard let host = url.host(), await Task.detached(operation: { resolvesPublic(host) }).value else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        guard let (bytes, response) = try? await session.bytes(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard type.hasPrefix("text/html") || type.hasPrefix("text/plain") || type.hasPrefix("application/xhtml") else { return nil }
        if http.expectedContentLength > Int64(maxBytes) { return nil }
        var data = Data()
        do {
            for try await b in bytes {
                data.append(b)
                if data.count > maxBytes { break }
            }
        } catch { return nil }
        let raw = String(decoding: data, as: UTF8.self)
        let (title, text) = type.contains("html") ? readable(raw) : ("", ChatImport.squash(raw))
        guard text.count >= 40 else { return nil }
        return LinkedPage(url: http.url ?? url, title: String(title.prefix(200)), text: String(text.prefix(perPageChars)))
    }

    /// Visible text of an HTML page, without scripts, styles or navigation boilerplate.
    static func readable(_ html: String) -> (String, String) {
        func strip(_ s: String, _ pattern: String) -> String {
            s.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        let title = html.range(of: #"<title[^>]*>([\s\S]*?)</title>"#, options: [.regularExpression, .caseInsensitive])
            .map { strip(String(html[$0]), "<[^>]+>") } ?? ""
        let description = html.range(of: #"<meta[^>]+name=["']description["'][^>]*>"#, options: [.regularExpression, .caseInsensitive])
            .flatMap { tag in String(html[tag]).range(of: #"content=["'][^"']*"#, options: .regularExpression).map { String(html[tag])[$0].dropFirst(9) } }
            .map(String.init) ?? ""
        var s = html
        for p in [#"<script[\s\S]*?</script>"#, #"<style[\s\S]*?</style>"#, #"<noscript[\s\S]*?</noscript>"#,
                  #"<svg[\s\S]*?</svg>"#, #"<nav[\s\S]*?</nav>"#, #"<footer[\s\S]*?</footer>"#, #"<head[\s\S]*?</head>"#,
                  #"<!--[\s\S]*?-->"#, "<[^>]+>"] {
            s = strip(s, p)
        }
        let body = decode(ChatImport.squash(s))
        return (decode(ChatImport.squash(title)), (description.isEmpty ? "" : decode(description) + " — ") + body)
    }

    private static func decode(_ s: String) -> String {
        var out = s
        for (k, v) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " ",
                       "&mdash;": "—", "&ndash;": "–", "&rsquo;": "’", "&lsquo;": "‘", "&ldquo;": "“", "&rdquo;": "”", "&hellip;": "…"] {
            out = out.replacingOccurrences(of: k, with: v)
        }
        return out.replacingOccurrences(of: #"&#\d+;"#, with: " ", options: .regularExpression)
    }
}

/// Re-checks every redirect, so a public link can't bounce the request onto this Mac or the local network.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let u = request.url, LinkReader.allowedShape(u), let host = u.host(), LinkReader.resolvesPublic(host) else { return nil }
        return request
    }
}

/// Just enough IP parsing to tell public addresses from private, loopback and link-local ones.
struct IPAddress {
    private var v4: [UInt8]?
    private var v6: [UInt8]?

    init?(_ s: String) {
        var a = in_addr(), b = in6_addr()
        let t = s.hasPrefix("[") && s.hasSuffix("]") ? String(s.dropFirst().dropLast()) : s
        if inet_pton(AF_INET, t, &a) == 1 {
            v4 = withUnsafeBytes(of: a) { Array($0) }
        } else if inet_pton(AF_INET6, t, &b) == 1 {
            let bytes = withUnsafeBytes(of: b) { Array($0) }
            // ::ffff:a.b.c.d is an IPv4 address in disguise.
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff { v4 = Array(bytes[12...]) }
            else { v6 = bytes }
        } else { return nil }
    }

    var isPublic: Bool {
        if let v = v4 {
            let (a, b) = (v[0], v[1])
            if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
            if a == 100 && (64...127).contains(b) { return false }      // carrier-grade NAT
            if a == 169 && b == 254 { return false }                     // link-local
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
            if a == 192 && b == 0 && v[2] == 0 { return false }
            if a == 198 && (b == 18 || b == 19) { return false }
            return true
        }
        guard let v = v6 else { return false }
        if v.allSatisfy({ $0 == 0 }) { return false }                                  // ::
        if v[0..<15].allSatisfy({ $0 == 0 }) && v[15] == 1 { return false }            // ::1
        if v[0] & 0xfe == 0xfc { return false }                                        // fc00::/7
        if v[0] == 0xfe && v[1] & 0xc0 == 0x80 { return false }                        // fe80::/10
        if v[0] == 0xff { return false }                                               // multicast
        return true
    }
}

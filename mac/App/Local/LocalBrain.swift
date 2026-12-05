// "This Mac" mode: the app is the Brain's server. It answers the same requests the dashboard website
// does: memories, search and to-dos go straight to the connector on Supabase (with the dashboard's own
// key, from the Keychain), Ask, Tidy, Suggest Tasks and Questions go to Claude, and the widget data is built here.
// The 3D map is the website's own page, served from inside the app.
import Foundation
import WebKit

final class LocalBrain: Sendable {
    static let shared = LocalBrain()

    /// The connector address up to the key, without /mcp.
    var base: URL? { Keychain.get("connector-dashboard").flatMap(Self.connectorBase) }

    /// A connector address (on Supabase or a Brain Server) without its /mcp, if it's one the app may use.
    static func connectorBase(_ s: String) -> URL? {
        guard s.hasSuffix("/mcp") else { return nil }
        #if DEBUG
        // Tests may point "this Mac" mode at a stand-in connector, or a Brain Server, on this Mac.
        let env = ProcessInfo.processInfo.environment
        if s.hasPrefix("http://127.0.0.1:") || s.hasPrefix("http://localhost:"),
           env["BRAIN_TEST_CONNECTOR"] != nil || env["BRAIN_TEST_SERVER_URL"] != nil {
            return URL(string: String(s.dropLast(4)))
        }
        #endif
        guard s.hasPrefix("https://") else { return nil }
        return URL(string: String(s.dropLast(4)))
    }

    // MARK: Requests

    func handle(_ method: String, _ path: String, _ body: Data?) async throws -> Data {
        let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let lower = route.lowercased()
        guard !lower.contains(".."), !lower.contains("%2f"), !lower.contains("%2e"), !lower.contains("//") else {
            throw BrainError.server("not found")
        }
        switch (method, route) {
        case ("GET", "api/session"):
            let c = ClaudeEngine.shared
            return try json(["authed": true, "passwordRequired": false,
                             "claude": ["on": c.on, "left": max(0, c.left), "demo": false]])
        case ("GET", "api/widget"):
            return try json(try await widget())
        case ("GET", "api/questions"):
            return try json(LocalQuestions.shared.status())
        case ("GET", "api/mirror"):
            return try json(LocalMirror.shared.status())
        case ("POST", "api/mirror/keep"), ("POST", "api/mirror/reject"):
            return try json(try await judgeInsight(keep: route.hasSuffix("keep"), body))
        case ("POST", "api/tasks/suggest"):
            let memories = try await memoriesList()
            let open = try await fetchJSON("GET", "api/tasks?show=open")["tasks"] as? [[String: Any]] ?? []
            do {
                let found = try await ClaudeEngine.shared.suggestTasks(memories: memories, tasks: open)
                return try json(["suggestions": found, "left": ClaudeEngine.shared.left])
            } catch let f as ClaudeFailure { throw Self.brainError(f.code) }
        case ("GET", "api/settings"), ("PATCH", "api/settings"):
            return try await forward(method, path, body)     // an older connector answers 404: the app hides the setting
        default:
            guard route.hasPrefix("api/memories") || route.hasPrefix("api/search") || route.hasPrefix("api/tasks") else {
                throw BrainError.server("not found")
            }
            return try await forward(method, path, body)
        }
    }

    /// Ask and Tidy, as the same server-sent events the website sends.
    func stream(_ path: String, body: [String: Any], onEvent: @escaping @Sendable ([String: Any]) async -> Void) async throws {
        if path == "api/questions/new" || path == "api/questions/answer" {
            return await questions(new: path.hasSuffix("new"), body: body, onEvent: onEvent)
        }
        if path == "api/mirror/new" { return await newReading(onEvent: onEvent) }
        if path == "api/mirror/portrait" { return await writePortrait(onEvent: onEvent) }
        let memories: [[String: Any]]
        do { memories = try await memoriesList() } catch { await onEvent(["t": "error", "code": "unreachable"]); return }
        let engine = ClaudeEngine.shared
        do {
            if path.hasSuffix("ask") {
                let question = (body["question"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...600).contains(question.count) else { throw ClaudeFailure(code: "invalid") }
                let history = (body["history"] as? [[String: Any]] ?? []).suffix(4).compactMap { h -> (q: String, a: String)? in
                    guard let q = h["q"] as? String, let a = h["a"] as? String else { return nil }
                    return (String(q.prefix(600)), String(a.prefix(2000)))
                }
                await onEvent(["t": "start", "left": max(0, engine.left - 1)])
                try await engine.ask(question, history: Array(history), memories: memories, onEvent: onEvent)
            } else {
                await onEvent(["t": "start", "left": max(0, engine.left - 1)])
                let found = try await engine.tidy(memories: memories, all: body["all"] as? Bool == true)
                await onEvent(["t": "result", "suggestions": found])
            }
            await onEvent(["t": "done"])
        } catch let f as ClaudeFailure {
            await onEvent(["t": "error", "code": f.code])
        }
    }

    /// Questions, the same steps as serve.py's /api/questions routes. The answers are sent to Claude and
    /// what it learns is saved to the Brain; the answers themselves are never kept.
    private func questions(new: Bool, body: [String: Any], onEvent: @escaping @Sendable ([String: Any]) async -> Void) async {
        let store = LocalQuestions.shared
        let engine = ClaudeEngine.shared
        func fail(_ code: String) async { await onEvent(["t": "error", "code": code]) }
        var round: LocalQuestions.Round?
        var pairs: [(q: String, a: String)] = []
        if new {
            guard body["skip"] == nil || body["skip"] is Bool else { return await fail("invalid") }
        } else {
            guard let r = store.current(body["round"] as? String ?? "") else { return await fail("stale") }
            guard let answers = body["answers"] as? [[String: Any]], answers.count <= 10 else { return await fail("invalid") }
            let texts = Dictionary(r.questions.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
            for a in answers {
                guard let id = a["id"] as? Int, let text = a["answer"] as? String else { return await fail("invalid") }
                let answer = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
                if let q = texts[id], !answer.isEmpty { pairs.append((q, answer)) }
            }
            round = r
            if pairs.isEmpty {     // everything skipped: no Claude request needed
                store.finish(answered: 0, learned: 0)
                await onEvent(["t": "start", "left": max(0, engine.left)])
                await onEvent(["t": "result", "saved": [Any](), "status": store.status()])
                await onEvent(["t": "done"])
                return
            }
        }
        guard engine.on else { return await fail("claude_off") }
        guard store.claim() else { return await fail("busy") }
        defer { store.release() }
        let memories: [[String: Any]]
        do { memories = try await memoriesList() } catch { return await fail("unreachable") }
        do {
            await onEvent(["t": "start", "left": max(0, engine.left - 1)])
            if new {
                let ctx = store.context(skip: body["skip"] as? Bool ?? false)
                let found = try await engine.questions(memories: memories, asked: ctx.asked, recent: ctx.recent, skipped: ctx.skipped)
                let started = store.startRound(found)
                var status = store.status()
                status["busy"] = false
                await onEvent(["t": "result", "round": LocalQuestions.dict(started), "status": status])
            } else if let round {
                let changes = try await engine.learn(memories: memories, topic: round.topic, pairs: pairs)
                var saved: [[String: Any]] = []
                for c in changes {
                    let payload = try? json(["content": c["content"] ?? "", "category": c["category"] ?? ""])
                    if c["kind"] as? String == "add" {
                        guard let d = try? await forward("POST", "api/memories", payload) else { continue }
                        let id = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["id"] as? Int ?? 0
                        saved.append(c.merging(["kind": "new", "id": id]) { _, b in b })
                    } else if let id = c["id"] as? Int, (try? await forward("PATCH", "api/memories/\(id)", payload)) != nil {
                        saved.append(c.merging(["kind": "updated"]) { _, b in b })
                    }
                }
                store.finish(answered: pairs.count, learned: saved.count)
                var status = store.status()
                status["busy"] = false
                await onEvent(["t": "result", "saved": saved, "status": status])
            }
            await onEvent(["t": "done"])
        } catch let f as ClaudeFailure {
            await fail(f.code)
        } catch {
            await fail("failed")
        }
    }

    /// Mirror, the same steps as serve.py's /api/mirror routes.
    private func newReading(onEvent: @escaping @Sendable ([String: Any]) async -> Void) async {
        let store = LocalMirror.shared
        let engine = ClaudeEngine.shared
        func fail(_ code: String) async { await onEvent(["t": "error", "code": code]) }
        guard engine.on else { return await fail("claude_off") }
        guard store.claim() else { return await fail("busy") }
        defer { store.release() }
        let memories: [[String: Any]]
        do { memories = try await memoriesList() } catch { return await fail("unreachable") }
        do {
            await onEvent(["t": "start", "left": max(0, engine.left - 1)])
            let ctx = store.context()
            let reading = store.start(try await engine.mirror(memories: memories, rejected: ctx.rejected, kept: ctx.kept))
            var status = store.status()
            status["busy"] = false
            await onEvent(["t": "result", "reading": LocalMirror.dict(reading), "status": status])
            await onEvent(["t": "done"])
        } catch let f as ClaudeFailure {
            await fail(f.code)
        } catch {
            await fail("failed")
        }
    }

    /// The portrait at the top of the You pane. 1 Claude request; it can run while a reading does.
    private func writePortrait(onEvent: @escaping @Sendable ([String: Any]) async -> Void) async {
        let store = LocalMirror.shared
        let engine = ClaudeEngine.shared
        func fail(_ code: String) async { await onEvent(["t": "error", "code": code]) }
        guard engine.on else { return await fail("claude_off") }
        guard store.claim(portrait: true) else { return await fail("busy") }
        defer { store.release(portrait: true) }
        let memories: [[String: Any]]
        do { memories = try await memoriesList() } catch { return await fail("unreachable") }
        do {
            await onEvent(["t": "start", "left": max(0, engine.left - 1)])
            let found = store.setPortrait(try await engine.portrait(memories: memories))
            await onEvent(["t": "result", "portrait": LocalMirror.dict(found)])
            await onEvent(["t": "done"])
        } catch let f as ClaudeFailure {
            await fail(f.code)
        } catch {
            await fail("failed")
        }
    }

    /// That's Me saves the insight as a memory; Not Me records it so later readings skip it. No Claude request.
    private func judgeInsight(keep: Bool, _ body: Data?) async throws -> [String: Any] {
        let store = LocalMirror.shared
        let payload = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let id = payload["reading"] as? String ?? "", index = payload["index"] as? Int
        guard let found = store.insight(id, index), let index else { throw BrainError.server("stale") }
        if !found.status.isEmpty { return ["status": found.status, "memoryId": found.memoryId] }
        if !keep {
            store.mark(id, index, kept: false)
            return ["status": "rejected", "memoryId": 0]
        }
        let (status, d) = try await send("POST", "api/memories", try json(["content": found.memory, "category": "insight"]))
        let out = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        // 409 duplicate: the Brain already has this in other words (it turns near-copies away). That counts too.
        guard (200..<300).contains(status) || (status == 409 && out["error"] as? String == "duplicate") else {
            throw BrainError.server(status == 401 || status == 403 ? "connector_refused" : "save_failed")
        }
        let mid = out["id"] as? Int ?? 0
        store.mark(id, index, kept: true, memoryId: mid)
        return ["status": "kept", "memoryId": mid]
    }

    static func brainError(_ code: String) -> BrainError {
        switch code {
        case "daily_limit": .dailyLimit
        case "claude_off": .claudeOff
        default: .server(code)
        }
    }

    // MARK: The connector

    private func forward(_ method: String, _ path: String, _ body: Data?) async throws -> Data {
        let (status, data) = try await send(method, path, body)
        if (200..<300).contains(status) { return data }
        if status == 401 || status == 403 { throw BrainError.server("connector_refused") }
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? "error \(status)"
        throw BrainError.server(code)
    }

    /// One request to the connector: its status and body, whatever the status.
    private func send(_ method: String, _ path: String, _ body: Data?) async throws -> (Int, Data) {
        guard let base else { throw BrainError.signedOut }
        return try await Self.send(method, path, body, to: base)
    }

    /// One request to any connector (`base` is its address without /mcp): moving to a Brain Server talks
    /// to the server before this Mac switches to it.
    static func send(_ method: String, _ path: String, _ body: Data?, to base: URL,
                     timeout: TimeInterval = 60) async throws -> (Int, Data) {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        var url = base.appending(path: parts[0])
        if parts.count == 2, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedQuery = parts[1]
            url = c.url ?? url
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body, ["POST", "PATCH"].contains(method) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch { throw BrainError.offline }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func fetchJSON(_ method: String, _ path: String) async throws -> [String: Any] {
        (try JSONSerialization.jsonObject(with: try await forward(method, path, nil)) as? [String: Any]) ?? [:]
    }

    private func memoriesList() async throws -> [[String: Any]] {
        let rows = try await fetchJSON("GET", "api/memories")["memories"] as? [[String: Any]] ?? []
        return rows.filter { $0["id"] is Int && $0["content"] is String }
    }

    private func json(_ v: Any) throws -> Data { try JSONSerialization.data(withJSONObject: v) }

    /// What the desktop widget may show: counts, dots and open task titles. No memory text.
    private func widget() async throws -> [String: Any] {
        async let mapData = fetchJSON("GET", "api/memories")
        async let taskData = fetchJSON("GET", "api/tasks?show=open")
        let (map, taskList) = try await (mapData, taskData)
        let memories = map["memories"] as? [[String: Any]] ?? []
        let links = map["links"] as? [[Any]] ?? []
        let tasks = (taskList["tasks"] as? [[String: Any]] ?? []).filter { ($0["done"] as? Bool) != true }
        var index: [Int: Int] = [:]
        for (i, m) in memories.enumerated() { if let id = m["id"] as? Int { index[id] = i } }
        var counts: [String: Int] = [:]
        for m in memories { counts[m["category"] as? String ?? "general", default: 0] += 1 }
        let iso = ISO8601DateFormatter(), isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let today = Calendar.current.startOfDay(for: .now)
        let newToday = memories.filter { m in
            guard let s = m["created_at"] as? String, let d = isoFrac.date(from: s) ?? iso.date(from: s) else { return false }
            return Calendar.current.startOfDay(for: d) == today
        }.count
        func num(_ v: Any?) -> Double { (v as? Double) ?? Double(v as? Int ?? 0) }
        return [
            "count": memories.count, "newToday": newToday,
            "topics": counts.sorted { $0.value > $1.value }.map { ["name": $0.key, "count": $0.value, "color": TopicColor.hex($0.key)] },
            "dots": memories.map { m in [(num(m["x"]) * 1000).rounded() / 1000, (num(m["y"]) * 1000).rounded() / 1000,
                                         TopicColor.hex(m["category"] as? String ?? "general")] as [Any] },
            "links": links.compactMap { l -> [Int]? in
                guard l.count >= 2, let a = l[0] as? Int, let b = l[1] as? Int, let ia = index[a], let ib = index[b] else { return nil }
                return [ia, ib]
            },
            "openTasks": tasks.count,
            "tasks": tasks.prefix(8).map { t in ["id": t["id"] ?? 0, "title": t["title"] ?? "", "due": t["due"] ?? NSNull(),
                                                 "priority": t["priority"] ?? 0] },
            "at": iso.string(from: .now),
        ]
    }
}

// MARK: - The map page, served from inside the app

/// Answers brainlocal://brain/… with the website's files (bundled as web/) and /api/… with LocalBrain.
final class LocalWebScheme: NSObject, WKURLSchemeHandler {
    static let scheme = "brainlocal"
    static let home = URL(string: "brainlocal://brain/?embed")!
    private var live = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let id = ObjectIdentifier(task)
        live.insert(id)
        if url.path.hasPrefix("/api/") {
            guard Brain.isLocal else {
                reply(task, id: id, url: url, status: 404, type: "application/json", data: Data(#"{"error":"not_found"}"#.utf8))
                return
            }
            let path = String(url.path(percentEncoded: true).dropFirst()) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
            let method = task.request.httpMethod ?? "GET"
            let body = task.request.httpBody
            Task { @MainActor in
                let status: Int, data: Data
                do { data = try await LocalBrain.shared.handle(method, path, body); status = 200 }
                catch BrainError.signedOut { data = Data(#"{"error":"signed_out"}"#.utf8); status = 401 }
                catch BrainError.server(let code) where code == "not found" { data = Data(#"{"error":"not_found"}"#.utf8); status = 404 }
                catch { data = Data(#"{"error":"failed"}"#.utf8); status = 502 }
                self.reply(task, id: id, url: url, status: status, type: "application/json", data: data)
            }
            return
        }
        var rel = url.path.isEmpty || url.path == "/" ? "index.html" : String(url.path.dropFirst())
        if rel.contains("..") { rel = "index.html" }
        guard let root = Bundle.main.resourceURL?.appending(path: "web"),
              let data = try? Data(contentsOf: root.appending(path: rel)) else {
            reply(task, id: id, url: url, status: 404, type: "text/plain", data: Data())
            return
        }
        let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "svg": "image/svg+xml",
                     "png": "image/png", "json": "application/json", "woff2": "font/woff2"]
        reply(task, id: id, url: url, status: 200, type: types[(rel as NSString).pathExtension] ?? "application/octet-stream", data: data)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        live.remove(ObjectIdentifier(task))
    }

    private func reply(_ task: any WKURLSchemeTask, id: ObjectIdentifier, url: URL, status: Int, type: String, data: Data) {
        guard live.remove(id) != nil else { return }   // the page stopped waiting
        // The same policy the dashboard server sends: memory text is written by AIs, so the page may
        // load and talk to nothing but itself.
        let csp = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; "
            + "font-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
        let headers = ["Content-Type": type + (type.hasPrefix("text/") ? "; charset=utf-8" : ""),
                       "Content-Length": "\(data.count)", "Cache-Control": "no-store",
                       "Content-Security-Policy": csp, "X-Content-Type-Options": "nosniff"]
        task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }
}

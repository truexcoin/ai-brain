// Shared by the app and the widget: the data they exchange, how they reach the Brain dashboard,
// and the small files they share through the app group.
import Foundation

enum Brain {
    /// The app group, set at build time from project.yml (team ID + bundle ID).
    static let group = Bundle.main.object(forInfoDictionaryKey: "BrainGroup") as? String ?? ""

    /// The dashboard address, fixed at build time (BRAIN_SERVER in project.yml), so nothing on this Mac
    /// can point the app somewhere else. Debug builds only: a `server` key in the app group's defaults
    /// points the app and the widget at a local demo server for testing.
    /// The dashboard's address: the one typed at sign-in, else the one built in (BRAIN_SERVER).
    static var server: URL {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"], let u = URL(string: s) { return u }
        #endif
        if let s = UserDefaults(suiteName: group)?.string(forKey: "server"), let u = URL(string: s), u.host() != nil {
            #if DEBUG
            return u
            #else
            if u.scheme == "https" { return u }
            #endif
        }
        if let s = Bundle.main.object(forInfoDictionaryKey: "BrainServer") as? String,
           let u = URL(string: s), u.scheme == "https", u.host() != nil { return u }
        return URL(string: "https://invalid.example")!
    }

    static var hasServer: Bool { server.host() != "invalid.example" }

    /// Saves the address this copy uses, so it survives an update to a build without one built in
    /// (the public download has none). Called at launch and before installing an update.
    static func rememberServer() {
        let d = UserDefaults(suiteName: group)
        guard d?.string(forKey: "server") == nil, let s = Bundle.main.object(forInfoDictionaryKey: "BrainServer") as? String,
              let u = URL(string: s), u.scheme == "https", u.host() != nil else { return }
        d?.set(u.absoluteString.hasSuffix("/") ? u.absoluteString : u.absoluteString + "/", forKey: "server")
    }

    /// Saves the address typed at sign-in. Returns nil unless it's an https address.
    static func setServer(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        guard var c = URLComponents(string: t), c.host?.contains(".") == true else { return nil }
        #if !DEBUG
        guard c.scheme == "https" else { return nil }
        #endif
        c.query = nil; c.fragment = nil
        if !c.path.hasSuffix("/") { c.path += "/" }
        guard let u = c.url else { return nil }
        UserDefaults(suiteName: group)?.set(u.absoluteString, forKey: "server")
        return u
    }

    /// "Set up a new Brain" mode: the app is its own server and talks to the Brain on Supabase directly.
    /// Otherwise it connects to a Brain dashboard website (BRAIN_SERVER).
    #if DEBUG
    /// Test runs with an in-memory Keychain keep the mode in memory too (starting in "this Mac" mode).
    nonisolated(unsafe) private static var testLocal = true
    #endif

    static var isLocal: Bool {
        get {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BRAIN_TEST_CONNECTOR"] != nil { return true }
            if ProcessInfo.processInfo.environment["BRAIN_TEST_KEYCHAIN"] != nil { return testLocal }
            #endif
            return UserDefaults(suiteName: group)?.string(forKey: "mode") == "local"
        }
        set {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BRAIN_TEST_CONNECTOR"] != nil { return }
            if ProcessInfo.processInfo.environment["BRAIN_TEST_KEYCHAIN"] != nil { testLocal = newValue; return }
            #endif
            UserDefaults(suiteName: group)?.set(newValue ? "local" : "remote", forKey: "mode")
        }
    }

    /// The app posts this when it should apply ticks the widget saved (on this Mac's own Brain).
    static let ticksNotice = "com.brain.widget-ticks"

    static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }
}

// MARK: - Models

struct BrainTask: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var title: String
    var notes: String?
    var due: String?          // YYYY-MM-DD
    var priority: Int
    var done: Bool
    var done_at: String?
    var source: String?
    var created_at: String?

    var dueDate: Date? { due.flatMap { BrainDate.day.date(from: $0) } }
}

struct TaskSuggestion: Codable, Identifiable, Hashable, Sendable {
    var title: String
    var why: String
    var due: String?
    var priority: Int
    var id: String { title }
}

struct WidgetData: Codable, Sendable {
    struct Topic: Codable, Hashable, Sendable { var name: String; var count: Int; var color: String }
    struct Task: Codable, Hashable, Identifiable, Sendable { var id: Int; var title: String; var due: String?; var priority: Int }
    var count: Int
    var newToday: Int
    var topics: [Topic]
    var dots: [[Dot]]          // [x, y, "#rrggbb"]
    var links: [[Int]]
    var openTasks: Int
    var tasks: [Task]
    var at: String

    enum Dot: Codable, Hashable, Sendable {
        case number(Double), color(String)
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let d = try? c.decode(Double.self) { self = .number(d) } else { self = .color(try c.decode(String.self)) }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self { case .number(let d): try c.encode(d); case .color(let s): try c.encode(s) }
        }
        var number: Double { if case .number(let d) = self { d } else { 0 } }
        var string: String { if case .color(let s) = self { s } else { "#cfd8e6" } }
    }

    static let placeholder = WidgetData(
        count: 0, newToday: 0, topics: [], dots: [], links: [], openTasks: 0, tasks: [], at: "")
}

enum BrainDate {
    static let day: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        f.defaultDate = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now)
        return f
    }()

    /// "Today", "Tomorrow", "Fri", "Dec 12", or "2 days ago".
    static func label(_ due: String?, now: Date = .now) -> String? {
        guard let due, let d = day.date(from: due) else { return nil }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: d)).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        case ..<(-1): return "\(-days) days ago"
        case 2...6: return d.formatted(.dateTime.weekday(.wide))
        default: return d.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    static func isOverdue(_ due: String?, now: Date = .now) -> Bool {
        guard let due, let d = day.date(from: due) else { return false }
        return d < Calendar.current.startOfDay(for: now)
    }
}

// MARK: - Talking to the dashboard server

enum BrainError: LocalizedError, Sendable {
    case signedOut, wrongPassword, locked(Int), offline, claudeOff, dailyLimit, server(String)

    var errorDescription: String? {
        switch self {
        case .signedOut: Brain.isLocal ? "This Mac can't read your connector address from the Keychain. Quit Brain and open it again, and click Allow if asked."
            : "This Mac isn't connected to your Brain. Sign in again."
        case .wrongPassword: "That password isn't right. Try again."
        case .locked(let s): "Too many tries. Wait \(max(1, s / 60)) minutes, then try again."
        case .offline: "Can't reach your Brain. Check your internet connection and try again."
        case .claudeOff: "Claude isn't set up on your Brain, so suggestions are off."
        case .dailyLimit: "Claude has used today's 50 requests. Suggestions come back tomorrow."
        case .server("connector_refused"): "Your connector didn't accept this Mac's address. Disconnect in Settings, then use Use a Brain I Already Have with a current address."
        case .server(let code): "Your Brain said “\(code)”. Try again in a moment."
        }
    }
}

extension BrainError {
    /// The Brain doesn't have this route: an older connector or dashboard answers 404 "not found".
    var isNotFound: Bool {
        if case .server(let code) = self { return ["not found", "not_found", "error 404"].contains(code) }
        return false
    }
}

struct BrainAPI: Sendable {
    var token: String

    /// In "this Mac" mode the app answers every request itself (set by the app at launch).
    nonisolated(unsafe) static var local: (@Sendable (String, String, Data?) async throws -> Data)?

    func request(_ method: String, _ path: String, body: [String: Any?]? = nil) async throws -> Data {
        if Brain.isLocal, let local = Self.local {
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0.mapValues { $0 ?? NSNull() }) }
            return try await local(method, path, data)
        }
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        var url = Brain.server.appending(path: parts[0])
        if parts.count == 2, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedQuery = parts[1]
            url = c.url ?? url
        }
        var req = URLRequest(url: url, timeoutInterval: parts[0].contains("suggest") ? 120 : 30)
        req.httpMethod = method
        req.setValue("1", forHTTPHeaderField: "X-Brain-Dashboard")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body.mapValues { $0 ?? NSNull() })
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch { throw BrainError.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return data }
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? "error \(status)"
        switch (status, code) {
        case (401, "wrong_password"): throw BrainError.wrongPassword
        case (401, _): throw BrainError.signedOut
        case (429, "locked"):
            let wait = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["retryAfter"] as? Int ?? 900
            throw BrainError.locked(wait)
        case (429, "daily_limit"): throw BrainError.dailyLimit
        case (503, "claude_off"): throw BrainError.claudeOff
        case (502, "unreachable"): throw BrainError.offline
        default: throw BrainError.server(code)
        }
    }

    func decode<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, body: [String: Any?]? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await request(method, path, body: body))
    }

    func widget() async throws -> WidgetData { try await decode(WidgetData.self, "GET", "api/widget") }

    func setDone(_ id: Int, _ done: Bool) async throws {
        _ = try await request("PATCH", "api/tasks/\(id)", body: ["done": done])
    }
}

// MARK: - Files shared through the app group

enum Shared {
    private static func url(_ name: String) -> URL? {
        #if DEBUG
        // Test runs with an in-memory Keychain leave the real widget's files alone too.
        if ProcessInfo.processInfo.environment["BRAIN_TEST_KEYCHAIN"] != nil {
            return FileManager.default.temporaryDirectory.appending(path: "brain-test-shared/\(name)")
        }
        #endif
        return Brain.container?.appending(path: name)
    }

    /// The widget's own read-only key (it can read widget data and tick tasks, nothing else).
    static var widgetToken: String? {
        get { url("widget-token").flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
        set {
            guard let u = url("widget-token") else { return }
            if let newValue {
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(newValue.utf8).write(to: u, options: [.atomic, .completeFileProtection])
            } else {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }

    /// Tasks the widget ticked done while the Brain is run by the app ("this Mac" mode); the app
    /// applies them and empties the list.
    static var pendingTicks: [Int] {
        get { url("ticks.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Int].self, from: $0) } ?? [] }
        set {
            guard let u = url("ticks.json") else { return }
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            if newValue.isEmpty { try? FileManager.default.removeItem(at: u) }
            else if let d = try? JSONEncoder().encode(newValue) { try? d.write(to: u, options: .atomic) }
        }
    }

    /// The last widget data the app saw, so the widget has something to show offline.
    static var snapshot: WidgetData? {
        get { url("widget.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(WidgetData.self, from: $0) } }
        set {
            guard let u = url("widget.json") else { return }
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: u, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }
}

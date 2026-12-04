// A Brain Server (server/ in the repo) keeps Brains for people its admin adds, instead of each person's
// own Supabase project. Signing in trades a name and password for this Mac's own four connector
// addresses; after that the app talks to the Brain exactly as it does on Supabase (the routes are the same).
//
// Also here: moving a Supabase Brain onto a server. Everything is read from Supabase, sent to the server,
// and checked there before this Mac switches; Supabase itself is only ever read.
import Foundation
import Observation

enum BrainServer {
    static let labels = ["claude", "chatgpt", "perplexity", "dashboard"]

    /// "mybrain.example.com" or any https address on it → https://mybrain.example.com (no path).
    static func address(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        guard let c = URLComponents(string: t), c.user == nil, c.password == nil,
              let host = c.host?.lowercased(), !host.isEmpty,
              host.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }),
              !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
        var out = URLComponents()
        out.host = host
        out.port = c.port
        #if DEBUG
        // Test runs only: a server on this Mac, over http.
        if ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER_URL"] != nil, c.scheme?.lowercased() == "http",
           host == "127.0.0.1" || host == "localhost" {
            out.scheme = "http"
            return out.url
        }
        #endif
        guard c.scheme?.lowercased() == "https", host.contains(".") else { return nil }
        out.scheme = "https"
        return out.url
    }

    /// Whether a connector address is a Brain Server's (…/b/<key>/mcp) rather than Supabase's.
    static func isServer(_ connector: String?) -> Bool {
        guard let s = connector, LocalBrain.connectorBase(s) != nil, let u = URL(string: s) else { return false }
        let p = u.pathComponents
        return p.count == 4 && p[1] == "b" && p[3] == "mcp" && p[2].count >= 20
            && p[2].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// This Mac's Brain lives on a Brain Server.
    static var inUse: Bool { isServer(Keychain.get("connector-dashboard")) }

    /// The server a connector belongs to: https://host, no path.
    static func origin(of connector: String) -> URL? {
        guard let u = URL(string: connector), var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        c.path = ""; c.query = nil; c.fragment = nil; c.user = nil; c.password = nil
        return c.url
    }

    static func adminPage(of connector: String) -> URL? { origin(of: connector)?.appending(path: "admin/") }

    // MARK: Sign in

    struct Session: Decodable, Sendable {
        var name: String
        var server: String
        var connectors: [String: String]
    }

    /// POST /signin. Each sign-in makes a fresh set of keys for this Mac. Throws the server's own words.
    static func signIn(_ server: URL, name: String, password: String) async throws -> Session {
        let host = server.host() ?? "the server"
        var req = URLRequest(url: server.appending(path: "signin"), timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": password.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch {
            throw SetupError("Can't reach \(host). Check the address and your internet connection, then try again.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            guard let s = try? JSONDecoder().decode(Session.self, from: data),
                  labels.allSatisfy({ isServer(s.connectors[$0]) }) else {
                throw SetupError("\(host) answered, but not like a Brain Server. Check the address with the person who runs it.")
            }
            return s
        }
        if let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String,
           !message.isEmpty {
            throw SetupError(String(message.prefix(300)))
        }
        switch status {
        case 404: throw SetupError("There's no Brain Server at \(host). Check the address with the person who runs it.")
        case 429: throw SetupError("Too many tries. Wait 15 minutes, then try again.")
        default: throw SetupError("\(host) couldn't sign you in (error \(status)). Try again in a minute.")
        }
    }

    /// Saves a sign-in's four addresses in the Keychain, the same way Supabase setup does.
    static func save(_ connectors: [String: String]) {
        for label in labels {
            Keychain.set("connector-\(label)", connectors[label], label: "Brain connector (\(label))")
        }
    }

    // MARK: Account (Brain Server only)

    struct Counts: Decodable, Sendable { var memories: Int; var tasks: Int }
    struct Account: Decodable, Sendable {
        var name: String
        var server: String
        var kind: String
        var counts: Counts
    }

    static func account(_ connector: String) async throws -> Account {
        guard let base = LocalBrain.connectorBase(connector) else { throw SetupError("This Mac doesn't have your server's address.") }
        let (status, data) = try await LocalBrain.send("GET", "api/account", nil, to: base, timeout: 30)
        guard status == 200, let a = try? JSONDecoder().decode(Account.self, from: data), a.kind == "brain-server" else {
            throw SetupError(status == 404 || status == 401 || status == 403
                ? "The server didn't accept this Mac's key. Sign out of the server, then sign in again."
                : "The server didn't answer properly (error \(status)). Try again in a minute.")
        }
        return a
    }
}

// MARK: - After a move: the old Supabase addresses, for Switch Back

enum MoveRecord {
    static let days = 30
    private static let key = "movedToServerAt"

    #if DEBUG
    nonisolated(unsafe) private static var testDate: Date?
    #endif

    /// When this Mac moved its Brain from Supabase to a server.
    static var movedAt: Date? {
        get {
            #if DEBUG
            if TestStore.on { return testDate }
            #endif
            return UserDefaults.standard.object(forKey: key) as? Date
        }
        set {
            #if DEBUG
            if TestStore.on { testDate = newValue; return }
            #endif
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }

    static var switchBackUntil: Date? {
        movedAt.flatMap { Calendar.current.date(byAdding: .day, value: days, to: $0) }
    }

    /// Switch Back to Supabase is offered for 30 days, while this Mac is on a server and has the old addresses.
    static var canSwitchBack: Bool {
        guard let until = switchBackUntil, until > .now, BrainServer.inUse else { return false }
        return Keychain.get("supabase-connector-dashboard").map { !BrainServer.isServer($0) } ?? false
    }

    /// Keeps the Supabase addresses this Mac uses now, before it switches.
    static func keepSupabase() {
        for l in BrainServer.labels {
            Keychain.set("supabase-connector-\(l)", Keychain.get("connector-\(l)"), label: "Brain connector, Supabase (\(l))")
        }
    }

    /// Uses the Supabase addresses again. False if they're gone or the Keychain didn't take them.
    static func switchBack() -> Bool {
        guard let dashboard = Keychain.get("supabase-connector-dashboard") else { return false }
        var server: [String: String] = [:]
        for l in BrainServer.labels { server[l] = Keychain.get("connector-\(l)") }
        for l in BrainServer.labels {
            Keychain.set("connector-\(l)", Keychain.get("supabase-connector-\(l)"), label: "Brain connector (\(l))")
        }
        guard Keychain.get("connector-dashboard") == dashboard else {
            BrainServer.save(server)
            return false
        }
        for l in BrainServer.labels { Keychain.set("supabase-connector-\(l)", nil) }
        movedAt = nil
        return true
    }
}

// MARK: - Moving a Supabase Brain to a server

@Observable @MainActor
final class MoveModel {
    enum Stage { case form, moving, done }
    enum Step: CaseIterable { case read, signIn, send, check, switchOver }

    var stage: Stage = .form
    var address = ""
    var name = ""
    var password = ""
    var steps: [Step: Bool] = [:]       // false = running, true = finished
    var sent = 0
    var total = 0
    var error: String?
    var moved = (memories: 0, tasks: 0)
    var tasksMayBeMissing = false       // Supabase lists at most 200 tasks
    var claudeCode: String?
    private var session: (server: URL, name: String, s: BrainServer.Session)?

    static let memoryKeys = ["id", "content", "category", "source", "created_at", "updated_at"]
    static let taskKeys = ["id", "title", "notes", "due", "priority", "done", "done_at", "source", "created_at", "updated_at"]
    static let batch = 100

    var ready: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty && !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func failed(_ what: String) -> SetupError {
        SetupError(what + " Nothing changed on this Mac: you're still using your Brain on Supabase.")
    }

    func run() async {
        guard stage == .form || error != nil else { return }
        error = nil
        guard let server = BrainServer.address(address) else {
            stage = .form
            error = "Type the server's address, like mybrain.example.com."
            return
        }
        guard let supabase = Keychain.get("connector-dashboard"), !BrainServer.isServer(supabase) else {
            stage = .form
            error = "This Mac's Brain is already on a server."
            return
        }
        stage = .moving; steps = [:]; sent = 0; total = 0
        do {

            // 1. Everything from Supabase (read only)
            steps[.read] = false
            let memories: [[String: Any]], tasks: [[String: Any]]
            do {
                let m = try JSONSerialization.jsonObject(with: try await LocalBrain.shared.handle("GET", "api/memories", nil)) as? [String: Any]
                let t = try JSONSerialization.jsonObject(with: try await LocalBrain.shared.handle("GET", "api/tasks?show=all", nil)) as? [String: Any]
                guard let mr = m?["memories"] as? [[String: Any]], let tr = t?["tasks"] as? [[String: Any]] else { throw BrainError.server("shape") }
                memories = mr.map { row in Dictionary(uniqueKeysWithValues: Self.memoryKeys.map { ($0, row[$0] ?? NSNull()) }) }
                tasks = tr.map { row in Dictionary(uniqueKeysWithValues: Self.taskKeys.map { ($0, row[$0] ?? NSNull()) }) }
            } catch {
                throw failed("Couldn't read your Brain from Supabase. Check your internet connection and try again.")
            }
            let memoryIds = Set(memories.compactMap { $0["id"] as? Int }), taskIds = Set(tasks.compactMap { $0["id"] as? Int })
            guard memoryIds.count == memories.count, taskIds.count == tasks.count else {
                throw failed("Some of your Brain came back from Supabase without an id, so it can't be moved safely.")
            }
            tasksMayBeMissing = tasks.count >= 200
            steps[.read] = true

            // 2. Sign in (once per server and name, so trying again doesn't keep making keys)
            steps[.signIn] = false
            let who = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let s: BrainServer.Session
            if let kept = session, kept.server == server, kept.name == who {
                s = kept.s
            } else {
                do { s = try await BrainServer.signIn(server, name: name, password: password) }
                catch { throw failed(error.localizedDescription) }
                session = (server, who, s)
            }
            password = ""
            guard let dashboard = s.connectors["dashboard"], let base = LocalBrain.connectorBase(dashboard) else {
                throw failed("The server didn't give this Mac an address to use.")
            }
            steps[.signIn] = true

            // 3. Send what the server doesn't have yet (a try that stopped halfway already sent some)
            steps[.send] = false
            var have = (memories: Set<Int>(), tasks: Set<Int>())
            let before: BrainServer.Account
            do { before = try await BrainServer.account(dashboard) } catch { throw failed(error.localizedDescription) }
            if before.counts.memories + before.counts.tasks > 0 {
                have = try await serverIds(base)
                guard have.memories.isSubset(of: memoryIds), have.tasks.isSubset(of: taskIds),
                      have.memories.count == before.counts.memories, have.tasks.count == before.counts.tasks else {
                    throw failed("Your Brain on the server already has notes that aren't from this one. Ask the person who runs the server for a fresh account.")
                }
            }
            let sendM = memories.filter { !have.memories.contains($0["id"] as? Int ?? 0) }
            let sendT = tasks.filter { !have.tasks.contains($0["id"] as? Int ?? 0) }
            total = sendM.count + sendT.count
            let mChunks = stride(from: 0, to: sendM.count, by: Self.batch).map { Array(sendM[$0..<min($0 + Self.batch, sendM.count)]) }
            let tChunks = stride(from: 0, to: sendT.count, by: Self.batch * 2).map { Array(sendT[$0..<min($0 + Self.batch * 2, sendT.count)]) }
            let rounds = max(mChunks.count, tChunks.count)
            for i in 0..<rounds {
                let m = i < mChunks.count ? mChunks[i] : [], t = i < tChunks.count ? tChunks[i] : []
                let body = try JSONSerialization.data(withJSONObject: ["memories": m, "tasks": t, "finish": i == rounds - 1] as [String: Any])
                let status: Int, data: Data
                do { (status, data) = try await LocalBrain.send("POST", "api/import", body, to: base, timeout: 300) }
                catch { throw failed("Lost the connection to the server partway. Try again: it picks up where it stopped.") }
                guard status == 200 else {
                    let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
                    throw failed(message.map { String($0.prefix(300)) } ?? (status == 413
                        ? "The server turned away a batch as too large."
                        : "The server couldn't take your Brain (error \(status)). Try again in a minute."))
                }
                sent += m.count + t.count
            }
            steps[.send] = true

            // 4. Check it all arrived
            steps[.check] = false
            let after: BrainServer.Account
            do { after = try await BrainServer.account(dashboard) } catch { throw failed(error.localizedDescription) }
            let ids = try await serverIds(base)
            guard after.counts.memories == memories.count, after.counts.tasks == tasks.count,
                  ids.memories == memoryIds, ids.tasks == taskIds else {
                throw failed("The server has \(after.counts.memories) memories and \(after.counts.tasks) to-dos, but your Brain has \(memories.count) and \(tasks.count). Try again, or ask the person who runs the server.")
            }
            steps[.check] = true

            // 5. Switch: keep the Supabase addresses for Switch Back, then use the server's
            steps[.switchOver] = false
            MoveRecord.keepSupabase()
            guard Keychain.get("supabase-connector-dashboard") == supabase else {
                throw failed("Couldn't keep your Supabase addresses in the Keychain. Quit Brain, open it again, and try once more.")
            }
            BrainServer.save(s.connectors)
            guard Keychain.get("connector-dashboard") == dashboard else {
                _ = MoveRecord.switchBack()
                throw failed("Couldn't save the server's addresses in the Keychain. Quit Brain, open it again, and try once more.")
            }
            MoveRecord.movedAt = .now
            session = nil
            moved = (memories.count, tasks.count)
            steps[.switchOver] = true

            claudeCode = await SetupModel.connectClaudeCode() ?? "Claude Code now uses the server. Restart it to pick up the change."
            stage = .done
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Every memory and to-do id the server's Brain has.
    private func serverIds(_ base: URL) async throws -> (memories: Set<Int>, tasks: Set<Int>) {
        do {
            let (ms, md) = try await LocalBrain.send("GET", "api/memories", nil, to: base)
            let (ts, td) = try await LocalBrain.send("GET", "api/tasks?show=all", nil, to: base)
            guard ms == 200, ts == 200,
                  let m = (try JSONSerialization.jsonObject(with: md) as? [String: Any])?["memories"] as? [[String: Any]],
                  let t = (try JSONSerialization.jsonObject(with: td) as? [String: Any])?["tasks"] as? [[String: Any]] else {
                throw BrainError.server("shape")
            }
            return (Set(m.compactMap { $0["id"] as? Int }), Set(t.compactMap { $0["id"] as? Int }))
        } catch {
            throw failed("Couldn't check what's on the server. Try again in a minute.")
        }
    }
}

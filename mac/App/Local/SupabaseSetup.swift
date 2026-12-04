// Sets up a Brain on the user's own free Supabase account, the same steps as setup.sh:
// a project, the database (supabase/schema.sql), the connector (supabase/functions/brain/index.ts)
// and a key each for Claude, ChatGPT, Perplexity and this app. Both files ship inside the app.
//
// The Supabase access token the user pastes is used only during setup and is never saved.
import CryptoKit
import Foundation
import Observation

struct SupabaseAPI: Sendable {
    var token: String

    struct Org: Decodable, Hashable { var id: String; var slug: String?; var name: String }
    struct Project: Decodable, Hashable, Identifiable {
        var id: String
        var ref: String?
        var name: String
        var region: String?
        var status: String?
        var key: String { ref ?? id }
    }

    func call(_ method: String, _ path: String, json: Any? = nil, timeout: TimeInterval = 60) async throws -> Data {
        var req = URLRequest(url: URL(string: "https://api.supabase.com" + path)!, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return try await send(req)
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch {
            throw SetupError("Can't reach Supabase. Check your internet connection and try again.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return data }
        let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
        switch status {
        case 401: throw SetupError("Supabase didn't accept that access token. Make a new one and paste it again.")
        case 402: throw SetupError(msg ?? "Your Supabase plan has no room for another project. Pause or delete one, or use one you have.")
        case 400 where (msg ?? "").lowercased().contains("limit"):
            throw SetupError("Supabase says you've reached your project limit. Pause or delete a project in Supabase, or go Back and use one you have.")
        default: throw SetupError("Supabase said: \(msg ?? "error \(status)")")
        }
    }

    func orgs() async throws -> [Org] { try JSONDecoder().decode([Org].self, from: try await call("GET", "/v1/organizations")) }
    func projects() async throws -> [Project] { try JSONDecoder().decode([Project].self, from: try await call("GET", "/v1/projects")) }
    func project(_ ref: String) async throws -> Project {
        try JSONDecoder().decode(Project.self, from: try await call("GET", "/v1/projects/\(ref)"))
    }

    func createProject(name: String, org: Org, region: String, password: String) async throws -> Project {
        let data = try await call("POST", "/v1/projects", json: [
            "name": name, "organization_slug": org.slug ?? org.id, "region": region, "db_pass": password,
        ])
        return try JSONDecoder().decode(Project.self, from: data)
    }

    @discardableResult
    func query(_ ref: String, _ sql: String) async throws -> Data {
        try await call("POST", "/v1/projects/\(ref)/database/query", json: ["query": sql], timeout: 120)
    }

    func deployConnector(_ ref: String, source: Data) async throws {
        let boundary = "brain-\(UUID().uuidString)"
        var body = Data()
        func part(_ name: String, filename: String? = nil, type: String, _ content: Data) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"".utf8))
            if let filename { body.append(Data("; filename=\"\(filename)\"".utf8)) }
            body.append(Data("\r\nContent-Type: \(type)\r\n\r\n".utf8))
            body.append(content)
            body.append(Data("\r\n".utf8))
        }
        let meta = try JSONSerialization.data(withJSONObject: ["entrypoint_path": "index.ts", "name": "brain", "verify_jwt": false])
        part("metadata", type: "application/json", meta)
        part("file", filename: "index.ts", type: "application/typescript", source)
        body.append(Data("--\(boundary)--\r\n".utf8))
        var req = URLRequest(url: URL(string: "https://api.supabase.com/v1/projects/\(ref)/functions/deploy?slug=brain")!,
                             timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        _ = try await send(req)
    }
}

struct SetupError: LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

@Observable @MainActor
final class SetupModel {
    enum Stage { case welcome, token, project, running, claude, done, existing, server }
    enum Step: String, CaseIterable { case project, database, connector, keys, check }

    var stage: Stage = .welcome
    var token = ""
    var orgs: [SupabaseAPI.Org] = []
    var projects: [SupabaseAPI.Project] = []
    var useNew = true
    var picked: String?
    var region = SetupModel.guessRegion()
    var busy = false
    var error: String?
    var steps: [Step: Bool] = [:]       // false = running, true = finished
    var waitingNote: String?
    var existingAddress = ""
    var serverAddress = ""
    var serverName = ""
    var serverPassword = ""
    private var createdRef: String?

    static let regions: [(String, String)] = [
        ("us-east-1", "US East (Virginia)"), ("us-east-2", "US East (Ohio)"), ("us-west-1", "US West (California)"),
        ("us-west-2", "US West (Oregon)"), ("ca-central-1", "Canada"), ("sa-east-1", "South America (São Paulo)"),
        ("eu-west-1", "Ireland"), ("eu-west-2", "London"), ("eu-west-3", "Paris"), ("eu-central-1", "Frankfurt"),
        ("eu-north-1", "Stockholm"), ("ap-south-1", "Mumbai"), ("ap-southeast-1", "Singapore"),
        ("ap-southeast-2", "Sydney"), ("ap-northeast-1", "Tokyo"), ("ap-northeast-2", "Seoul"),
    ]

    static func guessRegion() -> String {
        let tz = TimeZone.current.identifier
        if tz.hasPrefix("America/Los_Angeles") || tz.hasPrefix("America/Vancouver") { return "us-west-1" }
        if tz.hasPrefix("America/Sao_Paulo") || tz.hasPrefix("America/Argentina") { return "sa-east-1" }
        if tz.hasPrefix("America/") { return "us-east-1" }
        if tz.hasPrefix("Europe/London") || tz.hasPrefix("Europe/Dublin") { return "eu-west-2" }
        if tz.hasPrefix("Europe/") { return "eu-central-1" }
        if tz.hasPrefix("Asia/Kolkata") { return "ap-south-1" }
        if tz.hasPrefix("Asia/Tokyo") { return "ap-northeast-1" }
        if tz.hasPrefix("Asia/Seoul") { return "ap-northeast-2" }
        if tz.hasPrefix("Australia/") { return "ap-southeast-2" }
        if tz.hasPrefix("Asia/") { return "ap-southeast-1" }
        return "us-east-1"
    }

    var activeProjects: Int { projects.filter { $0.status == "ACTIVE_HEALTHY" }.count }

    private var api: SupabaseAPI { SupabaseAPI(token: token.trimmingCharacters(in: .whitespacesAndNewlines)) }

    // MARK: Steps the user sees

    func checkToken() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            orgs = try await api.orgs()
            projects = try await api.projects()
            if orgs.isEmpty { throw SetupError("Your Supabase account has no organisation yet. Make one at supabase.com, then try again.") }
            useNew = true
            stage = .project
        } catch { self.error = error.localizedDescription }
    }

    func run() async {
        stage = .running; error = nil; steps = [:]
        do {
            // 1. The project
            steps[.project] = false
            let ref: String
            if useNew, let made = createdRef {
                ref = made          // Try Again: keep using the project this setup already made
            } else if useNew {
                let p = try await api.createProject(name: "ai-brain", org: orgs[0], region: region,
                                                    password: Self.randomKey(24))
                ref = p.key
                createdRef = ref
            } else {
                guard let picked else { throw SetupError("Pick a project first.") }
                ref = picked
            }
            UserDefaults.standard.set(ref, forKey: "brainProject")
            waitingNote = "Supabase is starting your project. This usually takes 1 to 3 minutes."
            var healthy = false
            for _ in 0..<60 {
                if try await api.project(ref).status == "ACTIVE_HEALTHY" { healthy = true; break }
                try await Task.sleep(for: .seconds(6))
            }
            guard healthy else { throw SetupError("Supabase is still starting your project. Wait a minute and click Try Again.") }
            waitingNote = nil
            steps[.project] = true

            // 2. The database (a new database can take a moment to accept queries)
            steps[.database] = false
            let schema = try bundled("supabase/schema.sql")
            var tries = 0
            while true {
                do { try await api.query(ref, String(decoding: schema, as: UTF8.self)); break }
                catch { tries += 1; if tries >= 8 { throw error }; try await Task.sleep(for: .seconds(10)) }
            }
            steps[.database] = true

            // 3. The connector
            steps[.connector] = false
            try await api.deployConnector(ref, source: try bundled("supabase/functions/brain/index.ts"))
            steps[.connector] = true

            // 4. Keys (kept from an earlier run on the same project)
            steps[.keys] = false
            let base = "https://\(ref).supabase.co/functions/v1/brain/"
            var rows: [String] = []
            for label in ["claude", "chatgpt", "perplexity", "dashboard"] {
                var url = Keychain.get("connector-\(label)") ?? ""
                if !url.hasPrefix(base) {
                    url = base + Self.randomKey(32) + "/mcp"
                    Keychain.set("connector-\(label)", url, label: "Brain connector (\(label))")
                }
                let key = String(url.dropFirst(base.count).dropLast(4))
                let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
                rows.append("('\(hash)', '\(label)')")
            }
            try await api.query(ref, "insert into public.brain_keys (key_hash, label) values " + rows.joined(separator: ", ")
                                + " on conflict (key_hash) do nothing;")
            steps[.keys] = true

            // 5. Check the connector answers
            steps[.check] = false
            var ok = false
            for _ in 0..<20 {
                if (try? await LocalBrain.shared.handle("GET", "api/memories", nil)) != nil { ok = true; break }
                try await Task.sleep(for: .seconds(5))
            }
            guard ok else { throw SetupError("Your connector didn't answer yet. Wait a minute and click Try Again.") }
            steps[.check] = true
            token = ""   // not needed any more
            stage = .claude
        } catch is CancellationError {
        } catch {
            waitingNote = nil
            self.error = error.localizedDescription
        }
    }

    /// Someone who runs a Brain Server gave the user a name and password: sign in, keep the four addresses.
    func signInToServer() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        guard let server = BrainServer.address(serverAddress) else {
            error = "Type the server's address, like mybrain.example.com."
            return
        }
        do {
            let s = try await BrainServer.signIn(server, name: serverName, password: serverPassword)
            BrainServer.save(s.connectors)
            guard Keychain.get("connector-dashboard") == s.connectors["dashboard"] else {
                throw SetupError("Couldn't save your addresses in the Keychain. Quit Brain, open it again, and sign in once more.")
            }
            serverPassword = ""
            stage = .claude
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// For people who already ran setup.sh, or use a Brain Server: paste the dashboard (or any) connector address.
    func useExisting() async {
        busy = true; error = nil
        defer { busy = false }
        let url = existingAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.wholeMatch(of: /https:\/\/[a-z0-9]+\.supabase\.co\/functions\/v1\/brain\/[A-Za-z0-9_-]{20,}\/mcp/) != nil
                || BrainServer.isServer(url) else {
            error = "Paste a connector address: it starts with https:// and ends with /mcp."
            return
        }
        let old = Keychain.get("connector-dashboard")
        Keychain.set("connector-dashboard", url, label: "Brain connector (dashboard)")
        if (try? await LocalBrain.shared.handle("GET", "api/memories", nil)) == nil {
            Keychain.set("connector-dashboard", old, label: "Brain connector (dashboard)")
            // A Brain Server only lets this app in with its own (dashboard) key, which only sign-in hands out.
            error = BrainServer.isServer(url)
                ? "That address is for one AI only, so this app can't use it. Go Back, choose Use a Brain Server, and sign in with your name and password."
                : "That address didn't answer. Check you copied all of it."
            return
        }
        existingAddress = ""
        stage = .claude
    }

    private func bundled(_ path: String) throws -> Data {
        guard let url = Bundle.main.resourceURL?.appending(path: path), let d = try? Data(contentsOf: url) else {
            throw SetupError("This copy of the app is missing \(path). Build it again from the repo.")
        }
        return d
    }

    static func randomKey(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return Data(b).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Adds the Brain to the user's Claude Code, so it can remember things in any project.
    nonisolated static func connectClaudeCode() async -> String? {
        await Task.detached { connectClaudeCodeNow() }.value
    }

    nonisolated private static func connectClaudeCodeNow() -> String? {
        #if DEBUG
        // Test runs must never change the real Claude Code's settings.
        if TestStore.on { return "Test run: Claude Code was left alone." }
        #endif
        guard let exe = ClaudeEngine.claudeCodePath(), let url = Keychain.get("connector-claude") else {
            return "Claude Code isn't installed on this Mac."
        }
        func run(_ args: [String]) -> Int32 {
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return -1 }
            p.waitUntilExit()
            return p.terminationStatus
        }
        _ = run(["mcp", "remove", "--scope", "user", "ai-brain"])
        return run(["mcp", "add", "--scope", "user", "--transport", "http", "ai-brain", url]) == 0
            ? nil : "Claude Code didn't accept it. Try again from Settings."
    }
}

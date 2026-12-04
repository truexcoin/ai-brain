// The Brain plugin for Perplexity: the brain-memory skill (bundled from ../perplexity) plus an mcp.json
// holding the "perplexity" connector address, zipped for Plugins > Add custom > Upload plugin or skill.
// Same contents as tools/perplexity_plugin.py.
//
// The zip holds a connector key, so it is readable only by the user, and the folder it's built in is
// deleted straight away. Brains set up before Perplexity was added have no "perplexity" key: makeKey
// adds one with a Supabase access token that is used once and never saved. A Brain Server gives every
// sign-in a "perplexity" address, so there it's never needed.
import CryptoKit
import Foundation

enum PerplexityPlugin {
    static let fileName = "Brain-for-Perplexity.zip"

    static var address: String? { Keychain.get("connector-perplexity") }

    /// Writes the plugin to `dest` (replacing what's there) with permissions 0600.
    static func save(address: String, to dest: URL) async throws {
        guard let source = Bundle.main.resourceURL?.appending(path: "perplexity"),
              FileManager.default.fileExists(atPath: source.appending(path: "plugin.json").path) else {
            throw SetupError("This copy of the app is missing the Perplexity plugin. Build it again from the repo.")
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "brain-perplexity-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        let plugin = work.appending(path: "plugin")
        try fm.createDirectory(at: plugin, withIntermediateDirectories: false)
        try fm.copyItem(at: source.appending(path: "plugin.json"), to: plugin.appending(path: "plugin.json"))
        try fm.copyItem(at: source.appending(path: "skills"), to: plugin.appending(path: "skills"))
        let mcp = ["mcpServers": ["brain": ["type": "http", "url": address]]]
        let json = try JSONSerialization.data(withJSONObject: mcp, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (json + Data("\n".utf8)).write(to: plugin.appending(path: "mcp.json"))

        let zip = work.appending(path: fileName)
        let status = try await Task.detached { () throws -> Int32 in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            // No --keepParent: plugin.json sits at the top of the zip, where Perplexity looks for it.
            p.arguments = ["-c", "-k", "--norsrc", "--noextattr", plugin.path, zip.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }.value
        guard status == 0 else { throw SetupError("Couldn't make the zip. Try again.") }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)

        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: zip, to: dest)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
    }

    /// Adds a "perplexity" key to this Brain and saves its address, only once Supabase has it.
    @MainActor static func makeKey(token: String) async throws -> String {
        // A Brain Server hands out a Perplexity address at sign-in: nothing to make.
        if BrainServer.inUse {
            if let address { return address }
            throw SetupError("Your server gives Perplexity its own address when you sign in. Sign out of the server in Settings, then sign in again.")
        }
        guard let dashboard = Keychain.get("connector-dashboard"),
              let m = dashboard.firstMatch(of: /^https:\/\/([a-z0-9]+)\.supabase\.co\/functions\/v1\/brain\//) else {
            throw SetupError("This Mac doesn't have your Brain's address. Sign in again, then try once more.")
        }
        let ref = String(m.1)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SetupError("Paste a Supabase access token first.") }
        let key = SetupModel.randomKey(32)
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        try await SupabaseAPI(token: token).query(ref, "insert into public.brain_keys (key_hash, label) values ('\(hash)', 'perplexity');")
        let url = "https://\(ref).supabase.co/functions/v1/brain/\(key)/mcp"
        Keychain.set("connector-perplexity", url, label: "Brain connector (perplexity)")
        return url
    }
}

// Import from another AI: reads a ChatGPT or Claude data export (the .zip, or conversations.json from
// inside it), or the reply to the dashboard's import prompt, and turns it into memories to choose from.
//
// Exports are read on this Mac. Only the user's own messages (plus any saved memories or custom
// instructions in the export) go to Claude, newest first and capped, to pick out lasting facts.
// Nothing is saved to the Brain until the user clicks Import.
import Foundation
import Observation

struct ImportItem: Identifiable, Hashable {
    let id = UUID()
    var topic: String
    var memory: String
    var secret = false
    var dupe = false
    var chosen = true
    var sent = false
    var from: String?               // the site a fact came from, for facts read from linked pages
}

/// What was found in an export, before Claude reads it.
struct ChatDigest: Sendable {
    var app: String                 // "ChatGPT", "Claude" or "your file"
    var conversations = 0
    var used = 0
    var oldestUsed: Date?
    var parts: [String] = []        // each one Claude request
    var links: [URL] = []           // web links in the user's own messages, newest first
    var files = 0                   // documents in the parts (from a folder), as <file> blocks
}

enum ChatImportError: LocalizedError {
    case unreadable, empty, tooBig
    var errorDescription: String? {
        switch self {
        case .unreadable: "Brain can't read that file. Choose the .zip your export email linked to, or conversations.json from inside it."
        case .empty: "No chats or memories found in that file."
        case .tooBig: "That file is too big to read (over 1 GB)."
        }
    }
}

enum ChatImport {
    static let partSize = 180_000      // characters of chat per Claude request
    static let maxParts = 3            // so one import uses at most 3 of the day's Claude requests
    static let messageCap = 1_500

    // MARK: Reading files

    /// Reads a file the user chose. Returns either ready items (a pasted-reply file) or a digest for Claude.
    static func read(_ url: URL, existing: Set<String>) throws -> (items: [ImportItem]?, digest: ChatDigest?) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 1_000_000_000 else { throw ChatImportError.tooBig }
        if url.pathExtension.lowercased() == "zip" { return (nil, try readZip(url)) }
        guard let data = try? Data(contentsOf: url), !data.prefix(8192).contains(0) else { throw ChatImportError.unreadable }
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let digest = digest(conversations: json, memories: [], instructions: nil) { return (nil, digest) }
        }
        let text = String(decoding: data, as: UTF8.self)
        let items = parseReply(text, existing: existing)
        if !items.isEmpty { return (items, nil) }
        // Plain notes (a copied memory page, say): let Claude read them as they are.
        let squashed = squash(text)
        guard squashed.count >= 20 else { throw ChatImportError.empty }
        return (nil, ChatDigest(app: "your file", parts: [String(squashed.prefix(partSize))],
                                links: LinkReader.pick(LinkReader.links(in: text))))
    }

    private static func readZip(_ zip: URL) throws -> ChatDigest {
        let (conversations, memories) = try exportContents(zip)
        guard let digest = digest(conversations: conversations, memories: memories, instructions: nil) else {
            throw ChatImportError.empty
        }
        return digest
    }

    /// The chats and saved memories inside an export .zip.
    static func exportContents(_ zip: URL) throws -> (conversations: [Any], memories: [String]) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "brain-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Only the chats and any saved memories come out of the zip; account details (user.json and
        // the like) are never unpacked.
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/unzip")
        p.arguments = ["-qq", "-o", "-j", zip.path, "conversations*.json", "*/conversations*.json",
                       "*memor*.json", "*/*memor*.json", "-d", dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { throw ChatImportError.unreadable }
        p.waitUntilExit()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        guard !files.isEmpty else { throw ChatImportError.unreadable }
        var conversations: [Any] = [], memories: [String] = []
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size < 1_000_000_000, let d = try? Data(contentsOf: f),
                  let json = try? JSONSerialization.jsonObject(with: d) else { continue }
            if f.lastPathComponent.lowercased().contains("memor") {
                collectStrings(json, into: &memories)
            } else if let list = json as? [Any] {
                conversations += list
            }
        }
        return (conversations, memories)
    }

    private static func collectStrings(_ v: Any, into out: inout [String]) {
        switch v {
        case let s as String: let t = squash(s); if t.count >= 12 { out.append(t) }
        case let a as [Any]: for x in a { collectStrings(x, into: &out) }
        case let d as [String: Any]:
            for (k, x) in d where !["uuid", "id", "created_at", "updated_at", "account_uuid"].contains(k) { collectStrings(x, into: &out) }
        default: break
        }
    }

    // MARK: Chats to text

    private struct Chat { var date: Date?; var title: String; var said: [String] }

    /// Understands ChatGPT's and Claude's conversations.json. Returns nil if it's neither.
    static func digest(conversations json: Any, memories: [String], instructions: String?, maxParts: Int = maxParts) -> ChatDigest? {
        let list = json as? [Any] ?? []
        var chats: [Chat] = [], app = "", custom: (Double, String)?
        let iso = ISO8601DateFormatter(), isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for case let c as [String: Any] in list {
            if let mapping = c["mapping"] as? [String: Any] {                     // ChatGPT
                app = "ChatGPT"
                var said: [(Double, String)] = []
                for case let node as [String: Any] in mapping.values {
                    guard let m = node["message"] as? [String: Any],
                          (m["author"] as? [String: Any])?["role"] as? String == "user" || (m["content"] as? [String: Any])?["content_type"] as? String == "user_editable_context",
                          let content = m["content"] as? [String: Any] else { continue }
                    let t = m["create_time"] as? Double ?? 0
                    if content["content_type"] as? String == "user_editable_context" {
                        let text = [content["user_profile"], content["user_instructions"]].compactMap { $0 as? String }.joined(separator: " ")
                        if !text.isEmpty, t >= (custom?.0 ?? -1) { custom = (t, text) }
                        continue
                    }
                    let parts = (content["parts"] as? [Any] ?? []).compactMap { $0 as? String }.joined(separator: " ")
                    if !parts.isEmpty { said.append((t, parts)) }
                }
                guard !said.isEmpty else { continue }
                let date = (c["update_time"] as? Double ?? c["create_time"] as? Double).map { Date(timeIntervalSince1970: $0) }
                chats.append(Chat(date: date, title: c["title"] as? String ?? "", said: said.sorted { $0.0 < $1.0 }.map(\.1)))
            } else if let messages = c["chat_messages"] as? [Any] {               // Claude
                app = "Claude"
                var said: [String] = []
                for case let m as [String: Any] in messages where m["sender"] as? String == "human" {
                    var text = m["text"] as? String ?? ""
                    if text.isEmpty {
                        text = (m["content"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["text"] as? String }.joined(separator: " ")
                    }
                    if !text.isEmpty { said.append(text) }
                }
                guard !said.isEmpty else { continue }
                let stamp = (c["updated_at"] as? String) ?? (c["created_at"] as? String) ?? ""
                chats.append(Chat(date: isoFrac.date(from: stamp) ?? iso.date(from: stamp), title: c["name"] as? String ?? "", said: said))
            }
        }
        guard !chats.isEmpty || !memories.isEmpty else { return nil }
        if app.isEmpty { app = memories.isEmpty ? "your file" : "Claude" }

        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        var result = ChatDigest(app: app, conversations: chats.count)
        var current = ""
        var first = ""
        if !memories.isEmpty {
            first += "<saved_memories>\n" + memories.prefix(400).map { "- " + String($0.prefix(messageCap)) }.joined(separator: "\n") + "\n</saved_memories>\n\n"
        }
        if let custom = (instructions ?? custom?.1).map(squash), !custom.isEmpty {
            first += "<custom_instructions>\n" + String(custom.prefix(4000)) + "\n</custom_instructions>\n\n"
        }
        current = first
        let newestFirst = chats.sorted(by: { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) })
        result.links = LinkReader.pick(newestFirst.flatMap { chat in chat.said.reversed().flatMap(LinkReader.links(in:)) })
        for chat in newestFirst {
            var block = "## " + squash(chat.title).prefix(120) + (chat.date.map { " (" + day.string(from: $0) + ")" } ?? "") + "\n"
            for m in chat.said {
                let t = squash(m)
                if t.count >= 3 { block += "- " + String(t.prefix(messageCap)) + "\n" }
            }
            block += "\n"
            if current.count + block.count > partSize, !current.isEmpty {
                result.parts.append(current)
                current = ""
                if result.parts.count == maxParts { break }
            }
            current += String(block.prefix(partSize))
            result.used += 1
            if let d = chat.date { result.oldestUsed = min(result.oldestUsed ?? d, d) }
        }
        if !current.isEmpty, result.parts.count < maxParts { result.parts.append(current) }
        return result.parts.isEmpty ? nil : result
    }

    // MARK: A pasted reply

    private static let secret = try! NSRegularExpression(
        pattern: #"(sk-[a-z0-9]{8,}|api[_ -]?key|password|passcode|\bpin\b|-----begin|\b(?:\d[ -]?){13,19}\b|\b\d{3}-\d{2}-\d{4}\b)"#,
        options: [.caseInsensitive])

    static func looksSecret(_ s: String) -> Bool {
        secret.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    static func squash(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    static func cleanTopic(_ t: String) -> String {
        let kept = t.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " _-".unicodeScalars.contains($0) }
        let s = squash(String(String.UnicodeScalarView(kept)))
        return s.isEmpty ? "general" : String(s.prefix(40))
    }

    /// Turns raw facts into choosable items: cleaned, de-duplicated, secrets and known ones marked.
    static func items(_ raw: [(topic: String, memory: String)], existing: Set<String>, from: [String?] = []) -> [ImportItem] {
        var seen = Set<String>(), out: [ImportItem] = []
        for (n, (topic, memory)) in raw.enumerated() {
            let m = squash(memory)
            guard (4...2000).contains(m.count), seen.insert(m.lowercased()).inserted else { continue }
            let isSecret = looksSecret(m), dupe = existing.contains(m.lowercased())
            out.append(ImportItem(topic: cleanTopic(topic), memory: m, secret: isSecret, dupe: dupe, chosen: !isSecret && !dupe,
                                  from: n < from.count ? from[n] : nil))
            if out.count == 150 { break }
        }
        return out
    }

    /// The same reading as the dashboard: the JSON block the prompt asks for, or one fact per line.
    static func parseReply(_ text: String, existing: Set<String>) -> [ImportItem] {
        var raw: [(String, String)] = []
        var body = text
        if let r = text.range(of: #"```(?:json)?\s*([\s\S]*?)```"#, options: [.regularExpression, .caseInsensitive]) {
            body = String(text[r]).replacingOccurrences(of: #"^```(?:json)?"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: "```", with: "")
        }
        if let a = body.firstIndex(of: "["), let b = body.lastIndex(of: "]"), a < b,
           let arr = try? JSONSerialization.jsonObject(with: Data(body[a...b].utf8)) as? [Any] {
            for o in arr {
                if let s = o as? String { raw.append(("general", s)) }
                else if let d = o as? [String: Any],
                        let m = (d["memory"] ?? d["fact"] ?? d["content"] ?? d["text"]) as? String {
                    raw.append(((d["topic"] ?? d["category"]) as? String ?? "general", m))
                }
            }
        }
        if raw.isEmpty {
            for var line in text.components(separatedBy: .newlines) {
                line = line.replacingOccurrences(of: #"^\s*(?:[-*•]|\d+[.)])\s*"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("```") { continue }
                if let m = line.firstMatch(of: /^\[([^\]]{1,40})\]\s*(.+)$/) { raw.append((String(m.1), String(m.2))) }
                else if let m = line.firstMatch(of: /^\*{0,2}([A-Za-z][\w -]{0,39})\*{0,2}:\s+(.{6,})$/) { raw.append((String(m.1), String(m.2))) }
                else if (12...400).contains(line.count), line.hasSuffix(".") || line.hasSuffix("!") { raw.append(("general", line)) }
            }
        }
        return items(raw, existing: existing)
    }

    static func prompt(topics: [String]) -> String {
        let base = ["identity", "preference", "person", "family", "project", "goal", "school", "work", "hobby", "health"]
        var all: [String] = []
        for t in topics + base where !all.contains(t) { all.append(t) }
        return """
        I'm moving what you know about me into my personal memory, called my Brain, which all of my AI assistants share.

        Please list every lasting fact you know or remember about me, from your saved memories, my custom instructions and our past conversations. Include:
        - who I am (name, age, where I live, school or work)
        - the people in my life and how I know them
        - my projects, goals, hobbies and interests
        - how I like you to answer me (tone, length, format)
        - anything else you'd want to know to help me well

        Rules:
        - One fact per item, written as one short sentence (under 300 characters) in the third person, starting with my name if you know it (for example: "Jordan plays bass in a band.").
        - Only things that will stay true for months. Skip one-off details from single chats.
        - Never include passwords, API keys, account or card numbers, or other secrets.
        - Give each fact a short lowercase topic. Use these when they fit: \(all.prefix(16).joined(separator: ", ")).

        Reply with only a JSON code block in exactly this shape, and nothing else:
        ```json
        [
          {"topic": "identity", "memory": "Jordan is 17 and lives in Portland."},
          {"topic": "preference", "memory": "Jordan wants short, direct answers."}
        ]
        ```
        """
    }
}

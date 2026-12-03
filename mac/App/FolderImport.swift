// Import from files and folders: walks what the user dropped or chose, reads the documents in it on
// this Mac, and packs their text (newest first, capped) into at most `ChatImport.maxParts` Claude requests.
//
// Safety limits: never follows symlinks or aliases; skips hidden files and folders, junk folders
// (.git, node_modules, build…), anything that looks like a secret (by name, or a key in the text),
// binaries and media, and files over 25 MB; looks at no more than 2,000 files. File text is untrusted:
// it only ever goes to Claude as data.
import Foundation
import PDFKit
import AppKit

struct FolderBatch: Sendable {
    var digest = ChatDigest(app: "your files")
    var replies: [(topic: String, memory: String)] = []   // facts from pasted-reply files, no Claude needed
    var read = 0
    var big = 0, secret = 0, link = 0, unreadable = 0
    var didntFit = 0
    var capped = false
    var skippedNames: [String] = []                          // "name (reason)", for the test harness

    var skipped: Int { big + secret + link + unreadable }

    /// "Read 118 files (skipped 9: 2 too big, 3 secret-looking, 4 unreadable)."
    var note: String {
        var s = "Read \(read) \(read == 1 ? "file" : "files")"
        if skipped > 0 {
            let why = [big > 0 ? "\(big) too big" : nil, secret > 0 ? "\(secret) secret-looking" : nil,
                       link > 0 ? "\(link) \(link == 1 ? "link" : "links") not followed" : nil,
                       unreadable > 0 ? "\(unreadable) unreadable" : nil].compactMap { $0 }.joined(separator: ", ")
            s += " (skipped \(skipped): \(why))"
        }
        s += ". "
        if didntFit > 0 { s += "\(didntFit) older \(didntFit == 1 ? "file didn't" : "files didn't") fit, so Claude read the newest. " }
        if capped { s += "Stopped looking after \(FolderImport.maxFiles.formatted()) files. " }
        return s
    }
}

enum FolderImport {
    static let maxFiles = 2_000
    static let maxBytes = 25_000_000
    static let perFile = 8_000

    enum Kind { case zip, export, json, text, html, rich, pdf }

    private struct Found { var url: URL; var name: String; var modified: Date; var size: Int; var kind: Kind }

    private static let junk: Set<String> = [".git", "node_modules", "build", "deriveddata", "pods", ".venv", "venv",
                                            "__pycache__", "library", ".build", ".trash"]
    private static let secretDirs: Set<String> = [".ssh", ".aws", ".gnupg"]
    private static let ownKeys: Set<String> = ["connector-url.txt", "my-connectors.txt", "brain.env", ".dashboard-key", ".brain-key"]

    static func kind(_ name: String) -> Kind? {
        let n = name.lowercased(), ext = (n as NSString).pathExtension
        if ext == "json" { return n.hasPrefix("conversations") ? .export : .json }
        switch ext {
        case "zip": return .zip
        case "txt", "md", "markdown", "csv", "log": return .text
        case "html", "htm": return .html
        case "rtf", "rtfd", "doc", "docx", "odt": return .rich
        case "pdf": return .pdf
        default: return nil
        }
    }

    /// Names (and folders) that likely hold passwords or keys. Never read.
    static func looksSecret(_ url: URL) -> Bool {
        if url.pathComponents.contains(where: { secretDirs.contains($0.lowercased()) }) { return true }
        let n = url.lastPathComponent.lowercased(), ext = (n as NSString).pathExtension
        if ownKeys.contains(n) { return true }
        if n.hasPrefix(".env") || n.hasSuffix(".env") || n.hasPrefix("id_rsa") || n.hasPrefix("id_ed25519")
            || n.hasPrefix("id_ecdsa") || n.hasPrefix("credential") || n.contains("keychain") || n.contains("password") { return true }
        return ["pem", "key", "p12", "pfx", "kdbx", "keystore", "jks", "sqlite", "sqlite3", "db",
                "sqlite-wal", "sqlite-shm", "db-wal", "db-shm"].contains(ext)
    }

    /// Keys and private key blocks inside a file's text.
    private static let secretText = try! NSRegularExpression(
        pattern: #"(-----BEGIN [A-Z ]*PRIVATE KEY-----|\bsk-[A-Za-z0-9_-]{20,}|\bAKIA[0-9A-Z]{16}\b|\bgh[pousr]_[A-Za-z0-9]{30,}|\bxox[abpr]-[A-Za-z0-9-]{10,})"#)

    private static func hasSecret(_ s: String) -> Bool {
        secretText.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// True when the dropped item should go through this reader rather than the single-file one.
    static func needsBatch(_ urls: [URL]) -> Bool {
        guard urls.count == 1, let u = urls.first else { return true }
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey])
        if v?.isSymbolicLink == true || v?.isAliasFile == true || looksSecret(u) { return true }
        if v?.isDirectory == true { return true }
        switch kind(u.lastPathComponent) {
        case .html, .rich, .pdf: return true
        default: return false
        }
    }

    // MARK: Walking

    private static let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey,
                                                 .isHiddenKey, .fileSizeKey, .contentModificationDateKey]

    private static func scan(_ roots: [URL], into b: inout FolderBatch) -> [Found] {
        var found: [Found] = [], seen = 0
        func skip(_ name: String, _ why: String, _ count: inout Int) {
            count += 1
            if b.skippedNames.count < 100 { b.skippedNames.append("\(name) (\(why))") }
        }
        func consider(_ u: URL, _ name: String, _ v: URLResourceValues) {
            if looksSecret(u) { skip(name, "secret-looking", &b.secret); return }
            guard let k = kind(u.lastPathComponent) else { skip(name, "not a document", &b.unreadable); return }
            let size = v.fileSize ?? 0
            // Chat exports are often big (they carry images); only the chats come out of them.
            let cap = (k == .export || k == .zip) ? 1_000_000_000 : maxBytes
            if size > cap { skip(name, "too big", &b.big); return }
            found.append(Found(url: u, name: name, modified: v.contentModificationDate ?? .distantPast, size: size, kind: k))
        }
        for root in roots {
            if Task.isCancelled { break }
            let top = root.lastPathComponent
            guard let v = try? root.resourceValues(forKeys: Set(keys)) else { skip(top, "unreadable", &b.unreadable); continue }
            if v.isSymbolicLink == true || v.isAliasFile == true { skip(top, "link", &b.link); continue }
            if v.isDirectory != true || (v.isPackage == true && root.pathExtension.lowercased() == "rtfd") {
                consider(root, top, v); continue
            }
            if looksSecret(root) { skip(top, "secret-looking", &b.secret); continue }
            let base = root.standardizedFileURL.pathComponents
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                         options: [.skipsPackageDescendants], errorHandler: { _, _ in true }) else { continue }
            for case let u as URL in e {
                if Task.isCancelled { break }
                if seen >= maxFiles { b.capped = true; break }
                guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
                let parts = u.standardizedFileURL.pathComponents
                let name = ([top] + (parts.starts(with: base) ? Array(parts.dropFirst(base.count)) : [u.lastPathComponent])).joined(separator: "/")
                let file = u.lastPathComponent
                let hidden = file.hasPrefix(".") || v.isHidden == true
                if v.isSymbolicLink == true || v.isAliasFile == true {
                    if !hidden { skip(name, "link", &b.link) }
                    continue
                }
                if v.isDirectory == true && !(v.isPackage == true && u.pathExtension.lowercased() == "rtfd") {
                    if v.isPackage == true { if !hidden { skip(name, "not a document", &b.unreadable) }; continue }
                    if hidden || junk.contains(file.lowercased()) { e.skipDescendants() }
                    continue
                }
                if looksSecret(u) { seen += 1; skip(name, "secret-looking", &b.secret); continue }
                if hidden { continue }
                seen += 1
                consider(u, name, v)
            }
        }
        return found.sorted { $0.modified > $1.modified }
    }

    // MARK: Reading

    /// Reads everything the user dropped. `progress(done, total)` is called as documents are read.
    static func read(_ roots: [URL], progress: @escaping @Sendable (Int, Int) async -> Void) async -> FolderBatch {
        var b = FolderBatch()
        let access = roots.map { $0.startAccessingSecurityScopedResource() }
        defer { for (u, a) in zip(roots, access) where a { u.stopAccessingSecurityScopedResource() } }
        let found = scan(roots, into: &b)
        await progress(0, found.count)
        func skip(_ f: Found, _ why: String) {
            if why == "secret-looking" { b.secret += 1 } else { b.unreadable += 1 }
            if b.skippedNames.count < 100 { b.skippedNames.append("\(f.name) (\(why))") }
        }

        // Chat exports first.
        var conversations: [Any] = [], memories: [String] = [], docs: [Found] = []
        for f in found {
            if Task.isCancelled { return b }
            switch f.kind {
            case .zip:
                guard isExport(f.url) else { skip(f, "not a chat export"); continue }
                if let (c, m) = try? ChatImport.exportContents(f.url) { conversations += c; memories += m; b.read += 1 }
                else { skip(f, "unreadable") }
            case .export:
                if let d = try? Data(contentsOf: f.url), let list = (try? JSONSerialization.jsonObject(with: d)) as? [Any],
                   let first = list.first as? [String: Any], first["mapping"] != nil || first["chat_messages"] != nil {
                    conversations += list; b.read += 1
                } else { docs.append(f) }
            default: docs.append(f)
            }
        }
        var parts: [String] = []
        if !conversations.isEmpty || !memories.isEmpty,
           let d = ChatImport.digest(conversations: conversations, memories: memories, instructions: nil,
                                     maxParts: docs.isEmpty ? ChatImport.maxParts : ChatImport.maxParts - 1) {
            b.digest = d
            parts = d.parts
        }

        // Then documents, newest first, until the requests are full.
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        var current = "", links: [URL] = []
        for (i, f) in docs.enumerated() {
            if Task.isCancelled { return b }
            await progress(i + 1, docs.count)
            guard let raw = text(of: f) else { skip(f, "unreadable"); continue }
            if hasSecret(raw) { skip(f, "secret-looking"); continue }
            if f.kind == .json, let r = replyFacts(raw) { b.replies += r; b.read += 1; continue }
            let body = ChatImport.squash(raw)
            guard body.count >= 20 else { skip(f, "empty"); continue }
            let safe = String(body.prefix(perFile)).replacingOccurrences(of: "</?file", with: "‹file", options: [.regularExpression, .caseInsensitive])
            let name = f.name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "<", with: "‹").prefix(300)
            let block = "<file name=\"\(name)\" modified=\"\(day.string(from: f.modified))\">\n\(safe)\n</file>\n\n"
            if !current.isEmpty, current.count + block.count > ChatImport.partSize {
                if parts.count + 1 >= ChatImport.maxParts { b.didntFit = docs.count - i; break }
                parts.append(current); current = ""
            }
            current += block
            b.read += 1
            b.digest.files += 1
            links += LinkReader.links(in: String(raw.prefix(200_000)))
        }
        if !current.isEmpty { parts.append(current) }
        b.digest.parts = parts
        b.digest.links = LinkReader.pick(b.digest.links + links)
        if b.digest.conversations == 0 { b.digest.app = "your files" }
        return b
    }

    /// A ChatGPT or Claude export has conversations.json at its top or one folder down.
    private static func isExport(_ zip: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/unzip")
        p.arguments = ["-Z1", zip.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { line in
            let parts = line.split(separator: "/")
            guard parts.count <= 2, let last = parts.last?.lowercased() else { return false }
            return last.hasPrefix("conversations") && last.hasSuffix(".json")
        }
    }

    /// Only the reply shape (a list of {"topic", "memory"}), so an ordinary JSON file isn't mistaken for one.
    private static func replyFacts(_ text: String) -> [(topic: String, memory: String)]? {
        guard let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String: Any]], !list.isEmpty else { return nil }
        var out: [(topic: String, memory: String)] = []
        for d in list {
            guard let m = d["memory"] as? String else { return nil }
            out.append((d["topic"] as? String ?? "general", m))
        }
        return out
    }

    private static func text(of f: Found) -> String? {
        switch f.kind {
        case .text, .json, .export:
            guard let d = try? Data(contentsOf: f.url) else { return nil }
            return decode(d)
        case .html:
            guard let d = try? Data(contentsOf: f.url), let s = decode(d.prefix(2_000_000)) else { return nil }
            let (title, body) = LinkReader.readable(s)
            return title.isEmpty ? body : title + "\n" + body
        case .rich:
            let types: [String: NSAttributedString.DocumentType] = ["rtf": .rtf, "rtfd": .rtfd, "doc": .docFormat,
                                                                   "docx": .officeOpenXML, "odt": .openDocument]
            guard let t = types[f.url.pathExtension.lowercased()],
                  let a = try? NSAttributedString(url: f.url, options: [.documentType: t], documentAttributes: nil) else { return nil }
            return a.string
        case .pdf:
            guard let doc = PDFDocument(url: f.url), !doc.isLocked else { return nil }
            var s = ""
            for i in 0..<doc.pageCount {
                s += (doc.page(at: i)?.string ?? "") + "\n"
                if s.count > perFile * 3 { break }
            }
            return s
        case .zip: return nil
        }
    }

    /// Text in UTF-8, UTF-16 (with a byte-order mark) or Latin-1. Nil for binary data.
    private static func decode(_ d: Data) -> String? {
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) { return String(data: d, encoding: .utf16) }
        if d.prefix(8192).contains(0) { return nil }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }
}

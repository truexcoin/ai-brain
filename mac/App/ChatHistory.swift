// Ask's chat history, kept on this Mac only: ~/Library/Application Support/Brain/chats.json, readable
// only by the user. It holds questions and answers (which quote memories), so Disconnect This Mac
// deletes it. At most `limit` chats; the oldest go first.
import Foundation

struct SavedChat: Codable, Identifiable, Hashable {
    struct Turn: Codable, Hashable {
        var question: String
        var answer: String
        var thinking: String
        var cut: Bool
    }
    var id: UUID
    var title: String
    var updated: Date
    var turns: [Turn]
}

enum ChatHistory {
    static let limit = 100

    private static var file: URL? {
        #if DEBUG
        if let f = ProcessInfo.processInfo.environment["BRAIN_TEST_CHATS"] { return URL(filePath: f) }
        #endif
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appending(path: "Brain/chats.json")
    }

    static func load() -> [SavedChat] {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return ((try? d.decode([SavedChat].self, from: data)) ?? []).sorted { $0.updated > $1.updated }
    }

    static func save(_ chats: [SavedChat]) {
        guard let file else { return }
        let fm = FileManager.default
        let dir = file.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(Array(chats.prefix(limit))) else { return }
        // Written to a private temp file first, so the history is never left half-written or readable by others.
        let tmp = dir.appending(path: ".chats-\(UUID().uuidString).json")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmp.path, file.path) != 0 { try? fm.removeItem(at: tmp) }
    }

    static func erase() {
        guard let file else { return }
        try? FileManager.default.removeItem(at: file)
    }
}

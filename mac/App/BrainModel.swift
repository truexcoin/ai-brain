// Memories, search and Ask, natively. The 3D map is the dashboard's own map in a web view
// (?embed shows the map alone); MapBridge keeps it in step with the native lists both ways.
import AppKit
import Foundation
import Observation
import WebKit

/// Start every chat with: the memories the user pins, or every memory.
enum StartWith: String, Codable, CaseIterable, Sendable {
    case core, everything
}

/// GET and PATCH api/settings.
struct StartSetting: Decodable, Sendable {
    var start: StartWith
}

struct Memory: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var content: String
    var category: String
    var source: String
    var created_at: String?
    var updated_at: String?
    /// Pinned to Core: what every AI loads first. Older connectors leave it out (nil).
    var pinned: Bool?

    var isPinned: Bool { pinned == true }

    /// "ChatGPT", "Claude Code", "Import"…
    var sourceName: String {
        switch source.lowercased() {
        case "chatgpt": "ChatGPT"
        case "perplexity": "Perplexity"
        case "claude-code": "Claude Code"
        case "mac": "Mac"
        default: source.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    var savedDate: Date? {
        (updated_at ?? created_at).flatMap { ISO8601DateFormatter.brain.date(from: $0) }
    }
}

extension ISO8601DateFormatter {
    static let brain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

struct ChatTurn: Identifiable, Hashable {
    enum State: Hashable { case thinking, writing, done, failed(String) }
    let id = UUID()
    var question: String
    var thinking = ""
    var answer = ""
    var state: State = .thinking
    var cut = false
}

/// A round of Questions: 5 questions from Claude on one area of the user's life.
struct QuestionRound: Identifiable, Equatable {
    struct Question: Identifiable, Equatable { var id: Int; var text: String; var why: String }
    var id: String
    var topic: String
    var title: String
    var questions: [Question]

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let id = d["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        topic = d["topic"] as? String ?? "general"
        title = d["title"] as? String ?? topic.capitalized
        questions = (d["questions"] as? [[String: Any]] ?? []).compactMap { q in
            guard let i = q["id"] as? Int, let t = q["text"] as? String else { return nil }
            return Question(id: i, text: t, why: q["why"] as? String ?? "")
        }
        if questions.isEmpty { return nil }
    }
}

/// A Mirror reading: up to 5 blunt insights about the user, each backed by notes.
struct MirrorReading: Equatable {
    struct Insight: Identifiable, Equatable {
        var id: Int                 // its place in the reading
        var headline: String, detail: String, change: String, memory: String
        var ids: [Int]
        var status: String          // "", "kept" or "rejected"
        var memoryId: Int
    }
    var id: String
    var when: Date?
    var insights: [Insight]

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let id = d["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        when = (d["when"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        insights = (d["insights"] as? [[String: Any]] ?? []).enumerated().compactMap { n, i in
            guard let h = i["headline"] as? String else { return nil }
            return Insight(id: n, headline: h, detail: i["detail"] as? String ?? "", change: i["change"] as? String ?? "",
                           memory: i["memory"] as? String ?? "", ids: i["ids"] as? [Int] ?? [],
                           status: i["status"] as? String ?? "", memoryId: i["memoryId"] as? Int ?? 0)
        }
        if insights.isEmpty { return nil }
    }
}

/// The portrait at the top of the You pane: Claude's plain summary of the whole Brain.
struct Portrait: Equatable {
    struct Part: Identifiable, Equatable {
        var id: String { title }
        var title: String           // "who", "now" or "changed"
        var text: String
        var ids: [Int]
        var heading: String {
            switch title {
            case "who": "Who you are"
            case "now": "What you're working on"
            default: "What's changed lately"
            }
        }
    }
    var headline: String
    var parts: [Part]
    var fingerprint: String
    var when: Date?

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let h = d["headline"] as? String, !h.isEmpty else { return nil }
        headline = h
        fingerprint = d["fingerprint"] as? String ?? ""
        when = (d["when"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        parts = (d["parts"] as? [[String: Any]] ?? []).compactMap { p in
            guard let t = p["title"] as? String, let x = p["text"] as? String else { return nil }
            return Part(title: t, text: x, ids: p["ids"] as? [Int] ?? [])
        }
        if parts.isEmpty { return nil }
    }
}

/// A memory a round of Questions saved or improved.
struct LearnedFact: Identifiable, Equatable {
    let id = UUID()
    var updated: Bool
    var memoryID: Int
    var content: String
    var category: String
}

/// Same colours as the dashboard's map (web/app.js colorOf).
enum TopicColor {
    static let palette: [String: String] = [
        "person": "#ff5fa8", "project": "#5b8cff", "cars": "#ff9a3c", "preference": "#a77bff", "tennis": "#b6ff3c",
        "sport": "#4dff8f", "tech": "#2ff0d8", "identity": "#ffd84a", "school": "#3fd6ff", "music": "#ff4f6d",
        "health": "#6bff6b", "family": "#f39bff", "work": "#8fb8ff", "money": "#ffe94a", "goal": "#ff8a7a",
        "career": "#9da8ff", "test": "#94a3b8", "general": "#cfd8e6", "hobby": "#ffb25c",
    ]

    static func hex(_ cat: String) -> String {
        if let h = palette[cat] { return h }
        var h = 0
        for u in cat.unicodeScalars { h = (h * 31 + Int(u.value)) % 360 }
        let s = 0.85, l = 0.70
        let c = (1 - abs(2 * l - 1)) * s, x = c * (1 - abs((Double(h) / 60).truncatingRemainder(dividingBy: 2) - 1)), m = l - c / 2
        let (r, g, b): (Double, Double, Double) = switch h {
        case 0..<60: (c, x, 0)
        case 60..<120: (x, c, 0)
        case 120..<180: (0, c, x)
        case 180..<240: (0, x, c)
        case 240..<300: (x, 0, c)
        default: (c, 0, x)
        }
        return String(format: "#%02x%02x%02x", Int(((r + m) * 255).rounded()), Int(((g + m) * 255).rounded()), Int(((b + m) * 255).rounded()))
    }
}

@Observable @MainActor
final class BrainModel {
    var memories: [Memory] = []
    var links: [(Int, Int, Double)] = []
    var loaded = false
    var error: String?

    var selected: Int? {
        didSet { if !fromMap { bridge.select(selected) } }
    }
    var topic: String? {
        didSet {
            if topic != oldValue { bridge.topic(topic); selected = nil }
            if topic != nil { coreOnly = false }
        }
    }
    /// The Core filter: only the pinned memories, in the order every AI loads them.
    var coreOnly = false {
        didSet { if coreOnly, topic != nil { topic = nil } }
    }
    var query = "" {
        didSet { if query != oldValue { scheduleSearch() } }
    }
    var results: [Int: Double]?
    var searching = false

    var chat: [ChatTurn] = []
    var asking = false
    var chats: [SavedChat] = ChatHistory.load()     // past Ask chats on this Mac, newest first
    private(set) var chatID: UUID?                  // the saved chat `chat` belongs to
    // Tidy
    var tidyItems: [TidySuggestion] = []
    var tidying = false
    var tidyRan = false
    var tidyError: String?
    var tidyNote: String?           // what Apply All did
    var applyingAll = false
    // Tidy Everything. What the last run changed stays in memory on this Mac until the app quits, for Undo.
    var tidyAllBusy = false
    var tidyAllStatus: String?
    var tidyAllChanges: [TidyChange] = []
    var claudeLeft: Int?
    // Questions. The answers stay in memory on this Mac until they're sent, and are never saved here.
    var qRound: QuestionRound?
    var qAnswers: [Int: String] = [:]
    var qIndex = 0
    var qAnswered = 0
    var qLearned = 0
    var qRounds = 0
    var qLoading = false            // Claude is writing a round
    var qSaving = false             // Claude is turning answers into memories
    var qError: String?
    var qLearnedNow: [LearnedFact]? // what the round just sent saved
    var questionsOpen = false
    // Mirror
    var mReading: MirrorReading?
    var mIndex = 0
    var mDone = false               // the end card of a reading
    var mReadings = 0
    var mKept = 0
    var mRejected = 0
    var mLoading = false            // Claude is reading the Brain
    var mJudging = false            // That's Me or Not Me is on its way
    var mError: String?
    var mirrorOpen = false
    // You: the portrait and what Questions has covered
    var portrait: Portrait?
    var portraitLoading = false
    var portraitError: String?
    private var portraitTried = false   // the automatic portrait runs at most once per session
    var qTopics: [String] = []

    let bridge = MapBridge()
    private var fromMap = false
    private var searchTask: Task<Void, Never>?
    private var askTask: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var api: BrainAPI { BrainAPI(token: Keychain.token ?? "") }

    init() {
        bridge.onSelect = { [weak self] id in
            guard let self else { return }
            self.fromMap = true
            self.selected = id
            self.fromMap = false
        }
    }

    func start(session: @escaping () async -> HTTPCookie?) {
        bridge.start(session: session)
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.load()
                await self?.loadSettings()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func stop() {
        poll?.cancel()
        askTask?.cancel()
        searchTask?.cancel()
        memories = []; links = []; chat = []; chatID = nil; selected = nil; loaded = false; coreOnly = false; startWith = nil; startSeq += 1
        chats = ChatHistory.load()      // empty after Disconnect This Mac
        query = ""; results = nil; topic = nil; claudeLeft = nil; asking = false; searching = false
        qRound = nil; qAnswers = [:]; qIndex = 0; qAnswered = 0; qLearned = 0; qRounds = 0
        qError = nil; qLearnedNow = nil; questionsOpen = false
        mReading = nil; mIndex = 0; mDone = false; mReadings = 0; mKept = 0; mRejected = 0; mError = nil; mirrorOpen = false
        portrait = nil; portraitLoading = false; portraitError = nil; portraitTried = false; qTopics = []
        bridge.stop()
    }

    // MARK: Reading

    private struct MapResponse: Decodable {
        var memories: [Memory]
        var links: [[Double]]
    }

    func load() async {
        do {
            let r = try await api.decode(MapResponse.self, "GET", "api/memories")
            memories = r.memories
            links = r.links.compactMap { $0.count >= 3 ? (Int($0[0]), Int($0[1]), $0[2]) : nil }
            loaded = true
            error = nil
            if let s = selected, !memories.contains(where: { $0.id == s }) { selected = nil }
            if let t = topic, !memories.contains(where: { $0.category == t }) { topic = nil }
            if coreOnly, !pinsSupported { coreOnly = false }
        } catch {
            self.error = error.localizedDescription
        }
    }

    var topics: [(name: String, count: Int)] {
        Dictionary(grouping: memories, by: \.category).map { ($0.key, $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    /// The list beside the map: the topic or Core filter, then search results best first, else newest first
    /// (Core: oldest first, the order every AI loads them in).
    var visible: [Memory] {
        var list = topic.map { t in memories.filter { $0.category == t } } ?? memories
        if coreOnly { list = list.filter(\.isPinned) }
        if let results {
            list = list.filter { results[$0.id] != nil }.sorted { (results[$0.id] ?? 0) > (results[$1.id] ?? 0) }
        } else if coreOnly {
            list.sort(by: Self.loadOrder)
        } else {
            list.sort { ($0.updated_at ?? "") > ($1.updated_at ?? "") }
        }
        return list
    }

    // MARK: Core

    /// The connector's memories carry `pinned` (older Supabase connectors don't: then pinning is hidden).
    var pinsSupported: Bool { memories.contains { $0.pinned != nil } }

    static let coreLimit = 6000
    static func loadOrder(_ a: Memory, _ b: Memory) -> Bool {
        (a.created_at ?? "", a.id) < (b.created_at ?? "", b.id)
    }

    /// What every AI loads first: the pinned memories, oldest first. Insights never load first.
    var core: [Memory] { memories.filter { $0.isPinned && $0.category != "insight" }.sorted(by: Self.loadOrder) }

    /// The core's size, and how many pins fit under the cap (AIs stop at the first one that won't).
    var coreSize: (count: Int, chars: Int, fit: Int) {
        var chars = 0, fit = 0, full = false
        let list = core
        for m in list {
            chars += m.content.count
            if !full && chars <= Self.coreLimit { fit += 1 } else { full = true }
        }
        return (list.count, chars, fit)
    }

    /// Pin to Core or Unpin. Doesn't change when the memory was last edited.
    func setPinned(_ m: Memory, _ on: Bool) async throws {
        _ = try await api.request("PATCH", "api/memories/\(m.id)", body: ["pinned": on])
        await load()
        bridge.reload()
    }

    // MARK: Start every chat with

    /// What a no-query recall gives every AI. nil until it's known, and for an older connector that
    /// answers 404: then the setting is hidden.
    var startWith: StartWith?
    private var startSeq = 0      // a change made while a read is out wins over that read

    func loadSettings() async {
        let seq = startSeq
        do {
            let s = try await api.decode(StartSetting.self, "GET", "api/settings")
            if seq == startSeq { startWith = s.start }
        } catch let e as BrainError where e.isNotFound {
            if seq == startSeq { startWith = nil }
        } catch {}   // offline or a hiccup: keep what was showing
    }

    /// Changes it on the Brain (PATCH api/settings) and shows what the Brain now holds.
    func setStart(_ s: StartWith) async throws {
        startSeq += 1
        let seq = startSeq
        do {
            let r = try await api.decode(StartSetting.self, "PATCH", "api/settings", body: ["start": s.rawValue])
            if seq == startSeq { startWith = r.start }
        } catch let e as BrainError where e.isNotFound {
            if seq == startSeq { startWith = nil }
            throw e
        }
    }

    func memory(_ id: Int?) -> Memory? { id.flatMap { i in memories.first { $0.id == i } } }

    /// The memories joined to this one on the map, closest first.
    func connected(to id: Int) -> [(Memory, Double)] {
        links.compactMap { a, b, s -> (Memory, Double)? in
            let other = a == id ? b : b == id ? a : nil
            return other.flatMap { o in memory(o).map { ($0, s) } }
        }
        .sorted { $0.1 > $1.1 }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            results = nil
            searching = false
            bridge.search("")
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.searching = true
            defer { if !Task.isCancelled { self.searching = false } }
            struct R: Decodable { struct Hit: Decodable { var id: Int; var score: Double }; var results: [Hit] }
            let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? ""
            let r = try? await self.api.decode(R.self, "GET", "api/search?q=\(encoded)")
            guard !Task.isCancelled else { return }
            guard let r else {
                self.results = [:]
                self.error = "Search didn't work. Check your connection and try again."
                return
            }
            self.results = Dictionary(r.results.map { ($0.id, $0.score) }, uniquingKeysWith: max)
            self.bridge.search(q)
        }
    }

    // MARK: Changing

    func tidy() async {
        guard !tidying else { return }
        tidying = true; tidyError = nil; tidyNote = nil; tidyItems = []
        do {
            try await api.stream("api/tidy", body: [:]) { ev in
                switch ev["t"] as? String {
                case "start": self.claudeLeft = ev["left"] as? Int
                case "result":
                    self.tidyItems = (ev["suggestions"] as? [[String: Any]] ?? []).compactMap(TidySuggestion.init)
                case "error": self.tidyError = Self.claudeError(ev["code"] as? String)
                default: break
                }
            }
        } catch BrainError.server(let code) {
            tidyError = Self.claudeError(code)
        } catch {
            tidyError = error.localizedDescription
        }
        tidyRan = true
        tidying = false
        if UserDefaults.standard.bool(forKey: "tidyAutoApply"), !tidyItems.isEmpty { await applyAll() }
    }

    func apply(_ s: TidySuggestion) async throws {
        try await send(s)
        tidyItems.removeAll { $0.id == s.id }
        await load()
        bridge.reload()
    }

    /// A merge keeps the first note: if a note merged away was pinned, the kept one takes the pin.
    private func carryPin(_ s: TidySuggestion, _ body: inout [String: Any?]) {
        guard s.kind == "merge", pinsSupported, memory(s.ids.first)?.isPinned == false,
              s.ids.dropFirst().contains(where: { memory($0)?.isPinned == true }) else { return }
        body["pinned"] = true
    }

    private func send(_ s: TidySuggestion) async throws {
        switch s.kind {
        case "merge", "update":
            var body: [String: Any?] = ["content": s.content, "category": s.category]
            carryPin(s, &body)
            _ = try await api.request("PATCH", "api/memories/\(s.ids[0])", body: body)
            for id in s.ids.dropFirst() { _ = try await api.request("DELETE", "api/memories/\(id)") }
        default:
            for id in s.ids { _ = try await api.request("DELETE", "api/memories/\(id)") }
        }
    }

    /// Memories that applying these suggestions removes (merged away or forgotten).
    static func removes(_ list: [TidySuggestion]) -> Int {
        list.reduce(0) { $0 + ($1.kind == "merge" ? $1.ids.count - 1 : $1.kind == "forget" ? $1.ids.count : 0) }
    }

    /// Applies every suggestion in order. One that touches a memory an earlier one already changed, or
    /// one that's gone, is skipped and stays in the list, since Claude wrote it before that change.
    func applyAll() async {
        guard !applyingAll, !tidyItems.isEmpty else { return }
        applyingAll = true; tidyError = nil; tidyNote = nil
        defer { applyingAll = false }
        var touched = Set<Int>(), done: [TidySuggestion] = [], skipped = 0, failed = 0
        for s in tidyItems {
            let usable = (s.kind == "forget" || !s.content.isEmpty) && s.ids.allSatisfy { memory($0) != nil }
            guard usable, touched.isDisjoint(with: s.ids) else { skipped += 1; continue }
            touched.formUnion(s.ids)
            do { try await send(s); done.append(s) } catch { failed += 1 }
        }
        let ids = Set(done.map(\.id))
        tidyItems.removeAll { ids.contains($0.id) }
        await load()
        bridge.reload()
        var parts = ["Applied \(done.count) of \(done.count + skipped + failed)"]
        let removed = Self.removes(done)
        if removed > 0 { parts.append("removed \(removed) \(removed == 1 ? "memory" : "memories")") }
        if skipped > 0 { parts.append("\(skipped) left because an earlier change touched the same memories") }
        if failed > 0 { parts.append("\(failed) didn't go through") }
        tidyNote = parts.joined(separator: ", ") + "."
    }

    // MARK: Tidy Everything

    static let tidyRounds = 5

    /// Rounds of Tidy over the whole Brain (up to 40 changes each), applied straight away, until Claude
    /// finds nothing more or 5 rounds have run. Each round is 1 Claude request.
    func tidyEverything() async {
        guard !tidyAllBusy, !tidying, !applyingAll else { return }
        tidyAllBusy = true; tidyAllStatus = nil; tidyError = nil; tidyNote = nil; tidyItems = []
        defer { tidyAllBusy = false }
        let from = memories.count
        var changes: [TidyChange] = [], failed = 0, problem: String?
        for round in 1...Self.tidyRounds {
            tidyAllStatus = round == 1
                ? "Round 1 of up to \(Self.tidyRounds): Claude is reading all \(from) memories. This can take a few minutes."
                : "Round \(round) of up to \(Self.tidyRounds): \(changes.count) \(changes.count == 1 ? "change" : "changes") so far. Claude is checking for more."
            var found: [TidySuggestion]?
            do {
                try await api.stream("api/tidy", body: ["all": true]) { ev in
                    switch ev["t"] as? String {
                    case "start": self.claudeLeft = ev["left"] as? Int
                    case "result": found = (ev["suggestions"] as? [[String: Any]] ?? []).compactMap(TidySuggestion.init)
                    case "error": problem = Self.claudeError(ev["code"] as? String)
                    default: break
                    }
                }
            } catch BrainError.server(let code) {
                problem = Self.claudeError(code)
            } catch {
                problem = error.localizedDescription
            }
            guard problem == nil, let found else { if problem == nil { problem = Self.claudeError(nil) }; break }
            if found.isEmpty { break }
            tidyAllStatus = "Round \(round): making \(found.count) \(found.count == 1 ? "change" : "changes")…"
            let r = await applyRound(found, into: &changes)
            failed += r.failed
            await load()
            bridge.reload()
            if r.done == 0 { break }
        }
        tidyAllChanges = changes
        tidyAllStatus = Self.tidyAllReport(changes, from: from, to: memories.count, error: problem, failed: failed)
    }

    /// Applies one round. A suggestion touching a memory an earlier one already changed waits for the next round.
    private func applyRound(_ found: [TidySuggestion], into changes: inout [TidyChange]) async -> (done: Int, failed: Int) {
        var touched = Set<Int>(), done = 0, failed = 0
        for s in found {
            let before = s.ids.compactMap { memory($0) }
            guard before.count == s.ids.count, touched.isDisjoint(with: s.ids),
                  s.kind == "forget" || !s.content.isEmpty else { continue }
            touched.formUnion(s.ids)
            var change = TidyChange(kind: s.kind, reason: s.reason,
                                    before: before.map { .init(id: $0.id, content: $0.content, category: $0.category) })
            if s.kind != "forget" {
                let after = TidyChange.Note(id: s.ids[0], content: s.content, category: s.category.isEmpty ? before[0].category : s.category)
                var body: [String: Any?] = ["content": after.content, "category": after.category]
                carryPin(s, &body)
                do { _ = try await api.request("PATCH", "api/memories/\(after.id)", body: body) }
                catch { failed += 1; continue }
                change.after = after
            }
            for id in s.kind == "forget" ? s.ids : Array(s.ids.dropFirst()) {
                do { _ = try await api.request("DELETE", "api/memories/\(id)"); change.deleted.append(id) } catch { failed += 1 }
            }
            if change.after != nil || !change.deleted.isEmpty { changes.append(change); done += 1 }
        }
        return (done, failed)
    }

    static func tidyAllReport(_ changes: [TidyChange], from: Int, to: Int, error: String?, failed: Int) -> String {
        var text: String
        if changes.isEmpty {
            text = error ?? "Your Brain is already tidy. Nothing to change."
        } else {
            let merged = changes.filter { $0.kind == "merge" }.count
            let updated = changes.filter { $0.kind == "update" }.count
            let forgot = changes.filter { $0.kind == "forget" }.reduce(0) { $0 + $1.deleted.count }
            var parts: [String] = []
            if merged > 0 { parts.append("merged \(merged) \(merged == 1 ? "set" : "sets") of notes") }
            if updated > 0 { parts.append("reworded or moved \(updated)") }
            if forgot > 0 { parts.append("forgot \(forgot)") }
            text = "\(error == nil ? "Done." : "Stopped early.") Claude \(parts.joined(separator: ", ")). You have \(to) \(to == 1 ? "memory" : "memories") now (\(from) before)."
            if let error { text += " " + error }
        }
        if failed > 0 { text += " \(failed) \(failed == 1 ? "change" : "changes") didn't go through." }
        return text
    }

    /// Puts back what the last Tidy Everything changed, newest change first. A note edited since is left
    /// as it is. Forgotten and merged-away notes are saved again, with new ids.
    func undoTidyEverything() async {
        guard !tidyAllBusy, !tidyAllChanges.isEmpty else { return }
        tidyAllBusy = true
        defer { tidyAllBusy = false }
        tidyAllStatus = "Putting your memories back the way they were…"
        await load()
        var live = Dictionary(memories.map { ($0.id, ($0.content, $0.category)) }, uniquingKeysWith: { a, _ in a })
        var remap: [Int: Int] = [:]
        var restored = 0, skipped = 0, failed = 0
        func saveAgain(_ n: TidyChange.Note) async {
            switch await add(n.content, category: n.category) {
            case .saved(let id): remap[n.id] = id; live[id] = (n.content, n.category); restored += 1
            case .dupe: restored += 1
            case .failed: failed += 1
            }
        }
        for i in tidyAllChanges.indices.reversed() where !tidyAllChanges[i].undone {
            let c = tidyAllChanges[i], failedBefore = failed
            if let after = c.after {
                let keep = c.before[0], id = remap[keep.id] ?? keep.id
                if let cur = live[id] {
                    if cur != (after.content, after.category) { skipped += 1 }
                    else {
                        do {
                            _ = try await api.request("PATCH", "api/memories/\(id)", body: ["content": keep.content, "category": keep.category])
                            live[id] = (keep.content, keep.category); restored += 1
                        } catch { failed += 1 }
                    }
                } else { await saveAgain(keep) }
            }
            for b in c.before where c.deleted.contains(b.id) { await saveAgain(b) }
            if failed == failedBefore { tidyAllChanges[i].undone = true }
        }
        await load()
        bridge.reload()
        if failed == 0 { tidyAllChanges = [] }
        var text = "Put back \(restored) \(restored == 1 ? "note" : "notes")."
        if skipped > 0 { text += " \(skipped) you edited since \(skipped == 1 ? "was" : "were") left as you wrote \(skipped == 1 ? "it" : "them")." }
        if failed > 0 { text += " \(failed) couldn't be put back. Check your connection and click Undo again." }
        tidyAllStatus = text
    }

    enum Saved { case saved(Int), dupe, failed }

    /// For imports: saves one memory without reloading; call `load()` once at the end.
    func add(_ content: String, category: String) async -> Saved {
        struct R: Decodable { var id: Int }
        do {
            let r = try await api.decode(R.self, "POST", "api/memories", body: ["content": content, "category": category])
            return .saved(r.id)
        } catch BrainError.server("duplicate") {
            return .dupe
        } catch {
            return .failed
        }
    }

    func finishImport() async {
        await load()
        bridge.reload()
    }

    func remember(_ content: String, category: String) async throws -> Int {
        struct R: Decodable { var id: Int }
        // With no topic, leave it out (the Brain files it under "general"); sending null is refused.
        let topic = category.trimmingCharacters(in: .whitespaces)
        var body: [String: Any?] = ["content": content]
        if !topic.isEmpty { body["category"] = topic }
        let r = try await api.decode(R.self, "POST", "api/memories", body: body)
        await load()
        bridge.reload()
        selected = r.id
        return r.id
    }

    func edit(_ m: Memory, content: String, category: String, pinned: Bool? = nil) async throws {
        var body: [String: Any?] = [:]
        if content != m.content { body["content"] = content }
        if category != m.category { body["category"] = category }
        if let pinned, pinned != m.isPinned { body["pinned"] = pinned }
        guard !body.isEmpty else { return }
        _ = try await api.request("PATCH", "api/memories/\(m.id)", body: body)
        await load()
        bridge.reload()
    }

    func forget(_ m: Memory) async throws {
        _ = try await api.request("DELETE", "api/memories/\(m.id)")
        selected = nil
        memories.removeAll { $0.id == m.id }
        await load()
        bridge.reload()
    }

    // MARK: Ask

    func ask(_ question: String) async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !asking else { return }
        asking = true
        let history = chat.filter { $0.state == .done }.suffix(4).map { ["q": $0.question, "a": $0.answer] }
        let turn = ChatTurn(question: String(q.prefix(600)))
        chat.append(turn)
        let id = turn.id
        // Every update looks the turn up by id: the chat can be cleared (New Chat, sign-out) mid-answer.
        func update(_ f: (inout ChatTurn) -> Void) {
            if let i = chat.firstIndex(where: { $0.id == id }) { f(&chat[i]) }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var ended = false
            do {
                try await self.api.stream("api/ask", body: ["question": turn.question, "history": Array(history)]) { ev in
                    switch ev["t"] as? String {
                    case "start": self.claudeLeft = ev["left"] as? Int
                    case "think": update { $0.thinking += ev["v"] as? String ?? "" }
                    case "text": update { $0.state = .writing; $0.answer += ev["v"] as? String ?? "" }
                    case "cut": update { $0.cut = true }
                    case "done": ended = true
                    case "error":
                        ended = true
                        update { $0.state = .failed(Self.claudeError(ev["code"] as? String)) }
                    default: break
                    }
                }
                update { t in
                    if case .failed = t.state { return }
                    if ended { t.state = .done } else if t.answer.isEmpty {
                        t.state = .failed("The answer didn't arrive. Check your connection and try again.")
                    } else { t.cut = true; t.state = .done }
                }
            } catch is CancellationError {
            } catch BrainError.server(let code) {
                update { $0.state = .failed(Self.claudeError(code)) }
            } catch {
                update { $0.state = .failed(error.localizedDescription) }
            }
            // Light up the first memory the answer cites.
            if let t = self.chat.first(where: { $0.id == id }), let first = Self.citations(in: t.answer).first {
                self.bridge.select(first)
            }
        }
        askTask = task
        await task.value
        asking = false
        saveChat()
    }

    func newChat() {
        askTask?.cancel()
        saveChat()
        chat = []
        chatID = nil
        asking = false
    }

    // MARK: Chat history

    /// Keeps the open chat's finished turns in the history.
    private func saveChat() {
        let turns = chat.filter { $0.state == .done && !$0.answer.isEmpty }
            .map { SavedChat.Turn(question: $0.question, answer: $0.answer, thinking: $0.thinking, cut: $0.cut) }
        guard !turns.isEmpty else { return }
        let id = chatID ?? UUID()
        chatID = id
        let saved = SavedChat(id: id, title: String(turns[0].question.prefix(80)), updated: Date(), turns: turns)
        chats.removeAll { $0.id == id }
        chats.insert(saved, at: 0)
        ChatHistory.save(chats)
    }

    func openChat(_ id: UUID) {
        guard let saved = chats.first(where: { $0.id == id }) else { return }
        askTask?.cancel()
        saveChat()
        asking = false
        chat = saved.turns.map { t in
            var turn = ChatTurn(question: t.question)
            turn.answer = t.answer; turn.thinking = t.thinking; turn.cut = t.cut; turn.state = .done
            return turn
        }
        chatID = id
    }

    func deleteChat(_ id: UUID) {
        chats.removeAll { $0.id == id }
        ChatHistory.save(chats)
        if chatID == id { askTask?.cancel(); chat = []; chatID = nil; asking = false }
    }

    func clearHistory() {
        chats = []
        ChatHistory.erase()
        askTask?.cancel(); chat = []; chatID = nil; asking = false
    }

    // MARK: Questions

    func loadQuestions() async {
        do {
            let d = try await api.request("GET", "api/questions")
            if let s = try JSONSerialization.jsonObject(with: d) as? [String: Any] { applyQuestions(s) }
        } catch {
            if Task.isCancelled { return }   // the pane went away mid-load: not a failure
            if qRound == nil { qError = Self.failure(error) }
        }
    }

    private func applyQuestions(_ s: [String: Any]) {
        qAnswered = s["answered"] as? Int ?? qAnswered
        qLearned = s["learned"] as? Int ?? qLearned
        qRounds = s["rounds"] as? Int ?? qRounds
        qTopics = s["topics"] as? [String] ?? qTopics
        let r = QuestionRound(s["round"])
        if r?.id != qRound?.id { qRound = r; qAnswers = [:]; qIndex = 0 }
    }

    /// Asks Claude for the next round. `skip`: the user passed on the current round's topic.
    func newRound(skip: Bool = false) async {
        guard !qLoading, !qSaving else { return }
        qLoading = true; qError = nil; qLearnedNow = nil
        defer { qLoading = false }
        var got = false
        do {
            try await api.stream("api/questions/new", body: ["skip": skip]) { ev in
                switch ev["t"] as? String {
                case "start": self.claudeLeft = ev["left"] as? Int
                case "result":
                    if let s = ev["status"] as? [String: Any] { self.applyQuestions(s) }
                    if let r = QuestionRound(ev["round"]) {
                        got = true
                        if r.id != self.qRound?.id { self.qRound = r; self.qAnswers = [:]; self.qIndex = 0 }
                    }
                case "error": self.qError = Self.claudeError(ev["code"] as? String)
                default: break
                }
            }
        } catch {
            qError = Self.failure(error)
        }
        if !got && qError == nil { qError = "The questions didn't arrive. Check your connection and try again." }
    }

    /// Sends this round's answers. Claude saves what it learns straight into the Brain.
    func submitAnswers() async {
        guard let round = qRound, !qSaving, !qLoading else { return }
        qSaving = true; qError = nil
        defer { qSaving = false }
        let answers: [[String: Any]] = round.questions.map {
            ["id": $0.id, "answer": String((qAnswers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))]
        }
        var got = false, stale = false
        do {
            try await api.stream("api/questions/answer", body: ["round": round.id, "answers": answers]) { ev in
                switch ev["t"] as? String {
                case "start": self.claudeLeft = ev["left"] as? Int
                case "result":
                    got = true
                    self.qLearnedNow = (ev["saved"] as? [[String: Any]] ?? []).compactMap { c in
                        guard let content = c["content"] as? String else { return nil }
                        return LearnedFact(updated: c["kind"] as? String == "updated", memoryID: c["id"] as? Int ?? 0,
                                           content: content, category: c["category"] as? String ?? "general")
                    }
                    self.qRound = nil; self.qAnswers = [:]; self.qIndex = 0
                    if let s = ev["status"] as? [String: Any] { self.applyQuestions(s) }
                case "error":
                    stale = ev["code"] as? String == "stale"
                    self.qError = Self.claudeError(ev["code"] as? String)
                default: break
                }
            }
        } catch BrainError.server("stale") {
            stale = true
            qError = Self.claudeError("stale")
        } catch {
            qError = Self.failure(error)
        }
        if stale {      // answered or replaced on another device: this round is gone
            qRound = nil; qAnswers = [:]; qIndex = 0
            await loadQuestions()
        } else if !got && qError == nil {
            qError = "Your answers didn't go through. Check your connection and try again."
        }
        if got && !(qLearnedNow ?? []).isEmpty {
            await load()
            bridge.reload()
        }
    }

    // MARK: Mirror

    func loadMirror() async {
        do {
            let d = try await api.request("GET", "api/mirror")
            if let s = try JSONSerialization.jsonObject(with: d) as? [String: Any] { applyMirror(s) }
        } catch {
            if Task.isCancelled { return }   // the pane went away mid-load: not a failure
            if mReading == nil { mError = Self.failure(error) }
        }
    }

    private func applyMirror(_ s: [String: Any]) {
        if let p = Portrait(s["portrait"]) { portrait = p }
        mReadings = s["readings"] as? Int ?? mReadings
        mKept = s["kept"] as? Int ?? mKept
        mRejected = s["rejected"] as? Int ?? mRejected
        let r = MirrorReading(s["reading"])
        if r?.id != mReading?.id { mReading = r; mIndex = r?.insights.firstIndex { $0.status.isEmpty } ?? 0; mDone = false }
        else if let r { mReading = r }
    }

    /// What the portrait would be written from now: the same fingerprint the server and LocalMirror keep.
    var brainFingerprint: String {
        let newest = memories.map { ($0.updated_at?.isEmpty == false ? $0.updated_at : $0.created_at) ?? "" }.max() ?? ""
        return "\(memories.count)|\(newest)"
    }

    /// No portrait yet, or the Brain changed since it was written and it's at least 12 hours old.
    var portraitDue: Bool {
        guard let p = portrait else { return true }
        let old = p.when.map { Date.now.timeIntervalSince($0) >= 12 * 3600 } ?? true
        return p.fingerprint != brainFingerprint && old
    }

    /// Writes a portrait by itself when one is due, once per session, and never when fewer than 10 of
    /// today's Claude requests are left.
    func maybePortrait() async {
        guard !portraitTried, !portraitLoading, loaded, portraitDue else { return }
        if Brain.isLocal, !ClaudeEngine.shared.on { return }
        let left = claudeLeft ?? (Brain.isLocal ? ClaudeEngine.shared.left : nil)
        if let left, left < 10 { return }
        portraitTried = true
        // Its own task, so leaving the pane doesn't cancel a portrait halfway (and waste the request).
        let t = Task { await writePortrait() }
        await t.value
    }

    /// Claude writes the portrait at the top of the You pane. 1 Claude request.
    func writePortrait() async {
        guard !portraitLoading else { return }
        portraitLoading = true; portraitError = nil
        defer { portraitLoading = false }
        var got = false
        do {
            try await api.stream("api/mirror/portrait", body: [:]) { ev in
                switch ev["t"] as? String {
                case "start": self.claudeLeft = ev["left"] as? Int
                case "result": if let p = Portrait(ev["portrait"]) { got = true; self.portrait = p }
                case "error": self.portraitError = Self.claudeError(ev["code"] as? String)
                default: break
                }
            }
        } catch {
            portraitError = Self.failure(error)
        }
        if !got && portraitError == nil { portraitError = "The portrait didn't arrive. Check your connection and try again." }
    }

    /// Opens the last reading at the first insight not yet answered.
    func openReading() {
        guard let r = mReading else { return }
        mIndex = r.insights.firstIndex { $0.status.isEmpty } ?? 0
        mDone = false; mError = nil
        mirrorOpen = true
    }

    /// Asks Claude for a new reading of the whole Brain. 1 Claude request.
    func newReading() async {
        guard !mLoading else { return }
        mLoading = true; mError = nil; mDone = false
        defer { mLoading = false }
        var got = false
        do {
            try await api.stream("api/mirror/new", body: [:]) { ev in
                switch ev["t"] as? String {
                case "start": self.claudeLeft = ev["left"] as? Int
                case "result":
                    if let s = ev["status"] as? [String: Any] { self.applyMirror(s) }
                    if let r = MirrorReading(ev["reading"]) { got = true; self.mReading = r; self.mIndex = 0 }
                case "error": self.mError = Self.claudeError(ev["code"] as? String)
                default: break
                }
            }
        } catch {
            mError = Self.failure(error)
        }
        if !got && mError == nil { mError = "The reading didn't arrive. Check your connection and try again." }
    }

    /// That's Me saves the insight as a memory; Not Me makes later readings skip it. No Claude request.
    func judge(_ index: Int, keep: Bool) async {
        guard let r = mReading, r.insights.indices.contains(index), !mJudging else { return }
        mJudging = true; mError = nil
        defer { mJudging = false }
        struct Answer: Decodable { var status: String; var memoryId: Int? }
        do {
            let a = try await api.decode(Answer.self, "POST", keep ? "api/mirror/keep" : "api/mirror/reject",
                                         body: ["reading": r.id, "index": index])
            guard mReading?.id == r.id else { return }
            mReading?.insights[index].status = a.status
            mReading?.insights[index].memoryId = a.memoryId ?? 0
            if a.status == "kept" { mKept += 1 } else { mRejected += 1 }
            advanceMirror(from: index)
            if a.status == "kept" {
                await load()
                bridge.reload()
            }
        } catch BrainError.server("stale") {
            mError = "This reading was replaced on another device. Open the new one."
            await loadMirror()
        } catch {
            mError = Self.failure(error)
        }
    }

    func advanceMirror(from index: Int) {
        guard let r = mReading else { return }
        if index >= r.insights.count - 1 { mDone = true } else { mIndex = index + 1 }
    }

    /// The message for a failed request to Claude, from either kind of Brain.
    static func failure(_ error: Error) -> String {
        switch error {
        case BrainError.server(let code): claudeError(code)
        case BrainError.dailyLimit: claudeError("daily_limit")
        case BrainError.claudeOff: claudeError("claude_off")
        default: error.localizedDescription
        }
    }

    static func citations(in text: String) -> [Int] {
        text.matches(of: /\[#(\d+)\]/).compactMap { Int($0.1) }
    }

    static func claudeError(_ code: String?) -> String {
        switch code {
        case "key": Brain.isLocal ? "Your Anthropic key isn't working. Check it in Settings." : "Claude's key on your Brain isn't working. Check it in the server's settings."
        case "no_claude_code": "Claude Code isn't installed on this Mac. Install it, or choose an API key in Settings."
        case "login": "Claude Code isn't signed in. Open Terminal, run claude, and sign in, then try again."
        case "plan_limit": "You've reached your Claude plan's limit for now. Try again later."
        case "invalid": "Ask something between 1 and 600 characters."
        case "claude_code_failed": "Claude Code didn't answer. Run claude in Terminal to check it's signed in and up to date."
        case "busy": "Claude is busy right now. Try again in a minute."
        case "refused": "Claude couldn't answer that one. Try asking another way."
        case "unreachable": "Can't reach Claude. Check your connection and try again."
        case "daily_limit": "Claude has used today's 50 requests. Ask again tomorrow."
        case "claude_off": Brain.isLocal ? "Claude is off. Choose Claude Code or an API key in Settings." : "Claude isn't set up on your Brain yet."
        case "stale": "These questions were already answered or replaced, maybe on another device. Start a new round."
        case "save_failed": "Couldn't save this to your Brain. Check your connection and try again."
        case "connector_refused": "Your Brain didn't accept this Mac's key. Check Settings."
        default: "Something went wrong. Try again."
        }
    }
}

extension BrainAPI {
    /// Server-sent events (the Ask stream): calls `onEvent` on the main actor for each event.
    @MainActor
    func stream(_ path: String, body: [String: Any], onEvent: @escaping @MainActor ([String: Any]) -> Void) async throws {
        if Brain.isLocal {
            try await LocalBrain.shared.stream(path, body: body) { ev in await MainActor.run { onEvent(ev) } }
            return
        }
        var req = URLRequest(url: Brain.server.appending(path: path), timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("1", forHTTPHeaderField: "X-Brain-Dashboard")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do { (bytes, response) = try await URLSession.shared.bytes(for: req) } catch { throw BrainError.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var data = Data()
            for try await b in bytes { data.append(b) }
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            switch (status, code) {
            case (401, _): throw BrainError.signedOut
            case (429, "daily_limit"): throw BrainError.dailyLimit
            case (503, _): throw BrainError.claudeOff
            default: throw BrainError.server(code ?? "error \(status)")
            }
        }
        for try await line in bytes.lines where line.hasPrefix("data: ") {
            if let d = line.dropFirst(6).data(using: .utf8),
               let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                onEvent(ev)
            }
        }
    }
}

// MARK: - The map

@MainActor
final class MapBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: WKWebView
    private let scheme: LocalWebScheme
    var onSelect: ((Int?) -> Void)?
    private var ready = false
    var isReady: Bool { ready }
    private var pending: [String] = []
    private var started = false

    override init() {
        let config = WKWebViewConfiguration()
        let scheme = LocalWebScheme()
        config.websiteDataStore = .default()
        config.setURLSchemeHandler(scheme, forURLScheme: LocalWebScheme.scheme)
        let controller = WKUserContentController()
        config.userContentController = controller
        #if DEBUG
        controller.addUserScript(WKUserScript(source: "window.__errs=[];addEventListener('error',e=>__errs.push(String(e.message)+' @'+(e.filename||'')+':'+(e.lineno||'')),true);addEventListener('unhandledrejection',e=>__errs.push('rejected: '+String(e.reason)));",
                                              injectionTime: .atDocumentStart, forMainFrameOnly: true))
        #endif
        webView = WKWebView(frame: .zero, configuration: config)
        self.scheme = scheme
        super.init()
        controller.add(WeakHandler(self), name: "brain")
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = NSColor(red: 0.008, green: 0.012, blue: 0.031, alpha: 1)
        webView.allowsMagnification = false
    }

    private var session: (() async -> HTTPCookie?)?
    private var generation = 0

    func start(session: @escaping () async -> HTTPCookie?) {
        guard !started else { return }
        started = true
        self.session = session
        generation += 1
        if Brain.isLocal {   // this Mac runs the Brain: the page comes from inside the app
            webView.load(URLRequest(url: LocalWebScheme.home))
            return
        }
        let gen = generation
        Task { @MainActor in
            // Reuse the stored sign-in; if the map hasn't loaded after a few seconds (signed out,
            // expired), make a fresh one and load again, once.
            let store = self.webView.configuration.websiteDataStore.httpCookieStore
            let host = Brain.server.host() ?? ""
            if !(await store.allCookies()).contains(where: { $0.domain.contains(host) && $0.name.contains("brain") }),
               let cookie = await session() {
                await store.setCookie(cookie)
            }
            await self.open(gen)
            try? await Task.sleep(for: .seconds(8))
            guard gen == self.generation, self.started, !self.ready else { return }
            if let cookie = await session() {
                await self.webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
                await self.open(gen)
            }
        }
    }

    private func open(_ gen: Int) async {
        guard gen == generation, started else { return }
        var c = URLComponents(url: Brain.server, resolvingAgainstBaseURL: false)!
        c.path = "/"
        c.query = "embed"
        webView.load(URLRequest(url: c.url!))
    }

    func stop() {
        started = false
        generation += 1
        ready = false
        pending = []
        webView.loadHTMLString("", baseURL: nil)
    }

    /// Removes the dashboard sign-in from the app's web storage (on Disconnect).
    static func forgetCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        guard let host = Brain.server.host(), !host.isEmpty else { return }
        for c in await store.allCookies() where c.domain == host || c.domain == "." + host {
            await store.deleteCookie(c)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        switch body["type"] as? String {
        case "select": onSelect?(body["id"] as? Int)
        case "loaded":
            if !ready, started {
                ready = true
                pending.forEach { webView.evaluateJavaScript($0) }
                pending = []
            }
        default: break
        }
    }

    private func call(_ js: String) {
        if ready { webView.evaluateJavaScript(js) } else { pending.append(js) }
    }

    /// A Swift string as a JavaScript string literal (JSON-escaped, so it can't break out).
    private func lit(_ s: String?) -> String {
        guard let s, let d = try? JSONSerialization.data(withJSONObject: [s]), let a = String(data: d, encoding: .utf8) else { return "null" }
        return String(a.dropFirst().dropLast())
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: MapBridge?
        init(_ t: MapBridge) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            target?.userContentController(c, didReceive: m)
        }
    }

    func select(_ id: Int?) { call("brainEmbed.select(\(id.map(String.init) ?? "null"))") }
    func topic(_ t: String?) { call("brainEmbed.topic(\(lit(t)))") }
    func search(_ q: String) { call("brainEmbed.search(\(lit(q)))") }
    func reload() { call("brainEmbed.reload()") }
    func zoom(_ f: Double) { call("brainEmbed.zoom(\(f))") }
    func reset() { call("brainEmbed.reset()") }
    func depth() { call("brainEmbed.depth()") }
    /// Where the app's panels cover the map (an older dashboard without this just ignores it).
    func insets(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
        call("brainEmbed.insets && brainEmbed.insets({left: \(Int(left)), right: \(Int(right)), top: \(Int(top)), bottom: \(Int(bottom))})")
    }

    // The map's own page only; links to other sites open in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let host = url.host() else { return .allow }
        if host == Brain.server.host() || url.scheme == LocalWebScheme.scheme { return .allow }
        if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
        return .cancel
    }
}

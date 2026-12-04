// Everything the app knows: whether this Mac is connected, the to-do list, Claude's suggestions.
// The list refreshes every 30 seconds while the app runs, so tasks Claude or ChatGPT add in a
// chat show up on their own; every change also refreshes the desktop widget.
import Foundation
import Observation
import WidgetKit

@Observable @MainActor
final class AppModel {
    // Through a website, the app needs both its key and the website's address; with no address it
    // shows the sign-in screen (which asks for one) instead of failing to reach the Brain.
    var connected = Brain.isLocal ? Keychain.get("connector-dashboard") != nil : (Keychain.token != nil && Brain.hasServer)
    var tasks: [BrainTask] = []
    var done: [BrainTask] = []
    var loaded = false
    var error: String?
    var suggestions: [TaskSuggestion] = []
    var suggesting = false
    var suggestError: String?
    var widget: WidgetData? = Shared.snapshot
    var focusAdd = 0
    var showImport = false      // the import sheet over the main window (Settings and File > Import open it)
    var pane: Pane = UserDefaults.standard.string(forKey: "pane").flatMap(Pane.init) ?? .memories {
        didSet { UserDefaults.standard.set(pane.rawValue, forKey: "pane") }
    }

    private var api: BrainAPI { BrainAPI(token: Keychain.token ?? "") }
    private var poll: Task<Void, Never>?
    private var changes = 0   // bumped by every local change, so an older refresh can't undo it

    init() {
        if connected { start() }
        watchTicks()
    }

    /// The setup screens finished: this Mac now runs the Brain itself.
    func finishLocalSetup() {
        Brain.isLocal = true
        connected = true
        start()
    }

    /// Bumped when this Mac's Brain moves (to a server, or back), so the main window reloads from the new place.
    var generation = 0

    /// This Mac's Brain moved: read the to-dos, memories and map from where it is now.
    func reconnect() {
        generation += 1
        start()
    }

    /// The widget can't reach the Brain on its own in "this Mac" mode; it saves ticks and pings the app.
    private var applyingTicks = false
    private static weak var current: AppModel?
    private static var watching = false

    private func watchTicks() {
        Self.current = self
        guard !Self.watching else { return }
        Self.watching = true
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in await AppModel.current?.applyTicks() } },
            Brain.ticksNotice as CFString, nil, .deliverImmediately)
    }

    func applyTicks() async {
        guard Brain.isLocal, connected else { return }
        let ids = Shared.pendingTicks
        guard !ids.isEmpty else { return }
        var sent = Set<Int>()
        for id in ids {
            do { try await api.setDone(id, true); sent.insert(id) } catch BrainError.server(_) { sent.insert(id) } catch {}
        }
        // Re-read: the widget may have added a tick meanwhile. Keep anything not sent (offline) for next time.
        Shared.pendingTicks = Shared.pendingTicks.filter { !sent.contains($0) }
        if sent.isEmpty { return }
        await refresh()
    }

    // MARK: Connecting

    func signIn(password: String) async throws {
        Brain.isLocal = false
        let name = Host.current().localizedName ?? "Mac"
        let pair = try await BrainAPI(token: "").decode([String: String].self, "POST", "api/app/pair",
                                                         body: ["password": password, "name": name])
        guard let app = pair["app"], let widget = pair["widget"] else { throw BrainError.server("pairing") }
        Keychain.token = app
        Shared.widgetToken = widget
        connected = true
        start()
    }

    func signOut() async {
        if Brain.isLocal {
            // Forget this Mac's copies of the connector addresses. The Brain itself is untouched.
            for k in ["claude", "chatgpt", "perplexity", "dashboard"] { Keychain.set("connector-\(k)", nil) }
            Brain.isLocal = false
        } else {
            _ = try? await api.request("POST", "api/app/unpair")
        }
        await MapBridge.forgetCookies()
        ChatHistory.erase()     // the chats quote memories from this Brain
        LocalQuestions.erase()  // the questions this Mac asked about you
        LocalMirror.erase()     // the last Mirror reading of you
        Keychain.token = nil
        Shared.widgetToken = nil
        Shared.snapshot = nil
        poll?.cancel()
        tasks = []; done = []; suggestions = []; widget = nil; loaded = false
        connected = false
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func start() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// A session cookie for the built-in dashboard view, so it opens already signed in.
    func webSession() async -> HTTPCookie? {
        if Brain.isLocal { return nil }
        guard let r = try? await api.decode(WebSession.self, "POST", "api/app/session") else { return nil }
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: r.cookie, .value: r.value, .path: "/", .domain: Brain.server.host() ?? "",
            .expires: Date.now.addingTimeInterval(TimeInterval(r.maxAge)), .init("HttpOnly"): "TRUE",
        ]
        if Brain.server.scheme == "https" { props[.secure] = "TRUE" }
        props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
        return HTTPCookie(properties: props)
    }

    private struct WebSession: Decodable { var cookie: String; var value: String; var maxAge: Int }

    // MARK: Tasks

    func refresh() async {
        if Brain.isLocal, !Shared.pendingTicks.isEmpty, !applyingTicks {
            applyingTicks = true
            defer { applyingTicks = false }
            await applyTicks()
        }
        let started = changes
        do {
            async let open = api.decode(TaskList.self, "GET", "api/tasks?show=open")
            async let finished = api.decode(TaskList.self, "GET", "api/tasks?show=done")
            let (o, f) = try await (open, finished)
            guard started == changes else { return }   // a change happened meanwhile; the next refresh catches up
            tasks = o.tasks
            done = Array(f.tasks.prefix(30))
            loaded = true
            error = nil
            await refreshWidget()
        } catch BrainError.signedOut where !Brain.isLocal {
            await signOut()
            error = BrainError.signedOut.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct TaskList: Decodable { var tasks: [BrainTask] }

    func add(title: String, due: Date?, priority: Int) async {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        await run {
            let new = try await self.api.decode(BrainTask.self, "POST", "api/tasks", body: [
                "title": String(t.prefix(300)), "due": due.map { BrainDate.day.string(from: $0) },
                "priority": priority, "source": "mac",
            ])
            self.tasks.append(new)
            self.sortTasks()
        }
    }

    func toggle(_ task: BrainTask) async {
        let now = !task.done
        changes += 1
        // Show the change at once; the server confirms it a moment later.
        if now {
            tasks.removeAll { $0.id == task.id }
            var t = task; t.done = true
            done.insert(t, at: 0)
        } else {
            done.removeAll { $0.id == task.id }
            var t = task; t.done = false
            tasks.append(t); sortTasks()
        }
        await run { try await self.api.setDone(task.id, now) }
    }

    func update(_ task: BrainTask, title: String? = nil, due: Date?? = nil, priority: Int? = nil, notes: String?? = nil) async {
        var body: [String: Any?] = [:]
        if let title { body["title"] = title }
        if let due { body["due"] = due.map { BrainDate.day.string(from: $0) } }
        if let priority { body["priority"] = priority }
        if let notes { body["notes"] = notes }
        guard !body.isEmpty else { return }
        await run {
            let t = try await self.api.decode(BrainTask.self, "PATCH", "api/tasks/\(task.id)", body: body)
            if let i = self.tasks.firstIndex(where: { $0.id == t.id }) { self.tasks[i] = t }
            self.sortTasks()
        }
    }

    func delete(_ task: BrainTask) async {
        changes += 1
        tasks.removeAll { $0.id == task.id }
        done.removeAll { $0.id == task.id }
        await run { _ = try await self.api.request("DELETE", "api/tasks/\(task.id)") }
    }

    private func sortTasks() {
        tasks.sort { a, b in
            switch (a.due, b.due) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.priority != b.priority ? a.priority > b.priority : a.id < b.id
            }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) async {
        changes += 1
        do {
            try await work()
            error = nil
            await refreshWidget()
        } catch {
            self.error = error.localizedDescription
            await refresh()
        }
    }

    // MARK: Claude

    func suggest() async {
        suggesting = true
        suggestError = nil
        defer { suggesting = false }
        do {
            struct R: Decodable { var suggestions: [TaskSuggestion] }
            let r = try await api.decode(R.self, "POST", "api/tasks/suggest", body: [:])
            suggestions = r.suggestions
            if r.suggestions.isEmpty { suggestError = "Claude has no new ideas right now. Your list already covers your goals." }
        } catch {
            suggestError = error.localizedDescription
        }
    }

    func accept(_ s: TaskSuggestion) async {
        suggestions.removeAll { $0 == s }
        await add(title: s.title, due: s.due.flatMap { BrainDate.day.date(from: $0) }, priority: s.priority)
    }

    func dismiss(_ s: TaskSuggestion) { suggestions.removeAll { $0 == s } }

    // MARK: Widget

    private func refreshWidget() async {
        guard let w = try? await api.widget() else { return }
        var a = w, b = widget
        a.at = ""; b?.at = ""
        let changed = b.map { (try? JSONEncoder().encode($0)) != (try? JSONEncoder().encode(a)) } ?? true
        widget = w
        Shared.snapshot = w
        if changed { WidgetCenter.shared.reloadAllTimelines() }   // the widget reads this snapshot; no second fetch
    }
}

/// Finds a date written into a new task ("Call the dentist friday") and takes it out of the title.
enum QuickDate {
    static func split(_ text: String) -> (title: String, due: Date?) {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
              let m = detector.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              var date = m.date, let r = Range(m.range, in: text) else { return (text, nil) }
        // "on the 1st" can come back as a day already gone this month: take the next one instead.
        let cal = Calendar.current
        while date < cal.startOfDay(for: .now), let next = cal.date(byAdding: .month, value: 1, to: date) { date = next }
        var title = text
        title.removeSubrange(r)
        title = title.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        for word in [" by", " on", " due", " for"] where title.lowercased().hasSuffix(word) {
            title = String(title.dropLast(word.count))
        }
        return (title.isEmpty ? text : title, date)
    }
}

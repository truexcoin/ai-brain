// Test-only (Debug builds): BRAIN_SNAPSHOT=1 draws the main screens and the widget into PNGs in the
// app's temporary folder, then quits. Not compiled into Release builds.
#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum Snapshot {
    static var enabled: Bool { ProcessInfo.processInfo.environment["BRAIN_SNAPSHOT"] != nil }

    static var localTest: Bool { ProcessInfo.processInfo.environment["BRAIN_TEST_CONNECTOR"] != nil }

    /// BRAIN_TEST_CONNECTOR=<connector address>: runs "this Mac" mode against that Brain and prints what
    /// worked. Prints counts and lengths only, never memory text.
    static func runLocal(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("LOCAL \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let t0 = Date()
        await brain.load()
        say("memories \(brain.memories.count) links \(brain.links.count) error \(brain.error ?? "none") \(Int(Date().timeIntervalSince(t0) * 1000))ms")
        await model.refresh()
        say("tasks open \(model.tasks.count) done \(model.done.count) widget count \(model.widget?.count ?? -1) dots \(model.widget?.dots.count ?? -1) error \(model.error ?? "none")")
        // write path: add, tick, delete one test task
        let before = model.tasks.count
        await model.add(title: "Brain app test task (deleting now)", due: nil, priority: 0)
        if let t = model.tasks.first(where: { $0.title.hasPrefix("Brain app test task") }) {
            await model.toggle(t)
            await model.delete(t)
        }
        await model.refresh()
        say("task add/tick/delete back to \(model.tasks.count) (was \(before)) error \(model.error ?? "none")")
        // search
        brain.query = "project"
        try? await Task.sleep(for: .seconds(3))
        say("search results \(brain.results?.count ?? -1)")
        brain.query = ""
        // the map page from inside the app
        brain.start(session: { nil })
        for _ in 0..<40 where !(brain.bridge.isReady) { try? await Task.sleep(for: .milliseconds(500)) }
        say("map loaded \(brain.bridge.isReady)")
        if !brain.bridge.isReady {
            let probe = "JSON.stringify({url: location.href, state: document.readyState, cls: document.documentElement.className, embed: !!window.brainEmbed, errs: window.__errs, cards: document.querySelectorAll('.card').length})"
            let r = try? await brain.bridge.webView.evaluateJavaScript(probe)
            say("map probe \(String(describing: r))")
        }
        let skipClaude = ProcessInfo.processInfo.environment["BRAIN_TEST_NO_CLAUDE"] != nil
        // Claude through Claude Code
        if !skipClaude {
        say("claude source \(ClaudeEngine.shared.source.rawValue) path \(ClaudeEngine.claudeCodePath() != nil)")
        let t1 = Date()
        await brain.ask("In one sentence, what is one project I'm working on?")
        if let turn = brain.chat.last {
            let cites = BrainModel.citations(in: turn.answer).count
            say("ask state \(turn.state) answer chars \(turn.answer.count) citations \(cites) thinking chars \(turn.thinking.count) \(Int(Date().timeIntervalSince(t1)))s")
        }
        let t2 = Date()
        await brain.tidy()
        say("tidy suggestions \(brain.tidyItems.count) kinds \(Set(brain.tidyItems.map(\.kind)).sorted()) error \(brain.tidyError ?? "none") \(Int(Date().timeIntervalSince(t2)))s")
        let t3 = Date()
        await model.suggest()
        say("suggest tasks \(model.suggestions.count) error \(model.suggestError ?? "none") \(Int(Date().timeIntervalSince(t3)))s")
        say("claude left \(ClaudeEngine.shared.left)")
        }
        // screens with no memory text
        window(WelcomeView().environment(model), 900, 760, dir.appending(path: "welcome.png"))
        window(SettingsView().environment(model).environment(brain), 520, 760, dir.appending(path: "settings-local.png"))
        window(TidyView().environment(brain), 900, 700, dir.appending(path: "tidy.png"))
        say("SNAPSHOTS \(dir.path)")
        NSApp.terminate(nil)
    }

    /// BRAIN_TEST_IMPORT=<file>:<file>… with BRAIN_TEST_SERVER=<a demo server>: imports each file into
    /// the demo Brain and prints what happened. Never point it at a real Brain.
    static func runImport(_ brain: BrainModel, files: [String]) async {
        func say(_ s: String) { print("IMPORT \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await brain.load()
        say("demo memories \(brain.memories.count)")
        let probe = ["http://localhost:4799/api/memories", "http://127.0.0.1/", "http://192.168.1.1/", "http://10.0.0.1/x",
                     "http://[::1]/", "http://169.254.169.254/latest/meta-data", "https://router.local/", "https://example.com/reset?token=abc",
                     "https://user:pw@example.com/", "https://example.com:8443/", "https://example.com/", "https://www.wikipedia.org/"]
        for u in probe { say("link \(u) -> \(LinkReader.allowedShape(URL(string: u)!) ? "allowed" : "refused")") }
        say("resolves public: example.com \(LinkReader.resolvesPublic("example.com")) localhost \(LinkReader.resolvesPublic("localhost"))")
        let model = ImportModel()
        window(ImportView(model: model).environment(brain), 900, 1000, dir.appending(path: "import-start.png"))
        for (n, f) in files.enumerated() {
            let t = Date()
            model.reset()
            model.open(URL(filePath: f), brain: brain)
            try? await Task.sleep(for: .milliseconds(200))
            while model.working { try? await Task.sleep(for: .milliseconds(300)) }
            say("\((f as NSString).lastPathComponent): items \(model.items.count) secret \(model.items.filter(\.secret).count) dupe \(model.items.filter(\.dupe).count) chosen \(model.chosenCount) note \(model.done ?? "-") error \(model.error ?? "none") \(Int(Date().timeIntervalSince(t)))s")
            for i in model.items { say("   [\(i.topic)] \(i.memory)\(i.secret ? " (secret)" : "")\(i.dupe ? " (dupe)" : "")") }
            for f in model.skippedFiles { say("   skipped \(f)") }
            if n == 0 { window(ImportView(model: model).environment(brain), 900, 1000, dir.appending(path: "import-results.png")) }
            let before = brain.memories.count
            await model.save(brain: brain)
            say("   saved: \(model.done ?? model.error ?? "?") memories \(before) -> \(brain.memories.count)")
        }
        say("SNAPSHOTS \(dir.path)")
        NSApp.terminate(nil)
    }

    /// BRAIN_TEST_UPDATE=1 BRAIN_TEST_VERSION=0.9 BRAIN_TEST_UPDATE_TARGET=<a copy of Brain.app>:
    /// checks GitHub, installs the release over the copy, and checks a tampered copy is refused.
    static func runUpdate() async {
        func say(_ s: String) { print("UPDATE \(s)"); fflush(stdout) }
        let u = Updater.shared
        say("repo \(Updater.repo ?? "none") current \(Updater.current)")
        await u.check()
        say("available \(u.available?.version ?? "none") url host \(u.available?.download.host() ?? "-") notice \(u.notice ?? "-")")
        if u.available != nil {
            await u.install()
            let target = ProcessInfo.processInfo.environment["BRAIN_TEST_UPDATE_TARGET"] ?? ""
            let v = Bundle(url: URL(filePath: target)).flatMap { NSDictionary(contentsOf: $0.bundleURL.appending(path: "Contents/Info.plist")) }?["CFBundleShortVersionString"]
            say("installed: target version now \(v ?? "?") status \(u.status ?? "-") error \(u.error ?? "none")")
            // A tampered copy must be refused.
            let bad = FileManager.default.temporaryDirectory.appending(path: "tampered-\(UUID().uuidString)/Brain.app")
            try? FileManager.default.createDirectory(at: bad.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: URL(filePath: target), to: bad)
            try? Data("alert('x')".utf8).write(to: bad.appending(path: "Contents/Resources/web/app.js"))
            do { try Updater.verify(bad, version: (v as? String) ?? "") ; say("tampered: ACCEPTED (bad)") }
            catch let e as UpdateError { say("tampered: refused (\(e.message))") } catch { say("tampered: refused") }
            do { try Updater.verify(URL(filePath: target), version: "9.9"); say("wrong version: ACCEPTED (bad)") }
            catch let e as UpdateError { say("wrong version: refused (\(e.message))") } catch {}
        }
        NSApp.terminate(nil)
    }

    /// BRAIN_TEST_TIDY=1 with BRAIN_TEST_SERVER=<a demo server> and BRAIN_TEST_CHATS=<a scratch file>:
    /// Tidy's Apply All and Ask's chat history. Never point it at a real Brain.
    static func runTidyAndHistory(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("TEST \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await brain.load()
        say("memories \(brain.memories.count)")
        if ProcessInfo.processInfo.environment["BRAIN_TEST_AUTO"] != nil {
            UserDefaults.standard.set(true, forKey: "tidyAutoApply")
            await brain.tidy()
            UserDefaults.standard.removeObject(forKey: "tidyAutoApply")
            say("auto apply on fresh data: \(brain.tidyNote ?? "-") memories \(brain.memories.count) left \(brain.tidyItems.count)")
            window(TidyView().environment(brain), 800, 600, dir.appending(path: "tidy-auto.png"))
            NSApp.terminate(nil)
            return
        }
        await brain.tidy()
        say("tidy suggestions \(brain.tidyItems.count) kinds \(brain.tidyItems.map(\.kind)) removes \(BrainModel.removes(brain.tidyItems)) error \(brain.tidyError ?? "none")")
        // An overlapping suggestion (must be skipped) and a forget (must be applied).
        if let merge = brain.tidyItems.first(where: { $0.kind == "merge" }),
           let overlap = TidySuggestion(["kind": "update", "ids": [merge.ids[1]], "reason": "overlap", "content": "x", "category": "person"]) {
            brain.tidyItems.append(overlap)
        }
        let used = Set(brain.tidyItems.flatMap(\.ids))
        if let spare = brain.memories.first(where: { !used.contains($0.id) }),
           let forget = TidySuggestion(["kind": "forget", "ids": [spare.id], "reason": "test forget", "content": "", "category": ""]) {
            brain.tidyItems.append(forget)
        }
        say("with test extras: \(brain.tidyItems.map(\.kind)) removes \(BrainModel.removes(brain.tidyItems))")
        window(TidyView().environment(brain), 800, 900, dir.appending(path: "tidy-before.png"))
        let before = brain.memories.count
        await brain.applyAll()
        say("apply all: \(brain.tidyNote ?? "-") memories \(before) -> \(brain.memories.count) left \(brain.tidyItems.count) error \(brain.tidyError ?? "none")")
        window(TidyView().environment(brain), 800, 900, dir.appending(path: "tidy-after.png"))
        UserDefaults.standard.set(true, forKey: "tidyAutoApply")
        await brain.tidy()
        say("auto apply: \(brain.tidyNote ?? "-") memories \(brain.memories.count) left \(brain.tidyItems.count)")
        UserDefaults.standard.removeObject(forKey: "tidyAutoApply")

        say("chats at start \(brain.chats.count)")
        await brain.ask("What am I building?")
        await brain.ask("And what else?")
        say("after 2 asks: chats \(brain.chats.count) turns \(brain.chats.first?.turns.count ?? 0) title \(brain.chats.first?.title ?? "-")")
        brain.newChat()
        await brain.ask("What are my goals?")
        say("after new chat: chats \(brain.chats.count) order \(brain.chats.map(\.title))")
        let first = brain.chats.last!.id
        brain.openChat(first)
        say("opened: turns on screen \(brain.chat.count) all done \(brain.chat.allSatisfy { $0.state == .done })")
        await brain.ask("One more?")
        say("continued: chats \(brain.chats.count) turns \(brain.chats.first?.turns.count ?? 0) same id \(brain.chats.first?.id == first)")
        let reloaded = ChatHistory.load()
        say("on disk: chats \(reloaded.count) turns \(reloaded.map(\.turns.count))")
        if let f = ProcessInfo.processInfo.environment["BRAIN_TEST_CHATS"] {
            let perms = (try? FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int) ?? -1
            say("file perms \(String(perms, radix: 8))")
        }
        brain.newChat()
        window(AskPane().environment(brain).environment(model), 900, 700, dir.appending(path: "ask-empty-history.png"))
        brain.openChat(first)
        window(AskPane().environment(brain).environment(model), 900, 700, dir.appending(path: "ask-opened.png"))
        window(ChatHistoryList(close: {}).environment(brain), 340, 420, dir.appending(path: "history-list.png"))
        brain.deleteChat(first)
        say("deleted open chat: chats \(brain.chats.count) chat on screen \(brain.chat.count)")
        brain.clearHistory()
        say("cleared: chats \(brain.chats.count) on disk \(ChatHistory.load().count)")
        say("SNAPSHOTS \(dir.path)")
        NSApp.terminate(nil)
    }

    /// BRAIN_TEST_PIN=1 with BRAIN_TEST_SERVER=<a demo server> and BRAIN_TEST_KEYCHAIN=1 (website mode), or with BRAIN_TEST_CONNECTOR=<a
    /// stand-in connector on this Mac> ("this Mac" mode): Pin to Core end to end, and the Core list drawn.
    /// BRAIN_TEST_PIN=unsupported: the connector leaves `pinned` out, so every pin control must be hidden.
    /// Prints ids and counts only, never memory text. Never point it at a real Brain.
    static func runPin(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("PIN \(s)"); fflush(stdout) }
        var failures = 0
        func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; say("\(ok ? "ok" : "FAILED") \(what)") }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func shot(_ name: String, _ w: CGFloat = 1320, _ h: CGFloat = 840) {
            window(MainView().environment(model).environment(brain), w, h, dir.appending(path: "pin-\(name).png"))
        }
        if !localTest {
            // Website mode only with the in-memory Keychain, so nothing here can reach a real Brain.
            guard TestStore.on else { say("FAILED website mode needs BRAIN_TEST_KEYCHAIN=1"); exit(1) }
            Brain.isLocal = false
        }
        await brain.load()
        model.pane = .memories
        say("mode \(Brain.isLocal ? "this Mac" : "website") memories \(brain.memories.count) error \(brain.error ?? "none")")
        check(brain.loaded && !brain.memories.isEmpty, "memories load")
        let supported = ProcessInfo.processInfo.environment["BRAIN_TEST_PIN"] != "unsupported"
        check(brain.pinsSupported == supported, "pin controls \(supported ? "shown" : "hidden")")
        if !supported {
            brain.coreOnly = true
            await brain.load()
            check(!brain.coreOnly, "Core filter turns itself off")
            brain.selected = brain.memories.first?.id
            shot("unsupported-selected")
            window(EditMemorySheet(memory: brain.memories[0]).environment(brain), 480, 360, dir.appending(path: "pin-unsupported-edit.png"))
            say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
            say("SNAPSHOTS \(dir.path)")
            exit(failures == 0 ? 0 : 1)
        }

        // Pin one, from the card's button.
        let pinnedBefore = brain.memories.filter(\.isPinned).count
        guard let m = brain.memories.first(where: { !$0.isPinned && $0.category != "insight" }) else {
            say("FAILED nothing to pin"); exit(1)
        }
        do { try await brain.setPinned(m, true) } catch { say("FAILED pin: \(error.localizedDescription)"); exit(1) }
        let now = brain.memory(m.id)
        check(now?.isPinned == true, "pinned #\(m.id)")
        check(now?.updated_at == m.updated_at && now?.content == m.content, "pinning kept the text and updated_at")
        check(brain.memories.filter(\.isPinned).count == pinnedBefore + 1, "one more pinned (\(pinnedBefore) -> \(pinnedBefore + 1))")

        // The Core filter: only pinned, oldest first; a topic turns it off.
        brain.coreOnly = true
        let core = brain.visible
        check(!core.isEmpty && core.allSatisfy(\.isPinned), "Core shows only pinned (\(core.count))")
        check(core.map(\.id) == core.sorted(by: BrainModel.loadOrder).map(\.id), "Core is oldest first")
        let size = brain.coreSize
        check(size.chars == brain.core.reduce(0) { $0 + $1.content.count } && size.fit == size.count, "core size \(size.chars) chars, \(size.fit) of \(size.count) fit")
        shot("core")
        window(MemoryCards().environment(brain), 420, 700, dir.appending(path: "pin-core-list.png"))
        brain.selected = m.id
        window(MemoryCards().environment(brain), 420, 700, dir.appending(path: "pin-core-selected.png"))
        window(EditMemorySheet(memory: brain.memory(m.id)!).environment(brain), 480, 360, dir.appending(path: "pin-edit.png"))
        brain.topic = brain.memories.first?.category
        check(!brain.coreOnly, "picking a topic leaves Core")
        brain.topic = nil

        // Unpin through the Edit sheet's toggle.
        do { try await brain.edit(brain.memory(m.id)!, content: m.content, category: m.category, pinned: false) }
        catch { say("FAILED unpin: \(error.localizedDescription)") }
        check(brain.memory(m.id)?.isPinned == false, "unpinned through Edit")

        // A Tidy merge that removes a pinned note moves its pin to the note it keeps.
        let free = brain.memories.filter { !$0.isPinned && $0.category != "insight" }
        if free.count >= 2 {
            let (a, b) = (free[0], free[1])
            try? await brain.setPinned(b, true)
            if let s = TidySuggestion(["kind": "merge", "ids": [a.id, b.id], "reason": "test", "content": a.content, "category": a.category]) {
                do { try await brain.apply(s) } catch { say("FAILED merge: \(error.localizedDescription)") }
            }
            check(brain.memory(a.id)?.isPinned == true && brain.memory(b.id) == nil, "a merge keeps the pin")
            try? await brain.setPinned(brain.memory(a.id)!, false)
        }

        // Over the cap: AIs get the oldest pins that fit.
        let test = BrainModel()
        test.memories = (1...4).map { i in Memory(id: i, content: String(repeating: "x", count: 1900), category: i == 4 ? "insight" : "identity",
                                                   source: "test", created_at: "2026-0\(i)-01T00:00:00.000Z", updated_at: nil, pinned: true) }
        + [Memory(id: 9, content: String(repeating: "y", count: 1900), category: "goal", source: "test",
                  created_at: "2026-09-01T00:00:00.000Z", updated_at: nil, pinned: true)]
        let over = test.coreSize
        check(over.count == 4 && over.chars == 7600 && over.fit == 3, "over the cap: \(over.fit) of \(over.count) fit, insights left out")
        test.coreOnly = true
        window(CoreHeader().environment(test), 420, 220, dir.appending(path: "pin-over.png"))
        test.memories = test.memories.map { var m = $0; m.pinned = false; return m }
        window(CoreHeader().environment(test), 420, 220, dir.appending(path: "pin-empty.png"))

        say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        say("SNAPSHOTS \(dir.path)")
        exit(failures == 0 ? 0 : 1)
    }

    /// BRAIN_TEST_START=1 with BRAIN_TEST_SERVER=<a demo server> and BRAIN_TEST_KEYCHAIN=1 (website mode), or with
    /// BRAIN_TEST_CONNECTOR=<a connector on this Mac> ("this Mac" mode): Start every chat with, end to end. The setting
    /// shows, switching sends PATCH and sticks after a reload, and the Core header follows it. Puts the setting back.
    /// BRAIN_TEST_START=unsupported: the Brain answers 404, so the setting must stay hidden.
    /// Prints settings and counts only, never memory text. Never point it at a real Brain.
    static func runStart(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("START \(s)"); fflush(stdout) }
        var failures = 0
        func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; say("\(ok ? "ok" : "FAILED") \(what)") }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !localTest {
            // Website mode only with the in-memory Keychain, so nothing here can reach a real Brain.
            guard TestStore.on else { say("FAILED website mode needs BRAIN_TEST_KEYCHAIN=1"); exit(1) }
            Brain.isLocal = false
        }
        let api = BrainAPI(token: Keychain.token ?? "")
        /// What the Brain holds right now, read straight from it: "core", "everything", "404" or an error.
        func onBrain() async -> String {
            do {
                let d = try await api.request("GET", "api/settings")
                return (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["start"] as? String ?? "unreadable"
            } catch let e as BrainError where e.isNotFound { return "404" } catch { return "error \(error.localizedDescription)" }
        }
        func settingsShot(_ name: String) {
            model.connected = true   // Settings shows the Brain's own sections only when connected
            window(SettingsView().environment(model).environment(brain), 520, 760, dir.appending(path: "start-\(name).png"))
        }
        await brain.load()
        await brain.loadSettings()
        say("mode \(Brain.isLocal ? "this Mac" : "website") memories \(brain.memories.count) error \(brain.error ?? "none")")
        check(brain.loaded, "memories load")

        if ProcessInfo.processInfo.environment["BRAIN_TEST_START"] == "unsupported" {
            check(await onBrain() == "404", "the Brain answers 404")
            check(brain.startWith == nil, "the setting is hidden")
            var threw = false
            do { try await brain.setStart(.everything) } catch let e as BrainError where e.isNotFound { threw = true } catch {}
            check(threw && brain.startWith == nil, "a change gets 404 and the setting stays hidden")
            brain.coreOnly = true
            check(CoreHeader.lead(brain.startWith) == CoreHeader.lead(.core), "the Core header talks about the Core")
            settingsShot("unsupported")
            window(CoreHeader().environment(brain), 420, 220, dir.appending(path: "start-unsupported-core.png"))
            say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
            say("SNAPSHOTS \(dir.path)")
            exit(failures == 0 ? 0 : 1)
        }

        guard let before = brain.startWith else { say("FAILED the setting is hidden (\(await onBrain()))"); exit(1) }
        check(true, "the setting shows (\(before.rawValue))")
        settingsShot(before.rawValue)

        // Switch to the other choice, the way the radio button does.
        let other: StartWith = before == .core ? .everything : .core
        do { try await brain.setStart(other) } catch { say("FAILED switch: \(error.localizedDescription)"); exit(1) }
        check(brain.startWith == other, "switched to \(other.rawValue)")
        check(await onBrain() == other.rawValue, "the Brain holds \(other.rawValue) (PATCH sent)")
        let fresh = BrainModel()
        await fresh.loadSettings()
        check(fresh.startWith == other, "a reload reads \(other.rawValue)")
        settingsShot(other.rawValue)

        // The Core header follows it.
        for s in [StartWith.everything, .core] {
            if brain.startWith != s { try? await brain.setStart(s) }
            brain.coreOnly = true
            let lead = CoreHeader.lead(brain.startWith)
            check(s == .everything ? lead.contains("every memory") : lead.hasPrefix("Pinned memories"), "Core header with \(s.rawValue)")
            window(CoreHeader().environment(brain), 420, 220, dir.appending(path: "start-core-\(s.rawValue).png"))
        }

        // Anything but core or everything is refused, and changes nothing.
        var refused = false
        do { _ = try await api.request("PATCH", "api/settings", body: ["start": "all"]) } catch BrainError.server("invalid") { refused = true } catch {}
        check(refused, "PATCH {start: all} gets 400 invalid")

        // Put it back.
        try? await brain.setStart(before)
        let back = BrainModel()
        await back.loadSettings()
        check(back.startWith == before && brain.startWith == before, "put back to \(before.rawValue)")

        say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        say("SNAPSHOTS \(dir.path)")
        exit(failures == 0 ? 0 : 1)
    }

    /// BRAIN_TEST_LAYOUT=1 with BRAIN_TEST_SERVER=<a demo server>: draws the main window for each section.
    /// The map itself (a web view) doesn't draw off screen, so this checks the layout around it.
    static func runLayout(_ model: AppModel, _ brain: BrainModel) async {
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await brain.load()
        await model.refresh()
        for (pane, name) in [(Pane.memories, "memories"), (.ask, "ask"), (.tidy, "tidy"), (.todo, "todo")] {
            model.pane = pane
            for (w, h) in [(1320.0, 840.0), (1000.0, 620.0)] {
                window(MainView().environment(model).environment(brain), w, h, dir.appending(path: "main-\(name)-\(Int(w)).png"))
            }
        }
        model.pane = .memories
        brain.selected = brain.memories.first(where: { !brain.connected(to: $0.id).isEmpty })?.id
        window(MainView().environment(model).environment(brain), 1320, 840, dir.appending(path: "main-selected.png"))
        brain.selected = nil
        brain.topic = "project"
        window(MainView().environment(model).environment(brain), 1320, 840, dir.appending(path: "main-topic.png"))
        // The map page: loads, and takes the panels' insets.
        brain.start(session: { nil })
        for _ in 0..<40 where !brain.bridge.isReady { try? await Task.sleep(for: .milliseconds(500)) }
        brain.bridge.insets(left: 276, right: 472, top: 84, bottom: 96)
        try? await Task.sleep(for: .seconds(1))
        let r = try? await brain.bridge.webView.evaluateJavaScript("JSON.stringify({insets: typeof window.brainEmbed?.insets, errs: window.__errs || null})")
        print("LAYOUT map ready \(brain.bridge.isReady) \(String(describing: r))")
        print("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    /// BRAIN_TEST_QUESTIONS=1 with BRAIN_TEST_SERVER=<a demo server> and BRAIN_TEST_QUESTIONS_FILE=<a scratch
    /// file>: a round of Questions end to end against the demo, the "this Mac" checks and store, and the
    /// panel and card drawn in each state. Never point it at a real Brain.
    static func runQuestions(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("Q \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func shot(_ name: String, _ w: CGFloat = 1320, _ h: CGFloat = 840) {
            window(MainView().environment(model).environment(brain), w, h, dir.appending(path: "q-\(name).png"))
        }

        // The checks "this Mac" uses, with no Claude.
        say("secret: card \(Prompts.looksSecret("my card is 4111 1111 1111 1111")) pin \(Prompts.looksSecret("my PIN is 1234")) "
            + "spin \(Prompts.looksSecret("I spin records")) key \(Prompts.looksSecret("sk-ant-abc")) plain \(Prompts.looksSecret("I surf at dawn"))")
        let raw: [String: Any] = ["topic": "Sport!!", "title": "  Surfing   mornings ", "questions": [
            ["text": "Where do you surf most?", "why": "place"], ["text": "short", "why": ""],
            ["text": "What's your password?", "why": "no"], ["text": "Who taught you to surf?", "why": "people"],
            ["text": "What board do you ride?", "why": "gear"], ["text": "When did you start?", "why": "history"],
            ["text": "How does a good session feel?", "why": "feelings"], ["text": "What scares you out there?", "why": "x"]]]
        if let r = Prompts.checkRound(raw) {
            say("checkRound: topic \(r.topic) title \(r.title) count \(r.questions.count) ids \(r.questions.map(\.id)) first \(r.questions[0].text)")
        } else { say("checkRound: nil (bad)") }
        say("checkRound too few: \(Prompts.checkRound(["topic": "x", "title": "x", "questions": [["text": "Where do you surf most?", "why": ""]]]) == nil ? "nil" : "kept (bad)")")
        let mems: [[String: Any]] = [["id": 1, "content": "Alex surfs."], ["id": 2, "content": "Alex likes tea."]]
        let changes = Prompts.checkChanges([
            ["kind": "add", "id": 0, "content": "Alex surfs at dawn because the water is calm.", "category": "Sport"],
            ["kind": "add", "id": 0, "content": "alex   SURFS.", "category": "sport"],
            ["kind": "add", "id": 0, "content": "Alex's card is 4111 1111 1111 1111.", "category": "money"],
            ["kind": "update", "id": 2, "content": "Alex likes green tea, no sugar.", "category": "preference"],
            ["kind": "update", "id": 2, "content": "Alex likes black tea.", "category": "preference"],
            ["kind": "update", "id": 99, "content": "Unknown id.", "category": "x"],
            ["kind": "forget", "id": 1, "content": "nope", "category": "x"],
        ], memories: mems, topic: "sport")
        say("checkChanges: \(changes.map { "\($0["kind"]!)#\($0["id"]!)/\($0["category"]!)" })")
        say("learnPrompt: \(Prompts.learnPrompt(topic: "sport", pairs: [("Where?", "The  north\nbeach")]).replacingOccurrences(of: "\n", with: " | "))")
        say("questionsPrompt ends: \(Prompts.questionsPrompt(asked: ["a"], recent: [], skipped: ["health"]).suffix(80).replacingOccurrences(of: "\n", with: " | "))")
        // The store.
        let store = LocalQuestions.shared
        let started = store.startRound(Prompts.checkRound(raw)!)
        let ctx = store.context(skip: true)
        say("store: id length \(started.id.count) current \(store.current(started.id) != nil) wrong id \(store.current("nope") == nil ? "nil" : "found (bad)") asked \(ctx.asked.count) recent \(ctx.recent) skipped \(ctx.skipped)")
        say("store busy: first claim \(store.claim()) second \(store.claim())")
        store.release()
        store.finish(answered: 3, learned: 4)
        if let f = ProcessInfo.processInfo.environment["BRAIN_TEST_QUESTIONS_FILE"] {
            let perms = (try? FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int) ?? -1
            let text = (try? String(contentsOfFile: f, encoding: .utf8)) ?? ""
            say("store file perms \(String(perms, radix: 8)) round cleared \(text.contains("\"round\"") == false || text.contains("\"round\":null")) status \(store.status().filter { $0.key != "round" })")
            LocalQuestions.erase()
            say("store erased: file exists \(FileManager.default.fileExists(atPath: f)) status answered \(store.status()["answered"] ?? "?")")
        }

        // Against the demo server.
        await brain.load()
        await model.refresh()
        model.pane = .questions
        await brain.loadQuestions()
        say("status: round \(brain.qRound?.title ?? "none") answered \(brain.qAnswered) learned \(brain.qLearned) rounds \(brain.qRounds) error \(brain.qError ?? "none")")
        if brain.qRound != nil {     // a round left over from an earlier run: answer nothing to clear it
            await brain.submitAnswers()
            say("cleared leftover round: saved \(brain.qLearnedNow?.count ?? -1) error \(brain.qError ?? "none")")
            brain.qLearnedNow = nil
        }
        shot("panel-start")
        shot("panel-start-1000", 1000, 620)
        brain.questionsOpen = true
        brain.qLoading = true
        shot("card-loading")
        brain.qLoading = false
        await brain.newRound()
        guard let round = brain.qRound else { say("no round: \(brain.qError ?? "-")"); exit(1) }
        say("round: \(round.title) topic \(round.topic) questions \(round.questions.count) left \(brain.claudeLeft ?? -1)")
        for q in round.questions { say("   \(q.id). \(q.text)  (\(q.why))") }
        brain.qIndex = 0
        shot("card-q1")
        brain.qAnswers[round.questions[0].id] = "Mostly at the north beach, before school, because it's empty then."
        brain.qAnswers[round.questions[1].id] = "My cousin Sam taught me when I was twelve."
        brain.qIndex = 2
        shot("card-q3")
        shot("card-q3-1000", 1000, 620)
        brain.qAnswers[round.questions[3].id] = "A 6'2 shortboard. My card is 4111 1111 1111 1111 by the way."
        brain.questionsOpen = false
        shot("panel-continue")
        brain.questionsOpen = true

        // A different topic replaces the round (and forgets what was typed).
        await brain.newRound(skip: true)
        say("different topic: \(brain.qRound?.title ?? "none") answers kept \(brain.qAnswers.count) error \(brain.qError ?? "none")")
        // Answering the old round now is stale.
        let newer = brain.qRound
        brain.qRound = round
        brain.qAnswers = [round.questions[0].id: "x"]
        await brain.submitAnswers()
        say("old round: error \(brain.qError ?? "none") round now \(brain.qRound?.title ?? "none") same as newer \(brain.qRound?.id == newer?.id)")
        brain.qError = nil
        // Answer 3 of 5, one with a card number.
        guard let r2 = brain.qRound else { say("no round after stale"); exit(1) }
        brain.qAnswers = [r2.questions[0].id: "I sleep about seven hours, more on weekends.",
                          r2.questions[2].id: "I read on my phone before bed, which I know isn't great.",
                          r2.questions[4].id: "Card 4111 1111 1111 1111, password hunter2"]
        brain.qIndex = 4
        shot("card-q5")
        let before = brain.memories.count
        brain.qSaving = true
        shot("card-saving")
        brain.qSaving = false
        await brain.submitAnswers()
        say("saved: \(brain.qLearnedNow?.count ?? -1) error \(brain.qError ?? "none") memories \(before) -> \(brain.memories.count) round now \(brain.qRound?.title ?? "none")")
        for f in brain.qLearnedNow ?? [] { say("   \(f.updated ? "updated" : "new") #\(f.memoryID) [\(f.category)] \(f.content)") }
        say("status: answered \(brain.qAnswered) learned \(brain.qLearned) rounds \(brain.qRounds)")
        shot("card-results")
        shot("card-results-1000", 1000, 620)
        brain.questionsOpen = false
        shot("panel-after")
        // Everything skipped: nothing goes to Claude, the round just ends.
        await brain.newRound()
        let left = brain.claudeLeft
        await brain.submitAnswers()
        say("all skipped: saved \(brain.qLearnedNow?.count ?? -1) error \(brain.qError ?? "none") round now \(brain.qRound?.title ?? "none") left \(left ?? -1) -> \(brain.claudeLeft ?? -1)")
        brain.questionsOpen = true
        shot("card-results-empty")
        brain.questionsOpen = false
        brain.qLearnedNow = nil
        brain.qError = "Claude has used today's 50 requests. Ask again tomorrow."
        brain.questionsOpen = true
        shot("card-failed")
        say("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    /// BRAIN_TEST_TIDYALL=1 with BRAIN_TEST_SERVER=<a demo server>: Tidy Everything, then Undo, against the
    /// demo, checking Undo puts every memory back. Never point it at a real Brain.
    static func runTidyAll(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("TIDYALL \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        say("prompt swapped: \(Prompts.tidyAll != Prompts.tidy && Prompts.tidyAll.contains("up to 40"))")
        await brain.load()
        let original = brain.memories.map { "\($0.category)|\($0.content)" }.sorted()
        await brain.tidyEverything()
        say("report: \(brain.tidyAllStatus ?? "-") changes \(brain.tidyAllChanges.count) kinds \(brain.tidyAllChanges.map(\.kind))")
        say("count \(original.count) -> \(brain.memories.count)")
        window(TidyView().environment(brain), 760, 1100, dir.appending(path: "tidyall-report.png"))
        await brain.undoTidyEverything()
        say("undo: \(brain.tidyAllStatus ?? "-") left \(brain.tidyAllChanges.count)")
        let back = brain.memories.map { "\($0.category)|\($0.content)" }.sorted()
        say("restored exactly: \(back == original)")
        if back != original { say("missing \(original.filter { !back.contains($0) }) extra \(back.filter { !original.contains($0) })") }
        window(TidyView().environment(brain), 760, 700, dir.appending(path: "tidyall-undone.png"))
        say("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    /// BRAIN_TEST_MIRROR=1 with BRAIN_TEST_SERVER=<a demo server>: a Mirror reading end to end against the
    /// demo (That's Me, Not Me, stale), the "this Mac" checks, and the window with the card open, to
    /// check it sits in the middle. Never point it at a real Brain.
    static func runMirror(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("MIRROR \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func shot(_ name: String) { window(MainView().environment(model).environment(brain), 1320, 840, dir.appending(path: "m-\(name).png")) }

        let mems: [[String: Any]] = [["id": 1, "content": "Alex surfs."], ["id": 2, "content": "Alex likes tea."]]
        let checked = Prompts.checkReading(["insights": [
            ["headline": "You surf to avoid your homework.", "detail": "d", "change": "c", "memory": "Alex surfs to avoid homework.", "ids": [1, 99]],
            ["headline": "No evidence for this one at all.", "detail": "d", "change": "c", "memory": "Alex has no evidence.", "ids": [99]],
            ["headline": "Your PIN is 1234 and you reuse it.", "detail": "d", "change": "c", "memory": "Alex reuses a PIN.", "ids": [2]],
            ["headline": "You surf to avoid your homework.", "detail": "dupe", "change": "c", "memory": "Alex dupe.", "ids": [1]],
        ]], memories: mems)
        say("checkReading kept \(checked.count) ids \(checked.map(\.ids))")
        say("prompt: \(Prompts.mirror.hasPrefix("You are the user's Mirror")) \(Prompts.mirror.contains("brutally honestly")) ends \(Prompts.mirror.hasSuffix("inside them."))")

        await brain.load()
        await model.refresh()
        model.pane = .mirror
        await brain.loadMirror()
        say("status: reading \(brain.mReading?.id ?? "none") readings \(brain.mReadings) portrait \(brain.portrait == nil ? "none" : "kept") due \(brain.portraitDue)")
        await brain.maybePortrait()
        say("portrait: \(brain.portrait?.headline ?? "none") parts \(brain.portrait?.parts.map(\.title) ?? []) error \(brain.portraitError ?? "none") due now \(brain.portraitDue)")
        await brain.loadQuestions()
        shot("you")
        brain.mirrorOpen = true
        await brain.newReading()
        say("reading: \(brain.mReading?.insights.count ?? 0) insights error \(brain.mError ?? "none") first \(brain.mReading?.insights.first?.headline ?? "-")")
        shot("insight")
        let before = brain.memories.count
        await brain.judge(0, keep: true)
        say("keep: status \(brain.mReading?.insights[0].status ?? "-") memoryId \(brain.mReading?.insights[0].memoryId ?? -1) memories \(before) -> \(brain.memories.count) index \(brain.mIndex) kept \(brain.mKept)")
        await brain.judge(1, keep: false)
        say("reject: status \(brain.mReading?.insights[1].status ?? "-") index \(brain.mIndex) rejected \(brain.mRejected)")
        let n = brain.mReading?.insights.count ?? 0
        for i in 2..<n { await brain.judge(i, keep: false) }
        say("done: \(brain.mDone) error \(brain.mError ?? "none")")
        shot("done")
        brain.mirrorOpen = false
        // Stale: a reading id the server doesn't know.
        if let r = brain.mReading {
            var fake = r
            fake.id = "nope"
            fake.insights[0].status = ""
            brain.mReading = fake
            await brain.judge(0, keep: true)
            say("stale: \(brain.mError ?? "none") reading now \(brain.mReading?.id == r.id)")
        }
        brain.mError = nil
        shot("pane")
        // Questions' card, to check it's centred too.
        model.pane = .questions
        brain.questionsOpen = true
        await brain.newRound()
        shot("questions")
        say("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    /// BRAIN_TEST_MIRROR=1 with BRAIN_TEST_CONNECTOR=http://127.0.0.1:<port>/<key>/mcp (a stand-in connector) and
    /// BRAIN_TEST_MIRROR_FILE holding a reading: That's Me and Not Me the way a public copy of the app does them.
    static func runMirrorLocal(_ model: AppModel, _ brain: BrainModel) async {
        func say(_ s: String) { print("MLOCAL \(s)"); fflush(stdout) }
        await brain.load()
        say("memories \(brain.memories.count) error \(brain.error ?? "none")")
        await brain.loadMirror()
        say("reading \(brain.mReading?.id ?? "none") insights \(brain.mReading?.insights.count ?? 0)")
        say("fingerprint \(brain.brainFingerprint) vs local \(Prompts.fingerprint(brain.memories.map { ["updated_at": $0.updated_at as Any, "created_at": $0.created_at as Any] }))")
        await brain.maybePortrait()
        say("portrait: \(brain.portrait?.headline ?? "none") parts \(brain.portrait?.parts.map { "\($0.title)\($0.ids)" } ?? []) error \(brain.portraitError ?? "none") due now \(brain.portraitDue)")
        await brain.maybePortrait()
        say("again: due \(brain.portraitDue) (a second automatic portrait would need the Brain to change and 12 hours)")
        brain.openReading()
        let n = brain.mReading?.insights.count ?? 0
        for i in 0..<n {
            await brain.judge(i, keep: i < 2)
            let it = brain.mReading?.insights[i]
            say("insight \(i): status \(it?.status ?? "-") memoryId \(it?.memoryId ?? -1) error \(brain.mError ?? "none")")
        }
        say("done \(brain.mDone) kept \(brain.mKept) rejected \(brain.mRejected) memories \(brain.memories.count)")
        exit(0)
    }

    /// BRAIN_TEST_MOVE=1 with BRAIN_TEST_KEYCHAIN=1 (an in-memory Keychain), BRAIN_TEST_SERVER_URL=<a local Brain
    /// Server>, BRAIN_TEST_SUPABASE=<a stand-in Supabase connector on this Mac> and BRAIN_TEST_PEOPLE=name:password,…
    /// (three people the local server has): sign-in, account, Perplexity, then moves from the stand-in to the
    /// server, Switch Back, a refused move and a move that picks up halfway. Prints checks and counts only,
    /// never an address or password. Exits 1 if any check fails.
    static func runServer(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        var failures = 0
        func say(_ s: String) { print("SERVER \(s)"); fflush(stdout) }
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            say("\(ok ? "PASS" : "FAIL") \(what)")
        }
        func clearKeychain() {
            for l in BrainServer.labels { Keychain.set("connector-\(l)", nil); Keychain.set("supabase-connector-\(l)", nil) }
            MoveRecord.movedAt = nil
        }
        func ids(_ data: Data?, _ key: String) -> [Int: [String: Any]] {
            let rows = data.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?[key] as? [[String: Any]] } ?? []
            return Dictionary(rows.compactMap { r in (r["id"] as? Int).map { ($0, r) } }, uniquingKeysWith: { a, _ in a })
        }
        guard TestStore.on, let serverText = env["BRAIN_TEST_SERVER_URL"], let supabase = env["BRAIN_TEST_SUPABASE"],
              let supabaseBase = LocalBrain.connectorBase(supabase) else {
            say("needs BRAIN_TEST_KEYCHAIN, BRAIN_TEST_SERVER_URL and BRAIN_TEST_SUPABASE"); exit(1)
        }
        let people = (env["BRAIN_TEST_PEOPLE"] ?? "").split(separator: ",").map { $0.split(separator: ":", maxSplits: 1).map(String.init) }
        guard people.count >= 3, people.allSatisfy({ $0.count == 2 }) else { say("needs BRAIN_TEST_PEOPLE with three people"); exit(1) }
        let (a, b, c) = (people[0], people[1], people[2])
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap-server")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        clearKeychain()

        // Addresses
        check(BrainServer.address("mybrain.example.com")?.absoluteString == "https://mybrain.example.com", "a bare host becomes https://host")
        check(BrainServer.address(" https://MyBrain.Example.com/admin/?x=1#y ")?.absoluteString == "https://mybrain.example.com", "a full https address loses its path")
        check(BrainServer.address("https://mybrain.example.com:8443/")?.absoluteString == "https://mybrain.example.com:8443", "a port is kept")
        check(BrainServer.address("http://mybrain.example.com") == nil, "plain http is refused")
        check(BrainServer.address("ftp://mybrain.example.com") == nil, "another scheme is refused")
        check(BrainServer.address("https://user:pw@mybrain.example.com") == nil, "an address with a user is refused")
        check(BrainServer.address("") == nil && BrainServer.address("nodots") == nil, "empty and dotless hosts are refused")
        check(BrainServer.address("http://localhost:4811") != nil && BrainServer.address("http://127.0.0.1:4811/x") != nil,
              "http on this Mac is allowed on a test run")
        check(BrainServer.address("http://example.com:4811") == nil, "http elsewhere is refused even on a test run")
        check(!BrainServer.isServer(supabase), "the stand-in Supabase connector isn't a server connector")
        check(!BrainServer.isServer("https://abcdefgh.supabase.co/functions/v1/brain/AAAAAAAAAAAAAAAAAAAAAAAAAAAA/mcp"), "a Supabase connector isn't a server connector")
        check(BrainServer.isServer("https://mybrain.example.com/b/AAAAAAAAAAAAAAAAAAAAAAAAAAAA/mcp"), "a server connector is recognised")
        check(!BrainServer.isServer("https://mybrain.example.com/b/short/mcp"), "a short key isn't")

        // Sign in from setup: a wrong password, then the right one typed loosely
        let setup = SetupModel()
        setup.stage = .server
        setup.serverAddress = serverText
        setup.serverName = a[0]
        setup.serverPassword = "wrong-wrong-wrong-wrong"
        await setup.signInToServer()
        check(setup.stage == .server && (setup.error ?? "").contains("don't match"), "a wrong password shows the server's message")
        check(Keychain.get("connector-dashboard") == nil, "a wrong password saves nothing")
        window(WelcomeView().environment(model), 900, 820, dir.appending(path: "setup-welcome.png"))
        window(WelcomeView(setup: setup).environment(model), 900, 760, dir.appending(path: "setup-server-error.png"))
        setup.serverAddress = "mybrain"
        setup.serverPassword = a[1]
        await setup.signInToServer()
        check(setup.stage == .server && (setup.error ?? "").contains("like mybrain.example.com"), "a bad address is explained")
        setup.serverAddress = serverText + "/some/path"
        setup.serverName = "  " + a[0].uppercased() + " "
        setup.serverPassword = " " + a[1].uppercased().replacingOccurrences(of: "-", with: " ") + " "
        await setup.signInToServer()
        check(setup.stage == .claude && setup.error == nil && setup.serverPassword.isEmpty, "sign-in goes on to the Claude step")
        let fourA = BrainServer.labels.compactMap { Keychain.get("connector-\($0)") }
        check(fourA.count == 4 && Set(fourA).count == 4 && fourA.allSatisfy(BrainServer.isServer), "four different server addresses are saved")
        check(BrainServer.inUse, "this Mac now counts as on a server")
        let accountA = try? await BrainServer.account(fourA[3])
        check(accountA?.name.lowercased() == a[0].lowercased() && accountA?.kind == "brain-server"
              && accountA?.counts.memories == 0 && accountA?.counts.tasks == 0, "api/account gives the name and empty counts")
        check(BrainServer.adminPage(of: fourA[3])?.absoluteString == BrainServer.address(serverText)!.absoluteString + "/admin/", "the admin page is the server's /admin/")
        let perplexity = try? await PerplexityPlugin.makeKey(token: "")
        check(perplexity != nil && perplexity == fourA[2], "Perplexity uses the sign-in's address without making a key")
        if let data = try? await LocalBrain.shared.handle("GET", "api/memories", nil) {
            check(ids(data, "memories").isEmpty, "the new Brain answers through the usual routes")
        } else { check(false, "the new Brain answers through the usual routes") }
        model.connected = true
        window(SettingsView().environment(model), 520, 900, dir.appending(path: "settings-server.png"))

        // Use a Brain I Already Have accepts a server connector
        let existing = SetupModel()
        existing.stage = .existing
        existing.existingAddress = "https://mybrain.example.com/notbrain"
        await existing.useExisting()
        check(existing.error != nil && existing.stage == .existing, "Use a Brain I Already Have still refuses junk")
        existing.existingAddress = fourA[0]
        await existing.useExisting()
        check((existing.error ?? "").contains("one AI only") && existing.stage == .existing && Keychain.get("connector-dashboard") == fourA[3],
              "Use a Brain I Already Have explains a server's Claude address and keeps the old one")
        existing.existingAddress = fourA[3]
        await existing.useExisting()
        check(existing.error == nil && existing.stage == .claude && Keychain.get("connector-dashboard") == fourA[3],
              "Use a Brain I Already Have takes a server's dashboard address")
        let pasted = "https://mybrain.example.com/b/AAAAAAAAAAAAAAAAAAAAAAAAAAAA/mcp"
        check(pasted.wholeMatch(of: /https:\/\/[a-z0-9]+\.supabase\.co\/functions\/v1\/brain\/[A-Za-z0-9_-]{20,}\/mcp/) == nil && BrainServer.isServer(pasted),
              "an https server connector is accepted by Use a Brain I Already Have's check")

        // The stand-in Supabase Brain, read directly for comparing
        let (_, sm) = (try? await LocalBrain.send("GET", "api/memories", nil, to: supabaseBase)) ?? (0, Data())
        let (_, st) = (try? await LocalBrain.send("GET", "api/tasks?show=all", nil, to: supabaseBase)) ?? (0, Data())
        let supaM = ids(sm, "memories"), supaT = ids(st, "tasks")
        say("stand-in Supabase has \(supaM.count) memories and \(supaT.count) tasks")
        func sameAsSupabase() async -> Bool {
            guard let md = try? await LocalBrain.shared.handle("GET", "api/memories", nil),
                  let td = try? await LocalBrain.shared.handle("GET", "api/tasks?show=all", nil) else { return false }
            let m = ids(md, "memories"), t = ids(td, "tasks")
            guard Set(m.keys) == Set(supaM.keys), Set(t.keys) == Set(supaT.keys) else { return false }
            let memoriesSame = supaM.allSatisfy { id, r in
                ["content", "category", "source", "created_at", "updated_at"].allSatisfy { m[id]?[$0] as? String == r[$0] as? String }
            }
            let tasksSame = supaT.allSatisfy { id, r in
                let o = t[id] ?? [:]
                return o["title"] as? String == r["title"] as? String && o["done"] as? Bool == r["done"] as? Bool
                    && o["due"] as? String == r["due"] as? String && o["notes"] as? String == r["notes"] as? String
                    && o["priority"] as? Int == r["priority"] as? Int && o["done_at"] as? String == r["done_at"] as? String
                    && o["created_at"] as? String == r["created_at"] as? String
            }
            return memoriesSame && tasksSame
        }
        // Pins: what Supabase had pinned arrives pinned; a Supabase without `pinned` arrives with nothing pinned.
        let supaPinned = Set(supaM.filter { ($0.value["pinned"] as? Bool) == true }.keys)
        let supaHasPins = supaM.values.contains { $0["pinned"] != nil }
        say("stand-in Supabase \(supaHasPins ? "carries pinned (\(supaPinned.count) pinned)" : "has no pinned field")")
        func pinsAsSupabase(_ who: String) async {
            guard let md = try? await LocalBrain.shared.handle("GET", "api/memories", nil) else { return check(false, "\(who): pins readable") }
            let m = ids(md, "memories")
            let pinned = Set(m.filter { ($0.value["pinned"] as? Bool) == true }.keys)
            check(!m.isEmpty && m.values.allSatisfy { $0["pinned"] is Bool }, "\(who): every memory on the server carries pinned")
            check(pinned == supaPinned, supaHasPins
                  ? "\(who): the \(supaPinned.count) pinned memories arrive pinned and the other \(supaM.count - supaPinned.count) unpinned (server has \(pinned.count) pinned)"
                  : "\(who): a source without pinned arrives with nothing pinned (server has \(pinned.count) pinned)")
        }

        // Move from the stand-in Supabase to person B
        clearKeychain()
        for l in BrainServer.labels { Keychain.set("connector-\(l)", supabase) }
        let move = MoveModel()
        move.address = serverText
        move.name = b[0]
        move.password = b[1]
        window(MoveToServerSheet(move: move).environment(model), 500, 560, dir.appending(path: "move-form.png"))
        await move.run()
        check(move.stage == .done && move.error == nil, "the move finishes (error: \(move.error == nil ? "none" : "yes"))")
        if let e = move.error { say("  \(e)") }
        check(move.moved.memories == supaM.count && move.moved.tasks == supaT.count, "it reports \(move.moved.memories) memories and \(move.moved.tasks) to-dos")
        check(move.tasksMayBeMissing, "200 to-dos from Supabase brings the warning")
        check(BrainServer.inUse && BrainServer.labels.allSatisfy { BrainServer.isServer(Keychain.get("connector-\($0)")) }, "all four addresses switched to the server")
        check(BrainServer.labels.allSatisfy { Keychain.get("supabase-connector-\($0)") == supabase }, "the Supabase addresses are kept for Switch Back")
        check(MoveRecord.movedAt.map { abs($0.timeIntervalSinceNow) < 120 } ?? false && MoveRecord.canSwitchBack, "the switch date is saved and Switch Back is offered")
        check((move.claudeCode ?? "").hasPrefix("Test run"), "Claude Code is left alone on a test run")
        check(await sameAsSupabase(), "the server has every memory and to-do, same ids and same text")
        await pinsAsSupabase("B")
        window(MoveToServerSheet(move: move).environment(model), 500, 760, dir.appending(path: "move-done.png"))
        await windowAfterTasks(SettingsView().environment(model), 520, 900, dir.appending(path: "settings-after-move.png"))

        // Moving again from a server is refused at once
        let again = MoveModel()
        again.address = serverText; again.name = b[0]; again.password = b[1]
        await again.run()
        check(again.stage == .form && (again.error ?? "").contains("already on a server"), "a Mac already on a server can't move again")

        // Something new on the server, then Switch Back, then a move into that Brain is refused and changes nothing
        let wrote = try? await LocalBrain.shared.handle("POST", "api/memories", try? JSONSerialization.data(withJSONObject: ["content": "Written on the server after the move", "category": "general"]))
        check(wrote != nil, "a memory can be saved on the server after the move")
        check(MoveRecord.switchBack(), "Switch Back works")
        check(BrainServer.labels.allSatisfy { Keychain.get("connector-\($0)") == supabase } && !BrainServer.inUse, "Switch Back restores the Supabase addresses")
        check(MoveRecord.movedAt == nil && Keychain.get("supabase-connector-dashboard") == nil && !MoveRecord.canSwitchBack, "Switch Back forgets the saved copies")
        window(SettingsView().environment(model), 520, 900, dir.appending(path: "settings-supabase.png"))
        let refused = MoveModel()
        refused.address = serverText; refused.name = b[0]; refused.password = b[1]
        await refused.run()
        check(refused.stage == .moving && (refused.error ?? "").contains("aren't from this one") && (refused.error ?? "").contains("Nothing changed"),
              "a move into a Brain with other notes is refused plainly")
        check(BrainServer.labels.allSatisfy { Keychain.get("connector-\($0)") == supabase } && MoveRecord.movedAt == nil
              && Keychain.get("supabase-connector-dashboard") == nil, "a refused move changes nothing on this Mac")
        window(MoveToServerSheet(move: refused).environment(model), 500, 560, dir.appending(path: "move-refused.png"))

        // A move that stopped halfway: person C already has the first 100 memories
        if let sc = try? await BrainServer.signIn(BrainServer.address(serverText)!, name: c[0], password: c[1]),
           let cb = sc.connectors["dashboard"].flatMap(LocalBrain.connectorBase) {
            let first = supaM.keys.sorted().prefix(100).map { id -> [String: Any] in
                var r = supaM[id]!.filter { MoveModel.memoryKeys.contains($0.key) }
                r["pinned"] = (supaM[id]!["pinned"] as? Bool) ?? false     // as the move sends it
                return r
            }
            let (status, _) = (try? await LocalBrain.send("POST", "api/import", try JSONSerialization.data(withJSONObject: ["memories": first, "tasks": []] as [String: Any]), to: cb)) ?? (0, Data())
            check(status == 200, "half a move into C sent first")
        } else { check(false, "half a move into C sent first") }
        let resume = MoveModel()
        resume.address = serverText; resume.name = c[0]; resume.password = c[1]
        await resume.run()
        check(resume.stage == .done && resume.error == nil, "a move that stopped halfway finishes")
        check(resume.total == supaM.count - 100 + supaT.count, "it sent only what was missing (\(resume.total))")
        check(await sameAsSupabase(), "C's Brain matches Supabase exactly")
        await pinsAsSupabase("C")
        check(MoveRecord.switchBack(), "and switches back for the next run")

        say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        say("SNAPSHOTS \(dir.path)")
        exit(failures == 0 ? 0 : 1)
    }

    /// BRAIN_TEST_MOVE=website with BRAIN_TEST_KEYCHAIN=1, BRAIN_TEST_SERVER=<serve.py --demo with a password, the
    /// Brain website>, BRAIN_TEST_WEBSITE_PASSWORD=<its password>, BRAIN_TEST_SERVER_URL=<a local Brain Server> and
    /// BRAIN_TEST_PEOPLE=name:password,name:password: signs in to the website the way the app does, then moves
    /// from it to the server (two refused tries first), checks the data and server mode, and switches back.
    /// Prints checks and counts only. Exits 1 if any check fails.
    static func runWebsiteMove(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        var failures = 0
        func say(_ s: String) { print("WEBMOVE \(s)"); fflush(stdout) }
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            say("\(ok ? "PASS" : "FAIL") \(what)")
        }
        func rows(_ data: Data?, _ key: String) -> [Int: [String: Any]] {
            let r = data.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?[key] as? [[String: Any]] } ?? []
            return Dictionary(r.compactMap { x in (x["id"] as? Int).map { ($0, x) } }, uniquingKeysWith: { a, _ in a })
        }
        guard TestStore.on, env["BRAIN_TEST_SERVER"] != nil, let serverText = env["BRAIN_TEST_SERVER_URL"],
              let websitePassword = env["BRAIN_TEST_WEBSITE_PASSWORD"] else {
            say("needs BRAIN_TEST_KEYCHAIN, BRAIN_TEST_SERVER, BRAIN_TEST_WEBSITE_PASSWORD and BRAIN_TEST_SERVER_URL"); exit(1)
        }
        let people = (env["BRAIN_TEST_PEOPLE"] ?? "").split(separator: ",").map { $0.split(separator: ":", maxSplits: 1).map(String.init) }
        guard people.count >= 2, people.allSatisfy({ $0.count == 2 }) else { say("needs BRAIN_TEST_PEOPLE with two people"); exit(1) }
        let (a, b) = (people[0], people[1])
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap-server")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A Debug build shares the real app's cookie stores: clear the test website's (this Mac's address only).
        func forgetTestCookies() async {
            guard let host = Brain.server.host(), host == "127.0.0.1" || host == "localhost" else { return }
            await MapBridge.forgetCookies()
            for c in HTTPCookieStorage.shared.cookies ?? [] where c.domain == host { HTTPCookieStorage.shared.deleteCookie(c) }
        }
        await forgetTestCookies()

        // Website mode, signed in the way the app's sign-in screen does it
        Brain.isLocal = false
        let noToken = try? await BrainAPI(token: "").request("GET", "api/memories")
        check(noToken == nil, "the website refuses reads without this Mac's token")
        do { try await model.signIn(password: websitePassword) } catch { say("sign-in to the website failed"); exit(1) }
        guard let token = Keychain.token else { say("no app token"); exit(1) }
        check(!Brain.isLocal && model.connected && BrainServer.labels.allSatisfy { Keychain.get("connector-\($0)") == nil },
              "this Mac is in website mode with no connector addresses")
        let webM = rows(try? await BrainAPI(token: token).request("GET", "api/memories"), "memories")
        let webT = rows(try? await BrainAPI(token: token).request("GET", "api/tasks?show=all"), "tasks")
        check(!webM.isEmpty && !webT.isEmpty, "the website has \(webM.count) memories and \(webT.count) to-dos")
        window(SettingsView().environment(model), 520, 760, dir.appending(path: "settings-website.png"))

        func websiteUnchanged() -> Bool {
            !Brain.isLocal && Keychain.token == token && model.connected
                && BrainServer.labels.allSatisfy { Keychain.get("connector-\($0)") == nil }
                && Keychain.get("website-app-token") == nil && Keychain.get("website-address") == nil
                && MoveRecord.movedAt == nil && MoveRecord.movedFrom == nil
        }

        // Refused 1: a wrong password, at the sign-in step
        let wrong = MoveModel()
        check(wrong.fromWebsite, "the move knows it reads from a website")
        wrong.address = serverText; wrong.name = a[0]; wrong.password = "wrong-wrong-wrong-wrong"
        await wrong.run()
        check(wrong.stage == .moving && (wrong.error ?? "").contains("don't match") && (wrong.error ?? "").contains("still using your Brain website"),
              "a wrong server password stops the move plainly")
        check(websiteUnchanged(), "and changes nothing on this Mac")

        // Refused 2: person A's Brain already has a note of its own
        if let sa = try? await BrainServer.signIn(BrainServer.address(serverText)!, name: a[0], password: a[1]),
           let base = sa.connectors["dashboard"].flatMap(LocalBrain.connectorBase) {
            let (status, _) = (try? await LocalBrain.send("POST", "api/memories", try JSONSerialization.data(withJSONObject: ["content": "A note written on the server first"]), to: base)) ?? (0, Data())
            check(status == 201, "person A has a note of their own")
        } else { check(false, "person A has a note of their own") }
        let full = MoveModel()
        full.address = serverText; full.name = a[0]; full.password = a[1]
        await full.run()
        check(full.stage == .moving && (full.error ?? "").contains("aren't from this one"), "a move into a Brain with other notes is refused")
        check(websiteUnchanged(), "and changes nothing on this Mac")
        window(MoveToServerSheet(move: full).environment(model), 500, 560, dir.appending(path: "move-website-refused.png"))

        // The move, into person B
        let move = MoveModel()
        move.address = serverText; move.name = b[0]; move.password = b[1]
        window(MoveToServerSheet(move: move).environment(model), 500, 560, dir.appending(path: "move-website-form.png"))
        await move.run()
        check(move.stage == .done && move.error == nil, "the move from the website finishes")
        if let e = move.error { say("  \(e)") }
        check(move.moved.memories == webM.count && move.moved.tasks == webT.count, "it reports \(move.moved.memories) memories and \(move.moved.tasks) to-dos")
        check(Brain.isLocal && BrainServer.inUse && BrainServer.labels.allSatisfy { BrainServer.isServer(Keychain.get("connector-\($0)")) },
              "this Mac is in server mode with four server addresses")
        check(Keychain.token == nil && Keychain.get("website-app-token") == token && Keychain.get("website-address") == Brain.server.absoluteString,
              "the website sign-in is kept under its own names for Switch Back")
        check(MoveRecord.movedFrom == .website && MoveRecord.movedAt.map { abs($0.timeIntervalSinceNow) < 120 } ?? false && MoveRecord.canSwitchBack,
              "the switch date is saved and Switch Back is offered")
        check((move.claudeCode ?? "").hasPrefix("Test run"), "Claude Code is left alone on a test run")
        // Read the way the app now does (BrainAPI goes to this Mac's own connector code, then the server)
        let srvM = rows(try? await BrainAPI(token: Keychain.token ?? "").request("GET", "api/memories"), "memories")
        let srvT = rows(try? await BrainAPI(token: Keychain.token ?? "").request("GET", "api/tasks?show=all"), "tasks")
        func same(_ x: Any?, _ y: Any?) -> Bool { "\(x ?? NSNull())" == "\(y ?? NSNull())" }
        func sameTime(_ x: Any?, _ y: Any?) -> Bool { String("\(x ?? "")".prefix(19)) == String("\(y ?? "")".prefix(19)) }
        check(Set(srvM.keys) == Set(webM.keys) && Set(srvT.keys) == Set(webT.keys), "the server has the same memory and to-do ids")
        check(webM.allSatisfy { id, r in ["content", "category", "source"].allSatisfy { same(srvM[id]?[$0], r[$0]) }
                                        && ["created_at", "updated_at"].allSatisfy { sameTime(srvM[id]?[$0], r[$0]) } },
              "every memory's text, topic, source and times match")
        check(webT.allSatisfy { id, r in ["title", "notes", "due", "priority", "done", "source"].allSatisfy { same(srvT[id]?[$0], r[$0]) }
                                        && ["created_at", "done_at"].allSatisfy { sameTime(srvT[id]?[$0], r[$0]) } },
              "every to-do matches")
        let webPinned = Set(webM.filter { ($0.value["pinned"] as? Bool) == true }.keys)
        let srvPinned = Set(srvM.filter { ($0.value["pinned"] as? Bool) == true }.keys)
        check(!webPinned.isEmpty && srvPinned == webPinned && srvM.values.allSatisfy { $0["pinned"] is Bool },
              "the website's \(webPinned.count) pinned memories arrive pinned and the other \(webM.count - webPinned.count) unpinned (server has \(srvPinned.count) pinned)")
        let gen = model.generation
        await windowAfterTasks(MoveToServerSheet(move: move).environment(model), 500, 820, dir.appending(path: "move-website-done.png"))
        check(model.generation > gen && model.connected, "the finish screen reloads the app from the server")
        await windowAfterTasks(SettingsView().environment(model), 520, 900, dir.appending(path: "settings-after-website-move.png"))

        // Switch Back to the website
        check(MoveRecord.switchBack(), "Switch Back works")
        check(!Brain.isLocal && Keychain.token == token && BrainServer.labels.allSatisfy { Keychain.get("connector-\($0)") == nil },
              "Switch Back restores website mode and this Mac's token")
        check(Keychain.get("website-app-token") == nil && Keychain.get("website-address") == nil && MoveRecord.movedAt == nil
              && MoveRecord.movedFrom == nil && !MoveRecord.canSwitchBack, "Switch Back forgets the saved copies")
        model.reconnect()
        let backM = rows(try? await BrainAPI(token: Keychain.token ?? "").request("GET", "api/memories"), "memories")
        let backT = rows(try? await BrainAPI(token: Keychain.token ?? "").request("GET", "api/tasks?show=all"), "tasks")
        check(Set(backM.keys) == Set(webM.keys) && Set(backT.keys) == Set(webT.keys)
              && webM.allSatisfy { id, r in same(backM[id]?["content"], r["content"]) && same(backM[id]?["updated_at"], r["updated_at"]) }
              && webT.allSatisfy { id, r in same(backT[id]?["updated_at"], r["updated_at"]) },
              "the app reads the website again, and its Brain is unchanged")

        model.connected = false     // stops the map asking the website for a fresh session
        await forgetTestCookies()
        say(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        say("SNAPSHOTS \(dir.path)")
        exit(failures == 0 ? 0 : 1)
    }

    static func run(_ model: AppModel, _ brain: BrainModel) async {
        if ProcessInfo.processInfo.environment["BRAIN_TEST_MOVE"] == "website" { return await runWebsiteMove(model) }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_MOVE"] != nil { return await runServer(model) }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_START"] != nil,
           localTest || ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil { return await runStart(model, brain) }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_PIN"] != nil,
           localTest || ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil { return await runPin(model, brain) }
        if localTest, ProcessInfo.processInfo.environment["BRAIN_TEST_MIRROR"] != nil { return await runMirrorLocal(model, brain) }
        if localTest { return await runLocal(model, brain) }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_MIRROR"] != nil, ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil {
            return await runMirror(model, brain)
        }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_TIDYALL"] != nil, ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil {
            return await runTidyAll(model, brain)
        }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_QUESTIONS"] != nil, ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil {
            return await runQuestions(model, brain)
        }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_LAYOUT"] != nil { return await runLayout(model, brain) }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_TIDY"] != nil, ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil {
            return await runTidyAndHistory(model, brain)
        }
        if ProcessInfo.processInfo.environment["BRAIN_TEST_UPDATE"] != nil { return await runUpdate() }
        if let f = ProcessInfo.processInfo.environment["BRAIN_TEST_IMPORT"], ProcessInfo.processInfo.environment["BRAIN_TEST_SERVER"] != nil {
            return await runImport(brain, files: f.split(separator: ":").map(String.init))
        }
        await model.refresh()
        await brain.load()
        await model.suggest()
        try? await Task.sleep(for: .seconds(1))
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = model.widget ?? .placeholder

        for (name, size, w, h) in [("widget-small", WidgetSize.small, 170.0, 170.0),
                                   ("widget-medium", .medium, 364, 170), ("widget-large", .large, 364, 382)] {
            let view = BrainWidgetView(data: data, connected: true, size: size)
                .padding(16)
                .frame(width: w, height: h)
                .background(SpaceBackground())
                .clipShape(.rect(cornerRadius: 22))
                .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: view)
            r.scale = 2
            write(r.nsImage, dir.appending(path: "\(name).png"))
        }
        window(TodoView().environment(model), 1000, 760, dir.appending(path: "todo.png"))
        window(MenuBarView().environment(model), 320, 420, dir.appending(path: "menubar.png"))
        window(SignInView().environment(model), 900, 620, dir.appending(path: "signin.png"))
        window(MemoryCards().environment(brain), 420, 700, dir.appending(path: "memories-list.png"))
        brain.selected = brain.memories.first(where: { !brain.connected(to: $0.id).isEmpty })?.id
        window(MemoryCards().environment(brain), 420, 700, dir.appending(path: "memory-detail.png"))
        brain.selected = nil
        await brain.ask("What am I building?")
        window(AskPane().environment(brain).environment(model), 900, 640, dir.appending(path: "ask.png"))
        print("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    private static func window(_ content: some View, _ w: CGFloat, _ h: CGFloat, _ url: URL) {
        let host = NSHostingView(rootView: NavigationStack { content }.background(Color(red: 0.11, green: 0.11, blue: 0.13)).preferredColorScheme(.dark).tint(Color(hex: "#a597ff")))
        let win = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: w, height: h), styleMask: [.titled, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now.addingTimeInterval(1.2))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        win.orderOut(nil)
    }

    /// Like window(), but lets the view's own .task work (network calls) finish before drawing it.
    private static func windowAfterTasks(_ content: some View, _ w: CGFloat, _ h: CGFloat, _ url: URL) async {
        let host = NSHostingView(rootView: NavigationStack { content }.background(Color(red: 0.11, green: 0.11, blue: 0.13)).preferredColorScheme(.dark).tint(Color(hex: "#a597ff")))
        let win = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: w, height: h), styleMask: [.titled, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .seconds(2))
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        win.orderOut(nil)
    }

    private static func write(_ image: NSImage?, _ url: URL) {
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif

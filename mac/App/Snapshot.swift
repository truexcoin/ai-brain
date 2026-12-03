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
        window(SettingsView().environment(model), 520, 760, dir.appending(path: "settings-local.png"))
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

    static func run(_ model: AppModel, _ brain: BrainModel) async {
        if localTest { return await runLocal(model, brain) }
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

    private static func write(_ image: NSImage?, _ url: URL) {
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif

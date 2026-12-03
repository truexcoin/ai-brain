import ServiceManagement
import SwiftUI
import WebKit

@main
struct BrainApp: App {
    @State private var model = AppModel()
    @State private var brain = BrainModel()

    init() {
        // "This Mac" mode: every request the app makes is answered inside the app.
        BrainAPI.local = { method, path, body in try await LocalBrain.shared.handle(method, path, body) }
        signal(SIGPIPE, SIG_IGN)       // a Claude Code that exits early must not take the app with it
        Brain.rememberServer()
        Updater.cleanUp()
        ClaudeEngine.warmUp()
    }

    var body: some Scene {
        WindowGroup("Brain", id: "main") {
            RootView()
                .environment(model)
                .environment(brain)
                .preferredColorScheme(.dark)
                .frame(minWidth: 880, minHeight: 580)
        }
        .defaultSize(width: 1320, height: 840)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await Updater.shared.check() } }
                    .disabled(Updater.repo == nil)
            }
            CommandGroup(after: .newItem) {
                Button("New Task") { model.pane = .todo; model.focusAdd += 1 }
                    .keyboardShortcut("t")
                    .disabled(!model.connected)
            }
            CommandGroup(after: .toolbar) {
                Button("Refresh") { Task { await model.refresh() } }
                    .keyboardShortcut("r")
                    .disabled(!model.connected)
            }
        }

        MenuBarExtra {
            MenuBarView().environment(model).preferredColorScheme(.dark)
        } label: {
            Image(systemName: "brain.head.profile")
            if model.connected, !model.tasks.isEmpty { Text("\(model.tasks.count)") }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}

enum Pane: String, Hashable, CaseIterable {
    case memories, ask, tidy, importer, todo
}

enum SidebarItem: Hashable {
    case pane(Pane)
    case topic(String)
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain

    var body: some View {
        Group {
            if model.connected { MainView() } else { WelcomeView() }
        }
        .tint(Color(hex: "#a597ff"))
        .sheet(isPresented: Binding(get: { Updater.shared.shouldOffer || Updater.shared.installing },
                                    set: { if !$0 && !Updater.shared.installing && !Updater.shared.restarting { Updater.shared.later() } })) {
            UpdateSheet(updater: Updater.shared).preferredColorScheme(.dark)
        }
        .alert(Updater.shared.notice ?? "", isPresented: Binding(get: { Updater.shared.notice != nil },
                                                                set: { if !$0 { Updater.shared.notice = nil } })) {
            Button("OK") { Updater.shared.notice = nil }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BRAIN_SNAPSHOT"] != nil { return }
            #endif
            #if DEBUG
            // Test: BRAIN_TEST_AUTOINSTALL=1 BRAIN_TEST_VERSION=1.0 checks, shows the prompt, then installs
            // over this copy and restarts, the same way a click on Install and Restart does.
            if ProcessInfo.processInfo.environment["BRAIN_TEST_AUTOINSTALL"] != nil {
                await Updater.shared.check()
                try? await Task.sleep(for: .seconds(2))
                await Updater.shared.install()
                return
            }
            #endif
            Updater.shared.checkIfDue()
        }
        .onChange(of: model.connected, initial: true) { _, on in
            if on { brain.start(session: { await model.webSession() }) } else { brain.stop() }
        }
        #if DEBUG
        .task { if Snapshot.enabled { await Snapshot.run(model, brain) } }
        #endif
        .onOpenURL { url in
            if url.host() == "todo" { model.pane = .todo }
            if url.host() == "brain" { model.pane = .memories }
        }
    }
}

// MARK: - Sign in

struct SignInView: View {
    var back: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @State private var address = Brain.hasServer ? (Brain.server.host() ?? "") + (Brain.server.path == "/" ? "" : Brain.server.path) : ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            SpaceBackground().ignoresSafeArea()
            VStack(spacing: 18) {
                if let back {
                    Button(action: back) { Label("Back", systemImage: "chevron.left") }
                        .buttonStyle(.borderless).frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white, Color(hex: "#a597ff"))
                    .symbolEffect(.breathe, isActive: !busy)
                VStack(spacing: 6) {
                    Text("Connect to your Brain").font(.title.bold())
                    Text("Enter your Brain dashboard's address and password. This Mac gets its own key, so you only do this once.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                TextField("Dashboard address, like brain.example.com", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .textContentType(.URL)
                    .disabled(busy)
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focused)
                    .onSubmit(connect)
                    .disabled(busy)
                if let error {
                    Text(error).font(.callout).foregroundStyle(Color(hex: "#ff8a7a")).multilineTextAlignment(.center)
                }
                Button(action: connect) {
                    Text(busy ? "Connecting…" : "Connect").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(password.isEmpty || address.isEmpty || busy)
            }
            .padding(32)
            .frame(width: 400)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
        }
        .onAppear { focused = true }
    }

    private func connect() {
        guard !password.isEmpty, !busy else { return }
        guard Brain.setServer(address) != nil else {
            error = "Enter your dashboard's https address, like brain.example.com."
            return
        }
        busy = true
        error = nil
        Task {
            do { try await model.signIn(password: password) } catch { self.error = error.localizedDescription }
            password = ""
            busy = false
        }
    }
}

// MARK: - Main window

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain

    var body: some View {
        let selection = Binding<SidebarItem?>(
            get: {
                if model.pane == .memories, let t = brain.topic { return .topic(t) }
                return .pane(model.pane)
            },
            set: { item in
                switch item {
                case .pane(let p)?:
                    model.pane = p
                    if p == .memories { brain.topic = nil }
                case .topic(let t)?:
                    model.pane = .memories
                    brain.topic = t
                case nil: break
                }
            })
        NavigationSplitView {
            List(selection: selection) {
                Label("Memories", systemImage: "point.3.connected.trianglepath.dotted")
                    .badge(brain.memories.count)
                    .tag(SidebarItem.pane(.memories))
                Label("Ask", systemImage: "sparkles").tag(SidebarItem.pane(.ask))
                Label("Tidy", systemImage: "wand.and.sparkles").tag(SidebarItem.pane(.tidy))
                Label("Import", systemImage: "square.and.arrow.down").tag(SidebarItem.pane(.importer))
                Label("To-do", systemImage: "checklist")
                    .badge(model.tasks.count)
                    .tag(SidebarItem.pane(.todo))
                if !brain.topics.isEmpty {
                    SwiftUI.Section("Topics") {
                        ForEach(brain.topics, id: \.name) { t in
                            Label {
                                Text(t.name.capitalized)
                            } icon: {
                                Circle().fill(Color(hex: TopicColor.hex(t.name))).frame(width: 9, height: 9)
                                    .shadow(color: Color(hex: TopicColor.hex(t.name)).opacity(0.8), radius: 3)
                            }
                            .badge(t.count)
                            .tag(SidebarItem.topic(t.name))
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            switch model.pane {
            case .memories: MemoriesPane()
            case .ask: AskPane()
            case .tidy: TidyView()
            case .importer: ImportView()
            case .todo: TodoView()
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            if Brain.isLocal && model.connected {
                SwiftUI.Section("Your Brain") {
                    LabeledContent("Runs on") { Text("This Mac and your Supabase project").foregroundStyle(.secondary) }
                    ConnectorAddresses()
                }
                SwiftUI.Section("Claude for Ask, Tidy and Suggest Tasks") { ClaudeChoice() }
                SwiftUI.Section {
                    Toggle("Open Brain when you log in", isOn: $atLogin)
                        .onChange(of: atLogin) { _, on in
                            if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                        }
                    Text("Keeps the widget and menu bar up to date. On this Mac, Brain is the server.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Disconnect This Mac", role: .destructive) { Task { await model.signOut() } }
                    Text("Forgets the connector addresses on this Mac. Your memories and connectors keep working; copy the addresses first if you need them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                LabeledContent("Brain") { Text(Brain.server.host() ?? "").foregroundStyle(.secondary) }
                LabeledContent("This Mac") {
                    Text(model.connected ? "Connected" : "Not connected").foregroundStyle(.secondary)
                }
                if model.connected {
                    Button("Disconnect This Mac", role: .destructive) { Task { await model.signOut() } }
                    Text("Removes this Mac's key from your Brain. The widget stops updating until you sign in again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                SwiftUI.Section("Claude for importing chat exports") { ClaudeChoice() }
            }
            SwiftUI.Section("Updates") { UpdateSettings() }
            Text("Add the widget: right-click the desktop, choose Edit Widgets, and search for Brain.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }
}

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
                .frame(minWidth: 1000, minHeight: 620)
        }
        .defaultSize(width: 1320, height: 840)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await Updater.shared.check() } }
                    .disabled(Updater.repo == nil)
            }
            CommandGroup(after: .newItem) {
                Button("Import from Another AI or Files…") { model.showImport = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(!model.connected)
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
            SettingsView().environment(model).environment(brain).preferredColorScheme(.dark)
        }
    }
}

enum Pane: String, Hashable, CaseIterable {
    case memories, ask, tidy, questions, mirror, todo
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
        .onChange(of: model.generation) {
            guard model.connected else { return }
            brain.stop()     // the map and memories came from where the Brain was before the move
            brain.start(session: { await model.webSession() })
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

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain: BrainModel?
    @Environment(\.openWindow) private var openWindow
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var connectors = 0     // bumped when this Mac's connector addresses change

    var body: some View {
        Form {
            let _ = connectors   // a move or Switch Back changes which of the parts below shows
            if model.connected {
                SwiftUI.Section("Import") {
                    Button("Import from Claude, ChatGPT or Your Files…") {
                        model.showImport = true
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    Text("Bring in what your other AIs know about you, or what your notes and documents say. You choose what to keep.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let brain, brain.startWith != nil {
                    SwiftUI.Section("Start every chat with") { StartChoice(brain: brain) }
                }
            }
            if Brain.isLocal && model.connected {
                let onServer = BrainServer.inUse
                SwiftUI.Section("Your Brain") {
                    LabeledContent("Runs on") {
                        Text(onServer ? "This Mac and a Brain Server" : "This Mac and your Supabase project").foregroundStyle(.secondary)
                    }
                    ConnectorAddresses().id(connectors)
                }
                if onServer {
                    SwiftUI.Section("Your Server") { YourServerRows { connectors += 1 } }
                } else {
                    SwiftUI.Section("Move to My Server") { MoveToServerRows(fromWebsite: false) { connectors += 1 } }
                }
                SwiftUI.Section("Claude for Ask, Tidy and Suggest Tasks") { ClaudeChoice() }
                SwiftUI.Section {
                    Toggle("Open Brain when you log in", isOn: $atLogin)
                        .onChange(of: atLogin) { _, on in
                            if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                        }
                    Text("Keeps the widget and menu bar up to date. On this Mac, Brain is the server.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !onServer {   // on a server, Your Server has Sign Out of This Server instead
                        Button("Disconnect This Mac", role: .destructive) { Task { await model.signOut() } }
                        Text("Forgets the connector addresses on this Mac. Your memories and connectors keep working; copy the addresses first if you need them.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
                    SwiftUI.Section("Move to My Server") { MoveToServerRows(fromWebsite: true) { connectors += 1 } }
                }
                SwiftUI.Section("Claude for importing chat exports") { ClaudeChoice() }
            }
            SwiftUI.Section("Updates") { UpdateSettings() }
            Text("Add the widget: right-click the desktop, choose Edit Widgets, and search for Brain.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .task(id: model.connected) { if model.connected { await brain?.loadSettings() } }
    }
}

/// Start every chat with: Your Core or Everything. Settings shows it only when the Brain has the
/// setting (an older connector answers 404).
struct StartChoice: View {
    let brain: BrainModel
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        Picker("Start every chat with", selection: Binding(get: { brain.startWith ?? .core }, set: { change($0) })) {
            ForEach(StartWith.allCases, id: \.self) { s in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(s))
                    Text(Self.detail(s)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 3)
                .tag(s)
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(saving)
        if let error {
            Text(error).font(.caption).foregroundStyle(.red)
        }
    }

    static func title(_ s: StartWith) -> String { s == .core ? "Your Core" : "Everything" }

    static func detail(_ s: StartWith) -> String {
        switch s {
        case .core: "AIs load the memories you pin (about 1,500 tokens), and search for the rest."
        case .everything: "AIs load every memory at the start of each chat. They know the most, and each chat uses more of the AI's space."
        }
    }

    private func change(_ s: StartWith) {
        guard s != brain.startWith, !saving else { return }
        saving = true
        error = nil
        Task {
            do { try await brain.setStart(s) }
            catch let e as BrainError where e.isNotFound {}     // an older connector: the setting hides itself
            catch { self.error = "Couldn't change how chats start. \(error.localizedDescription)" }
            saving = false
        }
    }
}

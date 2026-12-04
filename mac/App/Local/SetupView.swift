// The first thing a new user sees: set up a Brain on this Mac (no server), use a Brain made with
// setup.sh, sign in to a Brain Server someone runs, or connect to a Brain dashboard website.
import SwiftUI
import UniformTypeIdentifiers

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @State private var setup: SetupModel
    @State private var website = false

    init(setup: SetupModel? = nil) { _setup = State(initialValue: setup ?? SetupModel()) }

    var body: some View {
        ZStack {
            SpaceBackground().ignoresSafeArea()
            Group {
                if website {
                    SignInView(back: { website = false })
                } else {
                    card
                }
            }
            .padding(32)
        }
    }

    @ViewBuilder private var card: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch setup.stage {
            case .welcome: welcome
            case .token: TokenStep(setup: setup)
            case .project: ProjectStep(setup: setup)
            case .running: RunningStep(setup: setup)
            case .existing: ExistingStep(setup: setup)
            case .server: ServerStep(setup: setup)
            case .claude: ClaudeStep(next: { setup.stage = .done })
            case .done: DoneStep(finish: { model.finishLocalSetup() })
            }
        }
        .padding(30)
        .frame(width: 520)
        .background(Color(red: 0.07, green: 0.07, blue: 0.11).opacity(0.82), in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.1)))
        .environment(\.colorScheme, .dark)
        .animation(.snappy, value: setup.stage)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "brain.head.profile")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.white, Color(hex: "#a597ff"))
                .symbolEffect(.breathe)
            VStack(alignment: .leading, spacing: 6) {
                Text("Welcome to Brain").font(.largeTitle.bold())
                Text("One memory that Claude, ChatGPT and your other AIs share, and this app to see it, ask it questions and keep your to-dos.")
                    .foregroundStyle(.secondary)
            }
            ChoiceButton(icon: "sparkles", title: "Set Up a New Brain",
                         detail: "About 5 minutes, all done for you. Free: it uses your own Supabase account. No server needed.",
                         prominent: true) { setup.stage = .token }
            ChoiceButton(icon: "link", title: "Use a Brain I Already Have",
                         detail: "You ran setup.sh before. Paste one of its connector addresses.") { setup.stage = .existing }
            ChoiceButton(icon: "server.rack", title: "Use a Brain Server",
                         detail: "Someone who runs a Brain server gave you a name and password.") { setup.stage = .server }
            ChoiceButton(icon: "globe", title: "Connect to My Brain Website",
                         detail: "Your Brain dashboard runs on a server. Sign in with its password.") { website = true }
        }
    }
}

private struct ChoiceButton: View {
    var icon: String, title: String, detail: String
    var prominent = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon).font(.title2).frame(width: 30).foregroundStyle(Color(hex: "#a597ff"))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).padding(.top, 4)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(prominent ? 0.10 : 0.05), in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(prominent ? 0.25 : 0.08)))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct StepHeader: View {
    var title: String, detail: String
    var back: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let back {
                Button(action: back) { Label("Back", systemImage: "chevron.left") }.buttonStyle(.borderless)
            }
            Text(title).font(.title.bold())
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ErrorText: View {
    var text: String?
    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Color(hex: "#ffb25c")).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Supabase sign-in

private struct TokenStep: View {
    @Bindable var setup: SetupModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        StepHeader(title: "Sign In to Supabase",
                   detail: "Your memories live in your own free Supabase project. Brain needs a one-time access token to set it up, and forgets it afterwards.",
                   back: { setup.stage = .welcome })
        VStack(alignment: .leading, spacing: 10) {
            Text("1. Open Supabase and sign in (or sign up, it's free).").font(.callout)
            Text("2. Click Generate New Token, name it Brain, and copy it.").font(.callout)
            Button { openURL(URL(string: "https://supabase.com/dashboard/account/tokens")!) } label: {
                Label("Open Supabase Access Tokens", systemImage: "arrow.up.right.square")
            }
            Text("3. Paste it here.").font(.callout)
            SecureField("sbp_…", text: $setup.token)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .onSubmit { Task { await setup.checkToken() } }
        }
        ErrorText(text: setup.error)
        HStack {
            Spacer()
            Button(setup.busy ? "Checking…" : "Continue") { Task { await setup.checkToken() } }
                .buttonStyle(.glassProminent).controlSize(.large)
                .disabled(setup.token.trimmingCharacters(in: .whitespaces).count < 20 || setup.busy)
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Which project

private struct ProjectStep: View {
    @Bindable var setup: SetupModel

    var body: some View {
        StepHeader(title: "Where Your Brain Lives",
                   detail: "A new project keeps your Brain separate from anything else. The free plan allows two active projects.",
                   back: { setup.stage = .token })
        Picker("", selection: $setup.useNew) {
            Text("Make a new project (recommended)").tag(true)
            Text("Use one of my projects").tag(false).disabled(setup.projects.isEmpty)
        }
        .pickerStyle(.radioGroup).labelsHidden()
        if setup.useNew {
            Picker("Region", selection: $setup.region) {
                ForEach(SetupModel.regions, id: \.0) { Text($0.1).tag($0.0) }
            }
            Text("Pick the one closest to you.").font(.caption).foregroundStyle(.secondary)
            if setup.activeProjects >= 2 {
                Text("You already have \(setup.activeProjects) active projects. Free accounts allow two, so pause one in Supabase first, or use one of yours.")
                    .font(.callout).foregroundStyle(Color(hex: "#ffb25c")).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Picker("Project", selection: $setup.picked) {
                Text("Choose…").tag(String?.none)
                ForEach(setup.projects) { p in Text("\(p.name) (\(p.region ?? ""))").tag(Optional(p.key)) }
            }
            Text("Brain adds three tables (memories, brain_keys, tasks) and one function (brain). It leaves everything else alone.")
                .font(.caption).foregroundStyle(.secondary)
        }
        ErrorText(text: setup.error)
        HStack {
            Spacer()
            Button("Set Up My Brain") { Task { await setup.run() } }
                .buttonStyle(.glassProminent).controlSize(.large)
                .disabled(!setup.useNew && setup.picked == nil)
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Progress

private struct RunningStep: View {
    @Bindable var setup: SetupModel
    private let names: [(SetupModel.Step, String)] = [
        (.project, "Making your Supabase project"), (.database, "Setting up the database"),
        (.connector, "Putting your connector online"), (.keys, "Making keys for Claude, ChatGPT, Perplexity and this app"),
        (.check, "Checking it all answers"),
    ]

    var body: some View {
        StepHeader(title: "Setting Up Your Brain", detail: "Keep this window open. It takes about 5 minutes.")
        VStack(alignment: .leading, spacing: 12) {
            ForEach(names, id: \.0) { step, name in
                HStack(spacing: 10) {
                    Group {
                        switch setup.steps[step] {
                        case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: "#4dff8f"))
                        case false?:
                            if setup.error == nil { ProgressView().controlSize(.small) }
                            else { Image(systemName: "xmark.circle.fill").foregroundStyle(Color(hex: "#ff8a7a")) }
                        case nil: Image(systemName: "circle").foregroundStyle(.tertiary)
                        }
                    }
                    .frame(width: 18)
                    Text(name).foregroundStyle(setup.steps[step] == nil ? .secondary : .primary)
                }
            }
        }
        if let note = setup.waitingNote { Text(note).font(.callout).foregroundStyle(.secondary) }
        ErrorText(text: setup.error)
        if setup.error != nil {
            HStack {
                Button("Back") { setup.error = nil; setup.stage = .project }
                Spacer()
                Button("Try Again") { Task { await setup.run() } }.buttonStyle(.glassProminent)
            }
        }
    }
}

// MARK: - Existing Brain

private struct ExistingStep: View {
    @Bindable var setup: SetupModel
    var body: some View {
        StepHeader(title: "Use a Brain You Have",
                   detail: "Paste a connector address from my-connectors.txt (the \"dashboard\" one is best), or one from a Brain Server. Brain keeps it in your Keychain.",
                   back: { setup.stage = .welcome })
        SecureField("https://….supabase.co/functions/v1/brain/…/mcp", text: $setup.existingAddress)
            .textFieldStyle(.roundedBorder).controlSize(.large)
            .onSubmit { Task { await setup.useExisting() } }
        ErrorText(text: setup.error)
        HStack {
            Spacer()
            Button(setup.busy ? "Checking…" : "Continue") { Task { await setup.useExisting() } }
                .buttonStyle(.glassProminent).controlSize(.large)
                .disabled(setup.existingAddress.isEmpty || setup.busy)
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Brain Server

/// The server's address, your name and your password: setup and Move to My Server both ask for these.
struct ServerFields: View {
    @Binding var address: String
    @Binding var name: String
    @Binding var password: String
    var disabled = false
    var submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Server address, like mybrain.example.com", text: $address)
                .textFieldStyle(.roundedBorder).controlSize(.large).textContentType(.URL).autocorrectionDisabled()
            TextField("Your name", text: $name)
                .textFieldStyle(.roundedBorder).controlSize(.large).autocorrectionDisabled()
            SecureField("Password, like abcde-fghjk-mnpqr-stuvw", text: $password)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .onSubmit(submit)
            Label("The person who runs this server can see what's in your Brain.", systemImage: "eye")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .disabled(disabled)
    }

    static func ready(_ address: String, _ name: String, _ password: String) -> Bool {
        ![address, name, password].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

struct ServerStep: View {
    @Bindable var setup: SetupModel
    private var ready: Bool { ServerFields.ready(setup.serverAddress, setup.serverName, setup.serverPassword) && !setup.busy }

    var body: some View {
        StepHeader(title: "Sign In to a Brain Server",
                   detail: "Type the server's address and the name and password you were given. Brain keeps your connector addresses in your Keychain.",
                   back: { setup.error = nil; setup.stage = .welcome })
        ServerFields(address: $setup.serverAddress, name: $setup.serverName, password: $setup.serverPassword,
                     disabled: setup.busy) { if ready { Task { await setup.signInToServer() } } }
        ErrorText(text: setup.error)
        HStack {
            Spacer()
            Button(setup.busy ? "Signing In…" : "Sign In") { Task { await setup.signInToServer() } }
                .buttonStyle(.glassProminent).controlSize(.large)
                .disabled(!ready)
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - Claude

struct ClaudeChoice: View {
    @State private var source = ClaudeEngine.shared.source
    @State private var key = ""
    @State private var saved = Keychain.get("anthropic-key") != nil
    private let hasClaudeCode = ClaudeEngine.claudeCodePath() != nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Claude", selection: $source) {
                ForEach(ClaudeSource.allCases) { s in Text(s.label).tag(s) }
            }
            .onChange(of: source) { _, s in ClaudeEngine.shared.source = s }
            switch source {
            case .claudeCode:
                if hasClaudeCode {
                    Text("Uses your own Claude Code and your Claude plan. Make sure you've signed in to it once (run claude in Terminal).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Claude Code isn't installed on this Mac. Install it from claude.com/code and sign in, or use an API key.")
                        .font(.caption).foregroundStyle(Color(hex: "#ffb25c"))
                }
            case .apiKey:
                HStack {
                    SecureField(saved ? "Key saved. Paste a new one to change it." : "sk-ant-…", text: $key)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard k.hasPrefix("sk-ant-") else { return }
                        Keychain.set("anthropic-key", k, label: "Brain (Anthropic API key)")
                        key = ""; saved = true
                    }
                    .disabled(!key.trimmingCharacters(in: .whitespaces).hasPrefix("sk-ant-"))
                }
                Text("From console.anthropic.com. Kept in your Keychain and sent only to Anthropic.")
                    .font(.caption).foregroundStyle(.secondary)
            case .off:
                Text("Ask, Tidy and Suggest Tasks stay off. Everything else works.").font(.caption).foregroundStyle(.secondary)
            }
            Text("At most \(ClaudeEngine.dailyLimit) Claude requests a day.").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

private struct ClaudeStep: View {
    var next: () -> Void
    var body: some View {
        StepHeader(title: "Claude for Ask and Tidy",
                   detail: "Ask answers questions about you from your memories. Tidy suggests merges and fixes. Pick how they reach Claude.")
        ClaudeChoice()
        HStack { Spacer(); Button("Continue", action: next).buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction) }
    }
}

// MARK: - Done

struct ConnectorAddresses: View {
    @State private var copied: String?
    @State private var claudeCodeNote: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach([("claude", "Claude", "Settings > Connectors > Add custom connector."),
                     ("chatgpt", "ChatGPT", "Turn on developer mode (Settings, Apps & Connectors), then create a connector with no authentication.")],
                    id: \.0) { key, name, how in
                if let url = Keychain.get("connector-\(key)") {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(.headline)
                            Text(how).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(copied == key ? "Copied" : "Copy Address") {
                            copyConcealed(url)
                            copied = key
                        }
                    }
                }
            }
            PerplexityRow(copied: $copied)
            if Keychain.get("connector-claude") != nil, ClaudeEngine.claudeCodePath() != nil {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code").font(.headline)
                        Text(claudeCodeNote ?? "Lets Claude Code remember things in every project.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Connect") {
                        claudeCodeNote = "Connecting…"
                        Task { claudeCodeNote = await SetupModel.connectClaudeCode() ?? "Connected. Restart Claude Code to use it." }
                    }
                }
            }
            Text("Keep these addresses secret: anyone with one can read your memories.")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }
}

/// Perplexity takes a plugin zip (the skill plus the connector), or the plain address as an MCP connector.
/// On Supabase, Brains set up before Perplexity was added make a key here; a Brain Server always has one.
struct PerplexityRow: View {
    @Binding var copied: String?
    @Environment(\.openURL) private var openURL
    @State private var address = PerplexityPlugin.address
    @State private var note: String?
    @State private var asking = false
    @State private var token = ""
    @State private var busy = false
    private let onServer = BrainServer.inUse

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Perplexity").font(.headline)
                    Text(note ?? (address != nil
                        ? "Save the plugin, then upload it in Perplexity: Plugins > Add custom > Upload plugin or skill."
                        : onServer
                        ? "This Mac has no Perplexity address. Sign out of your server in Settings, then sign in again to get one."
                        : "Make a key for Perplexity first. You'll need a Supabase access token once."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let address {
                    Button("Save Plugin…") { Task { await savePlugin(address) } }.disabled(busy)
                    Button(copied == "perplexity" ? "Copied" : "Copy Address") {
                        copyConcealed(address)
                        copied = "perplexity"
                    }
                } else if !asking && !onServer {
                    Button("Make a Key…") { asking = true; note = nil }
                }
            }
            if asking && address == nil {
                HStack {
                    SecureField("Supabase access token (sbp_…)", text: $token)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await makeKey() } }
                    Button("Get a Token") { openURL(URL(string: "https://supabase.com/dashboard/account/tokens")!) }
                    Button("Cancel") { asking = false; token = "" }.disabled(busy)
                    Button(busy ? "Making…" : "Make Key") { Task { await makeKey() } }
                        .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text("Used once to add the key to your Brain, then forgotten.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private func makeKey() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            address = try await PerplexityPlugin.makeKey(token: token)
            token = ""
            asking = false
            note = "Key made. Save the plugin, then upload it in Perplexity: Plugins > Add custom > Upload plugin or skill."
        } catch {
            note = error.localizedDescription
        }
    }

    private func savePlugin(_ address: String) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = PerplexityPlugin.fileName
        panel.allowedContentTypes = [.zip]
        panel.message = "The plugin holds your Perplexity key. Delete it once it's uploaded."
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        busy = true
        defer { busy = false }
        do {
            try await PerplexityPlugin.save(address: address, to: dest)
            note = "Saved \(dest.lastPathComponent). In Perplexity, open Plugins > Add custom > Upload plugin or skill, choose it and connect “brain”. Then delete the file: it holds your key."
        } catch {
            note = "Couldn't save the plugin: \(error.localizedDescription)"
        }
    }
}

/// Copies an address, marked concealed so clipboard managers and history tools skip it.
func copyConcealed(_ s: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.declareTypes([.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
    pb.setString(s, forType: .string)
    pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
}

private struct DoneStep: View {
    var finish: () -> Void
    var body: some View {
        StepHeader(title: "Your Brain Is Ready",
                   detail: "Now connect your AIs. Copy each address and paste it where it says. You can find these again in Settings.")
        ConnectorAddresses()
        Text("Then try it: tell one AI \"remember that I'm learning the drums\", and ask another what you're learning.")
            .font(.callout).foregroundStyle(.secondary)
        HStack { Spacer(); Button("Open My Brain", action: finish).buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction) }
    }
}

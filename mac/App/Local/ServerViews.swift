// Settings for a Brain on a Brain Server (Your Server), and for a Brain on Supabase or behind a Brain website
// that can move to one (Move to My Server, then Switch Back for 30 days).
import SwiftUI

// MARK: - Settings > Your Server

/// The rows of Settings > Your Server. (Inside a Form, a Section with modifiers stops being a section,
/// so SettingsView owns the Section and each modifier sits on a row.)
struct YourServerRows: View {
    /// Called when this Mac's connector addresses change (Switch Back).
    var changed: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var account: BrainServer.Account?
    @State private var note: String?
    @State private var confirmSignOut = false
    @State private var confirmSwitchBack = false
    @State private var switchNote: String?
    private let connector = Keychain.get("connector-dashboard") ?? ""
    private let canSwitchBack = MoveRecord.canSwitchBack
    private let backToWebsite = MoveRecord.movedFrom == .website

    var body: some View {
        LabeledContent("Server") { Text(BrainServer.origin(of: connector)?.host() ?? "").foregroundStyle(.secondary) }
        LabeledContent("Signed in as") {
            Text(account?.name ?? note ?? "Checking…").foregroundStyle(.secondary)
        }
        .task {
            do { account = try await BrainServer.account(connector) } catch { note = "Couldn't reach the server" }
        }
        if let admin = BrainServer.adminPage(of: connector) {
            VStack(alignment: .leading, spacing: 4) {
                Button("Open Admin Dashboard") { openURL(admin) }
                Text("For the person who runs this server.").font(.caption).foregroundStyle(.secondary)
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Button("Sign Out of This Server", role: .destructive) { confirmSignOut = true }
            Text("Forgets this Mac's connector addresses. Your Brain stays on the server.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("Sign out of this server?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
        } message: {
            Text("Claude, ChatGPT and Perplexity keep their own addresses and keep working. To use this Brain on this Mac again, sign in with your name and password.")
        }
        if canSwitchBack, let until = MoveRecord.switchBackUntil {
            VStack(alignment: .leading, spacing: 4) {
                Button(backToWebsite ? "Switch Back to My Brain Website" : "Switch Back to Supabase") { confirmSwitchBack = true }
                Text(switchNote ?? "Until \(until.formatted(date: .long, time: .omitted)). Uses your \(backToWebsite ? "Brain website" : "Brain on Supabase") again, as it was when you moved.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .confirmationDialog(backToWebsite ? "Switch back to your Brain website?" : "Switch back to Supabase?", isPresented: $confirmSwitchBack) {
                Button("Switch Back") { switchBack() }
            } message: {
                Text(backToWebsite
                     ? "This Mac uses your Brain website again. Anything saved since you moved stays on the server and won't be on the website. Claude, ChatGPT, Perplexity and Claude Code keep the server's addresses until you put your old ones back."
                     : "Anything saved since you moved stays on the server and won't be on Supabase. Claude Code switches back too; in Claude, ChatGPT and Perplexity, put your old addresses back yourself.")
            }
        }
    }

    private func switchBack() {
        let website = backToWebsite
        guard MoveRecord.switchBack() else {
            switchNote = website ? "Couldn't switch back: this Mac's website sign-in isn't in the Keychain any more. Sign out, then sign in to your website again."
                                 : "Couldn't switch back: your Supabase addresses aren't in the Keychain any more."
            return
        }
        Task {
            // Claude Code goes back to Supabase's address; a website's own address isn't on this Mac.
            if !website { _ = await SetupModel.connectClaudeCode() }
            model.reconnect()
            changed()
        }
    }
}

// MARK: - Settings > Move to My Server

struct MoveToServerRows: View {
    var fromWebsite: Bool
    var changed: () -> Void
    @State private var moving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(fromWebsite
                 ? "If someone runs a Brain server for you, your memories and to-dos can move there from your Brain website. The website's Brain isn't changed, and you can switch back for \(MoveRecord.days) days."
                 : "If someone runs a Brain server for you, your memories and to-dos can move there from Supabase. Supabase keeps its copy, and you can switch back for \(MoveRecord.days) days.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Move to My Server…") { moving = true }
        }
        .sheet(isPresented: $moving, onDismiss: changed) { MoveToServerSheet() }
    }
}

struct MoveToServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var move: MoveModel
    @State private var copied: String?

    init(move: MoveModel? = nil) { _move = State(initialValue: move ?? MoveModel()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch move.stage {
            case .form: form
            case .moving: progress
            case .done: finished
            }
        }
        .padding(28)
        .frame(width: 500)
        .interactiveDismissDisabled(move.stage == .moving && move.error == nil)
        .animation(.snappy, value: move.stage)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(title: "Move to My Server",
                       detail: "Brain copies your memories and to-dos to the server, checks they all arrived, then switches this Mac to it. \(move.fromWebsite ? "Your Brain website" : "Your Brain on Supabase") isn't changed.")
            ServerFields(address: $move.address, name: $move.name, password: $move.password) {
                if move.ready { Task { await move.run() } }
            }
            ErrorText(text: move.error)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
                Spacer()
                Button("Move My Brain") { Task { await move.run() } }
                    .buttonStyle(.glassProminent).controlSize(.large)
                    .disabled(!move.ready)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var names: [(MoveModel.Step, String)] { [
        (.read, "Reading your Brain from \(move.origin)"), (.signIn, "Signing in to the server"),
        (.send, "Sending your memories and to-dos"), (.check, "Checking everything arrived"),
        (.switchOver, "Switching this Mac to the server"),
    ] }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(title: "Moving Your Brain", detail: "Keep this window open. Nothing switches until everything has arrived.")
            VStack(alignment: .leading, spacing: 12) {
                ForEach(names, id: \.0) { step, name in
                    HStack(spacing: 10) {
                        Group {
                            switch move.steps[step] {
                            case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: "#4dff8f"))
                            case false?:
                                if move.error == nil { ProgressView().controlSize(.small) }
                                else { Image(systemName: "xmark.circle.fill").foregroundStyle(Color(hex: "#ff8a7a")) }
                            case nil: Image(systemName: "circle").foregroundStyle(.tertiary)
                            }
                        }
                        .frame(width: 18)
                        Text(name).foregroundStyle(move.steps[step] == nil ? .secondary : .primary)
                    }
                    if step == .send, move.steps[.send] != nil, move.total > 0 {
                        ProgressView(value: Double(move.sent), total: Double(move.total)) {
                            EmptyView()
                        } currentValueLabel: {
                            Text("\(move.sent) of \(move.total)").monospacedDigit()
                        }
                        .padding(.leading, 28)
                    }
                }
            }
            ErrorText(text: move.error)
            if move.error != nil {
                HStack {
                    Button("Back") { move.error = nil; move.stage = .form }
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Try Again") { Task { await move.run() } }.buttonStyle(.glassProminent)
                }
                .controlSize(.large)
            }
        }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(title: "Your Brain Is on the Server",
                       detail: "\(move.moved.memories) memories and \(move.moved.tasks) to-dos moved, and this Mac uses the server now.\(move.fromWebsite ? "" : " Your Brain on Supabase is still there, unchanged.")")
            if move.fromWebsite {
                Label("Your Brain website still shows your old Brain until whoever runs it points it at your server.", systemImage: "globe")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if move.tasksMayBeMissing {
                Label("You have 200 or more to-dos, and Supabase sends at most 200, so some older finished ones may not have moved.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color(hex: "#ffb25c")).fixedSize(horizontal: false, vertical: true)
            }
            if let note = move.claudeCode {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Claude Code").font(.headline)
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            NewConnectorRows()
            PerplexityRow(copied: $copied)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }
        }
        .task { model.reconnect() }
    }
}

/// The new Claude and ChatGPT addresses, with how to swap them in.
private struct NewConnectorRows: View {
    @State private var copied: String?
    private let rows = [
        ("claude", "Claude", "1. In Claude, open Settings > Connectors and remove your old Brain connector.\n2. Click Add custom connector and paste this address."),
        ("chatgpt", "ChatGPT", "1. In ChatGPT, open Settings > Apps & Connectors and delete your old Brain connector.\n2. Create a connector with this address and no authentication."),
    ]

    var body: some View {
        ForEach(rows, id: \.0) { key, name, how in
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
    }
}

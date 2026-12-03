import SwiftUI

/// Ask your Brain: Claude answers from your memories and cites them; tap a citation to see it on the map.
struct AskPane: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var app
    @State private var text = ""
    @State private var showHistory = false
    @FocusState private var focused: Bool

    private let starters = ["What am I working on right now?", "What are my goals?", "What do my AIs know about my hobbies?"]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if brain.chat.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(Color(hex: "#a597ff"))
                            Text("Ask your Brain").font(.largeTitle.bold())
                            Text("Claude answers from your memories and shows which ones it used.")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(starters, id: \.self) { s in
                                    Button { send(s) } label: {
                                        Text(s).padding(.horizontal, 14).padding(.vertical, 8)
                                    }
                                    .buttonStyle(.plain)
                                    .glassEffect(.regular.interactive(), in: .capsule)
                                }
                            }
                            .padding(.top, 6)
                            if !brain.chats.isEmpty {
                                Text("Recent Chats").font(.headline).padding(.top, 18)
                                ForEach(brain.chats.prefix(5)) { c in
                                    Button { brain.openChat(c.id) } label: {
                                        HStack {
                                            Image(systemName: "bubble.left").foregroundStyle(.secondary)
                                            Text(c.title).lineLimit(1)
                                            Spacer()
                                            Text(c.updated, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.tertiary)
                                        }
                                        .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                }
                                if brain.chats.count > 5 {
                                    Button("Show All Chats") { showHistory = true }.buttonStyle(.link)
                                }
                            }
                        }
                        .padding(.top, 60)
                    }
                    ForEach(brain.chat) { turn in
                        TurnView(turn: turn).id(turn.id)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: brain.chat.last?.answer) {
                if let id = brain.chat.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .background(SpaceBackground().opacity(0.6).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    TextField("Ask about yourself…", text: $text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .lineLimit(1...4)
                        .focused($focused)
                        .onSubmit { send(text) }
                    Button { send(text) } label: {
                        Image(systemName: brain.asking ? "ellipsis" : "arrow.up")
                            .font(.headline)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || brain.asking)
                    .help("Ask")
                }
                .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                if let left = brain.claudeLeft {
                    Text("\(left) Claude requests left today").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 16)
            .frame(maxWidth: 760)
        }
        .toolbar {
            ToolbarItem {
                Button { showHistory.toggle() } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                    .disabled(brain.chats.isEmpty)
                    .help("Your past chats")
                    .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                        ChatHistoryList { showHistory = false }
                    }
            }
            ToolbarItem {
                Button { brain.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                    .disabled(brain.chat.isEmpty || brain.asking)
                    .help("Start a new chat")
            }
        }
        .navigationTitle("Ask")
        .onAppear { focused = true }
    }

    private func send(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !brain.asking else { return }
        text = ""
        Task { await brain.ask(q) }
    }
}

/// Past chats, newest first: click one to carry on with it.
struct ChatHistoryList: View {
    @Environment(BrainModel.self) private var brain
    var close: () -> Void
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Chats").font(.headline)
                Spacer()
                Button("Clear History", role: .destructive) { confirmClear = true }
                    .buttonStyle(.link)
                    .disabled(brain.chats.isEmpty)
            }
            .padding(12)
            Divider()
            if brain.chats.isEmpty {
                Text("No saved chats.").foregroundStyle(.secondary).padding(12)
            } else {
                List {
                    ForEach(brain.chats) { c in
                        HStack(spacing: 8) {
                            Button {
                                brain.openChat(c.id)
                                close()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title).lineLimit(2)
                                    Text("\(c.turns.count) \(c.turns.count == 1 ? "question" : "questions"), \(c.updated.formatted(.relative(presentation: .named)))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            Button { brain.deleteChat(c.id) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete this chat")
                        }
                        .padding(.vertical, 3)
                        .listRowBackground(brain.chatID == c.id ? Color(hex: "#a597ff").opacity(0.15) : Color.clear)
                    }
                }
                .listStyle(.plain)
            }
        }
        .frame(width: 340, height: 420)
        .confirmationDialog("Delete all your saved chats?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { brain.clearHistory(); close() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They're kept only on this Mac. Your memories aren't touched.")
        }
    }
}

struct TurnView: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var app
    var turn: ChatTurn
    @State private var showThinking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer(minLength: 80)
                Text(turn.question)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.white.opacity(0.9), in: .rect(cornerRadius: 18))
                    .foregroundStyle(.black)
                    .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 10) {
                if !turn.thinking.isEmpty {
                    DisclosureGroup(isExpanded: $showThinking) {
                        Text(turn.thinking).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    } label: {
                        HStack(spacing: 6) {
                            if turn.state == .thinking { ProgressView().controlSize(.mini) }
                            Text(turn.state == .thinking ? "Thinking…" : "How Claude thought about it")
                        }
                        .font(.callout).foregroundStyle(.secondary)
                    }
                } else if turn.state == .thinking {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading your Brain…").foregroundStyle(.secondary) }
                }
                if !turn.answer.isEmpty {
                    Text(attributed(turn.answer))
                        .font(.body)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .environment(\.openURL, OpenURLAction { url in
                            if url.scheme == "brain-memory", let id = Int(url.host() ?? "") {
                                app.pane = .memories
                                brain.topic = nil
                                brain.selected = id
                                return .handled
                            }
                            return .systemAction
                        })
                }
                if turn.cut {
                    Text("The answer was cut short. Ask for the rest.").font(.caption).foregroundStyle(.secondary)
                }
                if case .failed(let msg) = turn.state {
                    Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
                }
            }
        }
    }

    /// The answer with each [#12] turned into a tappable link to that memory.
    private func attributed(_ text: String) -> AttributedString {
        var out = AttributedString()
        var rest = Substring(text)
        while let m = rest.firstMatch(of: /\[#(\d+)\]/) {
            out += AttributedString(String(rest[..<m.range.lowerBound]))
            var chip = AttributedString(" #\(m.1) ")
            if let id = Int(m.1) {
                chip.link = URL(string: "brain-memory://\(id)")
                chip.foregroundColor = Color(hex: brain.memory(id).map { TopicColor.hex($0.category) } ?? "#a597ff")
                chip.font = .callout.weight(.semibold)
            }
            out += chip
            rest = rest[m.range.upperBound...]
        }
        out += AttributedString(String(rest))
        return out
    }
}

import SwiftUI
import WebKit

struct MapView: NSViewRepresentable {
    let bridge: MapBridge
    func makeNSView(context: Context) -> WKWebView { bridge.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct MemoriesPane: View {
    @Environment(BrainModel.self) private var brain
    @State private var showList = true
    @State private var composing = false

    var body: some View {
        @Bindable var brain = brain
        ZStack(alignment: .bottom) {
            SpaceBackground().ignoresSafeArea()
            MapView(bridge: brain.bridge).ignoresSafeArea()
            MapControls()
                .padding(.bottom, 18)
        }
        .inspector(isPresented: $showList) {
            MemoryInspector()
                .inspectorColumnWidth(min: 300, ideal: 360, max: 480)
        }
        .searchable(text: $brain.query, placement: .toolbar, prompt: "Search by meaning")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { composing = true } label: { Label("Remember", systemImage: "plus") }
                    .help("Remember something new")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showList.toggle() } label: { Label("Memories", systemImage: "sidebar.right") }
                    .help(showList ? "Hide the memory list" : "Show the memory list")
            }
        }
        .navigationTitle(brain.topic.map { $0.capitalized } ?? "Memories")
        .navigationSubtitle(brain.loaded ? "\(brain.visible.count) of \(brain.memories.count)" : "")
        .sheet(isPresented: $composing) { RememberSheet() }
    }
}

struct MapControls: View {
    @Environment(BrainModel.self) private var brain
    var body: some View {
        HStack(spacing: 2) {
            Button { brain.bridge.depth() } label: { Image(systemName: "cube") }
                .help("Switch between 3D and flat")
            Divider().frame(height: 16)
            Button { brain.bridge.zoom(1.4) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in")
            Button { brain.bridge.zoom(1 / 1.4) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out")
            Button { brain.bridge.reset() } label: { Image(systemName: "arrow.counterclockwise") }
                .help("Reset the view")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 15))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

// MARK: - The panel beside the map

struct MemoryInspector: View {
    @Environment(BrainModel.self) private var brain

    var body: some View {
        Group {
            if let m = brain.memory(brain.selected) {
                MemoryDetail(memory: m)
            } else {
                MemoryList()
            }
        }
        .animation(.snappy(duration: 0.25), value: brain.selected)
    }
}

struct MemoryList: View {
    @Environment(BrainModel.self) private var brain

    var body: some View {
        @Bindable var brain = brain
        List(selection: $brain.selected) {
            if let e = brain.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
            }
            if brain.searching {
                HStack { ProgressView().controlSize(.small); Text("Searching…").foregroundStyle(.secondary) }
            } else if brain.results != nil, brain.visible.isEmpty {
                Text("Nothing matches “\(brain.query)”. Try other words.").foregroundStyle(.secondary)
            }
            if !brain.loaded && brain.error == nil {
                ForEach(0..<6, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06)).frame(height: 54)
                }
            }
            ForEach(brain.visible) { m in
                MemoryRow(memory: m, score: brain.results?[m.id]).tag(m.id)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let t = brain.topic {
                HStack {
                    Circle().fill(Color(hex: TopicColor.hex(t))).frame(width: 8, height: 8)
                    Text("Only \(t.capitalized)").font(.callout.weight(.semibold))
                    Spacer()
                    Button("Show All") { brain.topic = nil }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
    }
}

struct TopicLabel: View {
    var category: String
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Color(hex: TopicColor.hex(category))).frame(width: 7, height: 7)
            Text(category.capitalized)
                .foregroundStyle(Color(hex: TopicColor.hex(category)).mix(with: .white, by: 0.35))
        }
        .font(.caption.weight(.semibold))
    }
}

struct MemoryRow: View {
    var memory: Memory
    var score: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TopicLabel(category: memory.category)
                Spacer()
                if let score {
                    Text(score, format: .percent.precision(.fractionLength(0)))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text(memory.content).lineLimit(3)
            HStack(spacing: 6) {
                Text(memory.sourceName)
                if let d = memory.savedDate { Text(d, format: .relative(presentation: .named)) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct MemoryDetail: View {
    @Environment(BrainModel.self) private var brain
    var memory: Memory
    @State private var editing = false
    @State private var confirmForget = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button { brain.selected = nil } label: {
                    Label("All Memories", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)

                VStack(alignment: .leading, spacing: 10) {
                    TopicLabel(category: memory.category)
                    Text(memory.content)
                        .font(.title3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("#\(memory.id)")
                        Text("Saved by \(memory.sourceName)")
                        if let d = memory.savedDate { Text(d, format: .dateTime.month().day().year()) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Button("Edit") { editing = true }
                    Button("Forget", role: .destructive) { confirmForget = true }
                }
                .controlSize(.large)

                if let error {
                    Text(error).font(.callout).foregroundStyle(Color(hex: "#ff8a7a"))
                }

                let near = brain.connected(to: memory.id)
                if !near.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Connected memories").font(.headline)
                        ForEach(near, id: \.0.id) { m, s in
                            Button { brain.selected = m.id } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    Circle().fill(Color(hex: TopicColor.hex(m.category))).frame(width: 7, height: 7)
                                    Text(m.content).lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer()
                                    Text(s, format: .percent.precision(.fractionLength(0)))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.white.opacity(0.05), in: .rect(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $editing) { EditMemorySheet(memory: memory) }
        .confirmationDialog("Forget this memory?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) {
                Task {
                    do { try await brain.forget(memory) } catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("Every AI that uses your Brain loses it too. This can't be undone.")
        }
    }
}

// MARK: - Remember and edit

struct TopicField: View {
    @Environment(BrainModel.self) private var brain
    @Binding var topic: String
    var body: some View {
        HStack {
            TextField("Topic", text: $topic, prompt: Text("general"))
            Menu {
                ForEach(brain.topics, id: \.name) { t in Button(t.name.capitalized) { topic = t.name } }
            } label: { Image(systemName: "tag") }
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

struct RememberSheet: View {
    @Environment(BrainModel.self) private var brain
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var topic = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remember").font(.title2.bold())
            Text("Write one lasting fact about yourself. Every AI that uses your Brain will know it.")
                .font(.callout).foregroundStyle(.secondary)
            Form {
                TextField("Memory", text: $text, prompt: Text("I'm learning to play the drums."), axis: .vertical)
                    .lineLimit(3...6)
                TopicField(topic: $topic)
            }
            .formStyle(.grouped)
            if let error { Text(error).font(.callout).foregroundStyle(Color(hex: "#ff8a7a")) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Saving…" : "Remember") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func save() {
        busy = true
        error = nil
        Task {
            do {
                _ = try await brain.remember(text.trimmingCharacters(in: .whitespacesAndNewlines),
                                             category: topic.trimmingCharacters(in: .whitespaces).lowercased())
                dismiss()
            } catch BrainError.server("duplicate") {
                error = "Your Brain already knows this."
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

struct EditMemorySheet: View {
    @Environment(BrainModel.self) private var brain
    @Environment(\.dismiss) private var dismiss
    let memory: Memory
    @State private var text = ""
    @State private var topic = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Memory").font(.title2.bold())
            Form {
                TextField("Memory", text: $text, axis: .vertical).lineLimit(3...8)
                TopicField(topic: $topic)
            }
            .formStyle(.grouped)
            if let error { Text(error).font(.callout).foregroundStyle(Color(hex: "#ff8a7a")) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Saving…" : "Save") {
                    busy = true
                    Task {
                        do {
                            try await brain.edit(memory, content: text.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 category: topic.trimmingCharacters(in: .whitespaces).lowercased())
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                        busy = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear { text = memory.content; topic = memory.category }
    }
}

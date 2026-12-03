// Import: bring in what ChatGPT or Claude already knows, or what the user's files say about them.
// Drop a data export, files or folders (or paste the reply to the import prompt), choose which
// memories to keep, then Import. Nothing is saved before that.
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor
final class ImportModel {
    var items: [ImportItem] = []
    var status: String?
    var error: String?
    var working = false
    var importing = false
    var done: String?
    var reply = ""
    var readLinks: Bool = UserDefaults.standard.object(forKey: "importLinks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(readLinks, forKey: "importLinks") }
    }
    private var job: Task<Void, Never>?

    var chosenCount: Int { items.filter { $0.chosen && !$0.secret }.count }
    var skippedFiles: [String] = []      // names only, for the test harness

    func open(_ url: URL, brain: BrainModel) { open([url], brain: brain) }

    func open(_ urls: [URL], brain: BrainModel) {
        guard let url = urls.first else { return }
        if FolderImport.needsBatch(urls) { return openBatch(urls, brain: brain) }
        let existing = Set(brain.memories.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let notes = Self.notes(brain.memories)
        let topics = Self.topics(brain)
        start { [weak self] in
            guard let self else { return }
            self.status = "Reading \(url.lastPathComponent)…"
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let read: (items: [ImportItem]?, digest: ChatDigest?)
            do { read = try await Task.detached { try ChatImport.read(url, existing: existing) }.value }
            catch { self.error = error.localizedDescription; return }
            if let items = read.items { self.show(items); return }
            guard let digest = read.digest else { self.error = ChatImportError.empty.localizedDescription; return }
            await self.extract(digest, existing: existing, notes: notes, topics: topics)
        }
    }

    /// Folders, several items, or documents: read them all, then one Claude pass over the lot.
    private func openBatch(_ urls: [URL], brain: BrainModel) {
        let existing = Set(brain.memories.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let notes = Self.notes(brain.memories)
        let topics = Self.topics(brain)
        start { [weak self] in
            guard let self else { return }
            self.status = "Looking through \(urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items")…"
            let task = Task.detached {
                await FolderImport.read(urls) { done, total in
                    await MainActor.run { [weak self] in
                        guard let self, self.working else { return }
                        self.status = done == 0 ? "Reading \(total) \(total == 1 ? "file" : "files")…" : "Reading \(done) of \(total) files…"
                    }
                }
            }
            let batch = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if Task.isCancelled { return }
            self.skippedFiles = batch.skippedNames
            let ready = ChatImport.items(batch.replies, existing: existing)
            if batch.digest.parts.isEmpty {
                if ready.isEmpty {
                    self.error = batch.read == 0 ? "Brain found no files it can read there. " + batch.note
                        : batch.note + "There was nothing in them for Claude to read."
                } else { self.show(ready, note: batch.note) }
                return
            }
            await self.extract(batch.digest, existing: existing, notes: notes, topics: topics, ready: batch.replies, readNote: batch.note)
        }
    }

    func readReply(brain: BrainModel) {
        let existing = Set(brain.memories.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let found = ChatImport.parseReply(reply, existing: existing)
        error = nil; done = nil
        if found.isEmpty {
            error = "No memories found in that reply. Check you pasted the whole reply, including the code block."
        } else {
            show(found)
        }
    }

    private func extract(_ d: ChatDigest, existing: Set<String>, notes: String, topics: String,
                         ready: [(topic: String, memory: String)] = [], readNote: String = "") async {
        let engine = ClaudeEngine.shared
        guard engine.on else {
            error = "Reading \(d.files > 0 ? "files" : "a chat export") needs Claude. Choose Claude Code or an API key in Settings, then try again."
            return
        }
        guard engine.left >= 1 else { error = BrainModel.claudeError("daily_limit"); return }
        let parts = Array(d.parts.prefix(max(1, min(d.parts.count, engine.left))))
        var raw: [(topic: String, memory: String)] = ready
        let found = d.conversations > 0 ? "Found \(d.conversations) \(d.app) \(d.conversations == 1 ? "chat" : "chats"). " : ""
        let what = d.files == 0 ? "what you wrote" : d.conversations > 0 ? "your chats and files" : "your files"
        for (i, part) in parts.enumerated() {
            if Task.isCancelled { return }
            status = found + "Claude is reading \(what)" + (parts.count > 1 ? " (part \(i + 1) of \(parts.count))…" : "…")
            do {
                raw += try await engine.extractFacts(part, notes: notes, topics: topics, files: d.files > 0)
            } catch let f as ClaudeFailure {
                if Task.isCancelled { return }
                if raw.count == ready.count { error = readNote + BrainModel.claudeError(f.code); return }
                break   // keep what earlier parts found
            } catch { return }
        }
        var items = ChatImport.items(raw, existing: existing)
        let known = existing.union(items.map { $0.memory.lowercased() })
        var linkNote = ""
        if readLinks, !d.links.isEmpty, !Task.isCancelled {
            // The page step also sees the facts just found, so it uses the same name and doesn't repeat them.
            let more = items.isEmpty ? "" : "\n<just_found>\n" + items.map { "- " + $0.memory }.joined(separator: "\n") + "\n</just_found>"
            let (found, note) = await readPages(d.links, existing: known, notes: notes + more, topics: topics)
            items += found
            linkNote = note
        }
        if Task.isCancelled { return }
        if items.isEmpty {
            let source = d.files > 0 ? "those files" : d.app == "your file" ? "that file" : "that export"
            error = readNote + "Claude didn't find anything lasting about you in \(source) that your Brain doesn't already know."
            return
        }
        var note = ""
        if d.used < d.conversations {
            let since = d.oldestUsed.map { " (back to \($0.formatted(date: .abbreviated, time: .omitted)))" } ?? ""
            note = "Claude read your newest \(d.used) of \(d.conversations) chats\(since). "
        }
        show(items, note: readNote + note + linkNote)
    }

    /// Opens the links found in the user's messages and asks Claude for facts about the user in them.
    private func readPages(_ links: [URL], existing: Set<String>, notes: String, topics: String) async -> ([ImportItem], String) {
        let engine = ClaudeEngine.shared
        guard engine.left >= 1 else { return ([], "Linked pages weren't read: today's Claude requests are used up. ") }
        status = "Opening the \(links.count) \(links.count == 1 ? "page" : "pages") you linked…"
        let total = links.count
        let pages = await LinkReader.read(links) { n in
            await MainActor.run { self.status = "Opening the pages you linked (\(n) of \(total))…" }
        }
        if Task.isCancelled || pages.isEmpty { return ([], pages.isEmpty ? "None of the linked pages could be read. " : "") }
        var text = "", used: [LinkedPage] = []
        for p in pages {
            let block = "<page n=\"\(used.count + 1)\" url=\"\(p.url.absoluteString.prefix(300))\">\n\(p.title)\n\(p.text)\n</page>\n\n"
            if text.count + block.count > ChatImport.partSize { break }
            text += block
            used.append(p)
        }
        status = "Claude is reading \(used.count) linked \(used.count == 1 ? "page" : "pages")…"
        guard let found = try? await engine.extractFromPages(text, notes: notes, topics: topics) else {
            return ([], "Claude couldn't read the linked pages this time. ")
        }
        let raw = found.map { (topic: $0.topic, memory: $0.memory) }
        let from = found.map { f in (1...used.count).contains(f.page) ? used[f.page - 1].url.host() : nil }
        return (ChatImport.items(raw, existing: existing, from: from), "Read \(used.count) of \(links.count) linked pages. ")
    }

    private func show(_ found: [ImportItem], note: String = "") {
        items = found
        status = nil
        done = note.isEmpty ? nil : note
    }

    func stop() {
        job?.cancel()
        job = nil
        working = false
        status = nil
    }

    func save(brain: BrainModel) async {
        let chosen = items.filter { $0.chosen && !$0.secret && !$0.sent }
        guard !chosen.isEmpty, !importing else { return }
        importing = true; error = nil; done = nil
        var saved = 0, dupes = 0, failed = 0
        for (n, item) in chosen.enumerated() {
            status = "Importing \(n + 1) of \(chosen.count)…"
            switch await brain.add(item.memory, category: item.topic) {
            case .saved:
                saved += 1
                if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].sent = true; items[i].chosen = false }
            case .dupe: dupes += 1
            case .failed: failed += 1
            }
        }
        status = nil
        importing = false
        await brain.finishImport()
        let extra = [dupes > 0 ? "\(dupes) already there" : nil, failed > 0 ? "\(failed) couldn't be saved" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        if saved == 0 {
            error = failed > 0 ? "Couldn't import those memories. Check your connection and try again."
                : "Everything you chose is already in your Brain."
        } else {
            done = "Imported \(saved) \(saved == 1 ? "memory" : "memories")" + (extra.isEmpty ? "." : " (\(extra)).")
            items.removeAll { $0.sent }
        }
    }

    func reset() {
        stop()
        items = []; error = nil; done = nil; reply = ""; skippedFiles = []
    }

    private func start(_ work: @escaping @MainActor () async -> Void) {
        job?.cancel()
        items = []; error = nil; done = nil
        working = true
        job = Task { @MainActor in
            await work()
            self.working = false
            if self.items.isEmpty { self.status = nil }
        }
    }

    /// What the Brain already knows, so Claude skips it.
    private static func notes(_ memories: [Memory]) -> String {
        "<notes>\n" + memories.prefix(1500).map { "- (\($0.category)) \(ChatImport.squash($0.content))" }.joined(separator: "\n") + "\n</notes>"
    }

    static func topics(_ brain: BrainModel) -> String {
        let base = ["identity", "preference", "person", "family", "project", "goal", "school", "work", "hobby", "health"]
        var all: [String] = []
        for t in brain.topics.map(\.name) + base where !all.contains(t) { all.append(t) }
        return all.prefix(16).joined(separator: ", ")
    }
}

struct ImportView: View {
    @Environment(BrainModel.self) private var brain
    @State private var model: ImportModel
    @MainActor init(model: ImportModel? = nil) { _model = State(initialValue: model ?? ImportModel()) }
    @State private var choosing = false
    @State private var dropping = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 30)).foregroundStyle(Color(hex: "#a597ff"))
                    Text("Import from Claude, ChatGPT or Your Files").font(.largeTitle.bold())
                    Text("Bring in what your other AIs already know about you, or what your notes and documents say. You choose what to keep, and nothing is saved until you click Import.")
                        .foregroundStyle(.secondary)
                }
                if model.items.isEmpty { sources } else { results }
                if let s = model.status {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(s).foregroundStyle(.secondary)
                        Spacer()
                        if model.working { Button("Stop") { model.stop() } }
                    }
                }
                if let e = model.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let d = model.done {
                    Label(d, systemImage: "checkmark.circle.fill").foregroundStyle(Color(hex: "#4dff8f"))
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(SpaceBackground().opacity(0.6).ignoresSafeArea())
        .navigationTitle("Import")
        .fileImporter(isPresented: $choosing, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty { model.open(urls, brain: brain) }
        }
    }

    private static let types: [UTType] = [.folder, .zip, .json, .text, .pdf, .rtf, .rtfd, .html, .commaSeparatedText]
        + ["md", "docx", "doc", "odt", "log"].compactMap { UTType(filenameExtension: $0) }

    // MARK: Where the memories come from

    private var sources: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Upload your chat export or files").font(.title3.bold())
                VStack(spacing: 10) {
                    Image(systemName: "folder").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text("Drop files or folders here").font(.headline)
                    Text("Your ChatGPT or Claude export (the .zip as it came), or notes and documents: text, Markdown, PDF, Word and web pages")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20)
                    Button("Choose Files or Folders…") { choosing = true }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .disabled(model.working)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .background(.white.opacity(dropping ? 0.10 : 0.04), in: .rect(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .foregroundStyle(dropping ? Color(hex: "#a597ff") : .white.opacity(0.2)))
                .dropDestination(for: URL.self) { urls, _ in
                    guard !urls.isEmpty, !model.working else { return false }
                    model.open(urls, brain: brain)
                    return true
                } isTargeted: { dropping = $0 }
                VStack(alignment: .leading, spacing: 4) {
                    Text("To get your export:").font(.callout.weight(.semibold))
                    Text("ChatGPT: Settings > Data controls > Export data.").font(.callout)
                    Text("Claude: Settings > Privacy > Export data.").font(.callout)
                    Text("Each emails you a link to a .zip. It can take a few minutes to arrive.").font(.callout).foregroundStyle(.secondary)
                }
                Toggle(isOn: $model.readLinks) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also read the web pages linked in your chats and files")
                        Text("Brain opens up to \(LinkReader.maxLinks) of the newest links from your own messages and files, without your logins, and skips anything on your home network or with a password or token in it. Those sites see a visit from this Mac.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(model.working)
                claudeNote
            }
            .padding(18)
            .background(.white.opacity(0.05), in: .rect(cornerRadius: 18))

            VStack(alignment: .leading, spacing: 12) {
                Text("Or ask the AI").font(.title3.bold())
                Text("Faster, and it includes what the AI has saved about you. Copy this prompt into ChatGPT or Claude, then paste its reply below.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(copied ? "Copied" : "Copy Prompt") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ChatImport.prompt(topics: brain.topics.map(\.name)), forType: .string)
                    copied = true
                }
                TextEditor(text: $model.reply)
                    .font(.callout.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 110, maxHeight: 200)
                    .background(.black.opacity(0.25), in: .rect(cornerRadius: 10))
                    .overlay(alignment: .topLeading) {
                        if model.reply.isEmpty {
                            Text("Paste the reply here").foregroundStyle(.tertiary).padding(14).allowsHitTesting(false)
                        }
                    }
                HStack {
                    Spacer()
                    Button("Find Memories") { model.readReply(brain: brain) }
                        .disabled(model.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.working)
                }
            }
            .padding(18)
            .background(.white.opacity(0.05), in: .rect(cornerRadius: 18))
        }
    }

    @ViewBuilder private var claudeNote: some View {
        if ClaudeEngine.shared.on {
            Label("Brain sends what you wrote in those chats, and the text of your files, to Claude (\(ClaudeEngine.shared.source == .apiKey ? "with your API key" : "through your Claude Code")) to pick out lasting facts. Your account details in the export are never read. Brain skips hidden files, links, files over 25 MB and anything that looks like a password or key, and reads at most \(FolderImport.maxFiles.formatted()) files.",
                  systemImage: "lock.shield")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack {
                Label("Reading an export or files needs Claude. Choose Claude Code or an API key in Settings.", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(Color(hex: "#ffb25c"))
                SettingsLink { Text("Open Settings") }.controlSize(.small)
            }
        }
    }

    // MARK: Choosing

    private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Found \(model.items.count) \(model.items.count == 1 ? "memory" : "memories"). Choose what to keep.")
                    .font(.headline)
                Spacer()
                let usable = model.items.filter { !$0.secret }
                Button(model.chosenCount == usable.count ? "Select None" : "Select All") {
                    let all = model.chosenCount != usable.count
                    for i in model.items.indices where !model.items[i].secret { model.items[i].chosen = all }
                }
                .disabled(model.importing)
            }
            VStack(spacing: 0) {
                ForEach($model.items) { $item in
                    HStack(alignment: .top, spacing: 12) {
                        Toggle("", isOn: $item.chosen).toggleStyle(.checkbox).labelsHidden()
                            .disabled(item.secret || model.importing)
                        VStack(alignment: .leading, spacing: 4) {
                            TopicLabel(category: item.topic)
                            Text(item.memory).fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(item.secret ? .secondary : .primary)
                            if let host = item.from {
                                Label("From a page you linked: \(host)", systemImage: "link").font(.caption).foregroundStyle(.secondary)
                            }
                            if item.secret {
                                Text("Looks like a secret, so it won't be imported.").font(.caption).foregroundStyle(Color(hex: "#ffb25c"))
                            } else if item.dupe {
                                Text("Already in your Brain.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 10).padding(.horizontal, 14)
                    .contentShape(.rect)
                    .onTapGesture { if !item.secret && !model.importing { item.chosen.toggle() } }
                    if item.id != model.items.last?.id { Divider().opacity(0.4) }
                }
            }
            .background(.white.opacity(0.05), in: .rect(cornerRadius: 16))
            HStack {
                Button("Start Over") { model.reset() }.disabled(model.importing)
                Spacer()
                Button(model.chosenCount == 0 ? "Choose at Least One"
                       : "Import \(model.chosenCount) \(model.chosenCount == 1 ? "Memory" : "Memories")") {
                    Task { await model.save(brain: brain) }
                }
                .buttonStyle(.glassProminent).controlSize(.large)
                .disabled(model.chosenCount == 0 || model.importing)
            }
        }
    }
}

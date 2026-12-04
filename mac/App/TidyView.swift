// Tidy: Claude suggests merges, rewording and topic moves. Nothing changes until you click Apply or
// Apply All, unless "Apply all automatically" is on.
import SwiftUI

struct TidySuggestion: Identifiable, Hashable {
    let id = UUID()
    var kind: String, ids: [Int], reason: String, content: String, category: String

    init?(_ d: [String: Any]) {
        guard let kind = d["kind"] as? String, let ids = d["ids"] as? [Int], !ids.isEmpty else { return nil }
        self.kind = kind; self.ids = ids
        reason = d["reason"] as? String ?? ""
        content = d["content"] as? String ?? ""
        category = d["category"] as? String ?? ""
    }
}

/// One change Tidy Everything made, with what the notes said before, so it can be undone.
struct TidyChange: Identifiable {
    struct Note { var id: Int; var content: String; var category: String }
    let id = UUID()
    var kind: String, reason: String
    var before: [Note]
    var after: Note?
    var deleted: [Int] = []
    var undone = false
}

struct TidyView: View {
    @Environment(BrainModel.self) private var brain
    @State private var applying: UUID?
    @State private var error: String?
    @State private var confirmAll = false
    @State private var confirmEverything = false
    @AppStorage("tidyAutoApply") private var autoApply = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(autoApply
                         ? "Claude reads all your memories and suggests merges, clearer wording and better topics. Everything it suggests is applied straight away."
                         : "Claude reads all your memories and suggests merges, clearer wording and better topics. Tidy My Brain lets you apply each one. Tidy Everything fixes your whole Brain in one go.")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        Task { await brain.tidy() }
                    } label: {
                        Label(brain.tidying ? "Reading your memories…" : (brain.tidyRan ? "Check Again" : "Tidy My Brain"),
                              systemImage: "sparkles")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    Button {
                        confirmEverything = true
                    } label: {
                        Label(brain.tidyAllBusy ? "Tidying…" : "Tidy Everything", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.bordered).controlSize(.large).clipShape(.capsule)
                    .help("Claude goes through your whole Brain and fixes everything it finds straight away. You can undo it.")
                }
                .disabled(brain.tidying || brain.applyingAll || brain.tidyAllBusy || brain.memories.isEmpty)
                .confirmationDialog("Tidy your whole Brain?", isPresented: $confirmEverything) {
                    Button("Tidy Everything") { Task { await brain.tidyEverything() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Claude goes through every memory and fixes everything it finds straight away: it merges duplicates, rewords unclear notes, moves notes to better topics and forgets notes that aren't about you. It takes up to \(BrainModel.tidyRounds) rounds, each using 1 Claude request. You can undo it afterwards.")
                }
                if let status = brain.tidyAllStatus {
                    HStack(alignment: .top, spacing: 8) {
                        if brain.tidyAllBusy { ProgressView().controlSize(.small) }
                        Text(status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !brain.tidyAllBusy && !brain.tidyAllChanges.isEmpty {
                        Button("Undo Tidy Everything") { Task { await brain.undoTidyEverything() } }
                            .buttonStyle(.bordered).clipShape(.capsule)
                    }
                }
                Toggle("Apply all automatically", isOn: $autoApply)
                    .toggleStyle(.switch).controlSize(.small)
                    .help("When Tidy finishes, apply every suggestion without asking, forgets included.")
                if brain.tidying { ProgressView().controlSize(.small) }
                if brain.applyingAll {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Applying everything…").foregroundStyle(.secondary) }
                }
                if let note = brain.tidyNote {
                    Label(note, systemImage: "checkmark.circle.fill").foregroundStyle(Color(hex: "#4dff8f"))
                }
                if let e = brain.tidyError ?? error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
                }
                if brain.tidyRan && !brain.tidying && brain.tidyItems.isEmpty && brain.tidyError == nil && brain.tidyNote == nil {
                    Label("Your Brain is already tidy.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
                if !brain.tidyItems.isEmpty && !brain.tidying {
                    HStack {
                        Text(summary).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button(brain.applyingAll ? "Applying…" : "Apply All") { confirmAll = true }
                            .buttonStyle(PrimaryCapsuleStyle())
                            .disabled(brain.applyingAll || applying != nil)
                    }
                    .confirmationDialog("Apply all \(brain.tidyItems.count) suggestions?", isPresented: $confirmAll) {
                        Button("Apply All") { Task { await brain.applyAll() } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(removedText + " This can't be undone.")
                    }
                }
                ForEach(brain.tidyItems) { s in card(s) }
                if !brain.tidyAllBusy { ForEach(brain.tidyAllChanges.filter { !$0.undone }) { c in doneCard(c) } }
                if let left = brain.claudeLeft {
                    Text("\(left) Claude requests left today").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var removedText: String {
        let n = BrainModel.removes(brain.tidyItems)
        return n == 0 ? "No memories are removed." : "This removes \(n) \(n == 1 ? "memory" : "memories")."
    }

    private var summary: String {
        let n = brain.tidyItems.count
        return "\(n) \(n == 1 ? "suggestion" : "suggestions"). " + removedText
    }

    /// A read-only card for a change Tidy Everything made.
    private func doneCard(_ c: TidyChange) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(c.kind == "merge" ? "Merged \(c.before.count)" : c.kind == "update" ? "Reworded" : "Forgot")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color(hex: c.kind == "forget" ? "#ff8a7a" : "#a597ff").opacity(0.2), in: .capsule)
                if let a = c.after, a.category != c.before.first?.category { TopicLabel(category: a.category) }
                Spacer()
            }
            Text(c.reason).font(.callout).foregroundStyle(.secondary)
            ForEach(c.before, id: \.id) { b in
                Text(b.content).font(.callout).strikethrough(true, color: .secondary.opacity(0.5)).foregroundStyle(.secondary)
            }
            if let a = c.after {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(Color(hex: "#4dff8f"))
                    Text(a.content)
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Site.line))
    }

    private func card(_ s: TidySuggestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(s.kind == "merge" ? "Merge \(s.ids.count)" : s.kind == "update" ? "Reword" : "Forget")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color(hex: s.kind == "forget" ? "#ff8a7a" : "#a597ff").opacity(0.2), in: .capsule)
                if !s.category.isEmpty { TopicLabel(category: s.category) }
                Spacer()
            }
            Text(s.reason).font(.callout).foregroundStyle(.secondary)
            ForEach(s.ids, id: \.self) { id in
                if let m = brain.memory(id) {
                    Text(m.content).font(.callout).strikethrough(true, color: .secondary.opacity(0.5))
                        .foregroundStyle(.secondary)
                }
            }
            if !s.content.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(Color(hex: "#4dff8f"))
                    Text(s.content)
                }
            }
            HStack {
                Spacer()
                Button("Skip") { brain.tidyItems.removeAll { $0.id == s.id } }.disabled(brain.applyingAll)
                Button(applying == s.id ? "Applying…" : "Apply") {
                    applying = s.id; error = nil
                    Task {
                        do { try await brain.apply(s) } catch { self.error = error.localizedDescription }
                        applying = nil
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(applying != nil || brain.applyingAll)
            }
        }
        .padding(16)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Site.line))
    }
}

import SwiftUI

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
    @State private var pinned = false
    @State private var busy = false
    @State private var error: String?

    /// Insights never load first, so they can't be pinned (one pinned elsewhere can still be unpinned).
    private var canPin: Bool { brain.pinsSupported && (memory.isPinned || memory.category != "insight") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Memory").font(.title2.bold())
            Form {
                TextField("Memory", text: $text, axis: .vertical).lineLimit(3...8)
                TopicField(topic: $topic)
                if canPin { Toggle("Pin to Core", isOn: $pinned) }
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
                                                 category: topic.trimmingCharacters(in: .whitespaces).lowercased(),
                                                 pinned: canPin ? pinned : nil)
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
        .onAppear { text = memory.content; topic = memory.category; pinned = memory.isPinned }
    }
}

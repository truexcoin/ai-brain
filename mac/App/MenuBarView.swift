import SwiftUI

/// The menu bar panel: your next tasks, a quick-add field, and a way into the full app.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "brain.head.profile").foregroundStyle(Color(hex: "#a597ff"))
                Text("Brain").font(.headline)
                Spacer()
                if let w = model.widget { Text("\(w.count) memories").font(.caption).foregroundStyle(.secondary) }
            }
            if !model.connected {
                Text("Open Brain and sign in to see your to-do list here.").font(.callout).foregroundStyle(.secondary)
            } else {
                QuickAdd(compact: true)
                if let e = model.error {
                    Text(e).font(.caption).foregroundStyle(Color(hex: "#ffb25c"))
                }
                if model.tasks.isEmpty {
                    Text(model.loaded ? "Nothing to do." : "Loading…").font(.callout).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.tasks.prefix(8)) { t in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Button { Task { await model.toggle(t) } } label: {
                                    Image(systemName: "circle").foregroundStyle(priorityColor(t.priority))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Finish \(t.title)")
                                Text(t.title).lineLimit(1)
                                Spacer()
                                if let label = BrainDate.label(t.due) {
                                    Text(label).font(.caption)
                                        .foregroundStyle(BrainDate.isOverdue(t.due) ? Color(hex: "#ff8a7a") : .secondary)
                                }
                            }
                        }
                        if model.tasks.count > 8 {
                            Text("\(model.tasks.count - 8) more").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Divider()
            HStack {
                Button("Open Brain") {
                    model.pane = .todo
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

import SwiftUI

struct TodoView: View {
    @Environment(AppModel.self) private var model
    @State private var editing: BrainTask?
    @State private var showDone = false

    private var groups: [(String, [BrainTask])] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        var overdue: [BrainTask] = [], now: [BrainTask] = [], soon: [BrainTask] = [], anytime: [BrainTask] = []
        for t in model.tasks {
            guard let d = t.dueDate else { anytime.append(t); continue }
            if d < today { overdue.append(t) } else if cal.isDateInToday(d) { now.append(t) } else { soon.append(t) }
        }
        return [("Overdue", overdue), ("Today", now), ("Upcoming", soon), ("Anytime", anytime)].filter { !$0.1.isEmpty }
    }

    private var subtitle: String {
        let n = model.tasks.count
        let today = model.tasks.filter { $0.dueDate.map(Calendar.current.isDateInToday) ?? false }.count
        let late = model.tasks.filter { BrainDate.isOverdue($0.due) }.count
        var parts = [n == 1 ? "1 open task" : "\(n) open tasks"]
        if today > 0 { parts.append("\(today) due today") }
        if late > 0 { parts.append("\(late) overdue") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        List {
            if !model.suggestions.isEmpty || model.suggesting || model.suggestError != nil {
                SwiftUI.Section {
                    if model.suggesting {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Claude is reading your Brain for ideas…").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                    if let e = model.suggestError {
                        Text(e).foregroundStyle(.secondary).padding(.vertical, 4)
                    }
                    ForEach(model.suggestions) { SuggestionRow(s: $0) }
                } header: {
                    Label("Suggested by Claude", systemImage: "sparkles")
                }
            }

            if model.loaded && model.tasks.isEmpty && model.suggestions.isEmpty {
                ContentUnavailableView {
                    Label("Nothing to do", systemImage: "checkmark.circle")
                } description: {
                    Text("Add a task above, or ask Claude or ChatGPT to “add it to my to-do list” in any chat.")
                }
                .listRowSeparator(.hidden)
            }

            ForEach(groups, id: \.0) { name, items in
                SwiftUI.Section(name) {
                    ForEach(items) { TaskRow(task: $0, editing: $editing) }
                }
            }

            if !model.done.isEmpty {
                SwiftUI.Section(isExpanded: $showDone) {
                    ForEach(model.done) { TaskRow(task: $0, editing: $editing) }
                } header: {
                    Text("Done")
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(SpaceBackground().opacity(0.55).ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("To-do").font(.largeTitle.bold())
                    Text(model.loaded ? subtitle : "Loading…").foregroundStyle(.secondary)
                }
                QuickAdd()
                if let e = model.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(Color(hex: "#ffb25c"))
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.suggest() }
                } label: {
                    Label("Suggest Tasks", systemImage: "sparkles")
                }
                .help("Ask Claude for next steps from your goals and projects")
                .disabled(model.suggesting)
            }
            ToolbarItem {
                Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Refresh the list")
            }
        }
        .navigationTitle("")
        .sheet(item: $editing) { TaskEditor(task: $0) }
    }
}

// MARK: - Adding

struct QuickAdd: View {
    @Environment(AppModel.self) private var model
    var compact = false
    @State private var text = ""
    @State private var due: Date?
    @State private var priority = 0
    @State private var pickingDate = false
    @FocusState private var focused: Bool

    private var detected: Date? { due ?? QuickDate.split(text).due }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus.circle.fill").foregroundStyle(Color(hex: "#a597ff")).font(.title3)
            TextField(compact ? "Add a task" : "Add a task, like “Call Sam on Friday”", text: $text)
                .textFieldStyle(.plain)
                .font(compact ? .body : .title3)
                .focused($focused)
                .onSubmit(add)
            if let d = detected {
                Text(BrainDate.label(BrainDate.day.string(from: d)) ?? "")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color(hex: "#a597ff").opacity(0.22), in: .capsule)
                    .transition(.scale.combined(with: .opacity))
            }
            if !compact {
                Button { pickingDate.toggle() } label: { Image(systemName: "calendar") }
                    .buttonStyle(.borderless)
                    .help("Set a due date")
                    .popover(isPresented: $pickingDate) {
                        VStack(alignment: .leading, spacing: 10) {
                            DatePicker("Due", selection: Binding(get: { due ?? .now }, set: { due = $0 }), displayedComponents: .date)
                                .datePickerStyle(.graphical)
                            HStack {
                                Button("No Date") { due = nil; pickingDate = false }
                                Spacer()
                                Button("Done") { pickingDate = false }.keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding()
                    }
                PriorityMenu(priority: $priority)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 8 : 11)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.snappy, value: detected)
        .onChange(of: model.focusAdd) { focused = true }
    }

    private func add() {
        let parts = QuickDate.split(text)
        let title = due == nil ? parts.title : text
        let when = due ?? parts.due
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let p = priority
        text = ""; due = nil; priority = 0
        Task { await model.add(title: title, due: when, priority: p) }
    }
}

struct PriorityMenu: View {
    @Binding var priority: Int
    var body: some View {
        Menu {
            Picker("Priority", selection: $priority) {
                Text("No Priority").tag(0)
                Text("Low").tag(1)
                Text("Medium").tag(2)
                Text("High").tag(3)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: priority == 0 ? "flag" : "flag.fill")
                .foregroundStyle(priorityColor(priority))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Set a priority")
    }
}

func priorityColor(_ p: Int) -> Color {
    switch p {
    case 3: Color(hex: "#ff8a7a")
    case 2: Color(hex: "#ffd84a")
    case 1: Color(hex: "#5b8cff")
    default: .secondary
    }
}

// MARK: - Rows

struct TaskRow: View {
    @Environment(AppModel.self) private var model
    var task: BrainTask
    @Binding var editing: BrainTask?
    @State private var hovering = false

    private var sourceName: String? {
        switch task.source?.lowercased() {
        case "claude", "claude-code": "Claude"
        case "chatgpt": "ChatGPT"
        case "perplexity": "Perplexity"
        default: nil
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button { Task { await model.toggle(task) } } label: {
                Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(task.done ? Color(hex: "#4dff8f") : priorityColor(task.priority))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.done ? "Mark \(task.title) not done" : "Finish \(task.title)")

            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .strikethrough(task.done)
                    .foregroundStyle(task.done ? .secondary : .primary)
                if let notes = task.notes, !notes.isEmpty, !task.done {
                    Text(notes).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 8) {
                    if let label = BrainDate.label(task.due), !task.done {
                        Label(label, systemImage: "calendar")
                            .foregroundStyle(BrainDate.isOverdue(task.due) ? Color(hex: "#ff8a7a") : .secondary)
                    }
                    if task.priority > 0, !task.done {
                        Label(["", "Low", "Medium", "High"][task.priority], systemImage: "flag.fill")
                            .foregroundStyle(priorityColor(task.priority))
                    }
                    if let s = sourceName {
                        Label("From \(s)", systemImage: "sparkles").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .labelStyle(.titleAndIcon)
            }
            Spacer()
            if hovering && !task.done {
                Button { editing = task } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help("Edit")
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if !task.done { editing = task } }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { Task { await model.delete(task) } } label: { Label("Delete", systemImage: "trash") }
        }
        .swipeActions(edge: .leading) {
            Button { Task { await model.toggle(task) } } label: {
                Label(task.done ? "Not Done" : "Done", systemImage: "checkmark")
            }
            .tint(.green)
        }
        .contextMenu {
            if !task.done {
                Button("Edit…") { editing = task }
                Menu("Due") {
                    Button("Today") { Task { await model.update(task, due: .some(.now)) } }
                    Button("Tomorrow") { Task { await model.update(task, due: .some(Calendar.current.date(byAdding: .day, value: 1, to: .now))) } }
                    Button("Next Week") { Task { await model.update(task, due: .some(Calendar.current.date(byAdding: .day, value: 7, to: .now))) } }
                    Divider()
                    Button("No Date") { Task { await model.update(task, due: .some(nil)) } }
                }
                Menu("Priority") {
                    ForEach([(3, "High"), (2, "Medium"), (1, "Low"), (0, "None")], id: \.0) { p, name in
                        Button(name) { Task { await model.update(task, priority: p) } }
                    }
                }
            }
            Button(task.done ? "Mark Not Done" : "Mark Done") { Task { await model.toggle(task) } }
            Divider()
            Button("Delete", role: .destructive) { Task { await model.delete(task) } }
        }
    }
}

struct SuggestionRow: View {
    @Environment(AppModel.self) private var model
    var s: TaskSuggestion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "sparkle").foregroundStyle(Color(hex: "#a597ff"))
            VStack(alignment: .leading, spacing: 3) {
                Text(s.title)
                Text(s.why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Add") { Task { await model.accept(s) } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button("Dismiss") { model.dismiss(s) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Editing

struct TaskEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: BrainTask
    @State private var title = ""
    @State private var notes = ""
    @State private var hasDue = false
    @State private var due = Date.now
    @State private var priority = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Task").font(.title2.bold())
            Form {
                TextField("Title", text: $title)
                TextField("Notes", text: $notes, axis: .vertical).lineLimit(3...6)
                Toggle("Due date", isOn: $hasDue)
                if hasDue { DatePicker("Due", selection: $due, displayedComponents: .date) }
                Picker("Priority", selection: $priority) {
                    Text("None").tag(0); Text("Low").tag(1); Text("Medium").tag(2); Text("High").tag(3)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Delete Task", role: .destructive) {
                    Task { await model.delete(task) }
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        await model.update(task, title: t.isEmpty ? nil : t, due: .some(hasDue ? due : nil),
                                           priority: priority, notes: .some(notes.isEmpty ? nil : notes))
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear {
            title = task.title
            notes = task.notes ?? ""
            hasDue = task.dueDate != nil
            due = task.dueDate ?? .now
            priority = task.priority
        }
    }
}

// The widget's look, shared so the app can draw the same thing (and test it).
import AppIntents
import SwiftUI

/// Tapping a task's circle in the widget finishes it.
struct FinishTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Finish Task"
    static let isDiscoverable = false

    @Parameter(title: "Task") var taskID: Int

    init() {}
    init(taskID: Int) { self.taskID = taskID }

    func perform() async throws -> some IntentResult {
        if Brain.isLocal {
            // The app holds this Mac's Brain: leave the tick for it and wake it up.
            Shared.pendingTicks = Array(Set(Shared.pendingTicks + [taskID]))
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName(Brain.ticksNotice as CFString), nil, nil, true)
        } else {
            guard let token = Shared.widgetToken else { return .result() }
            try await BrainAPI(token: token).setDone(taskID, true)
        }
        if var snap = Shared.snapshot {
            snap.tasks.removeAll { $0.id == taskID }
            snap.openTasks = max(0, snap.openTasks - 1)
            Shared.snapshot = snap
        }
        return .result()
    }
}

// MARK: - Views

private let ink = Color.white
private let dim = Color.white.opacity(0.62)

struct CountLabel: View {
    var data: WidgetData
    var big: CGFloat = 30
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(data.count, format: .number)
                .font(.system(size: big, weight: .bold, design: .rounded))
                .foregroundStyle(ink)
                .contentTransition(.numericText())
            Text(data.count == 1 ? "memory" : "memories")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(dim)
        }
    }
}

struct TaskLine: View {
    var task: WidgetData.Task
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Button(intent: FinishTaskIntent(taskID: task.id)) {
                Image(systemName: "circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(task.priority >= 3 ? Color(hex: "#ff8a7a") : dim)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Finish \(task.title)")
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                if let label = BrainDate.label(task.due) {
                    Text(label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(BrainDate.isOverdue(task.due) ? Color(hex: "#ff8a7a") : dim)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct TaskList: View {
    var data: WidgetData
    var limit: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("To do").font(.system(size: 13, weight: .semibold)).foregroundStyle(ink)
                Spacer()
                if data.openTasks > 0 {
                    Text("\(data.openTasks)").font(.system(size: 12, weight: .semibold)).foregroundStyle(dim)
                }
            }
            if data.tasks.isEmpty {
                Text("Nothing to do. Ask Claude or ChatGPT to add something.")
                    .font(.system(size: 11.5)).foregroundStyle(dim)
            } else {
                ForEach(data.tasks.prefix(limit)) { TaskLine(task: $0) }
            }
            Spacer(minLength: 0)
        }
    }
}

enum WidgetSize { case small, medium, large }

struct BrainWidgetView: View {
    var data: WidgetData
    var connected: Bool
    var size: WidgetSize

    var body: some View {
        Group {
            if !connected {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "brain.head.profile").font(.title2).foregroundStyle(ink)
                    Spacer()
                    Text("Open the Brain app and sign in to show your Brain here.")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(dim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                switch size {
                case .small:
                    ZStack(alignment: .bottomLeading) {
                        BrainMap(data: data).padding(-6)
                        VStack(alignment: .leading) {
                            Spacer()
                            CountLabel(data: data, big: 26)
                            if data.openTasks > 0 {
                                Text("\(data.openTasks) to do")
                                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(hex: "#b9adff"))
                            }
                        }
                    }
                case .medium:
                    HStack(spacing: 14) {
                        ZStack(alignment: .bottomLeading) {
                            BrainMap(data: data)
                            CountLabel(data: data, big: 24)
                        }
                        .frame(maxWidth: .infinity)
                        TaskList(data: data, limit: 4).frame(maxWidth: .infinity)
                    }
                default:
                    VStack(alignment: .leading, spacing: 12) {
                        ZStack(alignment: .bottomLeading) {
                            BrainMap(data: data)
                            HStack(alignment: .bottom) {
                                CountLabel(data: data)
                                Spacer()
                                if data.newToday > 0 {
                                    Text("\(data.newToday) new today")
                                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(hex: "#b9adff"))
                                }
                            }
                        }
                        .frame(maxHeight: .infinity)
                        TaskList(data: data, limit: 6).frame(maxHeight: .infinity)
                    }
                }
            }
        }
    }
}


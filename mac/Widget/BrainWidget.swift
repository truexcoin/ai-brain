// The desktop widget: the Brain's map, the memory count and the next few to-dos.
// It uses its own read-only key (shared by the app through the app group), which can read the
// widget data and tick a task done, nothing else. It never shows what a memory says.
import AppIntents
import SwiftUI
import WidgetKit

struct BrainEntry: TimelineEntry {
    var date: Date
    var data: WidgetData
    var connected: Bool
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> BrainEntry {
        BrainEntry(date: .now, data: Shared.snapshot ?? .placeholder, connected: true)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (BrainEntry) -> Void) {
        completion(BrainEntry(date: .now, data: Shared.snapshot ?? .placeholder, connected: Shared.widgetToken != nil))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<BrainEntry>) -> Void) {
        Task {
            let entry = await Self.load()
            // A second entry at midnight so "Today" and "Tomorrow" stay right overnight.
            let midnight = Calendar.current.startOfDay(for: .now.addingTimeInterval(86400))
            var late = entry; late.date = midnight
            let next = min(.now.addingTimeInterval(15 * 60), midnight.addingTimeInterval(60))
            completion(Timeline(entries: [entry, late], policy: .after(next)))
        }
    }

    static func load() async -> BrainEntry {
        if Brain.isLocal {   // the app keeps the snapshot up to date
            guard let snap = Shared.snapshot else { return BrainEntry(date: .now, data: .placeholder, connected: false) }
            return BrainEntry(date: .now, data: snap, connected: true)
        }
        guard let token = Shared.widgetToken else {
            return BrainEntry(date: .now, data: .placeholder, connected: false)
        }
        // The app saves fresh data whenever it changes; use it if it's under a minute old.
        if let snap = Shared.snapshot, let at = ISO8601DateFormatter().date(from: snap.at), Date.now.timeIntervalSince(at) < 60 {
            return BrainEntry(date: .now, data: snap, connected: true)
        }
        if let fresh = try? await BrainAPI(token: token).widget() {
            Shared.snapshot = fresh
            return BrainEntry(date: .now, data: fresh, connected: true)
        }
        return BrainEntry(date: .now, data: Shared.snapshot ?? .placeholder, connected: true)
    }
}

struct WidgetRoot: View {
    @Environment(\.widgetFamily) private var family
    var entry: BrainEntry
    var body: some View {
        BrainWidgetView(data: entry.data, connected: entry.connected, size: family == .systemSmall ? .small : family == .systemMedium ? .medium : .large)
            .containerBackground(for: .widget) { SpaceBackground() }
            .widgetURL(URL(string: "brain://todo"))
    }
}

struct BrainWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "BrainWidget", provider: Provider()) { WidgetRoot(entry: $0) }
            .configurationDisplayName("Brain")
            .description("Your Brain's map, how many memories it holds, and your next to-dos.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct BrainWidgets: WidgetBundle {
    var body: some Widget { BrainWidget() }
}

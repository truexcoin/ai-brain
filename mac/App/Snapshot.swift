// Test-only (Debug builds): BRAIN_SNAPSHOT=1 draws the main screens and the widget into PNGs in the
// app's temporary folder, then quits. Not compiled into Release builds.
#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum Snapshot {
    static var enabled: Bool { ProcessInfo.processInfo.environment["BRAIN_SNAPSHOT"] != nil }

    static func run(_ model: AppModel, _ brain: BrainModel) async {
        await model.refresh()
        await brain.load()
        await model.suggest()
        try? await Task.sleep(for: .seconds(1))
        let dir = FileManager.default.temporaryDirectory.appending(path: "snap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = model.widget ?? .placeholder

        for (name, size, w, h) in [("widget-small", WidgetSize.small, 170.0, 170.0),
                                   ("widget-medium", .medium, 364, 170), ("widget-large", .large, 364, 382)] {
            let view = BrainWidgetView(data: data, connected: true, size: size)
                .padding(16)
                .frame(width: w, height: h)
                .background(SpaceBackground())
                .clipShape(.rect(cornerRadius: 22))
                .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: view)
            r.scale = 2
            write(r.nsImage, dir.appending(path: "\(name).png"))
        }
        window(TodoView().environment(model), 1000, 760, dir.appending(path: "todo.png"))
        window(MenuBarView().environment(model), 320, 420, dir.appending(path: "menubar.png"))
        window(SignInView().environment(model), 900, 620, dir.appending(path: "signin.png"))
        window(MemoryList().environment(brain), 380, 700, dir.appending(path: "memories-list.png"))
        brain.topic = "project"
        window(MemoryList().environment(brain), 380, 400, dir.appending(path: "memories-topic.png"))
        brain.topic = nil
        brain.selected = brain.memories.first(where: { !brain.connected(to: $0.id).isEmpty })?.id
        window(MemoryInspector().environment(brain), 380, 700, dir.appending(path: "memory-detail.png"))
        brain.selected = nil
        await brain.ask("What am I building?")
        window(AskPane().environment(brain).environment(model), 900, 640, dir.appending(path: "ask.png"))
        print("SNAPSHOTS \(dir.path)")
        exit(0)
    }

    private static func window(_ content: some View, _ w: CGFloat, _ h: CGFloat, _ url: URL) {
        let host = NSHostingView(rootView: NavigationStack { content }.background(Color(red: 0.11, green: 0.11, blue: 0.13)).preferredColorScheme(.dark).tint(Color(hex: "#a597ff")))
        let win = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: w, height: h), styleMask: [.titled, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now.addingTimeInterval(1.2))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        win.orderOut(nil)
    }

    private static func write(_ image: NSImage?, _ url: URL) {
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif

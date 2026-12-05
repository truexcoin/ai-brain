// The main window, laid out like the Brain dashboard website: the map fills the window, a glass menu
// floats on the left (sections and topics), search floats over the map, and one glass panel on the
// right holds Memories, Ask, Tidy or To-do. The colours come from the site's styles.css.
import SwiftUI
import WebKit

enum Site {
    static let bg = Color(hex: "#06070c")
    static let ink = Color(hex: "#eef0ff")
    static let ink2 = Color(hex: "#b9bdd6")
    static let ink3 = Color(hex: "#8a8fae")
    static let accent = Color(hex: "#8b7bff")
    static let accent2 = Color(hex: "#5ee1ff")
    static let accentInk = Color(hex: "#0b0820")
    static let danger = Color(hex: "#ff6b8a")
    static let ok = Color(hex: "#5af0a8")
    static let line = Color.white.opacity(0.08)
    static let line2 = Color.white.opacity(0.14)
    static let edge: CGFloat = 16
    static let menuWidth: CGFloat = 244

    static func title(_ size: CGFloat) -> Font { .system(size: size, weight: .bold, design: .rounded) }
}

/// The site's page background: near-black with a violet glow top left and a cyan one bottom right.
struct SiteBackground: View {
    var body: some View {
        ZStack {
            Site.bg
            RadialGradient(colors: [Site.accent.opacity(0.16), .clear], center: UnitPoint(x: 0.18, y: 0.12), startRadius: 0, endRadius: 700)
            RadialGradient(colors: [Site.accent2.opacity(0.10), .clear], center: UnitPoint(x: 0.8, y: 0.9), startRadius: 0, endRadius: 600)
        }
        .ignoresSafeArea()
    }
}

struct MapView: NSViewRepresentable {
    let bridge: MapBridge
    func makeNSView(context: Context) -> WKWebView { bridge.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var model = model
        GeometryReader { geo in
            let panel = min(440, max(360, geo.size.width * 0.34))
            let open = brain.questionsOpen || brain.mirrorOpen
            ZStack {
                SiteBackground()
                MapView(bridge: brain.bridge).ignoresSafeArea()
                HStack(alignment: .top, spacing: Site.edge) {
                    SideMenu()
                    MapColumn()
                    SidePanel().frame(width: panel)
                }
                .padding(Site.edge)
                // Questions and Mirror: everything else steps back behind a frosted veil, like a window
                // coming forward on Vision Pro, and the card floats in the middle of the window.
                .scaleEffect(open && !reduceMotion ? 0.975 : 1)
                .allowsHitTesting(!open)
                .accessibilityHidden(open)
                if open {
                    QuestionsVeil { brain.questionsOpen = false; brain.mirrorOpen = false }
                        .transition(.opacity)
                    // The veil hides the menu and the panel, so the card sits in the middle of the window.
                    Group {
                        if brain.mirrorOpen { MirrorOverlay() } else { QuestionsOverlay() }
                    }
                    .frame(width: cardWidth(geo.size.width))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .transition(.depth(reduceMotion))
                    .zIndex(2)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.5, bounce: 0.12), value: open)
            .ignoresSafeArea()
            .onAppear { tellMap(panel) }
            .onChange(of: panel) { tellMap(panel) }
        }
        .sheet(isPresented: $model.showImport) { ImportSheet() }
    }

    private func cardWidth(_ w: CGFloat) -> CGFloat { min(640, w - Site.edge * 4) }

    /// The map centres its network in the space the panels leave open.
    private func tellMap(_ panel: CGFloat) {
        brain.bridge.insets(left: Site.edge * 2 + Site.menuWidth, right: Site.edge * 2 + panel, top: 84, bottom: 96)
    }
}

// MARK: - The menu on the left

struct SideMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Room for the window's close, minimise and zoom buttons; drag here to move the window.
            Color.clear.frame(height: 26).contentShape(.rect).gesture(WindowDragGesture())
            HStack(spacing: 10) {
                Orb().frame(width: 26, height: 26)
                Text("Brain").font(Site.title(22)).foregroundStyle(Site.ink)
                Spacer()
            }
            .padding(.horizontal, 18).padding(.bottom, 14)
            .contentShape(.rect).gesture(WindowDragGesture())

            VStack(spacing: 2) {
                navRow(.memories, "Memories", "point.3.connected.trianglepath.dotted", count: nil)
                navRow(.ask, "Ask", "sparkles", count: nil)
                navRow(.tidy, "Tidy", "wand.and.sparkles", count: nil)
                navRow(.questions, "Questions", "questionmark.bubble", count: nil)
                navRow(.mirror, "You", "eye", count: nil)
                navRow(.todo, "To-do", "checklist", count: model.tasks.isEmpty ? nil : model.tasks.count)
            }
            .padding(.horizontal, 10)

            if !brain.topics.isEmpty {
                Text("Topics").font(.system(size: 13, weight: .semibold)).foregroundStyle(Site.ink3)
                    .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 6)
                ScrollView {
                    VStack(spacing: 2) {
                        topicRow(nil, "All", count: brain.memories.count)
                        if brain.pinsSupported { coreRow }
                        ForEach(brain.topics, id: \.name) { t in topicRow(t.name, t.name.capitalized, count: t.count) }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 12)
                }
                .scrollIndicators(.never)
            } else {
                Spacer()
            }
        }
        .frame(width: Site.menuWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func navRow(_ pane: Pane, _ title: String, _ icon: String, count: Int?) -> some View {
        let on = model.pane == pane
        return Button {
            model.pane = pane
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium)).frame(width: 22)
                Text(title).font(.system(size: 15, weight: .medium))
                Spacer()
                if let count { Text("\(count)").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Site.ink3) }
            }
            .foregroundStyle(on ? Site.ink : Site.ink2)
            .padding(.horizontal, 14).frame(height: 42)
            .background(on ? Color.white.opacity(0.12) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        .buttonStyle(HoverRowStyle(selected: on))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Core: the pinned memories every AI loads first.
    private var coreRow: some View {
        let on = brain.coreOnly && model.pane == .memories
        return Button {
            brain.coreOnly = true
            model.pane = .memories
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "pin.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(Site.accent2)
                    .frame(width: 8)
                Text("Core").font(.system(size: 14.5, weight: on ? .semibold : .medium))
                Spacer()
                Text("\(brain.memories.filter(\.isPinned).count)").font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Site.ink3)
            }
            .foregroundStyle(on ? Site.ink : Site.ink2)
            .padding(.horizontal, 14).frame(height: 38)
            .background(on ? Color.white.opacity(0.12) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        .buttonStyle(HoverRowStyle(selected: on))
        .help("The memories every AI loads first")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func topicRow(_ name: String?, _ title: String, count: Int) -> some View {
        let on = brain.topic == name && !brain.coreOnly && model.pane == .memories
        return Button {
            brain.coreOnly = false
            brain.topic = name
            model.pane = .memories
        } label: {
            HStack(spacing: 12) {
                if let name {
                    Circle().fill(Color(hex: TopicColor.hex(name))).frame(width: 8, height: 8)
                        .shadow(color: Color(hex: TopicColor.hex(name)).opacity(0.9), radius: 4)
                } else {
                    Circle().fill(AngularGradient(colors: [.pink, .yellow, .green, .cyan, .purple, .pink], center: .center))
                        .frame(width: 8, height: 8)
                }
                Text(title).font(.system(size: 14.5, weight: on ? .semibold : .medium))
                Spacer()
                Text("\(count)").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Site.ink3)
            }
            .foregroundStyle(on ? Site.ink : Site.ink2)
            .padding(.horizontal, 14).frame(height: 38)
            .background(on ? Color.white.opacity(0.12) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        .buttonStyle(HoverRowStyle(selected: on))
    }
}

/// A row that lights up a little under the pointer, like the site's menu.
struct HoverRowStyle: ButtonStyle {
    var selected: Bool
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(!selected && hovering ? Color.white.opacity(0.07) : .clear, in: .rect(cornerRadius: 12))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .onHover { hovering = $0 }
    }
}

/// The site's glowing brand orb.
struct Orb: View {
    var body: some View {
        Circle()
            .fill(RadialGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: 0.1),
                                         .init(color: Color(hex: "#9fd8ff"), location: 0.32), .init(color: Color(hex: "#5b6dff"), location: 0.7),
                                         .init(color: Color(hex: "#2a1f7a"), location: 1)],
                                 center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: 16))
            .shadow(color: Color(red: 0.47, green: 0.67, blue: 1).opacity(0.7), radius: 8)
            .accessibilityHidden(true)
    }
}

// MARK: - Over the map: search at the top, counts and controls at the bottom

struct MapColumn: View {
    @Environment(BrainModel.self) private var brain
    @FocusState private var searching: Bool

    var body: some View {
        @Bindable var brain = brain
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Site.ink3)
                TextField("Search by meaning…", text: $brain.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15.5))
                    .focused($searching)
                    .onExitCommand { brain.query = ""; searching = false }
                if brain.searching {
                    ProgressView().controlSize(.small)
                } else if !brain.query.isEmpty {
                    Button { brain.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Site.ink3).help("Clear the search")
                } else {
                    Text("⌘F").font(.system(size: 12, weight: .medium)).foregroundStyle(Site.ink3)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.2)))
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 48)
            .frame(maxWidth: 520)
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay(Capsule().strokeBorder(Color.white.opacity(searching ? 0.7 : 0), lineWidth: 2))
            .padding(.top, 2)
            .background {
                Button("") { searching = true }.keyboardShortcut("f").hidden()
            }

            Spacer(minLength: 0)
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
                .allowsHitTesting(false)

            Text("Across and up are meaning; depth is time, newest in front.\nDrag to turn, scroll to zoom.")
                .font(.system(size: 12.5)).foregroundStyle(Site.ink3).multilineTextAlignment(.center)
                .shadow(color: .black, radius: 6)
                .padding(.bottom, 12)
                .allowsHitTesting(false)
            MapOrnament()
        }
        .frame(maxWidth: .infinity)
    }
}

struct MapOrnament: View {
    @Environment(BrainModel.self) private var brain

    var body: some View {
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                (Text("\(brain.memories.count)").foregroundStyle(Site.ink).bold() + Text(" memories  •  ")
                 + Text("\(brain.topics.count)").foregroundStyle(Site.ink).bold() + Text(" topics  •  ")
                 + Text("\(brain.links.count)").foregroundStyle(Site.ink).bold() + Text(" connections"))
                (Text("\(brain.memories.count)").foregroundStyle(Site.ink).bold() + Text(" memories"))
            }
            .font(.system(size: 13)).foregroundStyle(Site.ink3)
            .lineLimit(1)
            HStack(spacing: 2) {
                iconButton("cube", "Switch between 3D and flat") { brain.bridge.depth() }
                iconButton("plus", "Zoom in") { brain.bridge.zoom(1.4) }
                iconButton("minus", "Zoom out") { brain.bridge.zoom(1 / 1.4) }
                iconButton("arrow.up.left.and.arrow.down.right", "Fit the whole map") { brain.bridge.reset() }
            }
        }
        .padding(.leading, 20).padding(.trailing, 6).padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }

    private func iconButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                .frame(width: 38, height: 38).contentShape(.circle)
        }
        .buttonStyle(CircleHoverStyle())
        .foregroundStyle(Site.ink2)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The site's primary button: a bright capsule with dark text.
struct PrimaryCapsuleStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 20).frame(height: 44)
            .background(Color(hex: "#f4f5f8"), in: .capsule)
            .foregroundStyle(Site.accentInk)
            .shadow(color: .white.opacity(enabled ? 0.22 : 0), radius: 12, y: 4)
            .opacity(enabled ? 1 : 0.5)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
    }
}

struct CircleHoverStyle: ButtonStyle {
    var filled = false
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.white.opacity(filled ? (hovering ? 0.16 : 0.1) : (hovering ? 0.12 : 0)), in: .circle)
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .onHover { hovering = $0 }
    }
}

// MARK: - The panel on the right

struct SidePanel: View {
    @Environment(AppModel.self) private var model
    @Environment(BrainModel.self) private var brain
    @State private var composing = false
    @State private var showHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Color.clear.frame(height: 44).contentShape(.rect).gesture(WindowDragGesture())
                paneActions
                Button { composing = true } label: {
                    Label("Remember", systemImage: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, 20).frame(height: 44)
                        .background(Color(hex: "#f4f5f8"), in: .capsule)
                        .foregroundStyle(Site.accentInk)
                        .shadow(color: .white.opacity(0.25), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
                .help("Remember something new")
                .disabled(!brain.loaded)
                SettingsLink {
                    Image(systemName: "gearshape").font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(.circle)
                }
                .buttonStyle(CircleHoverStyle(filled: true))
                .foregroundStyle(Site.ink2)
                .help("Settings")
            }
            .padding(.top, 12).padding(.horizontal, 14)

            HStack {
                Text(title).font(Site.title(24)).foregroundStyle(Site.ink)
                Spacer()
                if model.pane == .memories && !brain.coreOnly { SortMenu() }
            }
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 10)

            Group {
                switch model.pane {
                case .memories: MemoryCards()
                case .ask: AskPane()
                case .tidy: TidyView()
                case .questions: QuestionsPane()
                case .mirror: MirrorPane()
                case .todo: TodoView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(Site.ink)
            .tint(Site.accent)
        }
        .frame(maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .sheet(isPresented: $composing) { RememberSheet() }
    }

    private var title: String {
        switch model.pane {
        case .memories: brain.coreOnly ? "Core" : brain.topic?.capitalized ?? "Memories"
        case .ask: "Ask"
        case .tidy: "Tidy"
        case .questions: "Questions"
        case .mirror: "You"
        case .todo: "To-do"
        }
    }

    @ViewBuilder private var paneActions: some View {
        switch model.pane {
        case .ask:
            circleButton("clock.arrow.circlepath", "Your past chats") { showHistory.toggle() }
                .disabled(brain.chats.isEmpty)
                .popover(isPresented: $showHistory, arrowEdge: .bottom) { ChatHistoryList { showHistory = false } }
            circleButton("square.and.pencil", "Start a new chat") { brain.newChat() }
                .disabled(brain.chat.isEmpty || brain.asking)
        case .todo:
            circleButton("sparkles", "Ask Claude for next steps from your goals and projects") { Task { await model.suggest() } }
                .disabled(model.suggesting)
            circleButton("arrow.clockwise", "Refresh the list") { Task { await model.refresh() } }
        default:
            EmptyView()
        }
    }

    private func circleButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .frame(width: 44, height: 44).contentShape(.circle)
        }
        .buttonStyle(CircleHoverStyle(filled: true))
        .foregroundStyle(Site.ink2)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SortMenu: View {
    @AppStorage("memorySort") private var sort = "newest"
    var body: some View {
        Menu {
            Picker("Sort", selection: $sort) {
                Text("Newest first").tag("newest")
                Text("Oldest first").tag("oldest")
                Text("By topic").tag("topic")
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Text(sort == "oldest" ? "Oldest first" : sort == "topic" ? "By topic" : "Newest first")
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(Site.ink3)
            }
            .font(.system(size: 13)).foregroundStyle(Site.ink2)
            .padding(.horizontal, 12).frame(height: 34)
            .background(Color.white.opacity(0.08), in: .capsule)
            .overlay(Capsule().strokeBorder(Site.line2))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort the list")
    }
}

// MARK: - Memories, as the site's cards

struct MemoryCards: View {
    @Environment(BrainModel.self) private var brain
    @AppStorage("memorySort") private var sort = "newest"

    private var list: [Memory] {
        let v = brain.visible
        guard brain.results == nil, !brain.coreOnly else { return v }     // search results stay best first, Core in load order
        switch sort {
        case "oldest": return v.reversed()
        case "topic": return v.sorted { $0.category != $1.category ? $0.category < $1.category : ($0.updated_at ?? "") > ($1.updated_at ?? "") }
        default: return v
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let e = brain.error {
                        Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: "#ffb25c"))
                            .font(.callout).padding(.bottom, 4)
                    }
                    if brain.coreOnly && brain.loaded { CoreHeader() }
                    if brain.results != nil, !brain.searching {
                        Text(brain.visible.isEmpty ? "Nothing matches “\(brain.query)”. Try other words."
                             : "\(brain.visible.count) \(brain.visible.count == 1 ? "match" : "matches"), closest first")
                            .font(.system(size: 13)).foregroundStyle(Site.ink3)
                    }
                    if !brain.loaded && brain.error == nil {
                        ForEach(0..<6, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 16).fill(.white.opacity(0.05)).frame(height: 92)
                        }
                    }
                    if brain.loaded && brain.memories.isEmpty {
                        VStack(spacing: 6) {
                            Text("Your Brain is empty").font(.headline).foregroundStyle(Site.ink2)
                            Text("Click Remember, or tell any connected AI something about yourself.")
                                .font(.callout).foregroundStyle(Site.ink3).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    ForEach(list) { m in
                        MemoryCard(memory: m, score: brain.results?[m.id]).id(m.id)
                    }
                }
                .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 30)
            }
            .scrollIndicators(.automatic)
            .onChange(of: brain.selected) { _, id in
                guard let id else { return }
                withAnimation(.snappy(duration: 0.35)) { proxy.scrollTo(id, anchor: .top) }
            }
        }
    }
}

struct MemoryCard: View {
    @Environment(BrainModel.self) private var brain
    var memory: Memory
    var score: Double?
    @State private var hovering = false
    @State private var editing = false
    @State private var confirmForget = false
    @State private var pinning = false
    @State private var error: String?

    private var color: Color { Color(hex: TopicColor.hex(memory.category)) }
    private var selected: Bool { brain.selected == memory.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.28)) { brain.selected = selected ? nil : memory.id }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Circle().fill(color).frame(width: 7, height: 7).shadow(color: color, radius: 4)
                        Text(memory.category.capitalized).font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(color.mix(with: .white, by: 0.3))
                        Spacer()
                        if memory.isPinned {
                            Label("Core", systemImage: "pin.fill")
                                .font(.system(size: 11, weight: .semibold)).labelStyle(.titleAndIcon)
                                .foregroundStyle(Site.ink2)
                                .padding(.horizontal, 7).frame(height: 20)
                                .background(Color.white.opacity(0.08), in: .capsule)
                                .help("Pinned to Core")
                                .accessibilityLabel("Pinned to Core")
                        }
                        if let score {
                            Capsule().fill(.white.opacity(0.1)).frame(width: 44, height: 4)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(LinearGradient(colors: [Site.accent, Site.accent2], startPoint: .leading, endPoint: .trailing))
                                        .frame(width: 44 * max(0, min(1, score)), height: 4)
                                }
                            Text(score, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit()).foregroundStyle(Site.ink2)
                        }
                    }
                    Text(memory.content).font(.system(size: 15)).foregroundStyle(Site.ink)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    HStack(spacing: 10) {
                        Text("#\(memory.id)")
                        Text(memory.sourceName.lowercased())
                        if let d = memory.savedDate { Text(d, format: .relative(presentation: .named)) }
                    }
                    .font(.system(size: 12)).foregroundStyle(Site.ink3)
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if selected { details }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(selected ? color.opacity(0.09) : Color.white.opacity(hovering ? 0.09 : 0.06), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? color.opacity(0.55) : (hovering ? Site.line2 : Site.line)))
        .onHover { hovering = $0 }
        .sheet(isPresented: $editing) { EditMemorySheet(memory: memory) }
        .confirmationDialog("Forget this memory?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) {
                Task { do { try await brain.forget(memory) } catch { self.error = error.localizedDescription } }
            }
        } message: {
            Text("Every AI that uses your Brain loses it too. This can't be undone.")
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { editing = true } label: {
                    Text("Edit").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 14).frame(height: 34)
                        .background(Color.white.opacity(0.1), in: .capsule)
                }
                .buttonStyle(.plain).foregroundStyle(Site.ink)
                // Insights never load first, so they can't be pinned (one pinned elsewhere can still be unpinned).
                if brain.pinsSupported && (memory.isPinned || memory.category != "insight") {
                    Button {
                        pinning = true
                        Task {
                            do { try await brain.setPinned(memory, !memory.isPinned) } catch { self.error = error.localizedDescription }
                            pinning = false
                        }
                    } label: {
                        Label(memory.isPinned ? "Unpin" : "Pin to Core", systemImage: memory.isPinned ? "pin.slash" : "pin")
                            .font(.system(size: 13, weight: .semibold)).padding(.horizontal, 14).frame(height: 34)
                            .background(Color.white.opacity(0.1), in: .capsule)
                    }
                    .buttonStyle(.plain).foregroundStyle(Site.ink)
                    .disabled(pinning)
                    .help(memory.isPinned ? "Stop loading this first in every AI" : "Load this first in every AI")
                }
                Button { confirmForget = true } label: {
                    Text("Forget").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 14).frame(height: 34)
                        .background(Site.danger.opacity(0.12), in: .capsule)
                        .overlay(Capsule().strokeBorder(Site.danger.opacity(0.35)))
                }
                .buttonStyle(.plain).foregroundStyle(Site.danger)
            }
            if let error { Text(error).font(.callout).foregroundStyle(Site.danger) }
            let near = brain.connected(to: memory.id)
            if !near.isEmpty {
                Rectangle().fill(Site.line2).frame(height: 1)
                Text("Connected memories").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Site.ink3)
                ForEach(near.prefix(6), id: \.0.id) { m, s in
                    Button { withAnimation(.snappy(duration: 0.28)) { brain.selected = m.id } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(Color(hex: TopicColor.hex(m.category))).frame(width: 6, height: 6)
                            Text(m.content).font(.system(size: 13)).foregroundStyle(Site.ink2).lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 6)
                            Text(s, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Site.ink3)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 10))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 12)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// Above the Core list: what it is, and how big it is against the 6,000-character cap.
struct CoreHeader: View {
    @Environment(BrainModel.self) private var brain

    var body: some View {
        let size = brain.coreSize
        let insights = brain.memories.filter { $0.isPinned && $0.category == "insight" }.count
        let everything = brain.startWith == .everything
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.lead(brain.startWith))
                .font(.system(size: 14)).foregroundStyle(Site.ink)
                .fixedSize(horizontal: false, vertical: true)
            if everything {
                // No 6,000-character cap applies, so no meter and no notes about it.
                Text(size.count == 0 ? "Nothing pinned yet." : "\(size.count.formatted()) pinned \(size.count == 1 ? "memory" : "memories").")
                    .font(.system(size: 13).monospacedDigit()).foregroundStyle(Site.ink2)
            } else if size.count > 0 {
                HStack(spacing: 10) {
                    Capsule().fill(.white.opacity(0.1)).frame(width: 72, height: 4)
                        .overlay(alignment: .leading) {
                            Capsule().fill(size.chars > BrainModel.coreLimit ? AnyShapeStyle(Site.danger)
                                           : AnyShapeStyle(LinearGradient(colors: [Site.accent, Site.accent2], startPoint: .leading, endPoint: .trailing)))
                                .frame(width: 72 * min(1, Double(size.chars) / Double(BrainModel.coreLimit)), height: 4)
                        }
                        .accessibilityHidden(true)
                    Text("\(size.chars.formatted()) of \(BrainModel.coreLimit.formatted()) characters, about \((min(size.chars, BrainModel.coreLimit) / 4).formatted()) of 1,500 tokens.")
                        .font(.system(size: 13).monospacedDigit()).foregroundStyle(Site.ink2)
                }
            }
            ForEach(everything ? [] : notes(size, insights: insights), id: \.self) { n in
                Text(n).font(.system(size: 13)).foregroundStyle(Site.ink3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Site.line2))
    }

    /// What the Core is, or, with Everything on, that AIs load every memory and not just these.
    static func lead(_ start: StartWith?) -> String {
        start == .everything
            ? "You chose Everything in Settings, so AIs load every memory at the start of a chat, not just your Core. Pinned memories come first."
            : "Pinned memories are what every AI sees at the start of a chat. Keep it to what you'd want any AI to know."
    }

    private func notes(_ size: (count: Int, chars: Int, fit: Int), insights: Int) -> [String] {
        var out: [String] = []
        if size.count == 0 {
            out.append("Nothing pinned yet. Until you pin something, every AI starts with your identity and preference memories. Pick All, select a memory and click Pin to Core.")
        }
        if size.count > size.fit {
            out.append("That's over the limit, so AIs get the oldest \(size.fit) and leave out \(size.count - size.fit). Unpin some to make room.")
        }
        if insights > 0 {
            out.append("Insights never load first, so \(insights == 1 ? "the pinned insight is" : "the \(insights) pinned insights are") left out.")
        }
        return out
    }
}

// MARK: - Import, opened from Settings or File > Import

struct ImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ImportView()
            .frame(width: 760, height: 720)
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
                }
                .padding(.horizontal, 20).padding(.top, 14)
            }
    }
}

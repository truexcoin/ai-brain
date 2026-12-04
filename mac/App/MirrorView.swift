// You: an overview of the whole Brain (a portrait Claude writes by itself, topics, Questions) above
// Mirror. Mirror: Claude reads the whole Brain and says, bluntly, what it sees in the user that they might not
// see themselves, with one thing to change for each. That's Me saves an insight as a memory; Not Me
// makes later readings skip it. The panel shows where things stand; the reading happens on the same
// floating glass card as Questions (MirrorOverlay), one insight at a time.
import SwiftUI

// MARK: - The panel

struct MirrorPane: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                YouOverview()

                Text("Mirror").font(Site.title(21)).foregroundStyle(Site.ink).padding(.top, 8)
                    .accessibilityAddTraits(.isHeader)
                Text("Claude reads everything in your Brain and tells you what it sees in you that you might not see yourself, and what to change. It doesn't soften anything.")
                    .font(.system(size: 14.5)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)

                if brain.mReadings > 0 {
                    HStack(spacing: 10) {
                        stat(brain.mReadings, "readings")
                        stat(brain.mKept, "that's me")
                        stat(brain.mRejected, "not me")
                    }
                }

                if !owned.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("You said these were you").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Site.ink3)
                        ForEach(owned) { m in
                            Button { show(m.id) } label: { NoteChip(text: m.content) }
                                .buttonStyle(.plain).help("Show this memory")
                        }
                    }
                }

                readingCard

                if let e = brain.mError, !brain.mirrorOpen {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Color(hex: "#ffb25c"))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "eye").font(.system(size: 11))
                    Text("Each reading uses 1 Claude request. That's Me saves an insight to your Brain. Not Me means it won't be said again.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12.5)).foregroundStyle(Site.ink3)
            }
            .padding(.horizontal, 22).padding(.top, 2).padding(.bottom, 30)
        }
        .task { await brain.loadMirror() }
    }

    @ViewBuilder private var readingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let r = brain.mReading {
                let waiting = r.insights.filter { $0.status.isEmpty }.count
                Text("Last reading").font(.system(size: 12, weight: .semibold)).foregroundStyle(Site.ink3).textCase(.uppercase)
                Text(r.when.map { $0.formatted(.relative(presentation: .named)).capitalizedFirst } ?? "Earlier")
                    .font(Site.title(21)).foregroundStyle(Site.ink)
                Text(waiting == 0 ? "You've answered all \(r.insights.count)." : "\(waiting) of \(r.insights.count) insights waiting for you.")
                    .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
                HStack(spacing: 8) {
                    Button { brain.openReading() } label: {
                        Label("Open Last Reading", systemImage: "arrow.right")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    Button {
                        brain.mirrorOpen = true
                        Task { await brain.newReading() }
                    } label: {
                        Text(brain.mLoading ? "Reading You…" : "New Reading")
                    }
                    .buttonStyle(GlassCapsuleStyle())
                    .help("Claude reads your whole Brain again. 1 Claude request.")
                }
                .disabled(brain.mLoading || !brain.loaded)
            } else {
                Text("Ready when you are").font(Site.title(21)).foregroundStyle(Site.ink)
                Text("The more your Brain knows about you, the sharper the reading.")
                    .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    brain.mirrorOpen = true
                    Task { await brain.newReading() }
                } label: {
                    Label(brain.mLoading ? "Reading You…" : "Read Me", systemImage: "eye")
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(brain.mLoading || !brain.loaded)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Site.accent2.opacity(0.16), Site.accent.opacity(0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Site.line2))
    }

    private var owned: [Memory] {
        Array(brain.memories.filter { $0.category == "insight" }.sorted { ($0.created_at ?? "") > ($1.created_at ?? "") }.prefix(6))
    }

    private func show(_ id: Int) {
        brain.topic = nil
        model.pane = .memories
        brain.selected = id
    }

    private func stat(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(n)").font(Site.title(22).monospacedDigit()).foregroundStyle(Site.ink)
            Text(label).font(.system(size: 12.5)).foregroundStyle(Site.ink3)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Site.line))
        .accessibilityElement(children: .combine)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - You: the overview above Mirror

/// A memory's text as a small tappable card (portrait evidence, owned insights).
struct NoteChip: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Site.ink2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Site.line))
            .contentShape(.rect)
    }
}

struct YouOverview: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open: Set<String> = []
    @State private var breathe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            portraitCard
            block("Your Brain") { brainBlock }
            block("Questions") { questionsBlock }
        }
        .task {
            await brain.loadQuestions()
            await brain.loadMirror()
            await brain.maybePortrait()
        }
        .onChange(of: brain.loaded) { Task { await brain.maybePortrait() } }
    }

    // MARK: Portrait

    private var portraitCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Your portrait").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(hex: "#9fdcff"))
            if let p = brain.portrait {
                Text(p.headline).font(Site.title(20)).foregroundStyle(Site.ink)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                    .accessibilityAddTraits(.isHeader)
                ForEach(p.parts) { part in
                    Divider().overlay(Site.line).padding(.vertical, 12)
                    Text(part.heading).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Site.ink3)
                    Text(part.text).font(.system(size: 14.5)).foregroundStyle(Site.ink).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                    evidence(part)
                }
            } else {
                Text(brain.portraitLoading ? "Writing your portrait…" : "Your portrait isn't written yet.")
                    .font(Site.title(20)).foregroundStyle(brain.portraitLoading ? Site.ink2 : Site.ink)
                    .opacity(brain.portraitLoading && !reduceMotion && breathe ? 0.55 : 1)
                    .animation(brain.portraitLoading && !reduceMotion ? .easeInOut(duration: 1.1).repeatForever() : .default, value: breathe)
                    .onAppear { breathe = true }
                    .padding(.top, 6)
                if brain.portraitLoading {
                    Text("Claude is reading everything in your Brain. The rest of this page is ready below.")
                        .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                }
            }
            if let e = brain.portraitError, !brain.portraitLoading {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color(hex: "#ffb25c"))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            HStack {
                if let p = brain.portrait {
                    if brain.portraitLoading { Text("Writing a new one…") }
                    else if let w = p.when { Text("Written \(w.formatted(.relative(presentation: .named)))") }
                }
                Spacer()
                if !(brain.portraitLoading && brain.portrait == nil) {
                    Button(brain.portrait == nil ? "Write It Now" : "Refresh") { Task { await brain.writePortrait() } }
                        .buttonStyle(GlassCapsuleStyle())
                        .controlSize(.small)
                        .disabled(brain.portraitLoading)
                        .help("Claude writes it again. 1 Claude request.")
                }
            }
            .font(.system(size: 12.5)).foregroundStyle(Site.ink3)
            .padding(.top, 14)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Color.white.opacity(0.03)
                RadialGradient(colors: [Color(hex: "#5ee1ff").opacity(0.13), .clear], center: .topLeading, startRadius: 0, endRadius: 320)
                RadialGradient(colors: [Site.accent.opacity(0.16), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 320)
            }
            .clipShape(.rect(cornerRadius: 22))
        }
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Site.line2))
    }

    @ViewBuilder private func evidence(_ part: Portrait.Part) -> some View {
        let notes = part.ids.compactMap { brain.memory($0) }
        if !notes.isEmpty {
            let isOpen = open.contains(part.title)
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    if isOpen { open.remove(part.title) } else { open.insert(part.title) }
                }
            } label: {
                Label("Based on \(notes.count) \(notes.count == 1 ? "note" : "notes")", systemImage: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Site.ink3)
            }
            .buttonStyle(.plain).padding(.top, 8)
            if isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(notes) { m in
                        Button { show(m.id) } label: { NoteChip(text: m.content) }
                            .buttonStyle(.plain).help("Show this memory")
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    // MARK: Your Brain

    @ViewBuilder private var brainBlock: some View {
        let topics = brain.topics, total = brain.memories.count
        let top = Array(topics.prefix(7)), rest = topics.dropFirst(7).reduce(0) { $0 + $1.count }
        Text(brain.loaded ? "\(total) \(total == 1 ? "memory" : "memories") in \(topics.count) \(topics.count == 1 ? "topic" : "topics").\(weekLine)" : "Loading…")
            .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
        if total > 0 {
            GeometryReader { geo in
                let gaps = CGFloat(top.count + (rest > 0 ? 1 : 0) - 1) * 3
                let unit = max(0, geo.size.width - gaps) / CGFloat(max(total, 1))
                HStack(spacing: 3) {
                    ForEach(top, id: \.name) { t in
                        Capsule().fill(Color(hex: TopicColor.hex(t.name)))
                            .frame(width: max(6, unit * CGFloat(t.count)))
                            .shadow(color: Color(hex: TopicColor.hex(t.name)).opacity(0.5), radius: 4)
                    }
                    if rest > 0 { Capsule().fill(Site.line2).frame(width: max(6, unit * CGFloat(rest))) }
                }
            }
            .frame(height: 10)
            .padding(.vertical, 4)
            .accessibilityElement()
            .accessibilityLabel(top.map { "\($0.name) \($0.count)" }.joined(separator: ", "))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(top, id: \.name) { t in
                    Button {
                        brain.topic = t.name
                        model.pane = .memories
                    } label: { chip(t.name, "\(t.name) \(t.count)") }
                    .buttonStyle(.plain).help("Show \(t.name) memories")
                }
                if rest > 0 { chip(nil, "\(topics.count - 7) more (\(rest))") }
            }
        }
        if !sources.isEmpty {
            Text("Saved by \(sources).").font(.system(size: 12.5)).foregroundStyle(Site.ink3)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
        }
    }

    private var weekLine: String {
        let since = Date.now.addingTimeInterval(-7 * 86400)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let g = ISO8601DateFormatter()
        let n = brain.memories.filter { m in
            guard let s = m.created_at, let d = f.date(from: s) ?? g.date(from: s) else { return false }
            return d >= since
        }.count
        return n > 0 ? " \(n) added this week." : ""
    }

    private var sources: String {
        var by: [String: Int] = [:]
        for m in brain.memories { by[m.sourceName, default: 0] += 1 }
        let items = by.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }.prefix(5).map { "\($0.key) (\($0.value))" }
        guard let last = items.last else { return "" }
        return items.count == 1 ? last : items.dropLast().joined(separator: ", ") + " and " + last
    }

    private func chip(_ topic: String?, _ label: String) -> some View {
        HStack(spacing: 6) {
            if let topic {
                Circle().fill(Color(hex: TopicColor.hex(topic))).frame(width: 8, height: 8)
                    .shadow(color: Color(hex: TopicColor.hex(topic)), radius: 3)
            }
            Text(label).lineLimit(1)
        }
        .font(.system(size: 12.5)).foregroundStyle(Site.ink2)
        .padding(.horizontal, 10).frame(height: 28)
        .background(Color.white.opacity(0.04), in: .capsule)
        .overlay(Capsule().strokeBorder(Site.line))
        .contentShape(.capsule)
    }

    // MARK: Questions

    @ViewBuilder private var questionsBlock: some View {
        Text(brain.qRounds > 0
             ? "\(brain.qRounds) \(brain.qRounds == 1 ? "round" : "rounds") so far. Your Brain learned \(brain.qLearned) \(brain.qLearned == 1 ? "fact" : "facts") from your answers."
             : "No rounds yet. Answer five questions and your Brain fills in what it doesn't know.")
            .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
            .fixedSize(horizontal: false, vertical: true)
        if !brain.qTopics.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(brain.qTopics.prefix(8), id: \.self) { chip($0, $0) }
            }
            .padding(.top, 4)
        }
        Button(brain.qRound != nil ? "Continue Questions" : "Answer Questions") { model.pane = .questions }
            .buttonStyle(GlassCapsuleStyle())
            .padding(.top, 6)
    }

    private func block<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Site.title(15)).foregroundStyle(Site.ink).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.025), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Site.line))
    }

    private func show(_ id: Int) {
        brain.topic = nil
        model.pane = .memories
        brain.selected = id
    }
}

// MARK: - Over the map

struct MirrorOverlay: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showNotes = false

    private enum Phase: Equatable { case loading, insight, done, failed }

    private var phase: Phase {
        if brain.mLoading { return .loading }
        if brain.mReading != nil { return brain.mDone ? .done : .insight }
        return .failed
    }

    private var cardKey: String {
        phase == .insight ? "i-\(brain.mReading?.id ?? "")-\(brain.mIndex)" : "\(phase)"
    }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                content
                    .id(cardKey)
                    .transition(.depth(reduceMotion))
            }
            .padding(34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GlassCardBackground())
            .glassEffect(.regular, in: .rect(cornerRadius: 36))
            .shadow(color: .black.opacity(0.45), radius: 40, y: 24)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.45, bounce: 0.14), value: cardKey)

            ornament
        }
        .environment(\.colorScheme, .dark)
        .foregroundStyle(Site.ink)
        .tint(Site.accent)
        .background {
            Button("") { brain.mirrorOpen = false }.keyboardShortcut(.cancelAction).hidden()
        }
        .onChange(of: cardKey) { showNotes = false }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            VStack(spacing: 16) {
                BreathingOrb().frame(width: 64, height: 64).padding(.top, 8)
                Text("Reading you…").font(Site.title(26)).foregroundStyle(Site.ink)
                Text("Claude is going through everything in your Brain.")
                    .font(.system(size: 14.5)).foregroundStyle(Site.ink2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .accessibilityElement(children: .combine)
        case .insight:
            if let r = brain.mReading { insight(r) }
        case .done:
            if let r = brain.mReading { done(r) }
        case .failed:
            VStack(alignment: .leading, spacing: 18) {
                header(count: nil)
                Text(brain.mError ?? "There's no reading yet.")
                    .font(.system(size: 17)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Spacer()
                    Button("Close") { brain.mirrorOpen = false }.buttonStyle(GlassCapsuleStyle())
                    Button("Try Again") { Task { await brain.newReading() } }.buttonStyle(PrimaryCapsuleStyle())
                }
            }
        }
    }

    private func header(count: String?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "eye").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(hex: "#9fdcff"))
            Text("Mirror").font(.system(size: 12.5, weight: .semibold)).kerning(1.1).textCase(.uppercase)
                .foregroundStyle(Site.ink2)
            Spacer()
            if let count { Text(count).font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(Site.ink3) }
            Button { brain.mirrorOpen = false } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34).contentShape(.circle)
            }
            .buttonStyle(CircleHoverStyle(filled: true))
            .foregroundStyle(Site.ink2)
            .help("Close (Esc). The reading is kept, so you can come back to it.")
            .accessibilityLabel("Close")
        }
    }

    private func insight(_ r: MirrorReading) -> some View {
        let i = min(brain.mIndex, r.insights.count - 1)
        let it = r.insights[i]
        let last = i == r.insights.count - 1
        let notes = it.ids.compactMap { brain.memory($0) }
        return VStack(alignment: .leading, spacing: 0) {
            header(count: "\(i + 1) of \(r.insights.count)")
            Text(it.headline)
                .font(Site.title(31))
                .foregroundStyle(Site.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 22)
                .accessibilityAddTraits(.isHeader)
            Text(it.detail)
                .font(.system(size: 15.5)).foregroundStyle(Site.ink2).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
            VStack(alignment: .leading, spacing: 4) {
                Text("What to change").font(.system(size: 12.5, weight: .bold)).foregroundStyle(Color(hex: "#9fdcff"))
                Text(it.change).font(.system(size: 15.5)).foregroundStyle(Site.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(hex: "#8fd8ff").opacity(0.08), in: .rect(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color(hex: "#8fd8ff").opacity(0.22)))
            .padding(.top, 18)
            if !notes.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showNotes.toggle() }
                } label: {
                    Label("Based on \(notes.count) \(notes.count == 1 ? "note" : "notes")",
                          systemImage: showNotes ? "chevron.down" : "chevron.right")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Site.ink3)
                }
                .buttonStyle(.plain)
                .padding(.top, 14)
                if showNotes {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(notes) { m in
                            Button {
                                brain.mirrorOpen = false
                                model.pane = .memories
                                brain.topic = nil
                                brain.selected = m.id
                            } label: {
                                Text(m.content).font(.system(size: 13)).foregroundStyle(Site.ink2)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.04), in: .rect(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Site.line))
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .help("Show this memory")
                        }
                    }
                    .padding(.top, 8)
                }
            }
            if let e = brain.mError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color(hex: "#ffb25c"))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            HStack(spacing: 10) {
                if i > 0 {
                    Button { brain.mError = nil; brain.mIndex = i - 1 } label: {
                        Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                            .frame(width: 44, height: 44).contentShape(.circle)
                    }
                    .buttonStyle(CircleHoverStyle(filled: true))
                    .foregroundStyle(Site.ink2)
                    .help("Previous insight")
                    .accessibilityLabel("Previous insight")
                }
                Spacer(minLength: 8)
                if it.status.isEmpty {
                    Button("Not Me") { Task { await brain.judge(i, keep: false) } }
                        .buttonStyle(GlassCapsuleStyle())
                        .help("This isn't you. Later readings won't say it again.")
                    Button { Task { await brain.judge(i, keep: true) } } label: {
                        Label("That's Me", systemImage: "checkmark")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .help("Save this to your Brain")
                } else {
                    Label(it.status == "kept" ? "Saved to your Brain" : "Marked as not you",
                          systemImage: it.status == "kept" ? "checkmark.circle.fill" : "xmark.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(it.status == "kept" ? Site.ok : Site.ink3)
                    Button { brain.advanceMirror(from: i) } label: {
                        Label(last ? "Finish" : "Next", systemImage: last ? "checkmark" : "arrow.right")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(brain.mJudging)
            .padding(.top, 22)
        }
    }

    private func done(_ r: MirrorReading) -> some View {
        let kept = r.insights.filter { $0.status == "kept" }
        let waiting = r.insights.filter { $0.status.isEmpty }.count
        return VStack(alignment: .leading, spacing: 0) {
            header(count: nil)
            Text(kept.isEmpty ? "You didn't keep any of this reading"
                 : "You owned \(kept.count) of \(r.insights.count)")
                .font(Site.title(30)).foregroundStyle(Site.ink)
                .padding(.top, 22)
            Text(kept.isEmpty ? "Not Me teaches it, so the next reading looks somewhere else."
                 : "\(kept.count == 1 ? "It's" : "They're") in your Brain now. Every AI you use can see \(kept.count == 1 ? "it" : "them").")
                .font(.system(size: 14.5)).foregroundStyle(Site.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            if waiting > 0 {
                Text("\(waiting) \(waiting == 1 ? "insight is" : "insights are") still waiting. Open Last Reading to come back to \(waiting == 1 ? "it" : "them").")
                    .font(.system(size: 13.5)).foregroundStyle(Site.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            if !kept.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(kept) { k in
                        Button {
                            guard k.memoryId > 0 else { return }
                            brain.mirrorOpen = false
                            model.pane = .memories
                            brain.topic = nil
                            brain.selected = k.memoryId
                        } label: {
                            LearnedRow(fact: LearnedFact(updated: false, memoryID: k.memoryId, content: k.memory, category: "insight"), compact: false)
                        }
                        .buttonStyle(.plain)
                        .help(k.memoryId > 0 ? "Show this memory" : "")
                    }
                }
                .padding(.top, 18)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("Done") { brain.mirrorOpen = false }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 22)
        }
    }

    // MARK: Progress, in an ornament under the card

    @ViewBuilder private var ornament: some View {
        if let r = brain.mReading, phase == .insight {
            HStack(spacing: 7) {
                ForEach(r.insights) { it in
                    let current = it.id == brain.mIndex
                    Button { brain.mError = nil; brain.mIndex = it.id } label: {
                        Capsule()
                            .fill(current ? Color.white : it.status == "kept" ? Site.ok : it.status.isEmpty ? Color.white.opacity(0.18) : Color.white.opacity(0.4))
                            .frame(width: current ? 22 : 8, height: 8)
                            .frame(height: 24).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Insight \(it.id + 1)")
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Insight \(brain.mIndex + 1) of \(r.insights.count)")
            .padding(.horizontal, 18).frame(height: 44)
            .background(Color.white.opacity(0.06), in: .capsule)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity)
        }
    }
}

// Questions: Claude asks 5 questions about one part of the user's life, and what they answer goes
// straight into their Brain. The panel shows where things stand; the answering happens on one large
// glass card that floats over the map (QuestionsOverlay), one question at a time, with its progress
// in a small ornament underneath, like a window on Vision Pro.
import SwiftUI

// MARK: - The panel

struct QuestionsPane: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Claude asks you five questions about one part of your life at a time. What you answer goes straight into your Brain, so every AI you use gets to know you better.")
                    .font(.system(size: 14.5)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    stat(brain.qAnswered, "answered")
                    stat(brain.qLearned, "learned")
                    stat(brain.qRounds, "rounds")
                }

                roundCard

                if let learned = brain.qLearnedNow, !learned.isEmpty, !brain.questionsOpen {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Saved from your last round").font(.system(size: 13, weight: .semibold)).foregroundStyle(Site.ink3)
                        ForEach(learned) { f in LearnedRow(fact: f, compact: true) }
                    }
                }

                if let e = brain.qError, !brain.questionsOpen {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Color(hex: "#ffb25c"))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "lock.fill").font(.system(size: 11))
                    Text("Skip anything you'd rather not answer. Your answers go to Claude to write the memories and aren't kept anywhere else. Passwords and card numbers are never saved.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12.5)).foregroundStyle(Site.ink3)
            }
            .padding(.horizontal, 22).padding(.top, 2).padding(.bottom, 30)
        }
        .task { await brain.loadQuestions() }
    }

    @ViewBuilder private var roundCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let round = brain.qRound {
                Text("Up next").font(.system(size: 12, weight: .semibold)).foregroundStyle(Site.ink3).textCase(.uppercase)
                HStack(spacing: 8) {
                    TopicDot(topic: round.topic)
                    Text(round.title).font(Site.title(21)).foregroundStyle(Site.ink)
                }
                let done = round.questions.filter { !(brain.qAnswers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
                Text(done == 0 ? "\(round.questions.count) questions waiting" : "\(done) of \(round.questions.count) answered so far")
                    .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
                HStack(spacing: 8) {
                    Button { brain.questionsOpen = true } label: {
                        Label(done == 0 ? "Start" : "Continue", systemImage: "arrow.right")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    Button {
                        brain.questionsOpen = true
                        Task { await brain.newRound(skip: true) }
                    } label: {
                        Text("Different Topic")
                    }
                    .buttonStyle(GlassCapsuleStyle())
                    .help("Skip this topic and get five questions about something else")
                }
                .disabled(brain.qLoading || brain.qSaving)
            } else {
                Text(brain.qRounds == 0 ? "Ready when you are" : "Ready for another round")
                    .font(Site.title(21)).foregroundStyle(Site.ink)
                Text("Claude reads your Brain, picks something it knows little about, and asks about that.")
                    .font(.system(size: 13.5)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    brain.questionsOpen = true
                    Task { await brain.newRound() }
                } label: {
                    Label(brain.qLoading ? "Thinking of Questions…" : "Ask Me Questions", systemImage: "sparkles")
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(brain.qLoading || brain.qSaving || !brain.loaded)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Site.accent.opacity(0.16), Site.accent2.opacity(0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Site.line2))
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

// MARK: - Over the map

/// The frosted veil behind the card. Clicking it puts the card away; the round and answers stay.
struct QuestionsVeil: View {
    var close: () -> Void
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.42)
            RadialGradient(colors: [Site.accent.opacity(0.18), .clear], center: .center, startRadius: 0, endRadius: 520)
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onTapGesture(perform: close)
        .accessibilityHidden(true)
    }
}

struct QuestionsOverlay: View {
    @Environment(BrainModel.self) private var brain
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var typing: Bool
    @State private var confirmSwitch = false

    private enum Phase: Equatable { case loading, saving, results, asking, failed }

    private var phase: Phase {
        if brain.qSaving { return .saving }
        if brain.qLearnedNow != nil { return .results }
        if brain.qLoading { return .loading }
        if brain.qRound != nil { return .asking }
        return .failed
    }

    /// One key for whatever the card shows, so each change of question flies in from behind.
    private var cardKey: String {
        switch phase {
        case .asking: "q-\(brain.qRound?.id ?? "")-\(brain.qIndex)"
        default: "\(phase)"
        }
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
            Button("") { brain.questionsOpen = false }.keyboardShortcut(.cancelAction).hidden()
        }
        .confirmationDialog("Switch to a different topic?", isPresented: $confirmSwitch) {
            Button("Different Topic") { Task { await brain.newRound(skip: true) } }
        } message: {
            Text("What you've typed for this round won't be saved.")
        }
    }

    // MARK: What the card shows

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            waiting("Thinking of questions…", "Claude is reading your Brain to choose what to ask about.")
        case .saving:
            waiting("Saving what you told me…", "Claude is turning your answers into memories.")
        case .results:
            results(brain.qLearnedNow ?? [])
        case .asking:
            if let round = brain.qRound { asking(round) }
        case .failed:
            VStack(alignment: .leading, spacing: 18) {
                header(title: "Questions", count: nil)
                Text(brain.qError ?? "There's no round of questions yet.")
                    .font(.system(size: 17)).foregroundStyle(Site.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Spacer()
                    Button("Close") { brain.questionsOpen = false }.buttonStyle(GlassCapsuleStyle())
                    Button("Try Again") { Task { await brain.newRound() } }.buttonStyle(PrimaryCapsuleStyle())
                }
            }
        }
    }

    private func header(title: String, count: String?, topic: String? = nil) -> some View {
        HStack(spacing: 8) {
            if let topic { TopicDot(topic: topic) }
            Text(title).font(.system(size: 12.5, weight: .semibold)).kerning(1.1).textCase(.uppercase)
                .foregroundStyle(Site.ink2).lineLimit(1)
            Spacer()
            if let count { Text(count).font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(Site.ink3) }
            Button { brain.questionsOpen = false } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34).contentShape(.circle)
            }
            .buttonStyle(CircleHoverStyle(filled: true))
            .foregroundStyle(Site.ink2)
            .help("Close (Esc). Your answers so far are kept until you quit.")
            .accessibilityLabel("Close")
        }
    }

    private func asking(_ round: QuestionRound) -> some View {
        let i = min(brain.qIndex, round.questions.count - 1)
        let q = round.questions[i]
        let last = i == round.questions.count - 1
        let answer = Binding(get: { brain.qAnswers[q.id] ?? "" }, set: { brain.qAnswers[q.id] = String($0.prefix(1000)) })
        let empty = answer.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            header(title: round.title, count: "\(i + 1) of \(round.questions.count)", topic: round.topic)
            Text(q.text)
                .font(Site.title(30))
                .foregroundStyle(Site.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 22)
                .accessibilityAddTraits(.isHeader)
            if !q.why.isEmpty {
                Label(q.why, systemImage: "sparkle")
                    .font(.system(size: 14)).foregroundStyle(Site.ink3)
                    .padding(.top, 10)
            }
            TextField("Type your answer…", text: answer, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .foregroundStyle(Site.ink)
                .lineLimit(3...9)
                .focused($typing)
                .onSubmit { next(round) }
                .padding(.horizontal, 18).padding(.vertical, 15)
                .background(Color.white.opacity(typing ? 0.1 : 0.07), in: .rect(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(typing ? Site.accent.opacity(0.7) : Site.line2, lineWidth: typing ? 1.5 : 1))
                .padding(.top, 24)
                .accessibilityLabel("Your answer")
            if let e = brain.qError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color(hex: "#ffb25c"))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            HStack(spacing: 10) {
                if i > 0 {
                    Button { go(to: i - 1) } label: {
                        Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                            .frame(width: 44, height: 44).contentShape(.circle)
                    }
                    .buttonStyle(CircleHoverStyle(filled: true))
                    .foregroundStyle(Site.ink2)
                    .help("Previous question")
                    .accessibilityLabel("Previous question")
                }
                Text("Return for next  •  ⌥Return for a new line")
                    .font(.system(size: 12)).foregroundStyle(Site.ink3)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                Button("Skip") {
                    brain.qAnswers[q.id] = nil
                    next(round)
                }
                .buttonStyle(GlassCapsuleStyle())
                .help("Leave this one out")
                Button {
                    next(round)
                } label: {
                    Label(last ? "Finish" : "Next", systemImage: last ? "checkmark" : "arrow.right")
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .help(empty ? "Nothing typed: this one is left out" : "")
            }
            .padding(.top, 22)
        }
        .disabled(brain.qLoading)
        .onAppear { focusSoon() }
    }

    private func results(_ learned: [LearnedFact]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(title: "Round complete", count: nil)
            Text(learned.isEmpty ? "Nothing new to save this time" : "Here's what I learned")
                .font(Site.title(30)).foregroundStyle(Site.ink)
                .padding(.top, 22)
            Text(learned.isEmpty ? "You skipped everything, or your answers were already in your Brain."
                 : "\(learned.count) \(learned.count == 1 ? "memory is" : "memories are") in your Brain now. Every AI you use can see them.")
                .font(.system(size: 14.5)).foregroundStyle(Site.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            if learned.count > 4 {
                ScrollView { learnedList(learned) }
                    .scrollIndicators(.automatic)
                    .frame(height: 300)
                    .padding(.top, 18)
            } else if !learned.isEmpty {
                learnedList(learned).padding(.top, 18)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("Done") {
                    brain.questionsOpen = false
                }
                .buttonStyle(GlassCapsuleStyle())
                Button {
                    Task { await brain.newRound() }
                } label: {
                    Label("Next Round", systemImage: "sparkles")
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 22)
        }
    }

    private func learnedList(_ learned: [LearnedFact]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(learned) { f in
                Button {
                    guard f.memoryID > 0 else { return }
                    brain.questionsOpen = false
                    model.pane = .memories
                    brain.topic = nil
                    brain.selected = f.memoryID
                } label: {
                    LearnedRow(fact: f, compact: false)
                }
                .buttonStyle(.plain)
                .help(f.memoryID > 0 ? "Show this memory" : "")
            }
        }
    }

    private func waiting(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 16) {
            BreathingOrb().frame(width: 64, height: 64).padding(.top, 8)
            Text(title).font(Site.title(26)).foregroundStyle(Site.ink).multilineTextAlignment(.center)
            Text(detail).font(.system(size: 14.5)).foregroundStyle(Site.ink2).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .accessibilityElement(children: .combine)
    }

    // MARK: Progress, in an ornament under the card

    @ViewBuilder private var ornament: some View {
        if let round = brain.qRound, phase == .asking || phase == .loading {
            HStack(spacing: 14) {
                HStack(spacing: 7) {
                    ForEach(Array(round.questions.enumerated()), id: \.element.id) { n, q in
                        let current = n == brain.qIndex
                        let answered = !(brain.qAnswers[q.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                        Button { go(to: n) } label: {
                            Capsule()
                                .fill(current ? Color.white : answered ? Site.accent : Color.white.opacity(0.18))
                                .frame(width: current ? 22 : 8, height: 8)
                                .shadow(color: answered ? Site.accent.opacity(0.8) : .clear, radius: 4)
                                .frame(height: 24).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .help("Question \(n + 1)")
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Question \(brain.qIndex + 1) of \(round.questions.count)")
                Rectangle().fill(Site.line2).frame(width: 1, height: 18)
                Button {
                    if brain.qAnswers.values.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                        confirmSwitch = true
                    } else {
                        Task { await brain.newRound(skip: true) }
                    }
                } label: {
                    Label("Different Topic", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize()
                }
                .buttonStyle(.plain)
                .foregroundStyle(Site.ink2)
                .disabled(brain.qLoading)
                .help("Skip this topic and get five questions about something else")
            }
            .padding(.horizontal, 18).frame(height: 44)
            .background(Color.white.opacity(0.06), in: .capsule)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity)
        }
    }

    // MARK: Moving between questions

    private func go(to n: Int) {
        brain.qError = nil
        brain.qIndex = n
        focusSoon()
    }

    private func next(_ round: QuestionRound) {
        if brain.qIndex < round.questions.count - 1 {
            go(to: brain.qIndex + 1)
        } else {
            Task { await brain.submitAnswers() }
        }
    }

    private func focusSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 50 : 300))
            typing = true
        }
    }
}

// MARK: - Pieces

struct LearnedRow: View {
    var fact: LearnedFact
    var compact: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(fact.updated ? "Updated" : "New")
                .font(.system(size: 11, weight: .bold)).textCase(.uppercase)
                .foregroundStyle(fact.updated ? Site.accent2 : Site.ok)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background((fact.updated ? Site.accent2 : Site.ok).opacity(0.14), in: .capsule)
                .fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                Text(fact.content).font(.system(size: compact ? 13.5 : 15)).foregroundStyle(Site.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TopicDot(topic: fact.category, size: 6)
                    Text(fact.category.capitalized).font(.system(size: 12)).foregroundStyle(Site.ink3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Site.line))
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

struct TopicDot: View {
    var topic: String
    var size: CGFloat = 8
    var body: some View {
        let c = Color(hex: TopicColor.hex(topic))
        Circle().fill(c).frame(width: size, height: size).shadow(color: c.opacity(0.9), radius: 4)
            .accessibilityHidden(true)
    }
}

/// The card's own light: a faint violet glow at the top and a bright rim, so it reads as a pane of
/// glass held in front of the map (the glass effect itself does the blur).
struct GlassCardBackground: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 36).fill(Color(hex: "#151827").opacity(0.92))
            RoundedRectangle(cornerRadius: 36)
                .fill(RadialGradient(colors: [Site.accent.opacity(0.22), .clear], center: UnitPoint(x: 0.2, y: 0), startRadius: 0, endRadius: 420))
            RoundedRectangle(cornerRadius: 36)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.06), .white.opacity(0.14)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        }
    }
}

/// The brand orb, slowly breathing while Claude works (still when Reduce Motion is on).
struct BreathingOrb: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var big = false
    var body: some View {
        Orb()
            .scaleEffect(big ? 1.08 : 0.92)
            .opacity(big ? 1 : 0.8)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { big = true }
            }
    }
}

/// A quiet glass capsule button, for the choice that isn't the main one.
struct GlassCapsuleStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 18).frame(height: 44)
            .foregroundStyle(Site.ink)
            .background(Color.white.opacity(hovering ? 0.16 : 0.1), in: .capsule)
            .overlay(Capsule().strokeBorder(Site.line2))
            .opacity(enabled ? 1 : 0.5)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .onHover { hovering = $0 }
    }
}

/// Cards come forward out of the depth and leave toward you, fading and softening as they go.
private struct DepthEffect: ViewModifier {
    var scale: CGFloat
    var opacity: Double
    var blur: CGFloat
    func body(content: Content) -> some View {
        content.scaleEffect(scale).opacity(opacity).blur(radius: blur)
    }
}

extension AnyTransition {
    static func depth(_ reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .modifier(active: DepthEffect(scale: 0.88, opacity: 0, blur: 10), identity: DepthEffect(scale: 1, opacity: 1, blur: 0)),
            removal: .modifier(active: DepthEffect(scale: 1.08, opacity: 0, blur: 10), identity: DepthEffect(scale: 1, opacity: 1, blur: 0)))
    }
}

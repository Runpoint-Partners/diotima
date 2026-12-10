import SwiftUI

struct CourseView: View {
    @ObservedObject private var store: CourseStore
    @StateObject private var session: TutorSession
    @ObservedObject private var player = PodcastPlayer.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: Tab
    @State private var draft = ""
    @FocusState private var typing: Bool

    enum Tab: String, CaseIterable { case primer = "Primer", map = "Skills", share = "Share" }

    init(courseID: UUID, store: CourseStore) {
        self.store = store
        _session = StateObject(wrappedValue: TutorSession(courseID: courseID, store: store))
        // New topics open on the primer; topics already under way open on the skill map.
        _tab = State(initialValue: (store.course(courseID)?.transcript.isEmpty ?? true) ? .primer : .map)
    }

    /// A brand-new topic asks what you want out of it first. "" means the learner skipped that step.
    @State private var changingFocus = false
    @State private var editingReminder = false
    @State private var choosingVoice = false
    @State private var shareURL: URL?
    @State private var sharing = false
    private func needsSetup(_ course: Course) -> Bool { changingFocus || (course.vision == nil && course.transcript.isEmpty) }
    private var compactOracle: Bool { tab == .primer && !session.state.isLive }

    private var course: Course? { store.course(session.courseID) }

    var body: some View {
        ZStack {
            if let course, needsSetup(course) {
                VStack(spacing: 0) {
                    topBar(course)
                    CourseSetupView(course: course) { vision in
                        withAnimation {
                            if vision != nil || course.vision == nil { store.update(course.id) { $0.vision = vision ?? "" } }
                            changingFocus = false
                        }
                    }
                }
            } else if let course {
                VStack(spacing: 0) {
                    topBar(course)
                    OracleView(state: session.state, level: session.level)
                        .scaleEffect(compactOracle ? 0.68 : 1)
                        .frame(height: compactOracle ? 170 : 250)
                        .animation(.spring(duration: 0.45), value: compactOracle)
                        .contentShape(Circle())
                        .onTapGesture { orbTapped() }
                        .padding(.top, 4)
                    statusLine
                    controls
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20).padding(.top, 14)
                    Group {
                        switch tab {
                        case .primer:
                            PrimerView(course: course, player: player) {
                                player.stopForSession()
                                tab = .map
                                Task { await session.start() }
                            }
                        case .map: SkillMapView(course: course)
                        case .share: ShareTab(course: course)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    if session.state.isLive { typeBar }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { MarbleBackground(dust: false) }
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear { session.stop() }
        .sheet(isPresented: $choosingVoice) { VoicePickerSheet(speed: session.speed) }
        .sheet(item: Binding(get: { shareURL.map { ShareItem(url: $0) } }, set: { shareURL = $0?.url })) { item in
            ShareSheet(items: [item.url]).presentationDetents([.medium])
        }
        .overlay {
            if sharing {
                ProgressView("Making a link…").padding(20).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16)).tint(Theme.gold)
            }
        }
        .onChange(of: session.needsOwnKey) {
            if session.needsOwnKey {
                session.needsOwnKey = false
                AppRouter.shared.settingsReason = "Your free time with Diotima is used up. Add your own OpenAI API key to keep going."
            }
        }
        .sheet(isPresented: $editingReminder) {
            if let course {
                ReminderSheet(title: "Remind me", subtitle: "A daily nudge to spend a few minutes on \(course.topic).", reminder: course.reminder) { r in
                    store.update(course.id) { $0.reminder = r }
                    Reminders.reschedule(store.courses)
                }
            }
        }
        .onAppear {
            UISegmentedControl.appearance().selectedSegmentTintColor = UIColor(Theme.gold.opacity(0.35))
            #if DEBUG
            if let t = UserDefaults.standard.string(forKey: "startTab"), let t = Tab(rawValue: t) { tab = t }
            if UserDefaults.standard.bool(forKey: "autostart") {
                tab = .map
                Task { await session.start() }
            }
            #endif
        }
    }

    // MARK: Pieces

    private func topBar(_ course: Course) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { session.stop(); dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.parchment).frame(width: 40, height: 40)
                    .background(Theme.card, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(course.topic).font(Theme.display(22)).foregroundStyle(Theme.parchment).lineLimit(2)
                HStack(spacing: 8) {
                    PhaseChip(phase: course.phase)
                    if let focus = course.currentFocus {
                        Text(focus).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            Menu {
                Button { withAnimation { changingFocus = true } } label: { Label("Change course focus", systemImage: "scope") }
                Button { tab = .share } label: { Label("Share course", systemImage: "square.and.arrow.up") }
                Button { choosingVoice = true } label: { Label("Diotima's voice", systemImage: "waveform") }
                Button { AppRouter.shared.settingsReason = "" } label: { Label("Settings & API key", systemImage: "gearshape") }
                Button { editingReminder = true } label: {
                    Label(course.reminder?.enabled == true ? "Edit daily reminder" : "Daily reminder", systemImage: "bell")
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    ProgressRing(progress: course.progress, size: 40)
                    if course.reminder?.enabled == true {
                        Image(systemName: "bell.fill").font(.system(size: 9)).foregroundStyle(Theme.night)
                            .padding(3).background(Theme.gold, in: Circle()).offset(x: 4, y: -4)
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 8)
    }

    private var statusLine: some View {
        Text(session.state.label)
            .font(.footnote.weight(.medium))
            .foregroundStyle(session.state.isFailed ? Color(red: 1, green: 0.55, blue: 0.5) : Theme.muted)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 30)
            .contentTransition(.opacity)
            .animation(.easeInOut, value: session.state)
            .frame(minHeight: 20)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            SpeedMenu(speed: $session.speed)
            Button { Task { session.state.isLive ? session.stop() : await session.start() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: session.state.isLive ? "stop.fill" : "waveform")
                    Text(session.state.isLive ? "End" : (course?.sessionCount ?? 0) > 0 ? "Resume" : "Begin")
                }
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.night)
                .padding(.horizontal, 26).frame(height: 48)
                .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: Capsule())
                .shadow(color: Theme.gold.opacity(0.45), radius: 12)
            }
            Button { session.muted.toggle() } label: {
                Image(systemName: session.muted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(session.muted ? Theme.night : Theme.parchment)
                    .frame(width: 48, height: 48)
                    .background(session.muted ? AnyShapeStyle(Theme.gold) : AnyShapeStyle(Theme.card), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline))
            }
            .disabled(!session.state.isLive)
            .opacity(session.state.isLive ? 1 : 0.4)
        }
        .padding(.top, 12)
    }

    private var typeBar: some View {
        HStack(spacing: 10) {
            TextField("", text: $draft, prompt: Text("Or type an answer…").foregroundStyle(Theme.muted.opacity(0.8)), axis: .vertical)
                .lineLimit(1...4)
                .focused($typing)
                .foregroundStyle(Theme.parchment)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline))
            Button {
                session.send(text: draft)
                draft = ""
            } label: {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.night)
                    .frame(width: 40, height: 40).background(Theme.gold, in: Circle())
            }
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.night.opacity(0.6))
    }

    private func shareCourse(_ course: Course) async {
        sharing = true
        defer { sharing = false }
        do { shareURL = try await CourseSharing.share(course) }
        catch { AppRouter.shared.settingsReason = nil; session.reportError(error.localizedDescription) }
    }

    private func orbTapped() {
        switch session.state {
        case .speaking: session.interrupt()
        case .idle, .failed: Task { await session.start() }
        default: break
        }
    }
}

struct SpeedMenu: View {
    @Binding var speed: Double
    private let options: [Double] = [1.0, 1.1, 1.2, 1.4, 1.5, 1.75, 2.0]

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { value in
                Button { speed = value } label: {
                    if abs(speed - value) < 0.01 { Label(Self.label(value), systemImage: "checkmark") } else { Text(Self.label(value)) }
                }
            }
        } label: {
            Text(Self.label(speed))
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.parchment)
                .frame(width: 58, height: 48)
                .background(Theme.card, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline))
        }
    }

    static func label(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(value))×" : String(format: "%g×", value)
    }
}

// MARK: - The animated bust

/// The marble bust in a gold medallion. Halo breathes when idle or listening, swells with her voice
/// when speaking, and a bright arc orbits while she's thinking.
struct OracleView: View {
    var state: TutorSession.State
    var level: Float

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let live = state.isLive
            let speaking = state == .speaking
            let thinking = state == .thinking || state == .connecting
            let breath = 0.5 + 0.5 * sin(t * (live ? 1.6 : 0.9))
            let voice = Double(level)
            ZStack {
                // Outer halo rings
                ForEach(0..<3) { i in
                    let wave = (t * (speaking ? 0.9 : 0.35) + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                    Circle()
                        .stroke(Theme.gold.opacity((1 - wave) * (live ? 0.35 : 0.12)), lineWidth: 1.2)
                        .frame(width: 190 + wave * 120, height: 190 + wave * 120)
                }
                // Glow
                Circle()
                    .fill(RadialGradient(colors: [Theme.gold.opacity(0.55 + voice * 0.4), Theme.gold.opacity(0.0)],
                                         center: .center, startRadius: 40, endRadius: 140 + voice * 40))
                    .frame(width: 300, height: 300)
                    .scaleEffect(1 + (speaking ? voice * 0.18 : breath * 0.04))
                    .opacity(live ? 1 : 0.55)
                // Medallion
                Circle()
                    .fill(RadialGradient(colors: [Color(red: 0.12, green: 0.14, blue: 0.24), Theme.night], center: .center, startRadius: 10, endRadius: 110))
                    .frame(width: 196, height: 196)
                    .overlay(Circle().strokeBorder(
                        AngularGradient(colors: [Theme.goldDeep, Theme.parchment, Theme.gold, Theme.goldDeep], center: .center,
                                        angle: .degrees(t * 20)), lineWidth: 2.5))
                    .shadow(color: Theme.gold.opacity(0.5), radius: 20)
                Image("Bust").resizable().scaledToFit()
                    .frame(width: 200, height: 200)
                    .offset(y: 6)
                    .clipShape(Circle().scale(0.98))
                    .scaleEffect(speaking ? 1 + voice * 0.03 : 1)
                    .saturation(live ? 1 : 0.7)
                // Thinking arc
                if thinking {
                    Circle()
                        .trim(from: 0, to: 0.22)
                        .stroke(LinearGradient(colors: [.clear, Theme.parchment], startPoint: .leading, endPoint: .trailing),
                                style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 214, height: 214)
                        .rotationEffect(.radians(t * 3.2))
                }
                // Listening shimmer ticks
                if state == .listening {
                    ForEach(0..<24) { i in
                        let a = Double(i) / 24 * 2 * .pi
                        let h = 4 + voice * 26 * (0.5 + 0.5 * sin(t * 9 + Double(i)))
                        Capsule().fill(Theme.gold.opacity(0.75))
                            .frame(width: 2.5, height: h)
                            .offset(y: -(116 + h / 2))
                            .rotationEffect(.radians(a))
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityLabel("Diotima, \(state.label)")
    }
}

// MARK: - Tabs

struct SkillMapView: View {
    var course: Course

    var body: some View {
        ScrollView {
            if course.subskills.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "scroll").font(.system(size: 28)).foregroundStyle(Theme.gold.opacity(0.8))
                    Text("Your skill map appears here after a few placement questions.")
                        .font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                }
                .padding(.top, 40).padding(.horizontal, 40)
            } else {
                VStack(spacing: 10) {
                    ForEach(course.subskills) { skill in
                        SkillRow(skill: skill, focused: skill.name == course.currentFocus, target: course.targetLevel)
                    }
                }
                .padding(16)
            }
        }
    }
}

private struct SkillRow: View {
    var skill: Subskill
    var focused: Bool
    var target: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(skill.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.parchment)
                if focused {
                    Text("NOW").font(.system(size: 9, weight: .heavy)).tracking(1).foregroundStyle(Theme.night)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.gold, in: Capsule())
                }
                Spacer()
                Text("\(skill.level)/5 · \(skill.levelLabel)").font(.caption).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 5) {
                ForEach(1...5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(i <= skill.level
                              ? AnyShapeStyle(LinearGradient(colors: [Theme.gold, Theme.parchment], startPoint: .leading, endPoint: .trailing))
                              : AnyShapeStyle(Theme.gold.opacity(i == target ? 0.22 : 0.1)))
                        .frame(height: 7)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(i == target ? Theme.gold.opacity(0.5) : .clear, lineWidth: 0.75))
                }
            }
        }
        .padding(14)
        .card()
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(focused ? Theme.gold.opacity(0.7) : .clear, lineWidth: 1))
    }
}

struct TranscriptView: View {
    var lines: [TranscriptLine]
    var live: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if lines.isEmpty && live.isEmpty {
                        Text("Nothing said yet.").font(.subheadline).foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    ForEach(lines.suffix(120)) { line in bubble(line.text, mine: line.speaker == .you) }
                    if !live.isEmpty { bubble(live, mine: false).opacity(0.8) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(16)
            }
            .onChange(of: lines.count) { withAnimation { proxy.scrollTo("end") } }
            .onChange(of: live) { proxy.scrollTo("end") }
            .onAppear { proxy.scrollTo("end") }
        }
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        HStack {
            if mine { Spacer(minLength: 40) }
            Text(text)
                .font(mine ? .subheadline : .system(size: 16, design: .serif))
                .foregroundStyle(mine ? Theme.night : Theme.parchment)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(mine ? AnyShapeStyle(Theme.gold.opacity(0.9)) : AnyShapeStyle(Theme.card),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(mine ? .clear : Theme.hairline))
            if !mine { Spacer(minLength: 40) }
        }
    }
}

struct NotesView: View {
    var course: Course
    var onChangeFocus: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Course focus").font(Theme.display(18)).foregroundStyle(Theme.parchment)
                Text((course.vision ?? "").isEmpty ? "None set: a well-rounded overview." : course.vision!)
                    .font(.system(size: 15, design: .serif)).foregroundStyle(Theme.parchment.opacity(0.9))
                Button("Change focus", action: onChangeFocus).font(.footnote.weight(.semibold)).foregroundStyle(Theme.gold)
                Divider().overlay(Theme.hairline).padding(.vertical, 4)
                Text("Diotima's notes").font(Theme.display(18)).foregroundStyle(Theme.parchment)
                Text(course.notes.isEmpty ? "She'll keep notes here on what you've covered, what you got wrong, and what to review next." : course.notes)
                    .font(.system(size: 15, design: .serif))
                    .foregroundStyle(course.notes.isEmpty ? Theme.muted : Theme.parchment.opacity(0.9))
                    .textSelection(.enabled)
                Text("\(course.sessionCount) session\(course.sessionCount == 1 ? "" : "s") · started \(course.createdAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .card()
            .padding(16)
        }
    }
}

private struct ShareItem: Identifiable { let url: URL; var id: String { url.absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

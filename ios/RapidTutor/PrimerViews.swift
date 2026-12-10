import SwiftUI

/// Step 2 of a new topic: pick what you want out of it. Four generated "flavors", or your own words.
struct CourseSetupView: View {
    let course: Course
    var onDone: (String?) -> Void

    @State private var options: [Backend.Flavor] = []
    @State private var loading = true
    @State private var error: String?
    @State private var custom = ""
    @State private var chosen: Backend.Flavor?
    @FocusState private var typing: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What do you want out of it?").font(Theme.display(24)).foregroundStyle(Theme.parchment)
                    Text("Pick an angle, or describe your own. Diotima and the primer podcast follow it.")
                        .font(.subheadline).foregroundStyle(Theme.muted)
                }
                .padding(.bottom, 4)

                if loading {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.card)
                            .frame(height: 112).overlay(ProgressView().tint(Theme.gold))
                    }
                } else if let error {
                    Text(error).font(.footnote).foregroundStyle(Color(red: 1, green: 0.6, blue: 0.55))
                    Button("Try again") { Task { await load() } }.foregroundStyle(Theme.gold)
                } else {
                    ForEach(options) { option in
                        FlavorCard(option: option, selected: chosen == option)
                            .onTapGesture {
                                withAnimation(.spring(duration: 0.3)) { chosen = option; custom = "" }
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("OR IN YOUR OWN WORDS").font(.system(size: 11, weight: .bold)).tracking(1.4).foregroundStyle(Theme.muted)
                    TextField("", text: $custom, prompt: Text("e.g. I start as a PM at a GC next month…").foregroundStyle(Theme.muted.opacity(0.8)), axis: .vertical)
                        .lineLimit(2...5)
                        .focused($typing)
                        .onChange(of: custom) { if !custom.isEmpty { chosen = nil } }
                        .foregroundStyle(Theme.parchment)
                        .padding(14)
                        .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
                }
                .padding(.top, 6)

                Button {
                    let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
                    onDone(trimmed.isEmpty ? chosen?.asVision : trimmed)
                } label: {
                    Text("Set course focus")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.night)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                        .shadow(color: Theme.gold.opacity(0.4), radius: 10)
                }
                .disabled(chosen == nil && custom.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(chosen == nil && custom.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1)
                .padding(.top, 4)

                Button("Skip for now") { onDone(nil) }
                    .font(.footnote).foregroundStyle(Theme.muted).frame(maxWidth: .infinity)
            }
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "demo") {
            options = [
                .init(title: "Options Trading Basics", pitch: "For new investors who want to understand calls, puts and what can go wrong before placing a trade.", focus: ["Calls and puts", "Premium and strike", "Expiration", "Risk of loss"]),
                .init(title: "Income Strategies", pitch: "For stock holders who want to earn income with covered calls and cash-secured puts.", focus: ["Covered calls", "Cash-secured puts", "Assignment", "Taxes"]),
                .init(title: "The Greeks, Properly", pitch: "For active traders who want to reason about delta, theta and vega instead of guessing.", focus: ["Delta", "Theta decay", "Vega and IV", "Gamma risk"]),
            ]
            loading = false
            return
        }
        #endif
        do { options = try await Backend.flavors(topic: course.topic) } catch { self.error = error.localizedDescription }
        loading = false
    }
}

private struct FlavorCard: View {
    let option: Backend.Flavor
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(option.title).font(Theme.display(18)).foregroundStyle(Theme.parchment)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Theme.gold : Theme.muted.opacity(0.6)).font(.system(size: 20))
            }
            Text(option.pitch).font(.subheadline).foregroundStyle(Theme.parchment.opacity(0.85))
            Text(option.focus.joined(separator: " · ")).font(.caption).foregroundStyle(Theme.muted).lineLimit(2)
        }
        .padding(16)
        .card()
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(selected ? Theme.gold : .clear, lineWidth: 1.5))
        .scaleEffect(selected ? 1.01 : 1)
    }
}

/// The primer tab: every primer for this topic, newest first, and a button to make another.
struct PrimerView: View {
    let course: Course
    @ObservedObject var player: PodcastPlayer
    var onStartSession: () -> Void
    @State private var making = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if course.allPrimers.isEmpty { intro }
                ForEach(course.allPrimers) { primer in
                    if primer.isReady {
                        PrimerPlayerCard(course: course, primer: primer, player: player, onStartSession: onStartSession)
                    } else {
                        PrimerProgressCard(course: course, primer: primer)
                    }
                }
                Button { making = true } label: {
                    Label(course.allPrimers.isEmpty ? "Make a primer" : "New primer", systemImage: "sparkles")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.night)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                }
            }
            .padding(16)
            .containerRelativeFrame(.horizontal)
        }
        .sheet(isPresented: $making) {
            NewPrimerSheet(course: course) { subtopic, minutes in
                PrimerStudio.shared.create(courseID: course.id, subtopic: subtopic, minutes: minutes)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "headphones").font(.system(size: 20)).foregroundStyle(Theme.gold)
                Text("Primer podcasts").font(Theme.display(20)).foregroundStyle(Theme.parchment)
            }
            Text("Two hosts talk you through the big picture (or one part of it) so the questions make sense. Listen first, then start a session. They're made in the cloud, so you can close the app while one is being made.")
                .font(.subheadline).foregroundStyle(Theme.muted)
        }
        .padding(18)
        .card()
    }
}

/// Choose what the next primer covers.
struct NewPrimerSheet: View {
    let course: Course
    var onMake: (String?, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wholeTopic = true
    @State private var subtopic = ""
    @State private var minutes = 10

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("", selection: $wholeTopic) {
                        Text("Whole topic").tag(true)
                        Text("One part of it").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if wholeTopic {
                        Text("A big-picture episode on \(course.topic)\((course.vision ?? "").isEmpty ? "" : ", shaped by your course focus").")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                    } else {
                        TextField("", text: $subtopic, prompt: Text("e.g. change orders").foregroundStyle(Theme.muted.opacity(0.8)))
                            .foregroundStyle(Theme.parchment)
                            .padding(14)
                            .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
                        if !course.subskills.isEmpty {
                            Text("FROM YOUR SKILL MAP").font(.system(size: 11, weight: .bold)).tracking(1.4).foregroundStyle(Theme.muted)
                            FlowChips(items: course.subskills.sorted { $0.level < $1.level }.map(\.name), selected: subtopic) { subtopic = $0 }
                        }
                    }
                    Picker("Length", selection: $minutes) {
                        Text("5 minutes").tag(5)
                        Text("10 minutes").tag(10)
                    }
                    .pickerStyle(.segmented)
                    Text("Takes about 2–4 minutes to make. You can close the app.").font(.caption).foregroundStyle(Theme.muted)
                }
                .padding(20)
            }
            .background(Theme.night)
            .navigationTitle("New primer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Make") {
                        let sub = subtopic.trimmingCharacters(in: .whitespacesAndNewlines)
                        onMake(wholeTopic || sub.isEmpty ? nil : sub, minutes)
                        dismiss()
                    }
                    .bold()
                    .disabled(!wholeTopic && subtopic.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .tint(Theme.gold)
        .preferredColorScheme(.dark)
    }
}

/// Wrapping row of tappable chips.
struct FlowChips: View {
    let items: [String]
    let selected: String
    var onTap: (String) -> Void

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { item in
                Button { onTap(item) } label: {
                    Text(item).font(.footnote)
                        .foregroundStyle(item == selected ? Theme.night : Theme.parchment.opacity(0.9))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(item == selected ? AnyShapeStyle(Theme.gold) : AnyShapeStyle(Theme.gold.opacity(0.10)), in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline))
                }
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(proposal.width ?? .infinity, subviews).last.map { CGSize(width: proposal.width ?? 0, height: $0.maxY) } ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in rows(bounds.width, subviews) {
            for (i, x) in zip(row.indices, row.xs) {
                subviews[i].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + row.y), proposal: .unspecified)
            }
        }
    }
    private struct Row { var indices: [Int] = []; var xs: [CGFloat] = []; var y: CGFloat = 0; var height: CGFloat = 0; var maxY: CGFloat { y + height } }
    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows = [Row()]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > width, !rows[rows.count - 1].indices.isEmpty {
                let y = rows[rows.count - 1].maxY + spacing
                rows.append(Row(y: y)); x = 0
            }
            rows[rows.count - 1].indices.append(i)
            rows[rows.count - 1].xs.append(x)
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            x += size.width + spacing
        }
        return rows
    }
}

/// A primer that's still being made (or stopped).
struct PrimerProgressCard: View {
    let course: Course
    let primer: Podcast

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(primer.label.uppercased()).font(.system(size: 10, weight: .bold)).tracking(1.2).foregroundStyle(Theme.gold)
                Spacer()
                if let m = primer.minutes { Text("\(m) min").font(.caption).foregroundStyle(Theme.muted) }
            }
            Text(primer.title).font(Theme.display(17)).foregroundStyle(Theme.parchment).lineLimit(2)
            switch primer.state {
            case .failed, .cancelled:
                Text(primer.error ?? "This primer stopped.").font(.footnote).foregroundStyle(Color(red: 1, green: 0.6, blue: 0.55))
                HStack(spacing: 16) {
                    Button(primer.jobID == nil && !primer.lines.isEmpty ? "Finish" : "Try again") {
                        if primer.jobID == nil { PrimerStudio.shared.finish(courseID: course.id, primer: primer) }
                        else {
                            PrimerStudio.shared.delete(courseID: course.id, primer: primer)
                            PrimerStudio.shared.create(courseID: course.id, subtopic: primer.subtopic, minutes: primer.minutes ?? 10)
                        }
                    }
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.gold)
                    Button("Remove", role: .destructive) { PrimerStudio.shared.delete(courseID: course.id, primer: primer) }
                        .font(.footnote)
                }
            default:
                ProgressView(value: progress).tint(Theme.gold)
                HStack {
                    Text(stepLabel).font(.footnote.weight(.medium)).foregroundStyle(Theme.parchment)
                    Spacer()
                    Button("Cancel", role: .destructive) { PrimerStudio.shared.cancel(courseID: course.id, primer: primer) }
                        .font(.caption)
                }
                Text("Being made in the cloud. You can close the app; it'll be here when you come back.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .padding(18)
        .card()
    }

    private var progress: Double {
        switch primer.state {
        case .starting: 0.03
        case .writing: 0.12
        case .recording:
            0.15 + 0.8 * Double(primer.chunksDone ?? 0) / Double(max(primer.chunkCount ?? 1, 1))
        case .downloading: 0.97
        default: 1
        }
    }

    private var stepLabel: String {
        switch primer.state {
        case .starting: "Starting…"
        case .writing: "Writing the episode…"
        case .recording: "Recording part \(min((primer.chunksDone ?? 0) + 1, primer.chunkCount ?? 1)) of \(primer.chunkCount ?? 1)…"
        case .downloading: "Downloading…"
        default: ""
        }
    }
}

/// A finished primer with its player.
struct PrimerPlayerCard: View {
    let course: Course
    let primer: Podcast
    @ObservedObject var player: PodcastPlayer
    var onStartSession: () -> Void
    @State private var showOutline = false

    var body: some View {
        let loaded = player.primerID == primer.id
        let position = loaded ? player.position : UserDefaults.standard.double(forKey: "podcastPosition-\(primer.id)")
        let duration = loaded ? player.duration : (primer.duration ?? 0)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image("Bust").resizable().scaledToFit().frame(width: 50, height: 50)
                    .background(Theme.night, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline))
                VStack(alignment: .leading, spacing: 3) {
                    Text(primer.label.uppercased()).font(.system(size: 10, weight: .bold)).tracking(1.2).foregroundStyle(Theme.gold)
                    Text(primer.title).font(Theme.display(17)).foregroundStyle(Theme.parchment).lineLimit(2)
                    Text("Maya & Theo · \(PrimerPlayerCard.clock(primer.duration ?? 0))").font(.caption).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                Menu {
                    Button(showOutline ? "Hide outline" : "Show outline") { withAnimation { showOutline.toggle() } }
                    Button("Delete primer", role: .destructive) { PrimerStudio.shared.delete(courseID: course.id, primer: primer) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.muted)
                        .frame(width: 32, height: 32)
                }
            }
            if loaded {
                Slider(value: Binding(get: { position }, set: { player.seek(to: $0) }), in: 0...max(duration, 1)).tint(Theme.gold)
                HStack { Text(Self.clock(position)); Spacer(); Text("-" + Self.clock(max(0, duration - position))) }
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.muted).padding(.top, -8)
            }
            HStack(spacing: 12) {
                Menu {
                    ForEach([1.0, 1.2, 1.5, 1.75, 2.0] as [Float], id: \.self) { r in
                        Button(SpeedMenu.label(Double(r))) { player.rate = r }
                    }
                } label: {
                    Text(SpeedMenu.label(Double(player.rate))).font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.parchment).frame(width: 52, height: 36)
                        .background(Theme.card, in: Capsule()).overlay(Capsule().strokeBorder(Theme.hairline))
                }
                Spacer()
                Button { player.skip(-15) } label: { Image(systemName: "gobackward.15").font(.system(size: 22)) }.disabled(!loaded)
                Button {
                    player.load(courseID: course.id, primer: primer)
                    player.toggle()
                } label: {
                    Image(systemName: loaded && player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22)).foregroundStyle(Theme.night)
                        .frame(width: 56, height: 56)
                        .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                        .shadow(color: Theme.gold.opacity(0.45), radius: 10)
                }
                Button { player.skip(15) } label: { Image(systemName: "goforward.15").font(.system(size: 22)) }.disabled(!loaded)
                Spacer()
                Color.clear.frame(width: 52, height: 36)
            }
            .foregroundStyle(Theme.parchment)
            if showOutline, !primer.outline.isEmpty {
                Text(primer.outline).font(.system(size: 14, design: .serif)).foregroundStyle(Theme.parchment.opacity(0.85))
            }
            if loaded {
                Button(action: onStartSession) {
                    Label("Done listening? Start the Socratic session", systemImage: "waveform")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.gold)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(18)
        .card()
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

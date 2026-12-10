import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var store: CourseStore
    @State private var topic = ""
    @State private var path: [UUID] = []
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var account = AccountState.shared
    @State private var showingSettings = false
    @FocusState private var focused: Bool

    private let suggestions = ["How Procore works", "Options trading", "Bayesian statistics", "Wine regions of France"]

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        header
                        newTopicCard
                        if !store.courses.isEmpty { courseList }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 40)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background { MarbleBackground() }
            .navigationDestination(for: UUID.self) { id in
                CourseView(courseID: id, store: store)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .tint(Theme.gold)
        .onChange(of: router.openCourse) { openFromNotification() }
        .onChange(of: router.settingsReason) { if router.settingsReason != nil { showingSettings = true } }
        .sheet(isPresented: $showingSettings, onDismiss: { router.settingsReason = nil }) {
            SettingsSheet(reason: router.settingsReason).environmentObject(store)
        }
        .task { await account.refresh() }
        .sheet(item: Binding(get: { router.importShareID.map { ShareRef(id: $0) } }, set: { router.importShareID = $0?.id })) { ref in
            ImportCourseSheet(shareID: ref.id) { id in path = [id] }.environmentObject(store)
        }
        .onAppear { openFromNotification() }
        #if DEBUG
        .onAppear {
            if UserDefaults.standard.bool(forKey: "openFirst") {
                let i = UserDefaults.standard.integer(forKey: "openIndex")
                if store.courses.indices.contains(i) { path = [store.courses[i].id] }
            }
        }
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Spacer()
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.gold)
                        .frame(width: 40, height: 40).background(Theme.card, in: Circle())
                        .overlay(Circle().strokeBorder(Theme.hairline))
                }
                .accessibilityLabel("Settings")
            }
            HStack(alignment: .center, spacing: 16) {
                Image("Bust").resizable().scaledToFit().frame(width: 84, height: 84)
                    .shadow(color: Theme.gold.opacity(0.45), radius: 18)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Diotima").font(Theme.display(42)).foregroundStyle(Theme.parchment)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Text("Learn anything by answering questions.")
                        .font(.subheadline).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { showingSettings = true } label: {
                        Text(account.usingOwnKey ? "Using your OpenAI key" :
                                account.freeSecondsLeft.map { $0 > 0 ? "\(AccountState.clock($0)) of free time left" : "Free time used up · add your key" } ?? " ")
                            .font(.caption.weight(.medium)).foregroundStyle(Theme.gold.opacity(0.9))
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    private var newTopicCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What do you want to master?")
                .font(Theme.display(20)).foregroundStyle(Theme.parchment)
            HStack(spacing: 10) {
                TextField("", text: $topic, prompt: Text("Any topic…").foregroundStyle(Theme.muted.opacity(0.8)))
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit(begin)
                    .foregroundStyle(Theme.parchment)
                    .padding(.horizontal, 14).padding(.vertical, 13)
                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
                Button(action: begin) {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(Theme.night)
                        .frame(width: 50, height: 50)
                        .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: Theme.gold.opacity(0.4), radius: 10)
                }
                .disabled(topic.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(topic.trimmingCharacters(in: .whitespaces).isEmpty ? 0.5 : 1)
            }
            if store.courses.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(suggestions, id: \.self) { s in
                            Button { topic = s } label: {
                                Text(s).font(.footnote).foregroundStyle(Theme.parchment.opacity(0.85))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Theme.gold.opacity(0.10), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Theme.hairline))
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .card()
    }

    private var courseList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("YOUR STUDIES").font(.system(size: 11, weight: .bold)).tracking(1.6).foregroundStyle(Theme.muted)
            ForEach(store.sorted) { course in
                NavigationLink(value: course.id) { CourseRow(course: course) }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            PrimerStudio.shared.courseDeleted(course)
                            withAnimation { store.delete(course.id) }
                            Reminders.reschedule(store.courses)
                        } label: {
                            Label("Delete topic", systemImage: "trash")
                        }
                    }
            }
        }
    }

    private func openFromNotification() {
        guard let id = router.openCourse, store.course(id) != nil else { return }
        router.openCourse = nil
        path = [id]
    }

    private func begin() {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let course = store.add(topic: trimmed)
        topic = ""
        focused = false
        path.append(course.id)
    }
}

private struct CourseRow: View {
    var course: Course

    var body: some View {
        HStack(spacing: 14) {
            ProgressRing(progress: course.progress)
            VStack(alignment: .leading, spacing: 6) {
                Text(course.topic).font(Theme.display(18)).foregroundStyle(Theme.parchment).lineLimit(2)
                HStack(spacing: 8) {
                    PhaseChip(phase: course.phase)
                    Text(subtitle).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.gold.opacity(0.7))
        }
        .padding(16)
        .card()
    }

    private var subtitle: String {
        let when = course.updatedAt.formatted(.relative(presentation: .named))
        if let focus = course.currentFocus { return "\(focus) · \(when)" }
        return when
    }
}

private struct ShareRef: Identifiable { let id: String }

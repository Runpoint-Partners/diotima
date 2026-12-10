import SwiftUI

/// Sharing a course: its topic, focus and finished primers go to Diotima's server; anyone with the link
/// gets the course with the primers ready to play.
enum CourseSharing {
    static func share(_ course: Course) async throws -> URL {
        let primers = course.allPrimers.filter(\.isReady)
        let body: [String: Any] = [
            "course": ["topic": course.topic, "vision": course.vision ?? ""],
            "primers": primers.map { p in
                ["id": p.id.uuidString, "title": p.title, "outline": p.outline, "subtopic": p.subtopic as Any,
                 "minutes": p.minutes as Any, "duration": p.duration as Any,
                 "lines": p.lines.map { ["speaker": $0.speaker, "text": $0.text] }] as [String: Any]
            },
        ]
        let reply = try await Backend.json("share/create", body)
        guard let id = reply["id"] as? String, let raw = reply["url"] as? String, let url = URL(string: raw) else {
            throw TutorError.server("Couldn't create the link.")
        }
        for p in primers {
            let file = PodcastFiles.episode(course.id, p.id)
            guard let audio = try? Data(contentsOf: file) else { continue }
            try await Backend.upload("share/upload?id=\(id)&primer=\(p.id.uuidString)", audio)
        }
        // The link-preview card (what iMessage, Slack etc. show for the link).
        if let png = await MainActor.run(body: { ShareCard.png(course: course, primerCount: primers.count) }) {
            try? await Backend.upload("share/og-upload?id=\(id)", png)
        }
        return url
    }

    /// The share id in a link: diotima://course/<id> or https://diotima.runpoint.ai/c/<id>.
    /// The old socrates:// scheme and socrates.runpoint.ai host still work, for links shared before the rename.
    static func shareID(from url: URL) -> String? {
        if ["diotima", "socrates"].contains(url.scheme ?? ""), url.host == "course" { return url.pathComponents.dropFirst().first }
        if ["diotima.runpoint.ai", "socrates.runpoint.ai"].contains(url.host ?? ""), url.pathComponents.count >= 3, url.pathComponents[1] == "c" { return url.pathComponents[2] }
        return nil
    }

    struct Shared {
        var topic: String
        var vision: String
        var primers: [[String: Any]]
    }

    static func fetch(_ id: String) async throws -> Shared {
        let reply = try await Backend.json("share/get", ["id": id])
        guard let topic = reply["topic"] as? String else { throw TutorError.server(reply["error"] as? String ?? "This course link doesn't work.") }
        return Shared(topic: topic, vision: reply["vision"] as? String ?? "", primers: reply["primers"] as? [[String: Any]] ?? [])
    }

    /// Adds the shared course and downloads its primer audio. Returns the new course's id.
    @MainActor
    static func importCourse(id: String, shared: Shared, store: CourseStore) async throws -> UUID {
        var course = Course(topic: shared.topic)
        course.vision = shared.vision.isEmpty ? "" : shared.vision
        var primers: [Podcast] = []
        for p in shared.primers {
            guard let pid = p["id"] as? String, let backend = TutorSession.backend,
                  var parts = URLComponents(url: backend.url.appendingPathComponent("share/audio"), resolvingAgainstBaseURL: false) else { continue }
            parts.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "primer", value: pid)]
            guard let url = parts.url, let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let primerID = UUID()
            try data.write(to: PodcastFiles.episode(course.id, primerID), options: .atomic)
            let lines = (p["lines"] as? [[String: String]] ?? []).compactMap { l in l["text"].map { PodcastLine(speaker: l["speaker"] ?? "host", text: $0) } }
            primers.append(Podcast(title: p["title"] as? String ?? shared.topic, outline: p["outline"] as? String ?? "", lines: lines,
                                   duration: (p["duration"] as? Double) ?? (p["duration"] as? Int).map(Double.init) ?? 60,
                                   primerID: primerID, subtopic: p["subtopic"] as? String, minutes: p["minutes"] as? Int, jobState: .ready))
        }
        course.primers = primers
        store.insert(course)
        return course.id
    }
}

/// "Someone shared a course with you": shows it and adds it.
struct ImportCourseSheet: View {
    let shareID: String
    var onAdded: (UUID) -> Void
    @EnvironmentObject private var store: CourseStore
    @Environment(\.dismiss) private var dismiss
    @State private var shared: CourseSharing.Shared?
    @State private var error: String?
    @State private var adding = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let shared {
                        Text("SHARED COURSE").font(.system(size: 11, weight: .bold)).tracking(1.4).foregroundStyle(Theme.gold)
                        Text(shared.topic).font(Theme.display(26)).foregroundStyle(Theme.parchment)
                        if !shared.vision.isEmpty { Text(shared.vision).font(.subheadline).foregroundStyle(Theme.muted) }
                        ForEach(Array(shared.primers.enumerated()), id: \.offset) { _, p in
                            HStack(spacing: 10) {
                                Image(systemName: "headphones").foregroundStyle(Theme.gold)
                                Text(p["title"] as? String ?? "Primer").foregroundStyle(Theme.parchment)
                            }
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading).card()
                        }
                        Text(shared.primers.isEmpty ? "No primers yet; you can make your own." : "Primers come ready to play. Nothing to regenerate.")
                            .font(.caption).foregroundStyle(Theme.muted)
                        Button {
                            Task {
                                adding = true
                                do { let id = try await CourseSharing.importCourse(id: shareID, shared: shared, store: store); dismiss(); onAdded(id) }
                                catch { self.error = error.localizedDescription }
                                adding = false
                            }
                        } label: {
                            HStack { if adding { ProgressView().tint(Theme.night) }; Text(adding ? "Adding…" : "Add course") }
                                .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.night)
                                .frame(maxWidth: .infinity).frame(height: 50)
                                .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                        }
                        .disabled(adding)
                    } else if let error {
                        Text(error).foregroundStyle(Theme.parchment)
                    } else {
                        ProgressView().tint(Theme.gold).frame(maxWidth: .infinity).padding(.top, 60)
                    }
                    if let error, shared != nil { Text(error).font(.footnote).foregroundStyle(.orange) }
                }
                .padding(20)
            }
            .background(Theme.night)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { do { shared = try await CourseSharing.fetch(shareID) } catch { self.error = error.localizedDescription } }
        }
        .tint(Theme.gold)
        .preferredColorScheme(.dark)
    }
}

/// The 1200x630 link-preview card for a shared course, in the app's look.
struct ShareCard: View {
    let topic: String
    let primerCount: Int

    var body: some View {
        ZStack {
            Theme.night
            Image("Marble").resizable().scaledToFill().opacity(0.85)
            LinearGradient(colors: [Theme.night.opacity(0.2), Theme.night.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Theme.gold.opacity(0.35), .clear], center: .init(x: 0.22, y: 0.5), startRadius: 0, endRadius: 330)
            HStack(spacing: 44) {
                Image("Bust").resizable().scaledToFit().frame(width: 430, height: 430)
                VStack(alignment: .leading, spacing: 18) {
                    Text("LEARN WITH DIOTIMA").font(.system(size: 26, weight: .bold)).tracking(4).foregroundStyle(Theme.gold)
                    Text(topic).font(.system(size: 84, weight: .semibold, design: .serif)).foregroundStyle(Theme.parchment)
                        .lineLimit(3).minimumScaleFactor(0.45)
                    Text(primerCount > 0 ? "\(primerCount) primer\(primerCount == 1 ? "" : "s") ready to play · Free to try on iPhone" : "A voice tutor that asks the questions · Free to try on iPhone")
                        .font(.system(size: 28, weight: .medium)).foregroundStyle(Theme.parchment.opacity(0.8))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 64)
        }
        .frame(width: 1200, height: 630)
        .clipped()
    }

    @MainActor
    static func png(course: Course, primerCount: Int) -> Data? {
        let renderer = ImageRenderer(content: ShareCard(topic: course.topic, primerCount: primerCount))
        renderer.scale = 1
        return renderer.uiImage?.pngData()
    }
}

/// The Share tab: what gets shared, what the link looks like, and the link itself.
struct ShareTab: View {
    let course: Course
    @EnvironmentObject private var store: CourseStore
    @State private var working = false
    @State private var error: String?
    @State private var copied = false

    private var ready: [Podcast] { course.allPrimers.filter(\.isReady) }
    private var link: URL? { course.shareURL.flatMap(URL.init(string:)) }
    private var outdated: Bool { link != nil && Set(course.sharedPrimerIDs ?? []) != Set(ready.map(\.id)) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Share this course").font(Theme.display(20)).foregroundStyle(Theme.parchment)
                    Text("Anyone with the link gets the topic, its focus and \(ready.isEmpty ? "any primers you make" : "your \(ready.count) primer\(ready.count == 1 ? "" : "s")"), ready to play. If they don't have Diotima yet, the link takes them to the App Store. Your progress and answers aren't shared.")
                        .font(.subheadline).foregroundStyle(Theme.muted)
                }
                .padding(18).card()

                ShareCard(topic: course.topic, primerCount: ready.count)
                    .scaleEffect(0.29, anchor: .topLeading)
                    .frame(width: 1200 * 0.29, height: 630 * 0.29, alignment: .topLeading)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Preview of the link card")

                if let link, !outdated {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(link.absoluteString).font(.callout.monospaced()).foregroundStyle(Theme.parchment).textSelection(.enabled)
                        HStack(spacing: 10) {
                            ShareLink(item: link, subject: Text("Learn \(course.topic) with Diotima"),
                                      message: Text("I've been learning \(course.topic) with Diotima. Here's the course.")) {
                                Label("Share link", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.night)
                                    .frame(maxWidth: .infinity).frame(height: 46)
                                    .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                            }
                            Button {
                                UIPasteboard.general.url = link
                                copied = true
                                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                            } label: {
                                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.parchment)
                                    .padding(.horizontal, 18).frame(height: 46)
                                    .background(Theme.card, in: Capsule()).overlay(Capsule().strokeBorder(Theme.hairline))
                            }
                        }
                    }
                    .padding(18).card()
                } else {
                    Button { Task { await create() } } label: {
                        HStack(spacing: 8) {
                            if working { ProgressView().tint(Theme.night) }
                            Text(working ? "Making the link…" : outdated ? "Update the link with new primers" : "Create share link")
                        }
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.night)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(LinearGradient(colors: [Theme.parchment, Theme.gold], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                    }
                    .disabled(working)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Color(red: 1, green: 0.6, blue: 0.55)) }
            }
            .padding(16)
            .containerRelativeFrame(.horizontal)
        }
    }

    private func create() async {
        working = true; error = nil
        do {
            let url = try await CourseSharing.share(course)
            let ids = ready.map(\.id)
            store.update(course.id) { $0.shareURL = url.absoluteString; $0.sharedPrimerIDs = ids }
        } catch { self.error = error.localizedDescription }
        working = false
    }
}

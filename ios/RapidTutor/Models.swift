import Foundation

/// One thing being learned, with a level from 0 (unaware) to 5 (can teach it).
struct Subskill: Codable, Identifiable, Hashable {
    var name: String
    var level: Int
    var id: String { name }

    static let levelLabels = ["unaware", "heard of it", "can follow along", "can do with help", "independent", "can teach it"]
    var levelLabel: String { Self.levelLabels[max(0, min(5, level))] }
}

enum CoursePhase: String, Codable {
    case diagnostic, teaching, finalAssessment = "final_assessment", complete

    var label: String {
        switch self {
        case .diagnostic: "Placement"
        case .teaching: "Learning"
        case .finalAssessment: "Final check"
        case .complete: "Mastered"
        }
    }
}

/// One line of the primer podcast script.
struct PodcastLine: Codable, Hashable {
    var speaker: String   // "host" (Maya) or "expert" (Theo)
    var text: String
}

/// A two-host primer episode (whole topic, or one part of it). Made by a cloud job so it finishes even
/// when the app is closed; the app downloads and joins the audio when it's ready.
/// Every field added after build 4 is optional so primers saved by older builds still decode.
struct Podcast: Codable, Hashable, Identifiable {
    enum State: String, Codable {
        case starting, writing, recording, downloading, ready, failed, cancelled
        var isWorking: Bool { [.starting, .writing, .recording, .downloading].contains(self) }
    }

    var title: String
    var outline: String
    var lines: [PodcastLine]
    var chunksDone: Int? = 0
    var chunkCount: Int? = nil
    var duration: Double? = nil
    var createdAt: Date? = Date()
    var primerID: UUID? = nil
    var subtopic: String? = nil
    var minutes: Int? = nil
    /// The cloud job making it (the primer id, as a string). Nil for build-4 primers made on the phone.
    var jobID: String? = nil
    var jobState: State? = nil
    var error: String? = nil

    var id: UUID { primerID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")! }
    var isReady: Bool { duration != nil }
    var state: State { isReady ? .ready : (jobState ?? (lines.isEmpty ? .starting : .failed)) }
    var label: String { subtopic.map { "Deep dive: \($0)" } ?? "Whole-topic primer" }
}

/// "Ping me to do a few minutes on this every day for two weeks."
struct Reminder: Codable, Hashable {
    var enabled = true
    var hour = 8
    var minute = 0
    var days = 14
    var startDate = Date()
    var minutesGoal = 10
    /// The last day a reminder fires.
    var endDate: Date { Calendar.current.date(byAdding: .day, value: days - 1, to: Calendar.current.startOfDay(for: startDate))! }
}

struct TranscriptLine: Codable, Hashable, Identifiable {
    enum Speaker: String, Codable { case tutor, you }
    var id = UUID()
    var speaker: Speaker
    var text: String
    var at = Date()
}

/// A topic and everything needed to pick it back up: the skill map, the tutor's notes and recent conversation.
struct Course: Codable, Identifiable, Hashable {
    var id = UUID()
    var topic: String
    var createdAt = Date()
    var updatedAt = Date()
    var phase: CoursePhase = .diagnostic
    var targetLevel = 4
    var subskills: [Subskill] = []
    var currentFocus: String?
    /// The tutor's own running notes: what's covered, misconceptions, what to review.
    var notes = ""
    var transcript: [TranscriptLine] = []
    var sessionCount = 0
    // Added after the first release. Optional so older saved courses still decode.
    /// What the learner wants out of this topic (a chosen "flavor" or their own words).
    var vision: String?
    /// Build 4 stored a single primer here; it moves into `primers` on load.
    var podcast: Podcast?
    var primers: [Podcast]?
    var reminder: Reminder?
    /// The course's share link, and which primers it included (to offer an update when more are made).
    var shareURL: String?
    var sharedPrimerIDs: [UUID]?

    var allPrimers: [Podcast] { primers ?? [] }

    /// Share of the way to the target level across all subskills.
    var progress: Double {
        guard !subskills.isEmpty else { return 0 }
        let earned = subskills.reduce(0) { $0 + min($1.level, targetLevel) }
        return Double(earned) / Double(subskills.count * targetLevel)
    }

    static let transcriptLimit = 400
}

/// Saves every course as JSON in Application Support. Small enough to rewrite on each change.
@MainActor
final class CourseStore: ObservableObject {
    @Published private(set) var courses: [Course] = []
    private let url: URL

    init(filename: String = "courses.json") {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent(filename)
        load()
    }

    var sorted: [Course] { courses.sorted { $0.updatedAt > $1.updatedAt } }

    func course(_ id: UUID) -> Course? { courses.first { $0.id == id } }

    @discardableResult
    func add(topic: String) -> Course {
        let course = Course(topic: topic.trimmingCharacters(in: .whitespacesAndNewlines))
        courses.append(course)
        save()
        return course
    }

    func insert(_ course: Course) {
        courses.append(course)
        save()
    }

    func update(_ id: UUID, _ change: (inout Course) -> Void) {
        guard let i = courses.firstIndex(where: { $0.id == id }) else { return }
        change(&courses[i])
        courses[i].updatedAt = Date()
        if courses[i].transcript.count > Course.transcriptLimit {
            courses[i].transcript.removeFirst(courses[i].transcript.count - Course.transcriptLimit)
        }
        save()
    }

    func delete(_ id: UUID) {
        courses.removeAll { $0.id == id }
        save()
    }

    /// True when a saved file exists but couldn't be read; saving is then refused so it's never overwritten.
    private var loadFailed = false

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            courses = try decoder.decode([Course].self, from: data)
            migrate()
        } catch {
            // Keep a copy and start fresh rather than silently losing everything on the next save.
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            // Only allow saving over the file once a copy of it exists.
            loadFailed = (try? FileManager.default.copyItem(at: url, to: backup)) == nil
            print("CourseStore: couldn't decode \(url.lastPathComponent): \(error). Backup: \(loadFailed ? "failed" : backup.lastPathComponent)")
        }
    }

    /// Build 4's single `podcast` becomes the first entry of `primers`, keeping its audio file.
    private func migrate() {
        var changed = false
        for i in courses.indices {
            guard var legacy = courses[i].podcast else { continue }
            let id = UUID()
            legacy.primerID = id
            if legacy.isReady {
                legacy.jobState = .ready
                let old = PodcastFiles.legacyEpisode(courses[i].id)
                try? FileManager.default.moveItem(at: old, to: PodcastFiles.episode(courses[i].id, id))
            } else {
                // Unfinished on the phone (no audio was ever recorded); it can be finished in the cloud from its script.
                legacy.jobState = .failed
                legacy.error = "Stopped when the app closed. Tap Finish to make it in the background."
            }
            courses[i].primers = [legacy] + (courses[i].primers ?? [])
            courses[i].podcast = nil
            changed = true
        }
        if changed { save() }
    }

    private func save() {
        guard !loadFailed else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(courses) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}

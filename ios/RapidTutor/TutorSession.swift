import Foundation
import SwiftUI

/// Runs one live tutoring conversation for a course: fetches a voice session, streams audio both ways,
/// applies the tutor's tool calls to the saved course, and keeps the transcript.
@MainActor
final class TutorSession: ObservableObject {
    enum State: Equatable {
        case idle, connecting, listening, thinking, speaking
        case failed(String)

        var label: String {
            switch self {
            case .idle: "Tap to begin"
            case .connecting: "Summoning Diotima…"
            case .listening: "Listening"
            case .thinking: "Thinking"
            case .speaking: "Speaking"
            case .failed(let message): message
            }
        }
        var isLive: Bool { ![.idle].contains(self) && !isFailed }
        var isFailed: Bool { if case .failed = self { true } else { false } }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var liveTutorText = ""
    @Published private(set) var level: Float = 0
    @Published var muted = false { didSet { audio?.setMuted(muted) } }
    /// Set when free time ran out; the screen offers the own-key settings.
    @Published var needsOwnKey = false
    @Published var speed: Double = UserDefaults.standard.object(forKey: "speed") as? Double ?? 1.1 {
        didSet { UserDefaults.standard.set(speed, forKey: "speed"); applySpeed() }
    }

    let courseID: UUID
    private let store: CourseStore
    private var realtime: RealtimeSession?
    /// What the microphone feeds; follows `realtime` across a rollover.
    private let link = RealtimeLink()
    private var connectedAt = Date()
    private var rolloverTimer: Task<Void, Never>?
    private var audio: TutorAudio?
    private var userSpeaking = false
    /// Replies cut off part-way; any audio for them that is still arriving is dropped.
    private var cutItems: Set<String> = []
    /// The turn now being heard interrupted the tutor mid-sentence.
    private var turnCutTutorOff = false
    private var meter: Task<Void, Never>?
    private var lastTick = Date()

    init(courseID: UUID, store: CourseStore) {
        self.courseID = courseID
        self.store = store
    }

    nonisolated static var backend: (url: URL, key: String)? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "TutorBackendURL") as? String,
              let url = URL(string: raw), url.scheme == "https",
              let key = Bundle.main.object(forInfoDictionaryKey: "TutorAppKey") as? String, !key.isEmpty
        else { return nil }
        return (url, key)
    }

    // MARK: Start / stop

    func start() async {
        guard !state.isLive, let course = store.course(courseID) else { return }
        PodcastPlayer.shared.stopForSession()
        state = .connecting
        do {
            guard await TutorAudio.requestPermission() else { throw TutorError.permissionDenied }
            // Own key: straight to OpenAI on the learner's account. Otherwise through Diotima's metered relay,
            // which spends free time, then credit, and ends the session when both run out.
            if AccountState.shared.ownKey == nil {
                await AccountState.shared.refresh()
                guard AccountState.shared.canUseDiotimaKey else {
                    needsOwnKey = true
                    throw TutorError.server("You're out of free time and credit. Add credit or your own OpenAI key in Settings.")
                }
            }
            guard let realtime = makeConnection() else { throw TutorError.server("Please sign in again.") }
            let audio = TutorAudio()
            wire(realtime, audio, speakFirst: true)
            self.realtime = realtime
            link.current = realtime
            self.audio = audio
            try audio.start { [link] pcm in link.current?.appendAudio(pcm) }
            audio.setMuted(muted)
            applySpeed()
            realtime.connect(session: sessionConfig(for: course))
            connectedAt = Date()
            startRolloverTimer()
            store.update(courseID) { $0.sessionCount += 1 }
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            teardown()
            state = .failed(error.localizedDescription)
        }
    }

    private func makeConnection() -> RealtimeSession? {
        if let ownKey = AccountState.shared.ownKey { return RealtimeSession(request: Backend.directRequest(key: ownKey)) }
        return Backend.relayRequest().map { RealtimeSession(request: $0) }
    }

    // MARK: Rollover

    /// OpenAI ends a Realtime session at 60 minutes. Before that, at a pause, the conversation moves to a fresh
    /// connection that is told where things stand, so a long sitting carries on without the learner restarting.
    static var rolloverAfter: TimeInterval {
        #if DEBUG
        let custom = UserDefaults.standard.double(forKey: "rolloverSeconds")
        if custom > 0 { return custom }
        #endif
        return 50 * 60
    }

    private var rolloverDue: Bool { Date().timeIntervalSince(connectedAt) >= Self.rolloverAfter }

    private func startRolloverTimer() {
        rolloverTimer?.cancel()
        rolloverTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                self.rollOverIfQuiet()
            }
        }
    }

    /// Only between turns: nobody talking, no reply or tool call in flight.
    private func rollOverIfQuiet() {
        guard rolloverDue, state == .listening, !userSpeaking, let realtime, realtime.isReady, !realtime.isResponding,
              audio?.isPlaying == false else { return }
        rollOver(speakFirst: false)
    }

    /// `speakFirst`: the old connection died mid-conversation, so the tutor picks the thread back up herself.
    @discardableResult
    private func rollOver(speakFirst: Bool) -> Bool {
        guard let course = store.course(courseID), let audio, let next = makeConnection() else { return false }
        let old = realtime
        wire(next, audio, speakFirst: speakFirst)
        realtime = next
        link.current = next
        connectedAt = Date()
        userSpeaking = false
        turnCutTutorOff = false
        cutItems = []
        next.connect(session: sessionConfig(for: course, continuing: true))
        old?.close()
        print("Realtime rollover (speakFirst: \(speakFirst))")
        return true
    }

    /// Shows a one-off problem in the status line (e.g. sharing failed).
    func reportError(_ message: String) { if !state.isLive { state = .failed(message) } }

    func stop() {
        teardown()
        state = .idle
        Task { await AccountState.shared.refresh() }
    }

    /// Reports time on Diotima's key every 30 s; ends the session when the free time runs out.
    private func startMeter() {
        lastTick = Date()
        meter = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                await self.tick()
            }
        }
    }

    private func tick() async {
        let seconds = Date().timeIntervalSince(lastTick)
        lastTick = Date()
        guard seconds > 1, let reply = try? await Backend.json("usage/tick", ["userId": AccountState.userID, "seconds": Int(seconds.rounded())]) else { return }
        AccountState.shared.apply(reply)
        if (reply["ok"] as? Bool) == false, state.isLive {
            teardown()
            needsOwnKey = true
            state = .failed("Your free time is used up. Add your own OpenAI key to keep going.")
        }
    }

    private func teardown() {
        if let meter {
            meter.cancel()
            self.meter = nil
            Task { await tick() }   // the last partial interval
        }
        rolloverTimer?.cancel()
        rolloverTimer = nil
        if !liveTutorText.isEmpty { record(.tutor, liveTutorText) }
        liveTutorText = ""
        realtime?.close()
        realtime = nil
        link.current = nil
        audio?.stop()
        audio = nil
        level = 0
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func send(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let realtime else { return }
        cutOff()
        record(.you, trimmed)
        realtime.sendUserText(trimmed)
    }

    /// Tap the orb while Diotima is talking to cut her off.
    func interrupt() {
        realtime?.cancelResponse()
        cutOff()
    }

    /// Stops her voice and tells the model how much of the reply was heard. Returns true if it cut anything.
    @discardableResult
    private func cutOff() -> Bool {
        guard let audio else { return false }
        let cuts = audio.unheard()
        for cut in cuts {
            realtime?.truncate(itemID: cut.item, playedMs: cut.ms)
            cutItems.insert(cut.item)
        }
        audio.stopPlayback()
        return !cuts.isEmpty
    }

    // MARK: Speed

    /// The API caps its own speech at 1.5x; anything past that is time-stretched on the phone.
    private func applySpeed() {
        let apiSpeed = min(speed, 1.5)
        audio?.localRate = Float(speed / apiSpeed)
        realtime?.update(session: ["type": "realtime", "audio": ["output": ["speed": apiSpeed]]])
    }

    // MARK: Backend

    private func fetchSecret(_ backend: (url: URL, key: String)) async throws -> (String, String) {
        var request = URLRequest(url: backend.url.appendingPathComponent("session"))
        request.httpMethod = "POST"
        request.setValue(backend.key, forHTTPHeaderField: "X-App-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["userId": AccountState.userID])
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if json?["code"] as? String == "free_time_used" {
            AccountState.shared.apply(json ?? [:])
            needsOwnKey = true
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let value = json?["value"] as? String else {
            throw TutorError.server(json?["error"] as? String ?? "Couldn't start a session. Try again.")
        }
        return (value, json?["model"] as? String ?? "gpt-realtime-2.1")
    }

    private func sessionConfig(for course: Course, continuing: Bool = false) -> [String: Any] {
        [
            "type": "realtime",
            "instructions": TutorPrompt.instructions(for: course, continuing: continuing),
            "tools": TutorPrompt.tools,
            "tool_choice": "auto",
            "audio": [
                "input": [
                    "format": ["type": "audio/pcm", "rate": 24_000],
                    "turn_detection": ["type": "semantic_vad", "eagerness": "medium",
                                       "create_response": true, "interrupt_response": true],
                    "noise_reduction": ["type": "far_field"],   // phone on a table / speakerphone
                    "transcription": ["model": "gpt-4o-mini-transcribe"],
                ],
                "output": ["format": ["type": "audio/pcm", "rate": 24_000], "voice": TutorVoice.current, "speed": min(speed, 1.5)],
            ],
        ]
    }

    // MARK: Events

    private func wire(_ realtime: RealtimeSession, _ audio: TutorAudio, speakFirst: Bool) {
        realtime.events.onReady = { [weak self, weak realtime] in
            guard speakFirst else { return }   // a rollover between turns: the learner has the floor
            self?.state = .listening
            realtime?.createResponse()   // Diotima speaks first
        }
        realtime.events.onUserSpeaking = { [weak self] in
            guard let self else { return }
            userSpeaking = true
            turnCutTutorOff = cutOff()   // barge-in
            if !liveTutorText.isEmpty { record(.tutor, liveTutorText + " —"); liveTutorText = "" }
            state = .listening
        }
        realtime.events.onThinking = { [weak self] in
            self?.userSpeaking = false
            self?.state = .thinking
        }
        realtime.events.onResponseStarted = { [weak self] in
            guard let self, !userSpeaking else { return }
            state = .thinking
        }
        realtime.events.onAudio = { [weak self] pcm, item in
            guard let self else { return }
            if let item, cutItems.contains(item) { return }
            self.audio?.play(pcm, item: item)
            state = .speaking
            level = level * 0.6 + RealtimeAudio.level(of: pcm) * 0.4
        }
        realtime.events.onTranscriptDelta = { [weak self] text in self?.liveTutorText += text }
        realtime.events.onTranscript = { [weak self] text in
            guard let self else { return }
            liveTutorText = ""
            record(.tutor, text)
        }
        realtime.events.onUserTranscript = { [weak self] text, itemID in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isNoise(trimmed) {
                // A cough, room noise or her own voice leaking back was taken as a turn. Drop it and
                // whatever reply it triggered, so she doesn't answer "Right." to nothing. If the noise cut her
                // off mid-sentence, she picks up again; otherwise the learner still has the floor.
                cutOff()
                self.liveTutorText = ""
                realtime.discard(itemID: itemID, thenRespond: turnCutTutorOff)
                turnCutTutorOff = false
                if state == .speaking || state == .thinking { state = .listening }
                return
            }
            turnCutTutorOff = false
            record(.you, trimmed)
        }
        realtime.events.onToolCall = { [weak self] name, args in
            self?.handleTool(name, args) ?? "{}"
        }
        realtime.events.onClosed = { [weak self, weak realtime] error in
            guard let self, realtime === self.realtime else { return }
            let outOfCredit = (error as? TutorError).map { if case .server(let m) = $0 { m.contains("credit") } else { false } } ?? false
            // The connection reached OpenAI's time limit before a pause came up: carry on with a fresh one.
            if error != nil, !outOfCredit, rolloverDue {
                if !liveTutorText.isEmpty { record(.tutor, liveTutorText + " —"); liveTutorText = "" }
                self.audio?.stopPlayback()
                if rollOver(speakFirst: true) { return }
            }
            teardown()
            if let e = error as? TutorError, case .server(let m) = e, m.contains("credit") {
                needsOwnKey = true
                state = .failed("You're out of credit. Add credit or your own OpenAI key in Settings.")
                Task { await AccountState.shared.refresh() }
                return
            }
            state = error.map { .failed($0.localizedDescription) } ?? .idle
        }
        audio.onMicLevel = { [weak self] value in
            guard let self, state == .listening || userSpeaking else { return }
            level = level * 0.7 + value * 0.3
        }
        audio.onProblem = { [weak self] message in self?.stop(); self?.state = .failed(message) }
        audio.onPlaybackIdle = { [weak self] in
            guard let self, state == .speaking else { return }
            state = .listening
            level = 0
            rollOverIfQuiet()
        }
    }

    /// Transcripts that mean "nobody said anything": empty, punctuation, or the phrases speech-to-text
    /// invents for background noise. Fillers ("um", "hmm", "mhm") are the learner speaking and are kept.
    static func isNoise(_ text: String) -> Bool {
        let words = text.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) || $0 == " " }
        let cleaned = String(String.UnicodeScalarView(words)).split(separator: " ").joined(separator: " ")
        let phantoms: Set<String> = ["", "you", "thank you", "thanks", "thanks for watching", "thank you for watching", "bye"]
        return phantoms.contains(cleaned)   // "" included; single letters like "B" are real answers
    }

    private func record(_ speaker: TranscriptLine.Speaker, _ text: String) {
        store.update(courseID) { $0.transcript.append(TranscriptLine(speaker: speaker, text: text)) }
    }

    // MARK: Tools

    private func handleTool(_ name: String, _ arguments: String) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
        switch name {
        case "set_skill_map":
            let items = (args["subskills"] as? [[String: Any]]) ?? []
            let subskills = items.compactMap { item -> Subskill? in
                guard let name = item["name"] as? String, !name.isEmpty else { return nil }
                return Subskill(name: name, level: max(0, min(5, item["level"] as? Int ?? 0)))
            }
            guard !subskills.isEmpty else { return #"{"ok":false,"error":"No subskills given."}"# }
            withAnimation(.spring(duration: 0.6)) { store.update(courseID) { $0.subskills = subskills } }
            return #"{"ok":true}"#
        case "update_level":
            guard let skill = args["subskill"] as? String, let level = args["level"] as? Int else {
                return #"{"ok":false,"error":"subskill and level are required."}"#
            }
            var found = false
            withAnimation(.spring(duration: 0.6)) {
                store.update(courseID) { course in
                    if let i = course.subskills.firstIndex(where: { $0.name.caseInsensitiveCompare(skill) == .orderedSame }) {
                        course.subskills[i].level = max(0, min(5, level))
                        found = true
                    }
                }
            }
            if found { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
            return found ? #"{"ok":true}"# : #"{"ok":false,"error":"No subskill with that name. Use an exact name from the map."}"#
        case "save_progress":
            store.update(courseID) { course in
                if let raw = args["phase"] as? String, let phase = CoursePhase(rawValue: raw) { course.phase = phase }
                if let focus = args["current_focus"] as? String, !focus.isEmpty { course.currentFocus = focus }
                if let notes = args["notes"] as? String { course.notes = notes }
            }
            return #"{"ok":true}"#
        default:
            return #"{"ok":false,"error":"Unknown tool."}"#
        }
    }
}

/// The connection the microphone feeds. Swapped when a session rolls over; read on the audio thread.
final class RealtimeLink: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RealtimeSession?
    var current: RealtimeSession? {
        get { lock.withLock { session } }
        set { lock.withLock { session = newValue } }
    }
}

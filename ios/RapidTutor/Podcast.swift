import AVFoundation
import MediaPlayer
import UIKit

/// Where primer audio lives: Application Support/podcasts/<course id>/<primer id>.m4a
enum PodcastFiles {
    static func folder(_ courseID: UUID) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("podcasts/\(courseID.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static func episode(_ courseID: UUID, _ primerID: UUID) -> URL { folder(courseID).appendingPathComponent("\(primerID.uuidString).m4a") }
    static func chunk(_ courseID: UUID, _ primerID: UUID, _ index: Int, _ ext: String) -> URL {
        folder(courseID).appendingPathComponent("\(primerID.uuidString)-part\(index).\(ext)")
    }
    /// A part already downloaded, whichever format it came in.
    static func existingChunk(_ courseID: UUID, _ primerID: UUID, _ index: Int) -> URL? {
        ["mp3", "wav"].map { chunk(courseID, primerID, index, $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    /// Build 4 kept one episode per course under this name.
    static func legacyEpisode(_ courseID: UUID) -> URL { folder(courseID).appendingPathComponent("primer.m4a") }
    static func remove(_ courseID: UUID) { try? FileManager.default.removeItem(at: folder(courseID)) }
    static func remove(_ courseID: UUID, _ primer: Podcast) {
        let dir = folder(courseID)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(primer.id.uuidString) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}

/// Starts primer jobs in the cloud and follows them: polls while the app is open, downloads and joins the
/// audio when a job is ready. Jobs keep running on the server when the app is closed.
@MainActor
final class PrimerStudio: ObservableObject {
    static let shared = PrimerStudio()
    private var store: CourseStore?
    private var poller: Task<Void, Never>?
    private var downloading: Set<UUID> = []

    func attach(_ store: CourseStore) {
        guard self.store == nil else { return }
        self.store = store
        resume()
    }

    /// Creates the primer record (with its job id) before calling the server, so a second tap or a relaunch
    /// finds the job instead of starting another one.
    func create(courseID: UUID, subtopic: String?, minutes: Int) {
        guard let store, let course = store.course(courseID) else { return }
        let primerID = UUID()
        let primer = Podcast(title: subtopic ?? course.topic, outline: "", lines: [], chunksDone: 0, primerID: primerID,
                             subtopic: subtopic, minutes: minutes, jobID: primerID.uuidString, jobState: .starting)
        store.update(courseID) { $0.primers = [primer] + $0.allPrimers }
        Task { await start(courseID: courseID, primerID: primerID, script: nil) }
    }

    /// A build-4 primer that stopped on the phone: record it in the cloud from its saved script.
    func finish(courseID: UUID, primer: Podcast) {
        guard let store else { return }
        store.update(courseID) { c in
            guard let i = c.primers?.firstIndex(where: { $0.id == primer.id }) else { return }
            let existing = c.primers?[i].jobID
            c.primers?[i].jobID = existing ?? primer.id.uuidString
            c.primers?[i].jobState = .starting
            c.primers?[i].error = nil
        }
        Task { await start(courseID: courseID, primerID: primer.id, script: primer.lines.isEmpty ? nil : primer) }
    }

    func cancel(courseID: UUID, primer: Podcast) {
        if let job = primer.jobID { Task { try? await Backend.primer("cancel", ["jobId": job]) } }
        delete(courseID: courseID, primer: primer)
    }

    func delete(courseID: UUID, primer: Podcast) {
        PodcastPlayer.shared.unload(primer.id)
        PodcastFiles.remove(courseID, primer)
        if let job = primer.jobID, primer.state.isWorking { Task { try? await Backend.primer("cancel", ["jobId": job]) } }
        store?.update(courseID) { $0.primers?.removeAll { $0.id == primer.id } }
    }

    /// Cancels every unfinished job for a course that's being deleted.
    func courseDeleted(_ course: Course) {
        for p in course.allPrimers where p.state.isWorking { if let job = p.jobID { Task { try? await Backend.primer("cancel", ["jobId": job]) } } }
        for p in course.allPrimers { PodcastPlayer.shared.unload(p.id) }
        PodcastFiles.remove(course.id)
    }

    /// Call when the app comes to the foreground.
    func resume() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.pollOnce() else { break }
                try? await Task.sleep(for: .seconds(4))
            }
            self?.poller = nil
        }
    }

    func pause() { poller?.cancel(); poller = nil }

    // MARK: Internals

    private func start(courseID: UUID, primerID: UUID, script: Podcast?) async {
        guard let store, let course = store.course(courseID),
              let primer = course.allPrimers.first(where: { $0.id == primerID }), let job = primer.jobID else { return }
        var body: [String: Any] = ["jobId": job, "topic": course.topic, "vision": course.vision ?? "",
                                   "minutes": primer.minutes ?? 10, "userId": AccountState.userID]
        // With their own key the learner pays (OpenAI voices); otherwise it spends free time on Diotima's keys.
        if let key = AccountState.shared.ownKey { body["openaiKey"] = key }
        if let sub = primer.subtopic { body["subtopic"] = sub }
        if let script {
            body["script"] = ["title": script.title, "outline": script.outline,
                              "lines": script.lines.map { ["speaker": $0.speaker, "text": $0.text] }]
        }
        do {
            let reply = try await Backend.primer("start", body)
            apply(reply, courseID: courseID, primerID: primerID)
            if reply["code"] as? String == "free_time_used" {
                AppRouter.shared.settingsReason = "Your free time is used up. Add your own OpenAI key to make more primers."
            }
            Task { await AccountState.shared.refresh() }
        } catch {
            // The record keeps its job id; polling retries the status, and the job (if it started) carries on.
            update(courseID, primerID) { $0.error = error.localizedDescription }
        }
        resume()
    }

    /// One pass over every unfinished primer. Returns false when nothing is left to follow.
    private func pollOnce() async -> Bool {
        guard let store else { return false }
        var active = false
        for course in store.courses {
            for primer in course.allPrimers where primer.state.isWorking {
                active = true
                guard let job = primer.jobID else { continue }
                guard let status = try? await Backend.primer("status", ["jobId": job]) else { continue }
                if status["state"] as? String == "missing", primer.state == .starting {
                    // The start call never reached the server: send it again (same job id, so it can't double up).
                    await start(courseID: course.id, primerID: primer.id, script: primer.lines.isEmpty ? nil : primer)
                    continue
                }
                apply(status, courseID: course.id, primerID: primer.id)
                if status["state"] as? String == "ready" { await download(courseID: course.id, primerID: primer.id) }
            }
        }
        return active
    }

    private func apply(_ status: [String: Any], courseID: UUID, primerID: UUID) {
        update(courseID, primerID) { p in
            if let t = status["title"] as? String { p.title = t }
            if let o = status["outline"] as? String { p.outline = o }
            if let n = status["chunkCount"] as? Int { p.chunkCount = n }
            if let n = status["chunksDone"] as? Int { p.chunksDone = n }
            if let lines = status["lines"] as? [[String: String]] {
                p.lines = lines.compactMap { l in l["text"].map { PodcastLine(speaker: l["speaker"] ?? "host", text: $0) } }
            }
            p.error = status["error"] as? String
            switch status["state"] as? String {
            case "writing": p.jobState = .writing
            case "recording": p.jobState = .recording
            case "ready": if !p.isReady { p.jobState = .downloading }
            case "failed": p.jobState = .failed
            case "cancelled", "gone", "missing": if !p.isReady && p.jobState != .starting { p.jobState = .failed; p.error = p.error ?? "This primer was stopped." }
            default: break
            }
        }
    }

    private func download(courseID: UUID, primerID: UUID) async {
        guard !downloading.contains(primerID), let primer = store?.course(courseID)?.allPrimers.first(where: { $0.id == primerID }),
              let job = primer.jobID, let count = primer.chunkCount else { return }
        downloading.insert(primerID)
        defer { downloading.remove(primerID) }
        do {
            var parts: [URL] = []
            for i in 0..<count {
                if let existing = PodcastFiles.existingChunk(courseID, primerID, i) { parts.append(existing); continue }
                let (data, ext) = try await Backend.primerChunk(job: job, index: i)
                let file = PodcastFiles.chunk(courseID, primerID, i, ext)
                try data.write(to: file, options: .atomic)
                parts.append(file)
            }
            let duration = try await Self.stitch(parts, to: PodcastFiles.episode(courseID, primerID))
            update(courseID, primerID) { $0.duration = duration; $0.jobState = .ready; $0.error = nil }
            parts.forEach { try? FileManager.default.removeItem(at: $0) }
            try? await Backend.primer("done", ["jobId": job])
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            update(courseID, primerID) { $0.error = "Download interrupted; retrying." }
        }
    }

    private func update(_ courseID: UUID, _ primerID: UUID, _ change: (inout Podcast) -> Void) {
        store?.update(courseID) { c in
            guard let i = c.primers?.firstIndex(where: { $0.id == primerID }) else { return }
            change(&c.primers![i])
        }
    }

    /// Joins the recorded parts into one m4a so seeking and the lock screen see a single episode.
    static func stitch(_ parts: [URL], to output: URL) async throws -> Double {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw TutorError.server("Couldn't assemble the episode.")
        }
        var cursor = CMTime.zero
        for url in parts {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: cursor)
            cursor = cursor + range.duration
        }
        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw TutorError.server("Couldn't assemble the episode.")
        }
        try await export.export(to: output, as: .m4a)
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        guard duration > 1 else { throw TutorError.server("The episode came out empty.") }
        return duration
    }
}

/// Plays primers with speed control and lock-screen controls. One shared player for the app.
@MainActor
final class PodcastPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = PodcastPlayer()

    @Published private(set) var primerID: UUID?
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var rate: Float = UserDefaults.standard.object(forKey: "podcastRate") as? Float ?? 1.2 {
        didSet { player?.rate = rate; UserDefaults.standard.set(rate, forKey: "podcastRate"); updateNowPlaying() }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var title = ""

    private override init() {
        super.init()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.play(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.skip(15); return .success }
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.skip(-15); return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: e.positionTime); return .success
        }
    }

    func load(courseID: UUID, primer: Podcast) {
        guard primerID != primer.id else { return }
        pause()
        guard let p = try? AVAudioPlayer(contentsOf: PodcastFiles.episode(courseID, primer.id)) else { return }
        p.enableRate = true
        p.rate = rate
        p.delegate = self
        p.prepareToPlay()
        p.currentTime = UserDefaults.standard.double(forKey: "podcastPosition-\(primer.id)")
        player = p
        primerID = primer.id
        title = primer.title
        duration = p.duration
        position = p.currentTime
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard let player else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { return }
        player.rate = rate
        player.play()
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        updateNowPlaying()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        savePosition()
        updateNowPlaying()
    }

    /// Before a tutoring session takes over the audio.
    func stopForSession() { if isPlaying { pause() } }

    func skip(_ seconds: Double) { seek(to: (player?.currentTime ?? 0) + seconds) }

    func seek(to time: Double) {
        guard let player else { return }
        player.currentTime = max(0, min(player.duration - 0.5, time))
        position = player.currentTime
        savePosition()
        updateNowPlaying()
    }

    func unload(_ id: UUID) {
        guard primerID == id else { return }
        pause()
        player = nil
        primerID = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func tick() {
        position = player?.currentTime ?? 0
        if Int(position) % 5 == 0 { savePosition() }
    }

    private func savePosition() {
        guard let primerID else { return }
        UserDefaults.standard.set(position, forKey: "podcastPosition-\(primerID)")
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "Diotima primer",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
        ]
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.timer?.invalidate()
            self.position = 0
            self.savePosition()
            self.updateNowPlaying()
        }
    }
}

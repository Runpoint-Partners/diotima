import AVFoundation

/// The Realtime API speaks 24 kHz mono 16-bit PCM in both directions.
enum RealtimeAudio {
    static let sampleRate: Double = 24_000
    static let pcm16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
    static let float32 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!

    static func playbackBuffer(from data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: float32, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { return nil }
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    /// Loudness of a PCM16 chunk, 0...1, for the speaking animation.
    static func level(of pcm: Data) -> Float {
        pcm.withUnsafeBytes { raw in
            let count = raw.count / 2
            guard count > 0 else { return 0 }
            var sum: Float = 0
            for i in stride(from: 0, to: count, by: 4) {
                let v = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                sum += v * v
            }
            return min(1, sqrt(sum / Float(max(1, count / 4))) * 4)
        }
    }
}

/// Converts microphone buffers (usually 48 kHz float) to Realtime PCM16 bytes. One per tap.
final class PCM16Converter {
    private let converter: AVAudioConverter
    private let ratio: Double

    init?(from input: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: RealtimeAudio.pcm16) else { return nil }
        self.converter = converter
        ratio = RealtimeAudio.sampleRate / input.sampleRate
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: RealtimeAudio.pcm16, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if fed { inputStatus.pointee = .noDataNow; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return nil }
        return Data(bytes: samples, count: Int(out.frameLength) * 2)
    }
}

/// Echo-cancelling microphone + speaker. The speaker runs through a time-pitch unit so the tutor can talk
/// faster than the API's 1.5x cap without sounding chipmunky.
final class TutorAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var tapInstalled = false
    private let lock = NSLock()
    private var sink: ((Data) -> Void)?
    private var muted = false

    /// Main queue.
    var onMicLevel: ((Float) -> Void)?
    var onPlaybackIdle: (() -> Void)?
    private var pendingBuffers = 0
    private var generation = 0
    /// Per conversation item since playback last stopped: frames queued and frames actually played.
    private var queued: [(item: String, frames: Int)] = []
    private var played: [String: Int] = [:]
    var isPlaying: Bool { pendingBuffers > 0 }

    /// Extra playback rate on top of the API's own speed (1.0 = none).
    var localRate: Float {
        get { timePitch.rate }
        set { timePitch.rate = max(0.5, min(2.0, newValue)) }
    }

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Main queue: a one-line note about audio trouble (shown in the status line).
    var onProblem: ((String) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var active = false

    func start(sink: @escaping (Data) -> Void) throws {
        lock.withLock { self.sink = sink }
        let session = AVAudioSession.sharedInstance()
        // Not .voiceChat: that mode adds phone-call processing that makes voices thin and nasal. Echo cancellation
        // comes from the input node's voice processing, which stays on.
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        active = true
        observe()
        do { try startEngine() } catch { stop(); throw error }
    }

    /// Builds the graph and starts it. Safe to call again after iOS stops the engine.
    private func startEngine() throws {
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
        let input = engine.inputNode
        if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TutorError.noMicrophone }
        if !engine.attachedNodes.contains(player) { engine.attach(player) }
        if !engine.attachedNodes.contains(timePitch) { engine.attach(timePitch) }
        engine.connect(player, to: timePitch, format: RealtimeAudio.float32)
        engine.connect(timePitch, to: engine.mainMixerNode, format: RealtimeAudio.float32)
        var converter: PCM16Converter?
        input.installTap(onBus: 0, bufferSize: 2400, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            if converter == nil { converter = PCM16Converter(from: buffer.format) }
            guard let pcm = converter?.convert(buffer) else { return }
            let (sink, muted) = self.lock.withLock { (self.sink, self.muted) }
            if !muted { sink?(pcm) }
            let level = muted ? 0 : RealtimeAudio.level(of: pcm)
            DispatchQueue.main.async { self.onMicLevel?(level) }
        }
        tapInstalled = true
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "silent") { engine.mainMixerNode.outputVolume = 0 }
        #endif
        engine.prepare()
        try engine.start()
        player.play()
    }

    /// Main queue. iOS stops the engine when it reconfigures audio (turning on echo cancellation, a route
    /// change, a call). Restart it, or the tutor's audio is silently dropped.
    private var recentRestarts: [Date] = []

    private func restart(_ why: String) {
        guard active else { return }
        // A restart can itself trigger a configuration change; never spin.
        recentRestarts = recentRestarts.filter { $0.timeIntervalSinceNow > -10 } + [Date()]
        guard recentRestarts.count <= 4 else { onProblem?("Audio keeps resetting (\(why)). End and resume the session."); return }
        generation += 1
        pendingBuffers = 0
        queued = []
        played = [:]
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startEngine()
        } catch {
            onProblem?("Audio stopped (\(why)). End and resume the session.")
        }
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.restart("audio change")
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.restart("interruption")
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restart("media reset")
        })
    }

    func setMuted(_ value: Bool) { lock.withLock { muted = value } }

    func stop() {
        active = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        lock.withLock { sink = nil }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        stopPlayback()
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Main queue. `item`: the conversation item this audio belongs to.
    func play(_ pcm: Data, item: String? = nil) {
        if !engine.isRunning { restart("engine stopped") }
        guard engine.isRunning, let buffer = RealtimeAudio.playbackBuffer(from: pcm) else { return }
        if !player.isPlaying { player.play() }
        pendingBuffers += 1
        let frames = Int(buffer.frameLength)
        if let item {
            if let i = queued.firstIndex(where: { $0.item == item }) { queued[i].frames += frames } else { queued.append((item, frames)) }
        }
        let generation = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == generation, self.pendingBuffers > 0 else { return }
                if let item { self.played[item, default: 0] += frames }
                self.pendingBuffers -= 1
                if self.pendingBuffers == 0 { self.onPlaybackIdle?() }
            }
        }
    }

    /// Main queue. Replies that are still playing or queued, with how much of each has been heard. Counted in
    /// whole buffers of the audio as received, so it runs slightly short and ignores the local speed-up.
    func unheard() -> [(item: String, ms: Int)] {
        queued.compactMap { entry in
            let done = played[entry.item] ?? 0
            return done < entry.frames ? (entry.item, Int(Double(done) / RealtimeAudio.sampleRate * 1000)) : nil
        }
    }

    /// Main queue. Cuts the tutor off (you started talking, or the session ended).
    func stopPlayback() {
        generation += 1
        pendingBuffers = 0
        queued = []
        played = [:]
        player.stop()
        if engine.isRunning { player.play() }
        onPlaybackIdle?()
    }
}

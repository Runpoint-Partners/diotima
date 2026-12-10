import SwiftUI

/// Diotima's voice: one of OpenAI's live voices plus a line of delivery direction.
enum TutorVoice {
    struct Option: Identifiable, Hashable {
        let id: String
        let note: String
    }

    /// Every voice the live model accepts (checked against the API).
    static let options: [Option] = [
        .init(id: "marin", note: "Clear, natural, friendly (default)"),
        .init(id: "sage", note: "Gentle and thoughtful"),
        .init(id: "ballad", note: "Warm, expressive, a little theatrical"),
        .init(id: "echo", note: "Calm, even, understated"),
        .init(id: "verse", note: "Measured and versatile"),
        .init(id: "ash", note: "Low and steady"),
        .init(id: "cedar", note: "Natural and bright (the original)"),
        .init(id: "alloy", note: "Neutral, balanced"),
        .init(id: "coral", note: "Bright and upbeat"),
        .init(id: "shimmer", note: "Light and airy"),
    ]

    static var current: String {
        get { UserDefaults.standard.string(forKey: "voice") ?? "marin" }   // a woman's voice for Diotima; "ash" was the default as Socrates
        set { UserDefaults.standard.set(newValue, forKey: "voice") }
    }

    /// Delivery direction added to every session. Realtime voices follow it.
    static let delivery = """
    Voice and delivery: sound like a seasoned, sophisticated professor: a low, resonant, unhurried register with precise \
    diction and a dry warmth. Calm authority, never sing-song, never chirpy, no upspeak. Brisk pace comes from short \
    sentences, not from rushing the words.
    """
}

/// Plays a short line in a given voice through the same audio path as a real session.
@MainActor
final class VoicePreview: ObservableObject {
    @Published private(set) var playing: String?
    private var realtime: RealtimeSession?
    private var audio: TutorAudio?

    func play(voice: String, speed: Double) async {
        stop()
        playing = voice
        do {
            let realtime: RealtimeSession
            if let key = AccountState.shared.ownKey { realtime = RealtimeSession(request: Backend.directRequest(key: key)) }
            else if let request = Backend.relayRequest() { realtime = RealtimeSession(request: request) }
            else { throw TutorError.server("Please sign in again.") }
            let audio = TutorAudio()
            self.realtime = realtime
            self.audio = audio
            realtime.events.onAudio = { [weak audio] pcm, _ in audio?.play(pcm) }
            realtime.events.onReady = { [weak realtime] in
                realtime?.sendUserText("Read this aloud exactly: Every answer you give tells me what you believe. So, tell me: why do you think that's true?")
            }
            audio.onPlaybackIdle = { [weak self] in
                guard let self, self.realtime?.isResponding == false else { return }
                self.stop()
            }
            realtime.events.onResponseFinished = { [weak self] in
                guard let self, self.audio?.isPlaying == false else { return }
                self.stop()
            }
            realtime.events.onClosed = { [weak self] _ in self?.stop() }
            PodcastPlayer.shared.stopForSession()
            try audio.start { _ in }
            audio.setMuted(true)
            let apiSpeed = min(speed, 1.5)
            audio.localRate = Float(speed / apiSpeed)
            realtime.connect(session: [
                "type": "realtime",
                "instructions": "You are a voice sample. Say only the requested line, verbatim.\n\n" + TutorVoice.delivery,
                "audio": [
                    "input": ["turn_detection": NSNull()],
                    "output": ["format": ["type": "audio/pcm", "rate": 24_000], "voice": voice, "speed": apiSpeed],
                ],
            ])
        } catch {
            stop()
        }
    }

    func stop() {
        realtime?.close()
        realtime = nil
        audio?.stop()
        audio = nil
        playing = nil
    }
}

struct VoicePickerSheet: View {
    let speed: Double
    @Environment(\.dismiss) private var dismiss
    @StateObject private var preview = VoicePreview()
    @State private var selected = TutorVoice.current
    @State private var atSessionSpeed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Preview speed", selection: $atSessionSpeed) {
                        Text("1×").tag(false)
                        Text("Session speed (\(SpeedMenu.label(speed)))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                } footer: {
                    Text("Tap a voice to hear it. Every voice is also directed to sound like a seasoned professor.")
                }
                Section {
                    ForEach(TutorVoice.options) { option in
                        HStack(spacing: 12) {
                            Button {
                                if preview.playing == option.id { preview.stop() }
                                else { Task { await preview.play(voice: option.id, speed: atSessionSpeed ? speed : 1.0) } }
                            } label: {
                                Image(systemName: preview.playing == option.id ? "stop.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 28)).foregroundStyle(Theme.gold)
                            }
                            .buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.id.capitalized).font(.body.weight(.semibold))
                                Text(option.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected == option.id { Image(systemName: "checkmark").foregroundStyle(Theme.gold) }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { selected = option.id }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.night)
            .navigationTitle("Diotima's voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { preview.stop(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use \(selected.capitalized)") { TutorVoice.current = selected; preview.stop(); dismiss() }.bold()
                }
            }
        }
        .tint(Theme.gold)
        .preferredColorScheme(.dark)
        .onDisappear { preview.stop() }
    }
}

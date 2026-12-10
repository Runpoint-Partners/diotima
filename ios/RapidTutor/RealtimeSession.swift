import Foundation

enum TutorError: LocalizedError {
    case notConfigured, noMicrophone, permissionDenied, server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: "Diotima isn't configured: the backend URL or app key is missing from config/Secrets.xcconfig."
        case .noMicrophone: "No microphone found."
        case .permissionDenied: "Diotima needs microphone access. Turn it on in Settings › Diotima."
        case .server(let message): message
        }
    }
}

/// One connection to OpenAI's Realtime API over a WebSocket.
/// Speaks the protocol only; TutorSession owns audio and app state.
final class RealtimeSession {
    struct Events {
        var onReady: () -> Void = {}
        var onUserSpeaking: () -> Void = {}
        var onThinking: () -> Void = {}
        /// PCM, and the id of the conversation item it belongs to.
        var onAudio: (Data, String?) -> Void = { _, _ in }
        var onTranscriptDelta: (String) -> Void = { _ in }
        var onTranscript: (String) -> Void = { _ in }
        /// What the learner said, and its conversation item id.
        var onUserTranscript: (String, String?) -> Void = { _, _ in }
        /// name, JSON arguments; returns the tool's output (JSON text).
        var onToolCall: (String, String) async -> String = { _, _ in "{}" }
        var onClosed: (Error?) -> Void = { _ in }
        var onResponseStarted: () -> Void = {}
        var onResponseFinished: () -> Void = {}
    }

    var events = Events()
    private(set) var isReady = false
    private(set) var isResponding = false
    private var activeResponseID: String?
    private let socket: URLSessionWebSocketTask
    private var isOpen = false
    private var outbox: [String] = []
    private let outboxLock = NSLock()
    private(set) var closed = false
    private var pingTimer: Timer?
    private var toolCalls: [Task<String, Never>] = []
    private var respondWhenIdle = false

    init(model: String, clientSecret: String) {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(model)")!)
        request.setValue("Bearer \(clientSecret)", forHTTPHeaderField: "Authorization")
        socket = URLSession.shared.webSocketTask(with: request)
    }

    /// Any prepared WebSocket request (the metered relay, or OpenAI directly with the learner's key).
    init(request: URLRequest) {
        socket = URLSession.shared.webSocketTask(with: request)
    }

    func connect(session: [String: Any]) {
        socket.resume()
        receive()
        update(session: session)
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.socket.sendPing { _ in }
        }
    }

    func update(session: [String: Any]) {
        send(["type": "session.update", "session": session])
    }

    /// Ask the model to speak now (e.g. the opening line, or after typed input).
    func createResponse(instructions: String? = nil) {
        guard activeResponseID == nil else { return }
        var response: [String: Any] = [:]
        if let instructions { response["instructions"] = instructions }
        send(["type": "response.create", "response": response])
    }

    /// A typed answer, treated like a spoken one.
    func sendUserText(_ text: String) {
        cancelResponse()
        send(["type": "conversation.item.create", "item": [
            "type": "message", "role": "user", "content": [["type": "input_text", "text": text]],
        ]])
        send(["type": "response.create"])
    }

    /// Forget a user turn that was really noise, and stop any reply it started. `thenRespond`: the noise cut
    /// the tutor off mid-sentence, so she takes the floor back once the cancelled reply has ended.
    func discard(itemID: String?, thenRespond: Bool = false) {
        cancelResponse()
        if let itemID { send(["type": "conversation.item.delete", "item_id": itemID]) }
        guard thenRespond else { return }
        if activeResponseID == nil { send(["type": "response.create"]) } else { respondWhenIdle = true }
    }

    /// Tell the model how much of a spoken reply was actually heard before it was cut off. Over a WebSocket
    /// the server can't know what was played, so without this it believes the learner heard all of it.
    func truncate(itemID: String, playedMs: Int) {
        send(["type": "conversation.item.truncate", "item_id": itemID, "content_index": 0, "audio_end_ms": max(0, playedMs)])
    }

    func cancelResponse() {
        guard isResponding, let activeResponseID else { return }
        send(["type": "response.cancel", "response_id": activeResponseID])
    }

    /// Any thread.
    func appendAudio(_ pcm: Data) {
        let chunk = 48_000
        var offset = 0
        while offset < pcm.count {
            let slice = pcm.subdata(in: offset..<min(offset + chunk, pcm.count))
            send(["type": "input_audio_buffer.append", "audio": slice.base64EncodedString()])
            offset += chunk
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        toolCalls.forEach { $0.cancel() }
        toolCalls = []
        outboxLock.withLock { outbox = [] }
        pingTimer?.invalidate()
        socket.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: Sending

    private func send(_ event: [String: Any]) {
        guard !closed, let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        let ready: Bool = outboxLock.withLock {
            if !isOpen { outbox.append(text) }
            return isOpen
        }
        if ready { transmit(text) }
    }

    private func transmit(_ text: String) {
        socket.send(.string(text)) { error in
            if let error { print("Realtime send failed: \(error.localizedDescription)") }
        }
    }

    private func markOpen() {
        let queued: [String] = outboxLock.withLock {
            guard !isOpen else { return [] }
            isOpen = true
            defer { outbox = [] }
            return outbox
        }
        queued.forEach(transmit)
    }

    // MARK: Receiving

    private func receive() {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.markOpen()
                if case .string(let text) = message,
                   let data = text.data(using: .utf8),
                   let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    DispatchQueue.main.async { self.handle(event) }
                }
                self.receive()
            case .failure(let error):
                DispatchQueue.main.async {
                    guard !self.closed else { return }
                    self.close()
                    self.events.onClosed(error)
                }
            }
        }
    }

    private func handle(_ event: [String: Any]) {
        guard !closed, let type = event["type"] as? String else { return }
        switch type {
        case "session.updated":
            if !isReady { isReady = true; events.onReady() }
        case "response.created":
            isResponding = true
            activeResponseID = (event["response"] as? [String: Any])?["id"] as? String
            events.onResponseStarted()
        case "input_audio_buffer.speech_started":
            events.onUserSpeaking()
        case "input_audio_buffer.speech_stopped":
            events.onThinking()
        case "response.output_audio.delta":
            if let b64 = event["delta"] as? String, let data = Data(base64Encoded: b64) { events.onAudio(data, event["item_id"] as? String) }
        case "response.output_audio_transcript.delta":
            if let text = event["delta"] as? String { events.onTranscriptDelta(text) }
        case "response.output_audio_transcript.done":
            if let text = event["transcript"] as? String { events.onTranscript(text) }
        case "conversation.item.input_audio_transcription.completed":
            if let text = event["transcript"] as? String { events.onUserTranscript(text, event["item_id"] as? String) }
        case "response.function_call_arguments.done":
            guard let callID = event["call_id"] as? String, let name = event["name"] as? String else { return }
            let arguments = event["arguments"] as? String ?? "{}"
            let call = Task { @MainActor in
                let output = await self.events.onToolCall(name, arguments)
                guard !self.closed, !Task.isCancelled else { return name }
                self.send(["type": "conversation.item.create",
                           "item": ["type": "function_call_output", "call_id": callID, "output": output]])
                return name
            }
            toolCalls.append(call)
        case "response.done":
            let response = event["response"] as? [String: Any]
            if let id = response?["id"] as? String, let activeResponseID, id != activeResponseID { return }
            let calls = toolCalls
            toolCalls = []
            activeResponseID = nil
            isResponding = !calls.isEmpty
            let respond = respondWhenIdle
            respondWhenIdle = false
            if calls.isEmpty {
                events.onResponseFinished()
                if respond { send(["type": "response.create"]) }
                return
            }
            // Tools ran: let the tutor carry on speaking once their results are in.
            Task { @MainActor in
                for call in calls { _ = await call.value }
                guard !self.closed else { return }
                if self.activeResponseID == nil { self.send(["type": "response.create"]) }
            }
        case "error":
            let error = event["error"] as? [String: Any]
            let message = error?["message"] as? String ?? "Unknown error"
            print("Realtime error: \(message)")
            // Most Realtime errors reject one event and leave the session usable; only end the call when the
            // session itself is gone. A dropped socket arrives separately through receive()'s failure path.
            let code = error?["code"] as? String ?? ""
            let fatal = ["session_expired", "invalid_api_key", "invalid_client_secret", "session_not_found", "insufficient_credit"]
            if fatal.contains(code) {
                close()
                events.onClosed(TutorError.server(message))
            }
        default:
            break
        }
    }
}

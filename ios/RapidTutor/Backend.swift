import Foundation

/// Calls to the Diotima Worker. Every key (OpenAI, ElevenLabs) stays on the server.
enum Backend {
    struct Flavor: Codable, Hashable, Identifiable {
        var title: String
        var pitch: String
        var focus: [String]
        var id: String { title }
        /// How the choice is stored as the course vision and shown to the tutor.
        var asVision: String { "\(title): \(pitch) Focus: \(focus.joined(separator: ", "))." }
    }

    static func flavors(topic: String) async throws -> [Flavor] {
        struct Reply: Codable { var options: [Flavor] }
        let data = try await post("flavors", ["topic": topic], timeout: 60)
        return try JSONDecoder().decode(Reply.self, from: data).options
    }

    /// Any JSON endpoint (account, usage).
    @discardableResult
    static func json(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        let data = try await post(path, body, timeout: 20)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Primer job calls (start / status / cancel / done). Returns the job's JSON.
    @discardableResult
    static func primer(_ action: String, _ body: [String: Any]) async throws -> [String: Any] {
        let data = try await post("primer/\(action)", body, timeout: 30)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// One recorded part of a finished primer: MP3 (ElevenLabs) or WAV (own-key OpenAI voices).
    static func primerChunk(job: String, index: Int) async throws -> (Data, String) {
        let (data, type) = try await postWithType("primer/chunk", ["jobId": job, "index": index], timeout: 90)
        return (data, type.contains("wav") ? "wav" : "mp3")
    }

    private static func post(_ path: String, _ body: Any, timeout: TimeInterval) async throws -> Data {
        try await postWithType(path, body, timeout: timeout).0
    }

    private static func postWithType(_ path: String, _ body: Any, timeout: TimeInterval) async throws -> (Data, String) {
        guard let backend = TutorSession.backend else { throw TutorError.notConfigured }
        var request = URLRequest(url: backend.url.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue(backend.key, forHTTPHeaderField: "X-App-Key")
        if let token = AccountState.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 401, AccountState.token != nil, path != "auth/apple" {
            await MainActor.run { AccountState.shared.signOut() }   // token expired or account deleted: sign in again
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw TutorError.server(message ?? "Something went wrong. Try again.")
        }
        return (data, (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "")
    }
}

extension Backend {
    /// Raw upload (shared primer audio).
    static func upload(_ pathAndQuery: String, _ data: Data) async throws {
        guard let backend = TutorSession.backend, let url = URL(string: backend.url.absoluteString + "/" + pathAndQuery) else { throw TutorError.notConfigured }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(backend.key, forHTTPHeaderField: "X-App-Key")
        if let token = AccountState.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.timeoutInterval = 120
        let (_, response) = try await URLSession.shared.upload(for: request, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TutorError.server("Couldn't upload a primer.") }
    }

    /// The metered relay WebSocket for sessions on Diotima's key.
    static func relayRequest() -> URLRequest? {
        guard let backend = TutorSession.backend, let token = AccountState.token,
              var parts = URLComponents(url: backend.url.appendingPathComponent("relay"), resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "wss"
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(backend.key, forHTTPHeaderField: "X-App-Key")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Straight to OpenAI with the learner's own key.
    static func directRequest(key: String, model: String = "gpt-realtime-2.1") -> URLRequest {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(model)")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
}

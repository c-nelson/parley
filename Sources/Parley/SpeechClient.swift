import Foundation

struct SpeechError: Error, CustomStringConvertible {
    let description: String
    /// HTTP status, or -1 for a transport failure (retryable).
    let code: Int
    init(_ message: String, code: Int = -1) {
        description = message
        self.code = code
    }
}

/// Transient failures worth one retry: transport errors, 429, and 5xx.
/// Permanent 4xx answers are not retried.
func isTransient(_ error: Error) -> Bool {
    guard let speech = error as? SpeechError else { return true }
    return speech.code < 0 || speech.code == 429 || speech.code >= 500
}

/// One retry after a short delay on transient errors.
func withRetry<T>(_ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch {
        guard isTransient(error) else { throw error }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return try await body()
    }
}

/// The configured OpenAI-compatible speech server, called directly: no
/// broker or tunnel sits in the audio path.
final class SpeechClient {
    let baseURL: URL

    init(baseURL: URL) { self.baseURL = baseURL }

    private func url(_ path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    /// Short timeouts for the request start: a dead server should say so in
    /// seconds, not after URLSession's 60 s default.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    func transcribe(wav: Data, model: String, language: String = "en", prompt: String = "") async throws -> String {
        let boundary = "Parley-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        if !language.isEmpty { field("language", language) }
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8
        ))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url("v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await withRetry {
            let (data, response) = try await Self.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                throw SpeechError("transcribe: HTTP \(code) \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")", code: code)
            }
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (object?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    struct VoiceOptions {
        var model: String
        var voice: String = ""
        var instructions: String = ""
        /// Fixes the server's sampling; a new seed gives a new invented voice.
        var seed: Int?
    }

    /// Requests a WAV stream and hands over 16-bit mono PCM as it arrives,
    /// after one `onFormat(sampleRate)` call parsed from the WAV header — so
    /// any server rate (Breeze 24 kHz, Ming 44.1 kHz, ...) plays at speed.
    func speak(
        text: String, options: VoiceOptions,
        onFormat: @escaping (Double) -> Void,
        onPCM: @escaping (Data) -> Void
    ) async throws {
        var request = URLRequest(url: url("v1/audio/speech"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["model": options.model, "input": text, "response_format": "wav"]
        if !options.voice.isEmpty { payload["voice"] = options.voice }
        if !options.instructions.isEmpty { payload["instructions"] = options.instructions }
        if let seed = options.seed { payload["seed"] = seed }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        // Retry once, but only before any audio has been handed over:
        // re-requesting mid-stream would repeat what was already played.
        var delivered = false
        for attempt in 0..<2 {
            do {
                let (bytes, response) = try await Self.session.bytes(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard code == 200 else {
                    throw SpeechError("tts: HTTP \(code)", code: code)
                }
                var header = WavHeaderParser()
                var pending = Data()
                pending.reserveCapacity(8192)
                for try await byte in bytes {
                    if !header.done {
                        if let rate = try header.feed(byte) { onFormat(rate) }
                        continue
                    }
                    pending.append(byte)
                    if pending.count >= 8192 {
                        delivered = true
                        onPCM(pending)
                        pending = Data()
                    }
                }
                if !pending.isEmpty {
                    delivered = true
                    onPCM(pending)
                }
                return
            } catch {
                guard attempt == 0, !delivered, isTransient(error) else { throw error }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// A saved voice: a short reference clip the server conditions on, so
    /// every sentence comes out in the same voice.
    struct Voice: Decodable, Identifiable, Hashable {
        let id: String
        let ref_text: String?
        let seconds: Double?
        /// Breeze's free-text description and custom fields. Parley reads two
        /// fields: `persona` (sent to the agent with each spoken message) and
        /// `direction` (this voice's default delivery).
        let description: String?
        let metadata: [String: String]?

        var persona: String { metadata?["persona"] ?? "" }
        var direction: String { metadata?["direction"] ?? "" }
    }

    /// One saved voice, or nil when it or the registry is unreachable. Short
    /// timeouts: this runs before a message is sent, and a dead TTS server
    /// must not hold up the agent.
    func voice(id: String, model: String) async -> Voice? {
        guard !id.isEmpty else { return nil }
        for base in [url("v1/voices"), url("upstream/\(model)/v1/voices")] {
            var request = URLRequest(url: base.appendingPathComponent(id))
            request.timeoutInterval = 2
            guard let (data, response) = try? await Self.session.data(for: request),
                (response as? HTTPURLResponse)?.statusCode == 200,
                let voice = try? JSONDecoder().decode(Voice.self, from: data)
            else { continue }
            return voice
        }
        return nil
    }

    /// Voice management lives at `/v1/voices` on the TTS server itself. A
    /// router such as llama-swap only routes model-bearing requests, so fall
    /// back to its pass-through path `/upstream/<model>/v1/voices`.
    private func voicesURL(model: String) async -> URL? {
        for candidate in [url("v1/voices"), url("upstream/\(model)/v1/voices")] {
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 10
            if let (_, response) = try? await Self.session.data(for: request),
                (response as? HTTPURLResponse)?.statusCode == 200
            {
                return candidate
            }
        }
        return nil
    }

    /// Saved voices, or [] when the server has no voice registry.
    func voices(model: String) async -> [Voice] {
        guard let endpoint = await voicesURL(model: model),
            let (data, _) = try? await Self.session.data(from: endpoint)
        else { return [] }
        return (try? JSONDecoder().decode([Voice].self, from: data)) ?? []
    }

    /// Whether this server can save voices at all.
    func supportsVoices(model: String) async -> Bool {
        await voicesURL(model: model) != nil
    }

    /// Saves `wav` (whose words are `refText`) as voice `name`.
    func saveVoice(name: String, wav: Data, refText: String, model: String) async throws -> Voice {
        guard let endpoint = await voicesURL(model: model) else {
            throw SpeechError("this server cannot save voices")
        }
        let boundary = "Parley-\(UUID().uuidString)"
        var body = Data()
        func field(_ key: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("name", name)
        field("ref_text", refText)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"ref_audio\"; filename=\"ref.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await Self.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            throw SpeechError("save voice: HTTP \(code) \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        return try JSONDecoder().decode(Voice.self, from: data)
    }

    func deleteVoice(id: String, model: String) async throws {
        guard let base = await voicesURL(model: model) else { throw SpeechError("this server cannot save voices") }
        var request = URLRequest(url: base.appendingPathComponent(id))
        request.httpMethod = "DELETE"
        let (_, response) = try await Self.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw SpeechError("delete voice: HTTP \(code)") }
    }

    /// A whole utterance as WAV bytes (for saving as a voice reference).
    func synthesizeWAV(text: String, options: VoiceOptions) async throws -> Data {
        var request = URLRequest(url: url("v1/audio/speech"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["model": options.model, "input": text, "response_format": "wav"]
        if !options.voice.isEmpty { payload["voice"] = options.voice }
        if !options.instructions.isEmpty { payload["instructions"] = options.instructions }
        if let seed = options.seed { payload["seed"] = seed }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await Self.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw SpeechError("tts: HTTP \(code)") }
        return Self.fixStreamingSizes(data)
    }

    /// Streaming WAVs carry 0xFFFFFFFF sizes; a saved clip needs real ones.
    static func fixStreamingSizes(_ wav: Data) -> Data {
        var data = wav
        guard data.count > 44, data.prefix(4) == Data("RIFF".utf8) else { return data }
        func put(_ value: UInt32, at i: Int) {
            for k in 0..<4 { data[i + k] = UInt8((value >> (8 * UInt32(k))) & 0xFF) }
        }
        put(UInt32(data.count - 8), at: 4)
        if let r = data.range(of: Data("data".utf8), in: 12..<min(data.count, 512)) {
            put(UInt32(data.count - r.upperBound - 4), at: r.upperBound)
        }
        return data
    }

    /// Model ids the server offers (`GET /v1/models`), for the settings pickers.
    func models() async throws -> [String] {
        let (data, response) = try await Self.session.data(from: url("v1/models"))
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw SpeechError("models: HTTP \(code)") }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let list = object?["data"] as? [[String: Any]] ?? []
        return list.compactMap { $0["id"] as? String }.sorted()
    }
}

/// Byte-at-a-time RIFF/WAVE header reader that stops at the `data` chunk.
/// Streaming servers write 0xFFFFFFFF sizes, so chunk sizes are only used to
/// skip non-data chunks, never to bound the audio.
struct WavHeaderParser {
    private(set) var done = false
    private var buffer = Data()
    private var sampleRate: Double = 24_000

    mutating func feed(_ byte: UInt8) throws -> Double? {
        buffer.append(byte)
        if buffer.count == 12 {
            guard buffer.prefix(4) == Data("RIFF".utf8), buffer[8..<12] == Data("WAVE".utf8) else {
                throw SpeechError("tts: response is not WAV")
            }
        }
        // After the 12-byte RIFF header: chunks of id(4) size(4) body(size).
        var offset = 12
        while buffer.count >= offset + 8 {
            let id = String(decoding: buffer[offset..<offset + 4], as: UTF8.self)
            let size = Int(buffer.u32(at: offset + 4))
            if id == "data" {
                done = true
                buffer = Data()
                return sampleRate
            }
            guard size < 1 << 20 else { throw SpeechError("tts: bad WAV chunk \(id)") }
            guard buffer.count >= offset + 8 + size else { return nil }
            if id == "fmt " {
                let channels = buffer.u16(at: offset + 10)
                let bits = buffer.u16(at: offset + 22)
                guard channels == 1, bits == 16 else {
                    throw SpeechError("tts: need 16-bit mono WAV, got \(bits)-bit \(channels)ch")
                }
                sampleRate = Double(buffer.u32(at: offset + 12))
            }
            offset += 8 + size + (size % 2)
        }
        return nil
    }
}

private extension Data {
    func u16(at i: Int) -> UInt16 {
        UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8
    }

    func u32(at i: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + i + $1]) << (8 * $1) }
    }
}

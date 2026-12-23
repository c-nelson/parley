import Combine
import Foundation

/// Which side of the pipeline a model serves. `/v1/models` rarely says (a
/// llama-swap entry for an ASR model even claims text->text), so Parley
/// guesses from the name and then trusts what has actually worked.
enum ModelRole: String {
    case speechToText, textToSpeech

    private static let sttWords = ["asr", "stt", "whisper", "transcri", "voxtral", "parakeet", "canary", "sensevoice", "moonshine", "speech-to-text"]
    private static let ttsWords = ["tts", "kokoro", "piper", "breeze", "ming", "orpheus", "sesame", "csm", "xtts", "bark", "dia", "f5", "chatterbox", "voice", "text-to-speech"]

    /// Learned from use first, then the name; nil when unknown.
    static func of(_ model: String) -> ModelRole? {
        if let learned = learned[model] { return learned }
        let name = model.lowercased()
        let stt = sttWords.contains { name.contains($0) }
        let tts = ttsWords.contains { name.contains($0) }
        if stt != tts { return stt ? .speechToText : .textToSpeech }
        return nil
    }

    private static let key = "modelRoles"

    private static var learned: [String: ModelRole] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        return raw.compactMapValues(ModelRole.init(rawValue:))
    }

    /// Called after a model succeeded in a role.
    static func record(_ model: String, _ role: ModelRole) {
        var raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        guard raw[model] != role.rawValue else { return }
        raw[model] = role.rawValue
        UserDefaults.standard.set(raw, forKey: key)
    }
}

/// The speech server's model list (`GET /v1/models`), cached per server URL so
/// the settings pickers do not re-fetch on every redraw. When the server is
/// down or lists nothing the Voice tab falls back to free-text model ids.
@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var models: [String] = []
    @Published private(set) var isLoading = false

    /// Result shown next to the Test button: "Connected — N models", or the
    /// failure the server answered with.
    @Published private(set) var testMessage: String?
    @Published private(set) var testFailed = false

    /// Saved voices on the TTS server, and whether it can save any.
    @Published private(set) var voices: [SpeechClient.Voice] = []
    @Published private(set) var supportsVoices = false

    /// Models for one picker: those of that role or of unknown role, never
    /// the one the other picker uses.
    func models(for role: ModelRole, excluding other: String) -> [String] {
        models.filter { model in
            model != other && (ModelRole.of(model).map { $0 == role } ?? true)
        }
    }

    func loadVoices(baseURL: URL, model: String) async {
        let client = SpeechClient(baseURL: baseURL)
        supportsVoices = await client.supportsVoices(model: model)
        voices = supportsVoices ? await client.voices(model: model) : []
    }

    /// Models fetched per server URL; `models` is their union, so the ASR
    /// and TTS pickers both work when the roles live on different servers.
    private var fetched: [String: [String]] = [:]

    /// Fetches the list once per server URL; `force` re-fetches on demand
    /// (Refresh button, or after the URL was edited).
    func load(baseURL: URL, force: Bool = false) async {
        let key = baseURL.absoluteString
        if !force, fetched[key] != nil { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await SpeechClient(baseURL: baseURL).models()
            fetched[key] = list
            AppLog.log("model list from \(key): \(list.count)")
        } catch {
            fetched[key] = []
            AppLog.log("model list from \(key) failed: \(error)")
        }
        models = Array(Set(fetched.values.flatMap { $0 })).sorted()
    }

    /// The Test button: says whether the server answers and how many models
    /// it offers, and handed back as the text next to the URL field.
    func test(baseURL: URL) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await SpeechClient(baseURL: baseURL).models()
            fetched[baseURL.absoluteString] = list
            models = Array(Set(fetched.values.flatMap { $0 })).sorted()
            testFailed = false
            testMessage = "Connected — \(list.count) model\(list.count == 1 ? "" : "s")"
            AppLog.log("model test from \(baseURL.absoluteString): \(list.count)")
        } catch {
            testFailed = true
            testMessage = "\(error)"
            AppLog.log("model test failed: \(error)")
        }
    }
}

/// Plays one sentence through the speech server so a voice or description
/// change can be heard from the settings window. It owns its own SpeechClient
/// and Player: the app's Player and speaking queue belong to AppState.
@MainActor
final class VoicePreview: ObservableObject {
    static let sentence = "Parley here. This is how your replies will sound."

    @Published private(set) var isPlaying = false
    @Published private(set) var message: String?

    private var player: Player?
    private var client: SpeechClient?
    private var task: Task<Void, Never>?

    func play(baseURL: URL, options: SpeechClient.VoiceOptions) {
        guard !isPlaying else { return }
        let player = Player()
        let client = SpeechClient(baseURL: baseURL)
        self.player = player
        self.client = client
        isPlaying = true
        message = nil
        player.unlock()
        task = Task { [weak self] in
            do {
                try await client.speak(
                    text: Self.sentence, options: options,
                    // Direct calls, not hopped Tasks: the rate has to be set
                    // before the first buffer, in stream order.
                    onFormat: { rate in player.setSampleRate(rate) },
                    onPCM: { pcm in player.schedule(pcm: pcm) }
                )
                // Let the already scheduled tail play out before re-enabling.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                AppLog.log("voice preview failed: \(error)")
                if !Task.isCancelled {
                    self?.message = "Preview failed: \(error)"
                }
            }
            if let player = self?.player { player.stop() }
            self?.player = nil
            self?.client = nil
            self?.isPlaying = false
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        client = nil
        isPlaying = false
    }
}

/// "Create a voice": generate a sample from a description with a random
/// seed (each try invents a different voice), listen, and save the one you
/// like as a server voice. Saving needs the server's `/v1/voices`.
@MainActor
final class VoiceDesigner: ObservableObject {
    @Published var sampleText = "Hi, I'm the voice you'll hear from your agents. Let me know what you need."
    @Published var name = ""
    @Published private(set) var draft: Data?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var failed = false

    private var player: Player?

    func generate(baseURL: URL, model: String, description: String) {
        busy = true
        message = nil
        failed = false
        let options = SpeechClient.VoiceOptions(
            model: model, instructions: description, seed: Int.random(in: 1...999_999)
        )
        let text = sampleText
        Task {
            defer { busy = false }
            do {
                let wav = try await SpeechClient(baseURL: baseURL).synthesizeWAV(text: text, options: options)
                draft = wav
                play(wav)
                message = "Like it? Name it and save. Not quite? Generate again."
            } catch {
                failed = true
                message = "\(error)"
            }
        }
    }

    /// Saves the draft and returns the new voice id.
    func save(baseURL: URL, model: String) async -> String? {
        guard let draft else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let id = trimmed.isEmpty ? "parley-\(Int(Date().timeIntervalSince1970))" : trimmed
        busy = true
        defer { busy = false }
        do {
            let voice = try await SpeechClient(baseURL: baseURL)
                .saveVoice(name: id, wav: draft, refText: sampleText, model: model)
            failed = false
            message = "Saved “\(voice.id)” and selected it."
            self.draft = nil
            name = ""
            return voice.id
        } catch {
            failed = true
            message = "\(error)"
            return nil
        }
    }

    private func play(_ wav: Data) {
        player?.stop()
        let player = Player()
        self.player = player
        player.unlock()
        var header = WavHeaderParser()
        var index = wav.startIndex
        while index < wav.endIndex, !header.done {
            if let rate = try? header.feed(wav[index]) { player.setSampleRate(rate) }
            index += 1
        }
        if index < wav.endIndex { player.schedule(pcm: wav[index...]) }
    }
}

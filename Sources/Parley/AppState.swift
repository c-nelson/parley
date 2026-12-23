import AppKit
import AVFoundation
import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {
    static var shared: AppState?

    let settings = AppSettings()
    let hotkeys = HotKeyMonitor()

    @Published private(set) var status: String = "Ready"
    @Published private(set) var targets: [TargetInfo] = []
    @Published private(set) var lastFocused: String?
    @Published private(set) var lastTranscript: String = ""
    @Published private(set) var lastReply: String = ""
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isBusy: Bool = false
    @Published private(set) var history: [HistoryEntry] = []

    /// A permission prompt the agent is blocked on, waiting for an answer
    /// (voice or the menu buttons). nil when no prompt is waiting.
    @Published private(set) var pendingAsk: PendingAsk?

    /// A question the agent is blocked on, waiting for a spoken answer.
    /// Mutually exclusive with `pendingAsk`.
    @Published private(set) var pendingQuestion: PendingQuestion?

    struct PendingQuestion: Identifiable {
        let id: String
        let address: String
        let harness: String
        let question: String
        let options: [(label: String, description: String)]
    }

    struct PendingAsk: Identifiable {
        let id: String
        let address: String
        let harness: String
        let tool: String
        let command: String
        let reason: String
        /// The hook's plain summary, for the destructive check; may be empty.
        let summary: String
    }

    private let recorder = Recorder()
    private let player = Player()
    private let hc = HcClient()
    private let historyStore = HistoryStore()
    private var currentTargetAddress: String?
    private var focusAtKeyDown: String?
    /// Terminals known to reply with <so> tags (seen doing it, or running
    /// the reply hook). Persisted so a restart does not re-send the hint.
    private var knownSpeakers = Set(UserDefaults.standard.stringArray(forKey: "knownSpeakers") ?? [])

    private func rememberSpeaker(_ address: String) {
        guard knownSpeakers.insert(address).inserted else { return }
        UserDefaults.standard.set(Array(knownSpeakers), forKey: "knownSpeakers")
    }

    /// Identity of a spoken block across sources: the screen and the hook's
    /// transcript copy differ in wrapping and markdown rendering.
    static func key(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init))
    }

    /// Records `block` as spoken and says whether it is new. The screen and the
    /// hook render the same block a little differently (wrapping, markdown,
    /// the screen losing a line that scrolled off), so an exact key match
    /// misses a block that is a fragment of, or a superset of, one already
    /// spoken. Long blocks that contain or sit inside a spoken one count as
    /// heard; short ones ("Okay.") are compared exactly so a repeat still works.
    static func claim(_ block: String, in spoken: inout Set<String>, source: String) -> Bool {
        let k = key(block)
        if spoken.contains(k) { return false }
        let minOverlap = 30
        if k.count >= minOverlap,
            let match = spoken.first(where: { $0.count >= minOverlap && ($0.contains(k) || k.contains($0)) })
        {
            AppLog.log("\(source) <so> skipped as overlap with a spoken block (\(k.count) vs \(match.count) chars): \(block.prefix(80))")
            spoken.insert(k)
            return false
        }
        spoken.insert(k)
        return true
    }

    /// Separates a block's delivery direction from its text inside one
    /// queued string: "\u{2}excited\u{2}We did it."
    static let dirMark = "\u{2}"

    static func directed(_ text: String, _ direction: String) -> String {
        let dir = normalized(direction)
        return dir.isEmpty ? text : dirMark + dir + dirMark + text
    }

    static func splitDirection(_ block: String) -> (direction: String, text: String) {
        guard block.hasPrefix(dirMark) else { return ("", block) }
        let parts = block.dropFirst().split(separator: Character(dirMark), maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return ("", block) }
        return (String(parts[0]).trimmingCharacters(in: .whitespaces), String(parts[1]).trimmingCharacters(in: .whitespaces))
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The spoken-message envelope. A persona (the selected voice's
    /// `persona` field) rides along as an attribute so the agent can give its
    /// `<so>` lines that character; nil leaves it off. An empty persona is
    /// sent as "none", which tells the agent to drop the previous one.
    static func spokenMessage(_ text: String, persona: String?) -> String {
        guard let persona else { return "<si>\(text)</si>" }
        // An attribute value: one line, no double quotes or angle brackets.
        let value = normalized(persona)
            .replacingOccurrences(of: "\"", with: "'")
            .filter { $0 != "<" && $0 != ">" }
        return "<si persona=\"\(value.isEmpty ? "none" : value)\">\(text)</si>"
    }

    /// What each terminal's agent was last told: its session stamp and the
    /// persona. The persona is sent only when one of them changes, not with
    /// every message, since the agent keeps it in context until then.
    private var personaSent: [String: (session: String?, persona: String)] = [:]

    /// The persona to attach to this message, or nil when the agent already has it.
    private func personaToSend(_ address: String, persona: String, session: String?) -> String? {
        let sent = personaSent[address]
        if persona.isEmpty {
            // Switched to a voice without one: clear it, unless this session never had one.
            guard let sent, !sent.persona.isEmpty, sent.session == session else { return nil }
            return ""
        }
        if let sent, sent.persona == persona, sent.session == session { return nil }
        return persona
    }

    /// Saved voices by id, so a turn does not wait on the TTS server for a
    /// voice it has already looked up. Refreshed in the background each turn.
    private var voiceCache: [String: SpeechClient.Voice] = [:]

    private func selectedVoice() async -> SpeechClient.Voice? {
        let id = settings.ttsVoice
        guard !id.isEmpty else { return nil }
        let client = speech
        let model = settings.ttsModel
        if let cached = voiceCache[id] {
            Task { [weak self] in
                if let fresh = await client.voice(id: id, model: model) { self?.voiceCache[id] = fresh }
            }
            return cached
        }
        let voice = await client.voice(id: id, model: model)
        if let voice { voiceCache[id] = voice }
        return voice
    }

    static let protocolHint = "(Spoken via Parley: put the part of your reply to read aloud in <so>…</so> tags, short plain sentences, no markdown; code and detail go outside the tags.)"
    private var turnGeneration = 0
    /// Ids of permission asks already presented in this run; a repeat poll
    /// seeing the same ask doc must not speak it again.
    private var handledAskIDs = Set<String>()
    private var handledQuestionIDs = Set<String>()
    private var answerInFlight = false
    /// An answer was just sent for a prompt; the agent may need a few
    /// seconds to leave `blocked`, so the poll loop waits longer before
    /// giving up on the turn.
    private var awaitingUnblock = false
    private var cancellables = Set<AnyCancellable>()
    private var speakQueue: [String] = []
    private var speaking = false
    private var refreshTimer: Timer?

    init() {
        AppState.shared = self
        history = historyStore.all
    }

    var iconName: String {
        if isRecording { return "mic.fill" }
        if isBusy { return "waveform" }
        return "mic"
    }

    var chosenTargetLabel: String {
        if settings.targetAddress.isEmpty {
            guard let lastFocused else { return "Focused pane (none found)" }
            let isAgent = targets.contains { $0.address == lastFocused }
            return isAgent ? "Focused pane → \(lastFocused)" : "Focused pane \(lastFocused) is not pi/Claude"
        }
        return settings.targetAddress
    }

    /// Synthesis (TTS) client; transcription goes through `asr`.
    private var speech: SpeechClient {
        SpeechClient(baseURL: settings.ttsBaseURL)
    }

    private var asr: SpeechClient {
        SpeechClient(baseURL: settings.asrBaseURL)
    }

    private func applyHotkeySpec() {
        hotkeys.configure(spec: settings.hotkeySpec)
    }

    func start() {
        recorder.preRollSeconds = { [weak self] in self?.settings.preRollSeconds ?? 1.5 }
        // Mid-take, endRecording re-applies the warm mic when the take ends.
        recorder.onInputChanged = { [weak self] in
            Task { @MainActor in self?.applyMicWarm() }
        }
        applyHotkeySpec()
        hotkeys.onDown = { [weak self] in self?.hotkeyDown() }
        hotkeys.onUp = { [weak self] in self?.hotkeyUp() }
        hotkeys.onEscape = { [weak self] in self?.cancelTake() }
        hotkeys.start()
        AppLog.log("hotkey trusted: \(hotkeys.isTrusted) spec: \(settings.hotkeyDisplay) hold: \(settings.holdToTalk)")

        settings.$hotkeyKeyCode
            .dropFirst() // the initial value is already applied by start()
            .sink { [weak self] _ in self?.applyHotkeySpec() }
            .store(in: &cancellables)
        settings.$hotkeyModifiers
            .dropFirst() // the initial value is already applied by start()
            .sink { [weak self] _ in self?.applyHotkeySpec() }
            .store(in: &cancellables)
        settings.$hotkeyIsModifierKey
            .dropFirst() // the initial value is already applied by start()
            .sink { [weak self] _ in self?.applyHotkeySpec() }
            .store(in: &cancellables)
        settings.$hotkeyModifierFlagRaw
            .dropFirst() // the initial value is already applied by start()
            .sink { [weak self] _ in self?.applyHotkeySpec() }
            .store(in: &cancellables)

        settings.$micWarmMode
            .dropFirst()
            .sink { [weak self] mode in self?.applyMicWarm(mode: mode) }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in self?.applyMicWarm() }
            .store(in: &cancellables)

        requestMicrophone()
        Task { await refreshTargets() }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshTargets() }
        }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            AppLog.log("microphone access: \(granted)")
            guard granted else { return }
            Task { @MainActor in self?.applyMicWarm() }
        }
    }

    static let herdrBundleID = "dev.herdr.app"

    /// Whether the mic engine should be running ahead of a key press now.
    private func wantsWarmMic(mode: MicWarmMode) -> Bool {
        switch mode {
        case .always: return true
        case .never: return false
        case .whileHerdrFront:
            return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.herdrBundleID
        }
    }

    /// Starts or stops the warm mic to match the mode and the frontmost app.
    /// Never stops it mid-take: `endRecording` re-applies when the take ends.
    func applyMicWarm(mode: MicWarmMode? = nil) {
        guard !isRecording else { return }
        if wantsWarmMic(mode: mode ?? settings.micWarmMode) {
            startWarmMic()
        } else if recorder.isWarm {
            recorder.stop()
        }
    }

    private func startWarmMic() {
        do {
            if !recorder.isWarm { try recorder.startWarm() }
        } catch {
            AppLog.log("recorder start failed: \(error)")
            status = "Mic error: \(error.localizedDescription)"
        }
    }

    func refreshTargets() async {
        do {
            let found = try await hc.listTargets()
            if found.map(\.address) != targets.map(\.address) {
                AppLog.log("targets (\(found.count)): \(found.map(\.address).joined(separator: " "))")
            }
            targets = found
        } catch {
            AppLog.log("targets refresh failed: \(error)")
        }
        await refreshFocus()
    }

    /// Re-reads which terminal Herdr has focused (see HcClient.focusedTerminal).
    func refreshFocus() async {
        let focused = await hc.focusedTerminal()
        if focused != lastFocused {
            AppLog.log("focused terminal: \(focused ?? "none")")
            lastFocused = focused
        }
    }

    private func resolveLocalTarget() -> TargetInfo? {
        if !settings.targetAddress.isEmpty,
            let chosen = targets.first(where: { $0.address == settings.targetAddress })
        {
            return chosen
        }
        // Auto mode only ever sends to the focused pane, and only when it runs
        // pi or Claude Code. No "first target" fallback: guessing sent turns to
        // the wrong agent, and a dictated sentence typed into a shell would run.
        guard settings.targetAddress.isEmpty, let lastFocused else { return nil }
        return targets.first { $0.address == lastFocused }
    }

    // MARK: - Push to talk

    func hotkeyDown() {
        if settings.holdToTalk {
            beginRecording()
        } else {
            if isRecording { endRecording() } else { beginRecording() }
        }
    }

    func hotkeyUp() {
        guard settings.holdToTalk, isRecording else { return }
        endRecording()
    }

    /// Escape mid-take: discard the samples without transcribing, in both
    /// hotkey modes. The next press starts a fresh take.
    func cancelTake() {
        guard isRecording else { return }
        isRecording = false
        _ = recorder.endTake()
        applyMicWarm()
        status = "Ready"
        AppLog.log("take cancelled with Escape; not transcribed")
    }

    func beginRecording() {
        // Talking over a running turn must not stop the agent: silence any
        // speech and stop following that turn, then record. The new message
        // reaches the agent as a normal queued prompt.
        if pendingAsk != nil || pendingQuestion != nil {
            // The next recording answers the pending prompt; it is not a
            // message to talk over the turn with. Quiet the prompt speech
            // but keep following the turn, so the reply still arrives
            // after the answer is sent.
            player.stop()
            speakQueue = []
            speaking = false
        } else if isBusy || speaking { silence() }
        player.unlock()
        if !recorder.isWarm {
            startWarmMic()
        }
        // While a permission prompt waits, skip the pre-roll: it holds the
        // tail of Parley's own "Approve or deny?" from the speakers.
        recorder.beginTake(preRoll: pendingAsk == nil)
        isRecording = true
        // Pin the target to the pane focused when you started talking, not
        // wherever focus has moved by the time transcription returns.
        focusAtKeyDown = nil
        if settings.targetAddress.isEmpty {
            Task { [weak self] in
                guard let self else { return }
                await self.refreshTargets()
                self.focusAtKeyDown = self.lastFocused
            }
        }
        status = "Listening…"
        AppLog.log("recording started (pre-roll \(settings.preRollSeconds)s)")
    }

    func endRecording() {
        guard isRecording else { return }
        isRecording = false
        let samples = recorder.endTake()
        applyMicWarm()
        // A tap on a cold mic captures nothing; the server answers an empty
        // file with HTTP 400, so say so here instead.
        guard Double(samples.count) >= recorder.inputRate * 0.25 else {
            AppLog.log("take too short (\(samples.count) samples); not sent")
            status = "Too short. Hold the key while you talk"
            return
        }
        status = "Transcribing…"
        let rate = recorder.inputRate
        let model = settings.asrModel
        Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await self.transcribeTake(samples: samples, rate: rate, model: model)
                AppLog.log("transcript: \(text)")
                ModelRole.record(model, .speechToText)
                self.lastTranscript = text
                if self.pendingAsk != nil {
                    // While a permission prompt waits, a recording is an
                    // answer to it — it must never reach the agent as text.
                    await self.handleSpokenAnswer(text)
                    return
                }
                if self.pendingQuestion != nil {
                    // While a question waits, a recording is the answer.
                    await self.handleSpokenQuestionAnswer(text)
                    return
                }
                if CancelPhrase.isCancel(text) {
                    AppLog.log("cancel phrase discarded: \(text)")
                    self.status = "Discarded"
                    return
                }
                if text.isEmpty {
                    self.status = "Didn't catch that"
                    return
                }
                await self.runTurn(text)
            } catch {
                AppLog.log("transcribe failed: \(error)")
                self.status = "STT error: \(error)"
            }
        }
    }

    /// Transcribes a take in ≤30 s chunks, in order. Each chunk is
    /// retried once on a transient failure; a chunk that fails twice
    /// aborts the take (naming the chunk) and sends no partial transcript.
    private func transcribeTake(samples: [Float], rate: Double, model: String) async throws -> String {
        let chunks = TakeChunker.split(samples, rate: rate)
        guard !chunks.isEmpty else { throw SpeechError("empty take") }
        var parts: [String] = []
        for (index, chunk) in chunks.enumerated() {
            let wav = WavWriter.wav16k(samples: chunk, rate: rate)
            var attempt = 0
            while true {
                attempt += 1
                do {
                    let text = try await asr.transcribe(
                        wav: wav, model: model,
                        language: settings.asrLanguage, prompt: settings.asrPrompt)
                    if !text.isEmpty { parts.append(text) }
                    break
                } catch {
                    if attempt == 1, isTransient(error) {
                        AppLog.log("transcribe chunk \(index + 1)/\(chunks.count) transient failure, retrying: \(error)")
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        continue
                    }
                    if chunks.count == 1 { throw error }
                    throw SpeechError("chunk \(index + 1) of \(chunks.count) failed: \(error)")
                }
            }
        }
        return parts.joined(separator: " ")
    }

    /// Stops playback and stops following the current turn; the agent runs on.
    func silence() {
        turnGeneration += 1
        player.stop()
        speakQueue = []
        speaking = false
        isBusy = false
        currentTargetAddress = nil
        if let ask = pendingAsk {
            // Talking over abandons this prompt; a later turn may ask again
            // if it is still live.
            handledAskIDs.remove(ask.id)
            pendingAsk = nil
        }
        if let question = pendingQuestion {
            handledQuestionIDs.remove(question.id)
            pendingQuestion = nil
        }
        answerInFlight = false
        awaitingUnblock = false
        AppLog.log("silenced (agent keeps working)")
    }

    /// Stops playback and the agent's turn (hc interrupt).
    func interrupt() {
        turnGeneration += 1
        player.stop()
        speakQueue = []
        speaking = false
        isBusy = false
        status = "Interrupted"
        pendingAsk = nil
        pendingQuestion = nil
        answerInFlight = false
        awaitingUnblock = false
        AppLog.log("interrupted by hotkey")
        if let address = currentTargetAddress {
            Task { await hc.interrupt(address) }
        }
    }

    /// Deliver via the Mac's own hc (all machines), then poll the pane
    /// screen for <so>…</so> blocks as they appear and speak each once.
    private func runTurn(_ text: String) async {
        isBusy = true
        status = "Thinking…"
        lastReply = ""
        turnGeneration += 1
        let generation = turnGeneration
        awaitingUnblock = false
        if settings.targetAddress.isEmpty, focusAtKeyDown == nil {
            await refreshTargets()
        }
        if let focusAtKeyDown { lastFocused = focusAtKeyDown }
        focusAtKeyDown = nil
        guard let target = resolveLocalTarget() else {
            status = settings.targetAddress.isEmpty
                ? (lastFocused.map { "\($0) is not a pi or Claude session" } ?? "No focused Herdr pane found")
                : "\(settings.targetAddress) is not running"
            AppLog.log("runTurn: no target")
            isBusy = false
            return
        }
        currentTargetAddress = target.address
        status = "→ \(target.address) thinking…"
        AppLog.log("turn -> \(target.address) (\(target.agent))")
        // <so> blocks already on screen belong to earlier turns; without this
        // seed they are spoken again at the start of every turn.
        var spokenBlocks = Set<String>()
        if let screen = try? await hc.read(target.address) {
            spokenBlocks.formUnion(Self.extractSpeechOut(screen).map(Self.key))
        }
        // The seed only covers the wait for this turn's prompt to reach the
        // screen. Once it is there, the screen holds none of those blocks and
        // everything read is new, even a line identical to the last reply
        // ("say that again"), which the seed would otherwise swallow.
        var previousTurnBlocks = spokenBlocks
        let startTurn = await hc.info(target.address)?.turn
        // A terminal whose agent runs the Parley end-of-turn hook publishes
        // its replies; that is also proof it knows the <so> protocol.
        let startReply = await hc.publishedReply(target.address)
        // An ask counts only if published during this turn: the doc outlives its prompt, and a
        // stale one read while the pane is blocked on something else (a question, say) would put
        // an old command in front of the user and send "approve" keys to the wrong dialog.
        let startAskVersion = await hc.publishedAsk(target.address)?.version ?? 0
        let startQuestionVersion = await hc.publishedQuestion(target.address)?.version ?? 0
        if (startReply?.version ?? 0) > 0 { rememberSpeaker(target.address) }
        // The pane is already stopped on a permission prompt (Parley was not
        // following that turn, or stopped following it): what was said is the
        // answer. Typing it would land in the dialog, and herdr refuses that.
        var turnPrompt = text
        var adopted = false
        if pendingAsk == nil, let now = await hc.info(target.address),
            now.state == "blocked", now.kind == "permission"
        {
            adoptAsk(await hc.publishedAsk(target.address), target: target)
            await handleSpokenAnswer(text)
            if pendingAsk != nil {
                // Not a clear answer: stay waiting; the next recording answers.
                isBusy = false
                currentTargetAddress = nil
                return
            }
            // Answered: follow the rest of the original voice turn.
            adopted = true
            turnPrompt = startReply?.prompt ?? text
        } else if pendingQuestion == nil, let now = await hc.info(target.address),
            now.state == "blocked", now.kind == "question"
        {
            adoptQuestion(await hc.publishedQuestion(target.address), target: target)
            await handleSpokenQuestionAnswer(text)
            if pendingQuestion != nil {
                // Not answered (empty take): stay waiting; next recording answers.
                isBusy = false
                currentTargetAddress = nil
                return
            }
            adopted = true
            turnPrompt = startReply?.prompt ?? text
        }
        if !adopted { do {
            // A session that has never answered in <so> tags (on screen now or
            // earlier in this run) gets a one-line reminder. Sessions with the
            // voice-replies skill or system append don't pay for it, and
            // agents started before that setup still learn it.
            let knows = knownSpeakers.contains(target.address)
            let persona = await selectedVoice()?.persona ?? ""
            let session = await hc.info(target.address)?.session
            let attached = personaToSend(target.address, persona: persona, session: session)
            let envelope = Self.spokenMessage(text, persona: attached)
            let message = knows ? envelope : "\(envelope) \(Self.protocolHint)"
            if !knows { AppLog.log("adding protocol hint for \(target.address)") }
            if attached != nil { AppLog.log("sending persona to \(target.address)") }
            try await hc.send(target.address, message)
            personaSent[target.address] = (session, persona)
        } catch {
            AppLog.log("hc send failed: \(error)")
            status = "Error: \(error)"
            isBusy = false
            currentTargetAddress = nil
            return
        } }

        var heardAny = false
        var spokenTexts: [String] = []
        var started = false
        var pendingFinish = false
        var blockedPolls = 0
        // Screen reads are throttled: a terminal with a hook publishes
        // replies itself, so its screen only needs the seed and the final
        // drain; others are re-read on state/turn changes or every 2 s.
        let hookOnly = (startReply?.version ?? 0) > 0
        var lastInfoState: String?
        var lastInfoTurn: Int?
        var lastScreenState: String?
        var lastScreenTurn: Int?
        var lastScreenReadAt: Date?
        let sentAt = Date()
        // Agent turns run long (a 20-minute turn is ordinary); the cap only stops a
        // forgotten follow. Talking over the turn or a new turn ends it sooner.
        let deadline = sentAt.addingTimeInterval(4 * 60 * 60)
        while Date() < deadline, generation == turnGeneration {
            let wantScreen = pendingFinish
                || (!hookOnly && (lastScreenReadAt == nil
                    || lastScreenState != lastInfoState || lastScreenTurn != lastInfoTurn
                    || Date().timeIntervalSince(lastScreenReadAt!) >= 2))
            if wantScreen, let screen = try? await hc.read(target.address) {
                lastScreenState = lastInfoState
                lastScreenTurn = lastInfoTurn
                lastScreenReadAt = Date()
                let onScreen = Self.extractSpeechOut(screen)
                if !previousTurnBlocks.isEmpty, previousTurnBlocks.isDisjoint(with: onScreen.map(Self.key)) {
                    spokenBlocks.subtract(previousTurnBlocks)
                    previousTurnBlocks = []
                }
                for block in onScreen where Self.claim(block, in: &spokenBlocks, source: "screen") {
                    AppLog.log("screen <so>: \(block.prefix(80))")
                    heardAny = true
                    rememberSpeaker(target.address)
                    lastReply += (lastReply.isEmpty ? "" : " ") + Self.splitDirection(block).text
                    spokenTexts.append(block)
                    enqueueSpeak(block)
                }
            }
            // The hook's copy is exact; speak what the screen read missed.
            if let reply = await hc.publishedReply(target.address),
                reply.version > (startReply?.version ?? 0),
                Self.normalized(reply.prompt) == Self.normalized(turnPrompt)
            {
                let blocks = reply.blocks.enumerated().map { i, text in
                    Self.directed(Self.normalized(text), i < reply.directions.count ? reply.directions[i] : "")
                }
                for block in blocks where Self.claim(block, in: &spokenBlocks, source: "hook") {
                    AppLog.log("hook <so>: \(block.prefix(80))")
                    heardAny = true
                    lastReply += (lastReply.isEmpty ? "" : " ") + Self.splitDirection(block).text
                    spokenTexts.append(block)
                    enqueueSpeak(block)
                }
                if reply.done {
                    // pi can report the end of a run that its own retry (a
                    // rate-limited model, say) then continues; trust it only
                    // once the pane has actually stopped.
                    let now = await hc.info(target.address)?.state ?? ""
                    if now != "working", now != "blocked" {
                        if pendingFinish {
                            AppLog.log("turn done (hook) on \(target.address)")
                            break
                        }
                        // One more pass first: the hook can run before the agent's last
                        // message is on screen or in its own copy, and that last message is
                        // the closing summary.
                        pendingFinish = true
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        continue
                    }
                }
            }
            if pendingFinish { break }
            // A fixed short poll: speech should start within ~0.5 s of a
            // <so> block appearing. (`hc wait` blocks until a status change,
            // which held new blocks back for up to 4 s.)
            try? await Task.sleep(nanoseconds: 500_000_000)
            let info = await hc.info(target.address)
            let state = info?.state ?? ""
            lastInfoState = state
            lastInfoTurn = info?.turn
            if state == "blocked" {
                started = true
                if pendingAsk != nil || pendingQuestion != nil {
                    // Waiting for an answer (by voice or the menu buttons);
                    // the loop keeps polling so the turn resumes afterwards.
                } else if info?.kind == "question",
                    let question = await hc.publishedQuestion(target.address),
                    question.version > startQuestionVersion, !question.id.isEmpty,
                    !handledQuestionIDs.contains(question.id)
                {
                    presentQuestion(question, address: target.address)
                    blockedPolls = 0
                } else if let ask = await hc.publishedAsk(target.address),
                    ask.version > startAskVersion, !ask.id.isEmpty, !handledAskIDs.contains(ask.id)
                {
                    presentAsk(ask, address: target.address)
                    blockedPolls = 0
                } else {
                    // No (new) ask yet: the hook may lag the prompt by a
                    // poll or two, and an answer just sent may take a
                    // while to clear the prompt. Give up only after a few
                    // blocked polls (more right after answering), as before.
                    blockedPolls += 1
                    status = "\(target.address) is waiting for input in its pane"
                    if blockedPolls >= (awaitingUnblock ? 12 : 4) {
                        AppLog.log("agent blocked: \(target.address)")
                        break
                    }
                }
            } else {
                blockedPolls = 0
                awaitingUnblock = false
                if !state.isEmpty, pendingAsk != nil {
                    // Answered at the terminal while we waited: drop the
                    // ask silently and follow the turn as normal.
                    AppLog.log("approval on \(target.address) resolved at the terminal (state \(state))")
                    pendingAsk = nil
                }
                if !state.isEmpty, pendingQuestion != nil {
                    AppLog.log("question on \(target.address) resolved at the terminal (state \(state))")
                    pendingQuestion = nil
                }
            }
            if state == "working" { started = true }
            if let now = info?.turn, let startTurn, now > startTurn { started = true }
            if state == "idle" || state == "done" {
                if started {
                    pendingFinish = true // one final drain at the top of the loop
                } else if Date().timeIntervalSince(sentAt) > 20 {
                    AppLog.log("turn never started on \(target.address) (state \(state))")
                    break
                }
            }
        }
        if Date() >= deadline { AppLog.log("stopped following \(target.address): turn ran past 4 hours") }
        currentTargetAddress = nil
        isBusy = false
        if generation == turnGeneration {
            if pendingAsk?.address == target.address { pendingAsk = nil }
            if pendingQuestion?.address == target.address { pendingQuestion = nil }
            historyStore.record(target: target.address, prompt: turnPrompt, reply: lastReply, spokenBlocks: spokenTexts)
            history = historyStore.all
            status = !heardAny
                ? "No <so> reply heard — that session may need a restart to load the voice skill"
                : "Ready"
        }
    }

    // MARK: - Permission prompts

    /// A permission prompt Parley did not see appear: take it over without
    /// speaking it, so a recording can answer it. The doc may be from an
    /// earlier prompt if this one's hook failed, so only a recent one names
    /// the command; the harness comes from the terminal either way.
    private func adoptAsk(_ ask: HcClient.PublishedAsk?, target: TargetInfo) {
        let harness = target.agent.hasPrefix("claude") ? "claude" : "pi"
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let fresh = ask.map { !$0.id.isEmpty && nowMs - $0.updatedMs < 10 * 60 * 1000 } ?? false
        let id = fresh ? ask!.id : "adopted-\(nowMs)"
        handledAskIDs.insert(id)
        pendingAsk = PendingAsk(
            id: id, address: target.address, harness: harness, tool: "bash",
            command: fresh ? ask!.command : "", reason: fresh ? ask!.reason : "",
            summary: fresh ? ask!.summary : ""
        )
        AppLog.log("adopted permission prompt on \(target.address) (\(harness))")
    }

    /// A question Parley did not see appear: take it over without speaking
    /// it, so a recording can answer it. A stale doc is not trusted for
    /// the question text, mirroring adoptAsk.
    private func adoptQuestion(_ question: HcClient.PublishedQuestion?, target: TargetInfo) {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let fresh = question.map { !$0.id.isEmpty && nowMs - $0.updatedMs < 10 * 60 * 1000 } ?? false
        let id = fresh ? question!.id : "adopted-\(nowMs)"
        handledQuestionIDs.insert(id)
        pendingQuestion = PendingQuestion(
            id: id, address: target.address,
            harness: fresh ? question!.harness : (target.agent.hasPrefix("claude") ? "claude" : "pi"),
            question: fresh ? question!.question : "", options: fresh ? question!.options : []
        )
        AppLog.log("adopted question on \(target.address)")
    }

    /// A question appeared: remember it and speak it, options included.
    private func presentQuestion(_ question: HcClient.PublishedQuestion, address: String) {
        handledQuestionIDs.insert(question.id)
        pendingQuestion = PendingQuestion(
            id: question.id, address: address, harness: question.harness,
            question: question.question, options: question.options
        )
        AppLog.log("question \(question.id) on \(address): \(question.question.prefix(80))")
        var spoken = question.question
        if !question.options.isEmpty {
            spoken += ". Options: " + question.options.map { $0.label }.joined(separator: ", ")
        }
        enqueueSpeak(spoken)
    }

    /// A recording made while a question waits: the answer, sent as text
    /// plus Enter to the dialog. An empty take keeps waiting.
    private func handleSpokenQuestionAnswer(_ text: String) async {
        guard let question = pendingQuestion else {
            // Resolved at the terminal while this was transcribed.
            if !text.isEmpty { await runTurn(text) }
            return
        }
        guard !text.isEmpty else {
            status = "Didn't catch that"
            return
        }
        do {
            try await hc.send(question.address, text)
            try await hc.keys(question.address, ["enter"])
            AppLog.log("question answered on \(question.address)")
            if pendingQuestion?.id == question.id { pendingQuestion = nil }
            awaitingUnblock = true
            status = "Answered"
        } catch {
            AppLog.log("question answer failed: \(error)")
            status = "Couldn't send that answer — try again"
        }
    }

    /// A permission prompt appeared: remember it, show it in the menu and
    /// speak it. The reason stays on screen only — too much to read aloud.
    private func presentAsk(_ ask: HcClient.PublishedAsk, address: String) {
        handledAskIDs.insert(ask.id)
        pendingAsk = PendingAsk(
            id: ask.id, address: address, harness: ask.harness,
            tool: ask.tool, command: ask.command, reason: ask.reason, summary: ask.summary
        )
        let agent: String
        switch ask.harness {
        case "claude": agent = "Claude"
        case "pi": agent = "Pi"
        case "": agent = "The agent"
        default: agent = ask.harness
        }
        AppLog.log("permission ask \(ask.id) on \(address) (\(ask.harness)): \(ask.command.prefix(80))")
        let what = Self.spokenSummary(ask.summary)
        enqueueSpeak(what.isEmpty
            ? "\(agent) wants to run: \(Self.spokenCommand(ask.command)). Approve or deny?"
            : "\(agent) wants to \(what). Approve or deny?")
    }

    /// The hook's plain summary, shaped to follow "wants to": one line, no
    /// trailing period, and a leading capital lowered ("Remove the build
    /// folder" -> "remove the build folder") unless it starts an acronym.
    static func spokenSummary(_ summary: String) -> String {
        var text = summary.components(separatedBy: .newlines).first ?? ""
        text = text.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix(".") { text.removeLast() }
        guard let first = text.first, first.isUppercase else { return text }
        let second = text.dropFirst().first
        if let second, second.isUppercase { return text }
        return first.lowercased() + text.dropFirst()
    }

    /// How much of a command to say aloud: all of it up to ~120 characters
    /// (flattened to one line), else just that it is a long command plus
    /// its first few words.
    static func spokenCommand(_ command: String) -> String {
        let flat = command.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        if flat.isEmpty { return "a command" }
        if flat.count <= 120 { return flat }
        let firstWords = flat.split(separator: " ").prefix(4).joined(separator: " ")
        return "a long command starting with \(firstWords)"
    }

    /// A recording made while a permission prompt waits. Only a bare
    /// approve/deny counts; anything else is asked for again, and nothing
    /// is sent to the agent either way until an answer lands.
    private func handleSpokenAnswer(_ text: String) async {
        guard pendingAsk != nil else {
            // Resolved at the terminal while this was transcribed; what was
            // said is a normal message again.
            if !text.isEmpty { await runTurn(text) }
            return
        }
        switch SpokenAnswer.classify(text) {
        case .some(.approve):
            // Destructive asks always need the button, even when spoken
            // approval is on; a misheard "approve" must not destroy anything.
            if settings.allowSpokenApproval,
                let ask = pendingAsk,
                !Destructive.isDestructive(summary: ask.summary, command: ask.command)
            {
                await answerPending(approved: true)
            } else {
                AppLog.log("spoken approval refused (setting off or destructive ask)")
                enqueueSpeak("Approve with the button in the menu")
            }
        case .some(.deny):
            await answerPending(approved: false)
        case nil:
            enqueueSpeak("Say approve or deny")
        }
    }

    /// Re-speaks a history entry's stored spoken blocks as they were heard.
    func rehear(_ entry: HistoryEntry) {
        let blocks = entry.spokenBlocks.isEmpty && !entry.reply.isEmpty ? [entry.reply] : entry.spokenBlocks
        guard !blocks.isEmpty else { return }
        for block in blocks { enqueueSpeak(block) }
        AppLog.log("re-hearing history entry for \(entry.target)")
    }

    /// Re-runs a history entry's prompt as a new turn against its target.
    func resend(_ entry: HistoryEntry) {
        guard !isRecording else { return }
        settings.targetAddress = entry.target
        AppLog.log("re-sending history prompt to \(entry.target)")
        Task { await runTurn(entry.prompt) }
    }

    func approvePending() { Task { await answerPending(approved: true) } }

    func denyPending() { Task { await answerPending(approved: false) } }

    /// Answer the pending prompt with herdr-core keys: pi's dialog defaults
    /// to Yes on Enter, Claude's takes "1"; Escape denies in both. On
    /// success the ask is dropped and the turn's poll loop carries on (the
    /// reply follows the answer). On failure the ask stays pending so the
    /// buttons — or another spoken answer — can retry.
    private func answerPending(approved: Bool) async {
        guard let ask = pendingAsk, !answerInFlight else { return }
        answerInFlight = true
        defer { answerInFlight = false }
        // Re-verify before sending keys: if the user answered at the
        // terminal meanwhile, these keys would land in the agent's prompt.
        // An adopted ask has a synthetic id and no doc, so a missing doc
        // falls back to the blocked check alone.
        guard let info = await hc.info(ask.address), info.state == "blocked" else {
            AppLog.log("answer dropped: \(ask.address) no longer blocked")
            if pendingAsk?.id == ask.id { status = "That prompt has changed — answer it again" }
            return
        }
        if let current = await hc.publishedAsk(ask.address), !current.id.isEmpty, current.id != ask.id {
            AppLog.log("answer dropped: ask changed on \(ask.address)")
            if pendingAsk?.id == ask.id { status = "That prompt has changed — answer it again" }
            return
        }
        let generation = turnGeneration
        let keys = approved ? (ask.harness == "claude" ? ["1"] : ["enter"]) : ["escape"]
        do {
            try await hc.keys(ask.address, keys)
            AppLog.log("permission \(approved ? "approved" : "denied") on \(ask.address) (keys \(keys.joined(separator: " ")))")
            if pendingAsk?.id == ask.id { pendingAsk = nil }
            awaitingUnblock = true
            status = approved ? "Approved" : "Denied"
        } catch {
            AppLog.log("hc keys failed: \(error)")
            if generation == turnGeneration, pendingAsk?.id == ask.id {
                status = "Couldn't send that answer — try again"
            }
        }
    }

    /// Spoken blocks in the reply to the newest message on a pane's screen.
    ///
    /// A real block opens at the start of a line (after the TUI's bullet or
    /// indent); a tag *mentioned* mid-sentence does not. That distinction is
    /// needed because TUIs render inline code without its backticks, so a
    /// mention looks exactly like a tag. Only lines after the last line that
    /// opens with `<si>` (the newest spoken message) are read.
    static func extractSpeechOut(_ screen: String) -> [String] {
        let lines = screen.components(separatedBy: "\n")
        let lastInput = lines.lastIndex { line in
            // `<si>` or `<si persona="…">`.
            guard let r = line.range(of: #"<si[\s>]"#, options: .regularExpression) else { return false }
            return isLeadIn(line[..<r.lowerBound])
        }
        let opener = "\u{1}"
        // `<so>` or `<so dir="…">`; a direction rides along as a prefix
        // (see `directed`) so screen and hook copies of a block match.
        let tag = try? NSRegularExpression(pattern: #"<so(?:\s+dir="([^"<>]*)")?>"#)
        var marked: [String] = []
        for line in lines[(lastInput.map { $0 + 1 } ?? 0)...] {
            var out = ""
            var rest = line
            while let tag,
                let m = tag.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
                let whole = Range(m.range, in: rest)
            {
                out += rest[..<whole.lowerBound]
                if isLeadIn(Substring(out)) {
                    let dir = Range(m.range(at: 1), in: rest).map { String(rest[$0]) } ?? ""
                    out += opener + (dir.isEmpty ? "" : Self.dirMark + dir + Self.dirMark)
                } else {
                    out += "<s o>"
                }
                rest = String(rest[whole.upperBound...])
            }
            marked.append(out + rest)
        }
        let joined = marked.joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard let regex = try? NSRegularExpression(pattern: "\u{1}(.*?)</so>") else { return [] }
        let range = NSRange(joined.startIndex..., in: joined)
        return regex.matches(in: joined, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: joined) else { return nil }
            let text = joined[r].trimmingCharacters(in: .whitespaces)
            return text.count >= 2 && !text.contains(opener) ? text : nil
        }
    }

    /// True when only whitespace and TUI decoration precede a tag on its line.
    private static func isLeadIn(_ prefix: Substring) -> Bool {
        prefix.allSatisfy { $0.isWhitespace || "●⏺•>❯›│-*".contains($0) }
    }

    private func enqueueSpeak(_ sentence: String) {
        speakQueue.append(sentence)
        guard !speaking else { return }
        speaking = true
        status = "Speaking…"
        Task { [weak self] in
            guard let self else { return }
            while !self.speakQueue.isEmpty {
                let (direction, sentence) = Self.splitDirection(self.speakQueue.removeFirst())
                // With a saved voice, instructions are Breeze's voice direction: the line's
                // own, else the default. Without one they describe the voice itself (which
                // then varies sentence to sentence).
                // A saved voice's own `direction` field beats the global default,
                // so switching voices switches delivery too.
                let voiceDirection = self.voiceCache[self.settings.ttsVoice]?.direction ?? ""
                let voice = SpeechClient.VoiceOptions(
                    model: self.settings.ttsModel, voice: self.settings.ttsVoice,
                    instructions: self.settings.ttsVoice.isEmpty
                        ? self.settings.ttsInstructions
                        : [direction, voiceDirection, self.settings.ttsDirection].first { !$0.isEmpty } ?? ""
                )
                if !direction.isEmpty { AppLog.log("direction: \(direction)") }
                do {
                    try await self.speech.speak(
                        text: sentence, options: voice,
                        // Direct calls, not hopped Tasks: the rate change must
                        // land before the first buffer, in stream order.
                        onFormat: { [player = self.player] rate in player.setSampleRate(rate) },
                        onPCM: { [player = self.player] pcm in player.schedule(pcm: pcm) }
                    )
                    ModelRole.record(voice.model, .textToSpeech)
                    AppLog.log("spoke: \(sentence.prefix(60))")
                } catch {
                    AppLog.log("tts failed: \(error)")
                    self.status = "TTS error: \(error)"
                }
            }
            self.speaking = false
            if self.pendingAsk != nil {
                self.status = "Waiting for your approval…"
            } else if !self.isBusy { self.status = "Ready" }
        }
    }
}

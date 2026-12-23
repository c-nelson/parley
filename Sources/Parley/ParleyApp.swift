import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainWatchdog.shared.start()
        AppState.shared?.start()
    }
}

@main
struct ParleyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state)
        } label: {
            Image(nsImage: BrandIcon.menuBar(recording: state.isRecording, busy: state.isBusy))
                .accessibilityLabel("Parley")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(state: state)
        }
    }
}

// MARK: - Shared pieces

/// Where AppLog writes (see Settings.swift); Settings → General shows it and
/// can reveal it in the Finder. Keep in step with the log name there.
private enum LogPaths {
    static let fileName = "parley.log"

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Parley", isDirectory: true)
    }

    static var fileURL: URL { directory.appendingPathComponent(fileName) }

    static let displayPath = "~/Library/Logs/Parley/\(fileName)"

    static func reveal() {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            // Nothing logged yet: the folder is the closest useful place.
            NSWorkspace.shared.open(directory)
        }
    }
}

/// One key drawn as a keycap, e.g. ⌥ or Space.
private struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.13), lineWidth: 1)
            )
    }
}

private struct Keycaps: View {
    let tokens: [String]

    var body: some View {
        HStack(spacing: 3) {
            // Hotkey tokens never repeat, so the token itself is the id.
            ForEach(tokens, id: \.self) { token in
                Keycap(text: token)
            }
        }
    }
}

/// `pi` / `claude` pill in front of a session row.
private struct AgentBadge: View {
    let agent: String

    private var label: String { agent == "claude-code" ? "claude" : agent }
    private var tint: Color { agent == "pi" ? .purple : .orange }

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .foregroundStyle(tint)
            .background(Capsule().fill(tint.opacity(0.14)))
    }
}

private struct SectionHeader: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

private enum StateTone {
    case ready, listening, thinking, speaking, error

    var color: Color {
        switch self {
        case .ready: return .green
        case .listening: return .accentColor
        case .thinking: return .orange
        case .speaking: return .purple
        case .error: return .red
        }
    }
}

// MARK: - Menu-bar popover

@MainActor
private struct MenuContent: View {
    @ObservedObject var state: AppState
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            talkControl
            pendingApproval
            Divider()
            talkingTo
            lastExchange
            historySection
            accessibilityWarning
            inputMonitoringWarning
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
        // Report the content's ideal height so the menu window is sized to it
        // and hangs from the menu bar, instead of floating partway down.
        .fixedSize(horizontal: false, vertical: true)
        .task {
            await state.refreshTargets()
        }
    }

    private var tone: StateTone {
        let status = state.status.lowercased()
        if state.isRecording { return .listening }
        if status.contains("error") || status.contains("didn't catch") || status.contains("no <so>") {
            return .error
        }
        if status.contains("speaking") { return .speaking }
        if state.isBusy || status.contains("thinking") || status.contains("transcribing") {
            return .thinking
        }
        return .ready
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Parley")
                .font(.system(size: 14, weight: .semibold))
            HStack(spacing: 5) {
                Circle()
                    .fill(tone.color)
                    .frame(width: 7, height: 7)
                Text(state.status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                // Talking never stops the agent; this does, on purpose.
                if state.isBusy {
                    Button("Stop agent") { state.interrupt() }
                        .font(.system(size: 10))
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var talkTitle: String {
        if state.isRecording { return "Click to send" }
        if state.isBusy { return "Click to talk over it" }
        return "Click to talk"
    }

    private var talkSubtitle: String {
        state.settings.holdToTalk ? "or hold the key to talk" : "or press the key to toggle"
    }

    private var talkControl: some View {
        Button {
            toggleTalk()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: state.isRecording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(state.isRecording ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(talkTitle)
                        .font(.system(size: 13, weight: .semibold))
                    Text(talkSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Keycaps(tokens: hotkeyTokens)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        state.isRecording
                            ? Color.accentColor.opacity(0.16)
                            : Color.primary.opacity(0.055)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        state.isRecording
                            ? Color.accentColor.opacity(0.45)
                            : Color.primary.opacity(0.10),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: [])

    }

    private func toggleTalk() {
        if state.isRecording {
            // Hold-to-talk ends on the key-up edge; toggle mode sends here.
            state.hotkeyUp()
            if !state.settings.holdToTalk { state.endRecording() }
        } else {
            state.beginRecording()
        }
    }

    /// The hotkey split into keycaps: leading modifier symbols, then the key.
    private var hotkeyTokens: [String] {
        let display = state.settings.hotkeyDisplay
        if state.settings.hotkeyIsModifierKey { return [display] }
        let symbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        var tokens: [String] = []
        var rest = Substring(display)
        while let first = rest.first, symbols.contains(first) {
            tokens.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { tokens.append(String(rest)) }
        return tokens.isEmpty ? [display] : tokens
    }

    /// The permission prompt an agent is blocked on: the full command and
    /// reason, with buttons that always work. A push-to-talk recording
    /// answers it instead (subject to the Allow spoken approval setting).
    @ViewBuilder
    private var pendingApproval: some View {
        if let ask = state.pendingAsk {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("Waiting for approval")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(ask.address)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if !ask.command.isEmpty {
                    Text(ask.command)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !ask.reason.isEmpty {
                    Text(ask.reason)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button("Approve") { state.approvePending() }
                        .buttonStyle(.borderedProminent)
                    Button("Deny", role: .destructive) { state.denyPending() }
                        .buttonStyle(.bordered)
                    Spacer(minLength: 4)
                    Text(state.settings.allowSpokenApproval ? "or say “approve” or “deny”" : "or say “deny”")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color.orange.opacity(0.35),
                        lineWidth: 1
                    )
            )
        }
    }

    private var talkingTo: some View {
        VStack(alignment: .leading, spacing: 3) {
            SectionHeader("Talking to")
            autoRow
            if state.targets.isEmpty {
                Text("No live pi or Claude sessions. Is Herdr running and connected?")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 2)
            } else if state.targets.count > 6 {
                ScrollView(.vertical) { targetRows }
                    .frame(height: 6 * 37)
            } else {
                targetRows
            }
        }
    }

    private var autoRow: some View {
        TargetRow(
            agent: nil,
            systemImage: "sparkles",
            title: "Focused pane in Herdr",
            detail: state.chosenTargetLabel,
            address: nil,
            selected: state.settings.targetAddress.isEmpty
        ) {
            state.settings.targetAddress = ""
        }
    }

    private var targetRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(state.targets) { target in
                TargetRow(
                    agent: target.agent,
                    title: target.name ?? target.address,
                    detail: target.whereLabel ?? target.cwd,
                    address: target.address,
                    selected: state.settings.targetAddress == target.address
                ) {
                    state.settings.targetAddress = target.address
                }
            }
        }
    }

    @ViewBuilder
    private var lastExchange: some View {
        if !state.lastTranscript.isEmpty || !state.lastReply.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                SectionHeader("Last exchange")
                if !state.lastTranscript.isEmpty {
                    Text("You: \(state.lastTranscript)")
                        .font(.system(size: 11))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !state.lastReply.isEmpty {
                    Text(state.lastReply)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 1)
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !state.history.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader("History")
                ForEach(state.history.prefix(5)) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.target)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(entry.timestamp.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button("Re-hear") { state.rehear(entry) }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10))
                            Button("Re-send") { state.resend(entry) }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10))
                        }
                        Text("You: \(entry.prompt)")
                            .font(.system(size: 11))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if !entry.reply.isEmpty {
                            Text(entry.reply)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.top, 1)
        }
    }

    @ViewBuilder
    private var inputMonitoringWarning: some View {
        if !state.hotkeys.inputMonitoringGranted {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("Escape cancel needs Input Monitoring")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Grant") {
                    HotKeyMonitor.openInputMonitoringSettings()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
            }
        }
    }

    @ViewBuilder
    private var accessibilityWarning: some View {
        if !state.hotkeys.isTrusted && state.settings.hotkeyIsModifierKey {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("Lone-modifier hotkeys need Accessibility")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Grant") {
                    HotKeyMonitor.openAccessibilitySettings()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
        }
    }

    /// Parley is an accessory app (LSUIElement), so the Settings window opens
    /// behind other apps unless we activate first and raise it afterwards.
    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows where window.isVisible && window.canBecomeKey
                && !(window is NSPanel) {
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Settings…") {
                showSettings()
            }
            .buttonStyle(.borderless)
            Spacer()
            Button("Refresh") {
                Task { await state.refreshTargets() }
            }
            .buttonStyle(.borderless)
            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
        }
        .controlSize(.small)
        .font(.system(size: 11))
    }
}

/// One selectable row of the "Talking to" list: checkmark, agent badge (or a
/// glyph for the auto row), name over where, dim address trailing.
@MainActor
private struct TargetRow: View {
    let agent: String?
    var systemImage: String? = nil
    let title: String
    let detail: String?
    let address: String?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: 11)

                if let agent {
                    AgentBadge(agent: agent)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 12)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let address {
                    Text(address)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Color.secondary.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.primary.opacity(0.07) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings

/// Capture state kept in an ObservableObject: the CLT Swift toolchain has
/// no SwiftUIMacros plugin, so @State fails to build here.
@MainActor
private final class CaptureState: ObservableObject {
    @Published var capturing = false
    var cancel: (() -> Void)?

    func stop() {
        capturing = false
        cancel?()
        cancel = nil
    }
}

@MainActor
private struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: AppSettings
    @StateObject private var capture = CaptureState()
    @StateObject private var catalog = ModelCatalog()

    init(state: AppState) {
        self.state = state
        _settings = ObservedObject(wrappedValue: state.settings)
    }

    var body: some View {
        TabView {
            GeneralTab(settings: settings)
                .tabItem { Label("General", systemImage: "gearshape") }
            VoiceTab(settings: settings, catalog: catalog)
                .tabItem { Label("Voice", systemImage: "waveform") }
            HotkeyTab(state: state, settings: settings, capture: capture)
                .tabItem { Label("Hotkey", systemImage: "keyboard") }
            SessionsTab(state: state, settings: settings)
                .tabItem { Label("Sessions", systemImage: "rectangle.on.rectangle") }
        }
        .frame(width: 520)
        .onDisappear { capture.stop() }
    }
}

@MainActor
private struct GeneralTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Microphone") {
                Picker("Keep mic open", selection: $settings.micWarmMode) {
                    ForEach(MicWarmMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text("While the mic runs, macOS shows the orange microphone indicator. Keeping it open holds a short pre-roll buffer, so the first words after you press the key are not clipped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Stepper(value: $settings.preRollSeconds, in: 0...3, step: 0.5) {
                    Text("Pre-roll: \(settings.preRollSeconds, specifier: "%.1f") s")
                }
                .disabled(settings.micWarmMode == .never)
                Text("Audio kept from just before the key press, so the breath you take before speaking is not lost.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Permission prompts") {
                Toggle("Allow spoken approval", isOn: $settings.allowSpokenApproval)
                Text("When an agent stops on a permission prompt, Parley speaks the command and the next recording answers it: “approve” accepts, “deny” refuses. Turn this off and a spoken “approve” is refused — use the Approve button in the menu instead. “Deny” still works by voice either way.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Log") {
                HStack(spacing: 8) {
                    Text(LogPaths.displayPath)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("Show in Finder") {
                        LogPaths.reveal()
                    }
                }
                Text("Every turn, target change and speech error is appended here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
private struct VoiceTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var catalog: ModelCatalog
    @StateObject private var preview = VoicePreview()
    @StateObject private var designer = VoiceDesigner()

    private func deleteSelectedVoice() {
        let id = settings.ttsVoice
        guard !id.isEmpty else { return }
        Task {
            do {
                try await SpeechClient(baseURL: settings.ttsBaseURL).deleteVoice(id: id, model: settings.ttsModel)
                settings.ttsVoice = ""
            } catch {
                AppLog.log("delete voice \(id) failed: \(error)")
            }
            await catalog.loadVoices(baseURL: settings.ttsBaseURL, model: settings.ttsModel)
        }
    }

    var body: some View {
        Form {
            Section("Speech servers") {
                TextField("Transcription server URL", text: $settings.asrURL)
                    .textContentType(.URL)
                HStack(spacing: 8) {
                    Button("Test") {
                        Task { await catalog.test(baseURL: settings.asrBaseURL) }
                    }
                    Button("Refresh models") {
                        Task {
                            await catalog.load(baseURL: settings.asrBaseURL, force: true)
                            await catalog.load(baseURL: settings.ttsBaseURL, force: true)
                        }
                    }
                    if catalog.isLoading {
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 4)
                    if let message = catalog.testMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(catalog.testFailed ? Color.red : Color.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                TextField("Synthesis server URL", text: $settings.ttsURL)
                    .textContentType(.URL)
                HStack(spacing: 8) {
                    Button("Test") {
                        Task { await catalog.test(baseURL: settings.ttsBaseURL) }
                    }
                }
                TextField("Transcription language", text: $settings.asrLanguage, prompt: Text("en"))
                TextField("Transcription prompt", text: $settings.asrPrompt, prompt: Text("e.g. Names and terms to expect"), axis: .vertical)
                    .lineLimit(1...3)
                Text("Any OpenAI-compatible speech server works: /v1/audio/transcriptions, /v1/audio/speech and /v1/models. Transcription and synthesis may live on different servers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Models") {
                modelField("Speech-to-text model", value: $settings.asrModel, role: .speechToText, other: settings.ttsModel)
                modelField("Text-to-speech model", value: $settings.ttsModel, role: .textToSpeech, other: settings.asrModel)
                Text(
                    catalog.models.isEmpty
                        ? "The server listed no models, so the ids are typed in by hand — whatever it serves for speech-to-text and text-to-speech."
                        : "Model ids as the server lists them."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section("Voice") {
                if catalog.supportsVoices {
                    HStack {
                        Picker("Voice", selection: $settings.ttsVoice) {
                            Text("None: changes every sentence").tag("")
                            if !settings.ttsVoice.isEmpty, !catalog.voices.contains(where: { $0.id == settings.ttsVoice }) {
                                Text("\(settings.ttsVoice) (not on server)").tag(settings.ttsVoice)
                            }
                            ForEach(catalog.voices) { voice in
                                Text(voice.id).tag(voice.id)
                            }
                        }
                        Button(role: .destructive) {
                            deleteSelectedVoice()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Delete this voice from the server")
                        .disabled(settings.ttsVoice.isEmpty)
                    }
                } else {
                    TextField("Voice id", text: $settings.ttsVoice, prompt: Text("Server default"))
                }
                if settings.ttsVoice.isEmpty {
                    Label(
                        "Without a saved voice, many servers invent a new one for each sentence. Create one below to keep it consistent.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    TextField(
                        "Delivery direction", text: $settings.ttsDirection,
                        prompt: Text("e.g. Speak slowly, with a dry, laid-back drawl"), axis: .vertical
                    )
                    .lineLimit(1...3)
                    Text("How the saved voice speaks every reply. An agent can direct a single line itself with <so dir=\"…\">.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button("Preview voice") {
                        preview.play(
                            baseURL: settings.ttsBaseURL,
                            options: SpeechClient.VoiceOptions(
                                model: settings.ttsModel,
                                voice: settings.ttsVoice,
                                instructions: settings.ttsVoice.isEmpty ? settings.ttsInstructions : settings.ttsDirection
                            )
                        )
                    }
                    .disabled(preview.isPlaying)
                    Button("Stop") { preview.stop() }
                        .disabled(!preview.isPlaying)
                    if preview.isPlaying {
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 4)
                    if let message = preview.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
            }

            if catalog.supportsVoices {
                Section("Create a voice") {
                    TextField(
                        "Description", text: $settings.ttsInstructions,
                        prompt: Text("e.g. A calm, warm voice at a relaxed pace"), axis: .vertical
                    )
                    .lineLimit(2...4)
                    TextField("Sample sentence", text: $designer.sampleText, axis: .vertical)
                        .lineLimit(2...3)
                    HStack(spacing: 8) {
                        Button(designer.draft == nil ? "Generate" : "Generate another") {
                            designer.generate(
                                baseURL: settings.ttsBaseURL, model: settings.ttsModel,
                                description: settings.ttsInstructions
                            )
                        }
                        .disabled(designer.busy || designer.sampleText.isEmpty)
                        if designer.busy {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if designer.draft != nil {
                        HStack(spacing: 8) {
                            TextField("Name", text: $designer.name, prompt: Text("e.g. calm-narrator"))
                            Button("Save voice") {
                                Task {
                                    if let id = await designer.save(baseURL: settings.ttsBaseURL, model: settings.ttsModel) {
                                        await catalog.loadVoices(baseURL: settings.ttsBaseURL, model: settings.ttsModel)
                                        settings.ttsVoice = id
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(designer.busy)
                        }
                    }
                    if let message = designer.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(designer.failed ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Each Generate picks a new random voice that fits the description. The saved voice is the sample clip, so every reply sounds like it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await catalog.load(baseURL: settings.asrBaseURL)
            await catalog.load(baseURL: settings.ttsBaseURL)
            await catalog.loadVoices(baseURL: settings.ttsBaseURL, model: settings.ttsModel)
        }
        .onChange(of: settings.asrURL) { _, _ in
            Task { await catalog.load(baseURL: settings.asrBaseURL, force: true) }
        }
        .onChange(of: settings.ttsURL) { _, _ in
            Task {
                await catalog.load(baseURL: settings.ttsBaseURL, force: true)
                await catalog.loadVoices(baseURL: settings.ttsBaseURL, model: settings.ttsModel)
            }
        }
        .onChange(of: settings.ttsModel) { _, _ in
            Task { await catalog.loadVoices(baseURL: settings.ttsBaseURL, model: settings.ttsModel) }
        }
        .onDisappear { preview.stop() }
    }

    /// A picker while the server's list is known, a plain field otherwise. The
    /// stored id stays selectable even when the server does not list it.
    /// Each picker lists models of its role (or of unknown role), and never
    /// the model the other picker uses.
    @ViewBuilder
    private func modelField(_ title: String, value: Binding<String>, role: ModelRole, other: String) -> some View {
        let choices = catalog.models(for: role, excluding: other)
        if catalog.models.isEmpty {
            TextField(title, text: value)
        } else {
            Picker(title, selection: value) {
                if value.wrappedValue.isEmpty {
                    Text("Not set").tag("")
                } else if !choices.contains(value.wrappedValue) {
                    Text("\(value.wrappedValue) (not listed)").tag(value.wrappedValue)
                }
                ForEach(choices, id: \.self) { model in
                    Text(model).tag(model)
                }
            }
        }
    }
}

@MainActor
private struct HotkeyTab: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: AppSettings
    @ObservedObject var capture: CaptureState

    var body: some View {
        Form {
            Section("Push-to-talk key") {
                HStack(spacing: 8) {
                    Text("Current key")
                    Spacer(minLength: 6)
                    Keycaps(tokens: hotkeyTokens)
                    Button(capture.capturing ? "Press the key… (Esc cancels)" : "Assign…") {
                        toggleCapture()
                    }
                }
                Picker("Mode", selection: $settings.holdToTalk) {
                    Text("Hold to talk").tag(true)
                    Text("Press to toggle").tag(false)
                }
                .pickerStyle(.segmented)
                Text("Hold to talk sends when the key is released. Press to toggle starts on the first press and sends on the next.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Permission") {
                Text(
                    settings.hotkeyIsModifierKey
                        ? "A lone modifier key such as Right ⌃ is watched through Accessibility permission. A combination like ⌥Space is registered with the system instead and needs none."
                        : "A key combination is registered with the system, so no permission is needed. Assigning a lone modifier key instead would need Accessibility."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if !state.hotkeys.isTrusted && settings.hotkeyIsModifierKey {
                    HStack(spacing: 8) {
                        Text("Not granted yet, so the key currently does nothing.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Grant…") {
                            HotKeyMonitor.openAccessibilitySettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { capture.stop() }
    }

    private var hotkeyTokens: [String] {
        let display = settings.hotkeyDisplay
        if settings.hotkeyIsModifierKey { return [display] }
        let symbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        var tokens: [String] = []
        var rest = Substring(display)
        while let first = rest.first, symbols.contains(first) {
            tokens.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { tokens.append(String(rest)) }
        return tokens.isEmpty ? [display] : tokens
    }

    private func toggleCapture() {
        if capture.capturing {
            capture.stop()
            return
        }
        capture.capturing = true
        capture.cancel = HotKeyMonitor.captureNext { spec in
            settings.hotkeyKeyCode = Int(spec.keyCode)
            settings.hotkeyModifiers = Int(spec.modifiers.rawValue)
            settings.hotkeyIsModifierKey = spec.isModifierKey
            settings.hotkeyModifierFlagRaw = Int(spec.modifierFlag.rawValue)
            AppLog.log("hotkey assigned: \(settings.hotkeyDisplay)")
            capture.stop()
        }
        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
        }
    }
}

@MainActor
private struct SessionsTab: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Sessions") {
                Picker("Talk to", selection: $settings.targetAddress) {
                    Text("Focused pane in Herdr (auto)").tag("")
                    ForEach(state.targets) { target in
                        Text(target.label).tag(target.address)
                    }
                }
                HStack(spacing: 8) {
                    Button("Refresh") {
                        Task { await state.refreshTargets() }
                    }
                    Spacer(minLength: 6)
                    if let lastFocused = state.lastFocused {
                        Text("Highlighted: \(lastFocused)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Sessions come from Herdr, so every machine and workspace it is connected to is listed. The auto option follows whichever pane was highlighted last.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .task {
            await state.refreshTargets()
        }
    }
}

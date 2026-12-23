import AppKit
import Combine
import Foundation

@MainActor
final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    /// Base URL of the OpenAI-compatible transcription server
    /// (`/v1/audio/transcriptions`, `/v1/models`).
    @Published var asrURL: String {
        didSet { defaults.set(asrURL, forKey: "asrURL") }
    }

    /// Base URL of the OpenAI-compatible synthesis server
    /// (`/v1/audio/speech`, `/v1/models`).
    @Published var ttsURL: String {
        didSet { defaults.set(ttsURL, forKey: "ttsURL") }
    }

    /// Transcription language sent with each request ("en" default).
    @Published var asrLanguage: String {
        didSet { defaults.set(asrLanguage, forKey: "asrLanguage") }
    }

    /// Context hint sent as the transcription `prompt` field; empty omits it.
    @Published var asrPrompt: String {
        didSet { defaults.set(asrPrompt, forKey: "asrPrompt") }
    }

    @Published var asrModel: String {
        didSet { defaults.set(asrModel, forKey: "asrModel") }
    }

    @Published var ttsModel: String {
        didSet { defaults.set(ttsModel, forKey: "ttsModel") }
    }

    /// "" means auto (highlighted session), else a Herdr terminal address like "t25".
    @Published var targetAddress: String {
        didSet { defaults.set(targetAddress, forKey: "targetAddress") }
    }

    @Published var hotkeyKeyCode: Int {
        didSet { defaults.set(hotkeyKeyCode, forKey: "hotkeyKeyCode") }
    }

    @Published var hotkeyModifiers: Int {
        didSet { defaults.set(hotkeyModifiers, forKey: "hotkeyModifiers") }
    }

    /// true = the hotkey is one modifier key alone (e.g. Right Control),
    /// detected via flagsChanged; false = a key combo via keyDown/keyUp.
    @Published var hotkeyIsModifierKey: Bool {
        didSet { defaults.set(hotkeyIsModifierKey, forKey: "hotkeyIsModifierKey") }
    }

    @Published var hotkeyModifierFlagRaw: Int {
        didSet { defaults.set(hotkeyModifierFlagRaw, forKey: "hotkeyModifierFlagRaw") }
    }

    /// true = hold to talk (needs Accessibility for the key-up edge),
    /// false = press once to start, again to send.
    @Published var holdToTalk: Bool {
        didSet { defaults.set(holdToTalk, forKey: "holdToTalk") }
    }

    /// Keep the mic engine running with a rolling pre-roll buffer so the
    /// first syllables are never clipped by engine start-up latency.
    /// When the mic engine runs ahead of the key press. While it runs, macOS
    /// shows its orange microphone indicator; that is the price of pre-roll.
    @Published var micWarmMode: MicWarmMode {
        didSet { defaults.set(micWarmMode.rawValue, forKey: "micWarmMode") }
    }

    /// TTS voice id sent as `voice`; empty means the server's default.
    @Published var ttsVoice: String {
        didSet { defaults.set(ttsVoice, forKey: "ttsVoice") }
    }

    /// Free-text voice description sent as `instructions`; empty omits it.
    /// How a saved voice delivers every reply ("Speak slowly, with a dry
    /// wit"): Breeze's voice direction. An agent's own `<so dir="…">`
    /// overrides it for that line. Ignored without a saved voice.
    @Published var ttsDirection: String {
        didSet { defaults.set(ttsDirection, forKey: "ttsDirection") }
    }

    @Published var ttsInstructions: String {
        didSet { defaults.set(ttsInstructions, forKey: "ttsInstructions") }
    }

    @Published var preRollSeconds: Double {
        didSet { defaults.set(preRollSeconds, forKey: "preRollSeconds") }
    }

    /// Whether a spoken "approve" may answer an agent's permission prompt.
    /// Off refuses spoken approval (the menu button still works); a spoken
    /// "deny" is always accepted.
    @Published var allowSpokenApproval: Bool {
        didSet { defaults.set(allowSpokenApproval, forKey: "allowSpokenApproval") }
    }

    init() {
        // Migration: one speech URL served both roles until the split.
        let legacy = defaults.string(forKey: "speechURL") ?? Self.defaultSpeechURL
        asrURL = defaults.string(forKey: "asrURL") ?? legacy
        ttsURL = defaults.string(forKey: "ttsURL") ?? legacy
        asrLanguage = defaults.string(forKey: "asrLanguage") ?? "en"
        asrPrompt = defaults.string(forKey: "asrPrompt") ?? ""
        asrModel = defaults.string(forKey: "asrModel") ?? "cohere-asr"
        ttsModel = defaults.string(forKey: "ttsModel") ?? "breeze-tts"
        targetAddress = defaults.string(forKey: "targetAddress") ?? ""
        let storedCode = defaults.object(forKey: "hotkeyKeyCode") as? Int
        // Migration: combos assigned before this flag existed have a stored
        // keyCode but no flag — a stored non-modifier keyCode means combo.
        let isModifier = defaults.object(forKey: "hotkeyIsModifierKey") as? Bool
            ?? storedCode.map { HotKeyMonitor.modifierKeyCodes[UInt16($0)] != nil } ?? false
        hotkeyIsModifierKey = isModifier
        // Default ⌥Space: a combo goes through Carbon RegisterEventHotKey and
        // needs no permission; a lone modifier key needs Accessibility.
        hotkeyKeyCode = storedCode ?? (isModifier ? 62 : 49) // Right Control, else Space
        hotkeyModifiers = defaults.object(forKey: "hotkeyModifiers") as? Int
            ?? Int(NSEvent.ModifierFlags.option.rawValue)
        hotkeyModifierFlagRaw = defaults.object(forKey: "hotkeyModifierFlagRaw") as? Int
            ?? Int(NSEvent.ModifierFlags.control.rawValue)
        holdToTalk = defaults.object(forKey: "holdToTalk") as? Bool ?? true
        micWarmMode = defaults.string(forKey: "micWarmMode").flatMap(MicWarmMode.init(rawValue:)) ?? .whileHerdrFront
        ttsVoice = defaults.string(forKey: "ttsVoice") ?? ""
        ttsInstructions = defaults.string(forKey: "ttsInstructions") ?? ""
        ttsDirection = defaults.string(forKey: "ttsDirection") ?? ""
        preRollSeconds = defaults.object(forKey: "preRollSeconds") as? Double ?? 1.5
        allowSpokenApproval = defaults.object(forKey: "allowSpokenApproval") as? Bool ?? true
    }

    static let defaultSpeechURL = "http://localhost:8080"

    private func baseURL(for raw: String) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let url = URL(string: trimmed), let scheme = url.scheme,
            scheme == "http" || scheme == "https", url.host != nil
        {
            return url
        }
        return URL(string: Self.defaultSpeechURL)!
    }

    var asrBaseURL: URL { baseURL(for: asrURL) }
    var ttsBaseURL: URL { baseURL(for: ttsURL) }

    var hotkeyModifiersSet: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: UInt(hotkeyModifiers))
    }

    var hotkeySpec: HotkeySpec {
        HotkeySpec(
            keyCode: UInt16(hotkeyKeyCode),
            modifiers: hotkeyModifiersSet,
            isModifierKey: hotkeyIsModifierKey,
            modifierFlag: NSEvent.ModifierFlags(rawValue: UInt(hotkeyModifierFlagRaw))
        )
    }

    var hotkeyDisplay: String {
        if hotkeyIsModifierKey { return Self.keyName(UInt16(hotkeyKeyCode)) }
        return Self.display(keyCode: UInt16(hotkeyKeyCode), modifiers: hotkeyModifiersSet)
    }

    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    static func display(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        if modifiers.contains(.command) { parts.append("⌘") }
        parts.append(keyName(keyCode))
        return parts.joined()
    }

    static func keyName(_ keyCode: UInt16) -> String {
        if let name = keyNames[keyCode] { return name }
        return "key\(keyCode)"
    }

    private static let keyNames: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C",
        9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
        34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space",
        51: "⌫", 53: "Esc", 36: "↩", 76: "↩", 115: "↖", 116: "⇟", 117: "⌦",
        119: "⇞", 121: "⇘", 122: "F1", 120: "F2", 99: "F3", 118: "F4",
        96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        59: "Left ⌃", 62: "Right ⌃", 58: "Left ⌥", 61: "Right ⌥",
        55: "Left ⌘", 54: "Right ⌘", 56: "Left ⇧", 60: "Right ⇧",
    ]
}

enum MicWarmMode: String, CaseIterable, Identifiable {
    case always
    /// Warm only while Herdr is the frontmost app: pre-roll where you talk to
    /// agents, no mic indicator the rest of the time.
    case whileHerdrFront
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: return "Always"
        case .whileHerdrFront: return "While Herdr is in front"
        case .never: return "Only while the key is held"
        }
    }
}

struct HotkeySpec: Equatable {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags
    var isModifierKey: Bool
    var modifierFlag: NSEvent.ModifierFlags
}

enum AppLog {
    private static let lock = NSLock()
    private static var fileHandle: FileHandle?

    static func log(_ message: String) {
        let line = "[\(dateString())] \(message)\n"
        NSLog("%@", line)
        lock.lock()
        defer { lock.unlock() }
        if fileHandle == nil {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/Parley", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("parley.log")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
        }
        if let data = line.data(using: .utf8) {
            try? fileHandle?.write(contentsOf: data)
        }
    }

    private static func dateString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: Date())
    }
}

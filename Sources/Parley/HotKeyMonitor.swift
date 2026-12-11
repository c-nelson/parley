import ApplicationServices
import AppKit
import Carbon.HIToolbox
import Foundation

/// Global push-to-talk key. Two shapes:
/// - key combo, e.g. ⌥Space: Carbon `RegisterEventHotKey`, which reports both
///   press and release and needs no permission at all;
/// - a lone modifier key, e.g. Right Control: NSEvent flagsChanged edges,
///   which macOS only delivers to apps with Accessibility permission.
@MainActor
final class HotKeyMonitor {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

    private var spec = HotkeySpec(keyCode: 49, modifiers: .option, isModifierKey: false, modifierFlag: [])
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var flagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var modifierWasDown = false
    private(set) var running = false

    /// Accessibility is only needed for lone-modifier hotkeys.
    var isTrusted: Bool { AXIsProcessTrusted() }
    var needsAccessibility: Bool { spec.isModifierKey && !isTrusted }

    func configure(spec: HotkeySpec) {
        self.spec = spec
        modifierWasDown = false
        if running { restart() }
    }

    func start() {
        guard !running else { return }
        running = true
        if spec.isModifierKey {
            startModifierMonitor()
        } else {
            registerCombo()
        }
    }

    func restart() {
        stop()
        start()
    }

    func stop() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        if let localFlagsMonitor { NSEvent.removeMonitor(localFlagsMonitor) }
        hotKeyRef = nil
        handlerRef = nil
        flagsMonitor = nil
        localFlagsMonitor = nil
        running = false
    }

    /// Asks macOS to show its Accessibility prompt (only useful for a lone
    /// modifier hotkey; combos never need it).
    func promptForAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private func registerCombo() {
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let monitor = Unmanaged<HotKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            // Carbon calls back on the main thread.
            MainActor.assumeIsolated {
                if pressed { monitor.onDown?() } else { monitor.onUp?() }
            }
            return noErr
        }, types.count, &types, context, &handlerRef)
        guard status == noErr else {
            AppLog.log("hotkey handler install failed: \(status)")
            return
        }
        let id = EventHotKeyID(signature: OSType(0x50524C59), id: 1) // "PRLY"
        let result = RegisterEventHotKey(
            UInt32(spec.keyCode), Self.carbonModifiers(spec.modifiers), id,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        if result != noErr {
            // eventHotKeyExistsErr: another app owns this combo.
            AppLog.log("hotkey register failed: \(result) (combo taken by another app?)")
        }
    }

    private func startModifierMonitor() {
        if !isTrusted { promptForAccessibility() }
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == self.spec.keyCode else { return }
            let pressed = event.modifierFlags.contains(self.spec.modifierFlag)
            if pressed && !self.modifierWasDown { self.onDown?() }
            if !pressed && self.modifierWasDown { self.onUp?() }
            self.modifierWasDown = pressed
        }
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { event in
            MainActor.assumeIsolated { handler(event) }
        }
        // Global monitors skip events aimed at this app's own windows.
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            MainActor.assumeIsolated { handler(event) }
            return event
        }
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    static let modifierKeyCodes: [UInt16: NSEvent.ModifierFlags] = [
        59: .control, 62: .control,
        58: .option, 61: .option,
        55: .command, 54: .command,
        56: .shift, 60: .shift,
    ]

    /// Capture the next hotkey while the settings window is focused: a key
    /// combo via keyDown, or a lone modifier key via its press+release.
    /// Esc cancels. Returns a cancel closure.
    @MainActor
    static func captureNext(onCapture: @escaping (HotkeySpec) -> Void) -> () -> Void {
        var monitors: [Any] = []
        var previousFlags = NSEvent.ModifierFlags()
        var candidate: (keyCode: UInt16, flag: NSEvent.ModifierFlags)?

        func cancel() {
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            monitors = []
        }
        func finish(_ spec: HotkeySpec) {
            onCapture(spec)
            cancel()
        }

        let flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let relevant = AppSettings.relevantModifiers
            let now = event.modifierFlags.intersection(relevant)
            let added = now.subtracting(previousFlags)
            let removed = previousFlags.subtracting(now)
            previousFlags = now
            if let candidate, removed.contains(candidate.flag), event.keyCode == candidate.keyCode {
                finish(HotkeySpec(
                    keyCode: candidate.keyCode, modifiers: [],
                    isModifierKey: true, modifierFlag: candidate.flag
                ))
                return nil
            }
            if let flag = Self.modifierKeyCodes[event.keyCode], added.contains(flag) {
                candidate = (event.keyCode, flag)
            }
            return event
        }
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc cancels
                cancel()
                return nil
            }
            candidate = nil
            finish(HotkeySpec(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags.intersection(AppSettings.relevantModifiers),
                isModifierKey: false, modifierFlag: []
            ))
            return event
        }
        monitors = [flagsMonitor, keyMonitor].compactMap { $0 }
        return cancel
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}

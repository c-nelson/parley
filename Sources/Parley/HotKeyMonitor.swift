import ApplicationServices
import AppKit
import IOKit
import Carbon.HIToolbox
import Foundation

/// Global push-to-talk key. Two shapes:
/// - key combo, e.g. ⌥Space: Carbon `RegisterEventHotKey`, which reports both
///   press and release and needs no permission at all;
/// - a lone modifier key, e.g. Right Control: flagsChanged edges from a
///   listen-only event tap, which needs Accessibility permission (NSEvent
///   monitors are the fallback while it is missing). Edges get lost, for
///   instance when focus moves mid-press, so each edge is judged from the
///   key's own state and a poll of the live modifier state repairs a missed
///   release or press; see `modifierChanged` and `pollModifier`.
@MainActor
final class HotKeyMonitor {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    /// Escape key pressed anywhere (53). The owner decides what it means;
    /// AppState uses it to cancel a take in progress.
    var onEscape: (() -> Void)?

    private var spec = HotkeySpec(keyCode: 49, modifiers: .option, isModifierKey: false, modifierFlag: [])
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var flagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var escapeGlobalMonitor: Any?
    private var escapeLocalMonitor: Any?
    private var modifierWasDown = false
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var pollTimer: Timer?
    private var trustTimer: Timer?
    /// The poll repairs edges only once it has seen the key held while an
    /// event said so too: if macOS hides other apps' key state from it, it
    /// would read "released" all the time and cut every take short.
    /// Consecutive polls that disagreed with the last edge.
    private var pollDisagreements = 0
    /// macOS's prompt once per launch, not on every restart of the monitor.
    private static var promptedThisLaunch = false
    private(set) var running = false

    /// Accessibility is only needed for lone-modifier hotkeys.
    var isTrusted: Bool { AXIsProcessTrusted() }

    /// Key-down events (Escape cancel) are withheld from taps and global
    /// monitors without Input Monitoring, even when Accessibility is granted.
    var inputMonitoringGranted: Bool {
        IOHIDCheckAccess(IOHIDRequestType(rawValue: 1)).rawValue == 0 // listenEvent / granted
    }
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
            startEscapeMonitors()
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
        if let escapeGlobalMonitor { NSEvent.removeMonitor(escapeGlobalMonitor) }
        if let escapeLocalMonitor { NSEvent.removeMonitor(escapeLocalMonitor) }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        pollTimer?.invalidate()
        trustTimer?.invalidate()
        hotKeyRef = nil
        handlerRef = nil
        flagsMonitor = nil
        localFlagsMonitor = nil
        escapeGlobalMonitor = nil
        escapeLocalMonitor = nil
        eventTap = nil
        tapSource = nil
        pollTimer = nil
        trustTimer = nil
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
        if !isTrusted {
            if !Self.promptedThisLaunch {
                Self.promptedThisLaunch = true
                promptForAccessibility()
            }
            // Restart once the grant lands, so the event tap replaces the
            // NSEvent fallback without relaunching Parley.
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isTrusted else { return }
                    AppLog.log("hotkey: Accessibility granted; restarting the key monitor")
                    self.restart()
                }
            }
        }
        // Escape monitors always, even with the event tap: macOS disables
        // the tap repeatedly ("off without notice" in the log), and Escape
        // key-downs arriving in those windows are lost. A duplicate firing
        // is harmless — cancelTake no-ops when not recording.
        startEscapeMonitors()
        if startEventTap() {
            AppLog.log("hotkey: watching \(spec.keyCode) with an event tap")
        } else {
            AppLog.log("hotkey: no event tap (Accessibility \(isTrusted ? "granted" : "missing")); using NSEvent monitors")
            flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.modifierChanged(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue), source: "event")
                }
            }
            // Global monitors skip events aimed at this app's own windows. The
            // event tap sees those too, so this is only needed here.
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.modifierChanged(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue), source: "event")
                }
                return event
            }
        }
        // Seed from the live state: a key held when monitoring starts is
        // not a press (pollModifier would otherwise repair it as one).
        modifierWasDown = isHeld(CGEventSource.flagsState(.combinedSessionState).rawValue)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollModifier() }
        }
    }

    /// NSEvent fallback for Escape: global monitors need Accessibility
    /// (nil without it), the local one covers Parley's own windows.
    private func startEscapeMonitors() {
        escapeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                if event.keyCode == 53 { self?.onEscape?() }
            }
        }
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                if event.keyCode == 53 { self?.onEscape?() }
            }
            return event
        }
    }

    /// A listen-only session tap for flagsChanged and Escape keyDown.
    /// Nil without Accessibility.
    private func startEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotKeyMonitor>.fromOpaque(info).takeUnretainedValue()
                // The tap's run loop source is on the main run loop.
                MainActor.assumeIsolated {
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        monitor.reenableTap(type)
                    } else if type == .flagsChanged {
                        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                        monitor.modifierChanged(keyCode: keyCode, rawFlags: event.flags.rawValue, source: "event")
                    } else if type == .keyDown,
                        UInt16(event.getIntegerValueField(.keyboardEventKeycode)) == 53
                    {
                        monitor.onEscape?()
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        tapSource = source
        return true
    }

    /// macOS switches a tap off when a callback is slow or on secure input.
    private func reenableTap(_ type: CGEventType) {
        AppLog.log("hotkey: event tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input")); re-enabling")
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }

    /// Device-dependent bits (IOLLEvent.h NX_DEVICE*KEYMASK) tell the left and
    /// right copies of a modifier apart, so holding Left ⌃ cannot keep a Right
    /// ⌃ talk key "down".
    static let deviceMasks: [UInt16: UInt64] = [
        59: 0x0001, 62: 0x2000, // control left, right
        56: 0x0002, 60: 0x0004, // shift
        55: 0x0008, 54: 0x0010, // command
        58: 0x0020, 61: 0x0040, // option
    ]

    private func isHeld(_ rawFlags: UInt64) -> Bool {
        if let mask = Self.deviceMasks[spec.keyCode] { return rawFlags & mask != 0 }
        return NSEvent.ModifierFlags(rawValue: UInt(rawFlags)).contains(spec.modifierFlag)
    }

    /// One flagsChanged event, or a poll that disagrees with the last edge.
    private func modifierChanged(keyCode: UInt16, rawFlags: UInt64, source: String) {
        guard keyCode == spec.keyCode else { return }
        let pressed = isHeld(rawFlags)
        if pressed == modifierWasDown {
            // Two presses in a row: the release between them never arrived.
            // Before, this press was ignored, so the key seemed dead once.
            guard pressed else { return }
            AppLog.log("hotkey: press while already down (\(source)); the release was missed")
            onUp?()
        }
        AppLog.log("hotkey \(pressed ? "down" : "up") (\(source))")
        modifierWasDown = pressed
        pollDisagreements = 0
        if pressed { onDown?() } else { onUp?() }
    }

    /// macOS can switch a tap off without delivering the tapDisabled event
    /// (seen as a dead key until Parley restarts); check it now and then.
    private var tapCheckTicks = 0

    private func checkTapEnabled() {
        tapCheckTicks += 1
        guard tapCheckTicks % 100 == 0, let eventTap else { return } // every 5 s
        if !CGEvent.tapIsEnabled(tap: eventTap) {
            AppLog.log("hotkey: event tap was off without notice; re-enabling")
            CGEvent.tapEnable(tap: eventTap, enable: true)
        }
    }

    /// Repairs a lost edge from the live modifier state.
    private func pollModifier() {
        checkTapEnabled()
        let held = isHeld(CGEventSource.flagsState(.combinedSessionState).rawValue)
        // No pollSeesKey gate: macOS disables the tap repeatedly, and a press
        // that lands in an outage must still be repaired. A key already held
        // when the monitor starts is absorbed by the live-state seed in
        // startModifierMonitor, so this cannot fire for a held-at-launch key.
        guard held != modifierWasDown else {
            pollDisagreements = 0
            return
        }
        // Wait out 150 ms, so an event still on its way wins and is not
        // mistaken for a second press.
        pollDisagreements += 1
        guard pollDisagreements >= 3 else { return }
        pollDisagreements = 0
        modifierChanged(keyCode: spec.keyCode, rawFlags: held ? (Self.deviceMasks[spec.keyCode] ?? 0) | UInt64(spec.modifierFlag.rawValue) : 0, source: "poll")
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

    static func openInputMonitoringSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        NSWorkspace.shared.open(url)
    }
}

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Watches a single modifier key (default: Fn) and emits press/release edges.
/// Requires Accessibility permission. If the tap fails to register, callers
/// will see an error from `start()`.
final class HotkeyMonitor {
    enum Event {
        case pressed, released
        /// Another key went down while the hotkey is held.
        case otherKeyPressed
    }
    enum HotkeyError: Error { case tapCreateFailed }

    /// The push-to-talk key we watch. Default: Fn.
    private var hotkey: Hotkey
    private let debug: Bool
    private var onEvent: ((Event) -> Void)?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isPressed = false
    private var systemObservers: [NSObjectProtocol] = []
    private var watchdog: Timer?

    init(hotkey: Hotkey = .fn, debug: Bool = false) {
        self.hotkey = hotkey
        self.debug = debug
    }

    /// Swap the watched key without tearing down the event tap. Any in-flight
    /// press is treated as released so we don't get stuck recording.
    func setHotkey(_ hotkey: Hotkey) {
        self.hotkey = hotkey
        if isPressed {
            isPressed = false
            onEvent?(.released)
        }
    }

    func start(onEvent: @escaping (Event) -> Void) throws {
        self.onEvent = onEvent

        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        if !trusted {
            FileHandle.standardError.write(Data(
                "accessibility not granted — system prompt opened. Grant access, then quit and relaunch ama.\n".utf8
            ))
            throw HotkeyError.tapCreateFailed
        }

        try installTap()
        observeSystemTransitions()
        startWatchdog()
    }

    func stop() {
        for observer in systemObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        systemObservers = []
        watchdog?.invalidate()
        watchdog = nil
        removeTap()
        isPressed = false
        onEvent = nil
    }

    private func installTap() throws {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        // .cgSessionEventTap is the right level for an accessibility-granted
        // user process (.cghidEventTap requires root).
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: hotkeyCallback,
                userInfo: userInfo
            )
        else {
            throw HotkeyError.tapCreateFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
    }

    private func removeTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        runLoopSource = nil
    }

    // MARK: - Tap recovery
    //
    // macOS can turn an event tap off, and when it does the hotkey just stops
    // working: no error, the app looks healthy, and only a relaunch used to fix
    // it. It tells us for a timeout or user input, but it can also do it silently
    // across sleep (seen by Hex, kitlangton/Hex#250). So recovery has three paths:
    // the disabled callback, a rebuild on wake or session switch, and a watchdog
    // for anything those miss.

    /// A wake or fast-user-switch can leave a tap enabled but dead, so rebuild
    /// rather than trust its state.
    private func observeSystemTransitions() {
        guard systemObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.rebuildTap()
            }
            systemObservers.append(observer)
        }
    }

    /// Every couple of seconds is plenty: the check is cheap, but it only has to
    /// beat the user noticing, and this app idles at 0% CPU on purpose.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkTap()
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func checkTap() {
        guard let tap else {
            rebuildTap()
            return
        }
        if !CGEvent.tapIsEnabled(tap: tap) { reviveTap() }
    }

    fileprivate func reviveTap() {
        guard let tap else { return }
        log("event tap was disabled; re-enabling")
        CGEvent.tapEnable(tap: tap, enable: true)
        releaseIfKeyUpWasMissed()
    }

    private func rebuildTap() {
        // Without this check a revoked grant would retry tapCreate forever.
        guard onEvent != nil, AXIsProcessTrusted() else { return }
        removeTap()
        do {
            try installTap()
        } catch {
            log("event tap rebuild failed; the watchdog will retry")
        }
        releaseIfKeyUpWasMissed()
    }

    /// The key may have come up while the tap was dead. That release is gone for
    /// good, so without this the next press would be ignored as a duplicate and a
    /// held recording would never stop.
    private func releaseIfKeyUpWasMissed() {
        guard isPressed else { return }
        guard !CGEventSource.flagsState(.combinedSessionState).contains(hotkey.flag) else { return }
        isPressed = false
        onEvent?(.released)
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        if debug {
            let flags = event.flags
            let keycode = event.getIntegerValueField(.keyboardEventKeycode)
            FileHandle.standardError.write(
                Data(
                    "  [debug] type=\(type.rawValue) keycode=\(keycode) flags=\(String(flags.rawValue, radix: 16))\n"
                        .utf8
                ))
        }
        if type == .keyDown {
            if isPressed, isRealKeyPress(event) { onEvent?(.otherKeyPressed) }
            return
        }
        guard type == .flagsChanged else { return }
        let pressed: Bool
        switch hotkey.transition(for: event) {
        case .pressed: pressed = true
        case .released: pressed = false
        case .irrelevant: return
        }
        guard pressed != isPressed else { return }
        isPressed = pressed
        onEvent?(pressed ? .pressed : .released)
    }

    /// False for the keyDowns that don't mean the user pressed another key: our
    /// own injected text (an earlier dictation still typing), auto-repeat from a
    /// key held since before the hotkey, and keycode 179, which the Globe key can
    /// send alongside its Fn flag (seen with Karabiner, anomalyco/hex#462).
    private func isRealKeyPress(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) != TextInjector.eventMarker
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
            && event.getIntegerValueField(.keyboardEventKeycode) != 179
    }
}

private func hotkeyCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        // The tap's run loop source is on the main run loop, so this is main.
        monitor.reviveTap()
        return Unmanaged.passUnretained(event)
    }

    let copy = event.copy()
    DispatchQueue.main.async {
        if let copy {
            monitor.handle(type: type, event: copy)
        }
    }
    return Unmanaged.passUnretained(event)
}

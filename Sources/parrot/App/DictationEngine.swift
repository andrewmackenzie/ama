import AppKit
import Foundation
import SwiftUI

/// The dictation pipeline, extracted from the old inline `Run.run()` wiring so
/// both the GUI (`AppDelegate`) and the CLI (`Run`) drive the exact same code:
/// hotkey → capture → transcribe → inject, with optional overlay + history.
@MainActor
final class DictationEngine: ObservableObject {
    enum Status: Equatable {
        case loading          // warming up / downloading the model
        case idle             // listening for the hotkey
        case recording
        case transcribing
        case error(String)
    }

    @Published private(set) var status: Status = .loading
    @Published private(set) var currentModelID: String
    @Published private(set) var lastTranscript: String = ""
    /// Live (and final) transcription progress from the engine, for the main
    /// window's progress panel. `nil` until the first dictation of the session.
    @Published private(set) var progressInfo: TranscriptionProgressInfo?
    /// True once the accessibility-backed hotkey tap is live.
    @Published private(set) var hotkeyActive = false
    /// True while in hands-free (double-tap) dictation; press again to stop.
    @Published private(set) var isLocked = false

    private let monitor: HotkeyMonitor
    private let capture = AudioCapture()
    /// Retained so the wake observer can be torn down; also gates double-registration.
    private var wakeObserver: NSObjectProtocol?
    private let transcriber: any Transcriber
    private var overlay: RecordingOverlay?
    private var history: History?

    private var overlayEnabled: Bool
    private let dumpWav: Bool
    private var modelReady = false

    // Per-stage overlay glyphs (emoji or SF Symbol) + shared size/tint.
    private var listeningGlyph: Glyph
    private var processingGlyph: Glyph
    private var doneGlyph: Glyph
    private var glyphSize: CGFloat
    private var symbolColor: Color
    private var pillColor: Color
    private var pillPadding: CGFloat

    // AI text cleanup (Apple Foundation Models).
    private var cleanupEnabled: Bool
    private var writingStyle: String
    private var cleanupSystemPrompt: String
    private var cleanupCorrections: String

    // Double-tap-to-lock state.
    private var doubleTapLockEnabled: Bool
    /// Max gap between the two taps to count as a double-tap.
    private let doubleTapWindow: TimeInterval = 0.35
    /// A press-release shorter than this is treated as a "tap" (a possible first
    /// tap of a double-tap) rather than a push-to-talk hold.
    private let shortTapDwell: TimeInterval = 0.30
    private var pressTime: Date?
    /// Exactly where focus was when this dictation *started* (app + window +
    /// element). Text is routed back to that precise window on release, even if
    /// focus moved to another window or app while you kept talking.
    private var focusTarget: FocusTarget?
    private var awaitingSecondTap = false
    private var secondTapTimeout: DispatchWorkItem?
    /// Another key pressed this soon after the hotkey means a shortcut like
    /// Fn+Delete, not dictation. Later than this, typing mid-dictation is fine.
    private let chordCancelWindow: TimeInterval = 1.0
    /// Set when a press is consumed as a control gesture (lock/stop) so its
    /// matching release is ignored.
    private var ignoreNextRelease = false
    /// Keep recording this long after the key comes up: a release often lands
    /// while the last word is still sounding, and stopping on the edge clips it.
    private let postReleaseTail: TimeInterval = 0.20
    /// The stop waiting out `postReleaseTail`. The mic is still live while set.
    private var pendingTail: DispatchWorkItem?
    /// You can start talking again while the last clip is still transcribing.
    /// Clips run one at a time, so text lands in the order it was spoken.
    private var lastTranscription: Task<Void, Never>?
    /// The newest clip still transcribing. Only it may end the session: an older
    /// one finishing must not reset the state of a dictation that started since.
    private var activeTranscription: UUID?
    /// Don't let a hung transcription block every later dictation until relaunch.
    private static let transcriptionQueueLimit: TimeInterval = 60

    init(
        hotkey: Hotkey,
        showOverlay: Bool,
        history: History? = nil,
        doubleTapLock: Bool = true,
        cleanup: Bool = false,
        writingStyle: String = "",
        cleanupSystemPrompt: String = TextCleaner.defaultSystemPrompt,
        cleanupCorrections: String = TextCleaner.defaultCorrections,
        listeningGlyph: Glyph = OverlayPreset.emoji.listening,
        processingGlyph: Glyph = OverlayPreset.emoji.processing,
        doneGlyph: Glyph = OverlayPreset.emoji.done,
        glyphSize: CGFloat = GlyphSize.defaultPoints,
        symbolColor: Color = RGBAColor.defaultSymbol.color,
        pillColor: Color = RGBAColor.defaultPill.color,
        pillPadding: CGFloat = 72,
        dumpWav: Bool = false,
        debugHotkey: Bool = false
    ) {
        // Bias the recognizer toward the corrections map's canonical spellings
        // (Addigy, Claude, Mosyle, …) so it emits them correctly rather than a
        // new phonetic guess each time.
        let transcriber = AppleSpeechTranscriber(
            contextualStrings: TextCleaner.correctionCanonicals(cleanupCorrections)
        )
        self.currentModelID = transcriber.modelID
        self.transcriber = transcriber
        self.monitor = HotkeyMonitor(hotkey: hotkey, debug: debugHotkey)
        self.overlayEnabled = showOverlay
        self.history = history
        self.doubleTapLockEnabled = doubleTapLock
        self.cleanupEnabled = cleanup
        self.writingStyle = writingStyle
        self.cleanupSystemPrompt = cleanupSystemPrompt
        self.cleanupCorrections = cleanupCorrections
        self.listeningGlyph = listeningGlyph
        self.processingGlyph = processingGlyph
        self.doneGlyph = doneGlyph
        self.glyphSize = glyphSize
        self.symbolColor = symbolColor
        self.pillColor = pillColor
        self.pillPadding = pillPadding
        self.dumpWav = dumpWav
        if showOverlay {
            self.overlay = makeOverlay()
        }
    }

    /// Build an overlay wired to the audio meter and current glyph choices.
    private func makeOverlay() -> RecordingOverlay {
        let overlay = RecordingOverlay()
        overlay.setGlyphs(listening: listeningGlyph, processing: processingGlyph, done: doneGlyph)
        overlay.setStyle(size: glyphSize, symbolColor: symbolColor, pillColor: pillColor, pillPadding: pillPadding)
        capture.onLevel = { level in overlay.pushLevel(level) }
        return overlay
    }

    // MARK: - Lifecycle

    /// Register the hotkey tap and warm up the model. Safe to call again after a
    /// failure (e.g. once the user grants Accessibility).
    func start() {
        startHotkey()
        warmUpModel()
        observeWake()
    }

    /// Prime the microphone when the Mac wakes. The audio HAL delivers silence
    /// until a stream has run on it post-wake, so without this the first couple
    /// of dictations after sleep come back empty. Priming at wake bridges that
    /// gap so the user's first real dictation lands.
    private func observeWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.capture.prewarm() }
        }
    }

    /// Attempt to register the global hotkey tap. Sets `hotkeyActive` and, on
    /// failure, surfaces an error status (usually missing Accessibility).
    func startHotkey() {
        guard !hotkeyActive else { return }
        do {
            try monitor.start { [weak self] event in
                guard let self else { return }
                switch event {
                case .pressed: self.handlePress()
                case .released: self.handleRelease()
                case .otherKeyPressed: self.handleOtherKeyPressed()
                }
            }
            hotkeyActive = true
            // Clear a prior accessibility error now that the tap is live.
            status = modelReady ? .idle : .loading
        } catch {
            hotkeyActive = false
            status = .error("Accessibility permission needed for the hotkey.")
        }
    }

    private func warmUpModel() {
        if hotkeyActive { status = .loading }
        let transcriber = self.transcriber
        Task {
            do {
                try await transcriber.warmUp()
                await MainActor.run {
                    self.modelReady = true
                    if self.hotkeyActive { self.status = .idle }
                }
                // Warm the cleanup model too (if enabled) so the first cleanup
                // isn't a cold start on top of the first transcription.
                if cleanupEnabled { await TextCleaner.prewarm() }
            } catch {
                await MainActor.run {
                    self.status = .error("Model failed to load: \(error.localizedDescription)")
                }
            }
        }
    }

    func stop() {
        monitor.stop()
        hotkeyActive = false
    }

    // MARK: - Settings changes

    func setHotkey(_ hotkey: Hotkey) {
        monitor.setHotkey(hotkey)
    }

    /// Set (or clear) the history sink transcripts are appended to.
    func setHistory(_ history: History?) {
        self.history = history
    }

    func setCleanup(_ enabled: Bool) {
        cleanupEnabled = enabled
        if enabled { Task { await TextCleaner.prewarm() } }
    }
    func setWritingStyle(_ style: String) { writingStyle = style }
    func setCleanupSystemPrompt(_ prompt: String) { cleanupSystemPrompt = prompt }
    func setCleanupCorrections(_ corrections: String) {
        cleanupCorrections = corrections
        // Re-bias the recognizer toward the edited term list, live.
        let terms = TextCleaner.correctionCanonicals(corrections)
        Task { await transcriber.updateContextualStrings(terms) }
    }

    func setDoubleTapLock(_ enabled: Bool) {
        doubleTapLockEnabled = enabled
        if !enabled {
            // End any pending first-tap wait so the pill isn't left dangling.
            cancelSecondTapTimeout()
            if awaitingSecondTap {
                awaitingSecondTap = false
                settleAfterDiscard()
            }
        }
    }

    func setOverlayEnabled(_ enabled: Bool) {
        guard enabled != overlayEnabled else { return }
        overlayEnabled = enabled
        if enabled {
            self.overlay = makeOverlay()
        } else {
            overlay?.hide()
            overlay = nil
            capture.onLevel = nil
        }
    }

    /// Update the per-stage overlay glyphs live.
    func setGlyphs(listening: Glyph, processing: Glyph, done: Glyph) {
        listeningGlyph = listening
        processingGlyph = processing
        doneGlyph = done
        overlay?.setGlyphs(listening: listening, processing: processing, done: done)
    }

    /// Update the overlay glyph size, SF Symbol tint, and pill style live.
    func setGlyphStyle(size: CGFloat, symbolColor: Color, pillColor: Color, pillPadding: CGFloat) {
        glyphSize = size
        self.symbolColor = symbolColor
        self.pillColor = pillColor
        self.pillPadding = pillPadding
        overlay?.setStyle(size: size, symbolColor: symbolColor, pillColor: pillColor, pillPadding: pillPadding)
    }

    /// Flash the overlay through all three stages so the user can preview their
    /// glyph choices without dictating. No-op if the overlay is disabled.
    func previewGlyphs() {
        guard let overlay else { return }
        // Preview on the display holding the Settings window (it's focused —
        // the user just clicked the button), not wherever the last dictation was.
        overlay.setFocusPoint(FocusTarget.capture().windowCenter)
        overlay.show(.recording)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { overlay.show(.transcribing) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { overlay.finish() }
    }

    // MARK: - Hotkey gestures
    //
    // Gestures on the push-to-talk key:
    //   • Hold → record while held, transcribe on release (push-to-talk).
    //   • Double-tap → lock into hands-free dictation; press again to stop.
    // A *short* tap is too brief to be speech, so its clip is thrown away; the
    // pill just stays up briefly to see if a second tap follows. A real hold
    // transcribes on release.

    private func handlePress() {
        // Ignore presses until the model is ready.
        if case .loading = status { return }

        // A new press during the tail ends the previous clip now, so it isn't
        // lost when this press takes over the mic.
        flushPendingTail()

        if isLocked {
            // Press-to-stop while locked.
            ignoreNextRelease = true
            finishLocked()
            return
        }

        if awaitingSecondTap {
            // Second tap → enter hands-free locked mode.
            awaitingSecondTap = false
            cancelSecondTapTimeout()
            ignoreNextRelease = true
            enterLocked()
            return
        }

        // Normal press → begin a (tentative) push-to-talk recording.
        startCapture()
        pressTime = Date()
    }

    private func handleRelease() {
        if ignoreNextRelease {
            ignoreNextRelease = false
            return
        }
        if isLocked { return }
        guard status == .recording else {
            if pendingTail == nil { _ = capture.stop() }
            return
        }

        let dwell = pressTime.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude

        if dwell < shortTapDwell {
            _ = capture.stop()
            guard doubleTapLockEnabled else {
                settleAfterDiscard()
                return
            }
            // Possibly the first tap of a double-tap. Wait a moment for a second
            // one. Keep the pill up during the wait so it stays continuous into lock.
            status = .idle
            awaitingSecondTap = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.awaitingSecondTap = false
                self.settleAfterDiscard()
            }
            secondTapTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
        } else {
            // Normal push-to-talk.
            finishCaptureAfterTail()
        }
    }

    private func handleOtherKeyPressed() {
        guard status == .recording, !isLocked, let pressTime,
              Date().timeIntervalSince(pressTime) < chordCancelWindow else { return }
        _ = capture.stop()
        settleAfterDiscard()
    }

    // MARK: - Recording helpers

    private func startCapture() {
        // Lock the exact focus target now, at press time. On release we route the
        // text back to this precise window even if focus wandered while you talked.
        focusTarget = FocusTarget.capture()
        // Same press-time snapshot picks which display the cue appears on.
        overlay?.setFocusPoint(focusTarget?.windowCenter)
        do {
            try capture.start()
            status = .recording
            overlay?.show(.recording)
        } catch {
            log("capture failed: \(error)")
            settleAfterDiscard()
        }
    }

    /// Back to rest after dropping a clip, unless an earlier one is still
    /// transcribing, which is then what the overlay should show.
    private func settleAfterDiscard() {
        if activeTranscription != nil {
            status = .transcribing
            overlay?.show(.transcribing)
        } else {
            status = .idle
            overlay?.hide()
        }
    }

    private func enterLocked() {
        startCapture()
        if status == .recording {
            isLocked = true
        }
    }

    private func finishLocked() {
        isLocked = false
        finishCaptureAfterTail()
    }

    /// Show processing right away, but keep the mic open through the tail.
    private func finishCaptureAfterTail() {
        status = .transcribing
        overlay?.show(.transcribing)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingTail = nil
            self.transcribeAndInject(self.capture.stop())
        }
        pendingTail = work
        DispatchQueue.main.asyncAfter(deadline: .now() + postReleaseTail, execute: work)
    }

    private func flushPendingTail() {
        guard let work = pendingTail else { return }
        work.cancel()
        pendingTail = nil
        transcribeAndInject(capture.stop())
    }

    private func cancelSecondTapTimeout() {
        secondTapTimeout?.cancel()
        secondTapTimeout = nil
    }

    private func transcribeAndInject(_ samples: [Float]) {
        // Whatever was said into a password field stays out of the transcript,
        // the progress panel, history, and the debug WAV.
        if focusTarget?.isSecure == true {
            log("dictation started in a secure field; discarded")
            settleAfterDiscard()
            return
        }
        if dumpWav, !samples.isEmpty {
            try? WAVWriter.write(samples: samples, sampleRate: 16_000, to: "/tmp/ama-last.wav")
        }
        guard !samples.isEmpty else {
            settleAfterDiscard()
            return
        }
        status = .transcribing
        overlay?.show(.transcribing)

        let transcription = UUID()
        activeTranscription = transcription
        let earlierTranscription = lastTranscription

        let transcriber = self.transcriber
        let style = writingStyle
        let sysPrompt = cleanupSystemPrompt
        let corrections = cleanupCorrections
        // Forward the engine's live progress to the main-window panel. Called
        // from a background thread, so hop to the main actor to publish.
        let onProgress: @Sendable (TranscriptionProgressInfo) -> Void = { [weak self] info in
            Task { @MainActor in self?.progressInfo = info }
        }
        // Use the app captured when dictation *started* (not whatever is frontmost
        // now) so cleanup adapts to the real target — and skip cleanup entirely in
        // code/terminal apps.
        let target = self.focusTarget
        let appContext = AppContext.from(target?.app)
        let doCleanup = cleanupEnabled && !appContext.category.skipsCleanup
        // Run transcription OFF the main actor. As a main-actor Task it could sit
        // unscheduled for tens of seconds even with the app idle; the ANE work is
        // off-main anyway, so only the final text-insert needs the main actor.
        lastTranscription = Task.detached(priority: .userInitiated) {
            await Self.wait(for: earlierTranscription, atMost: Self.transcriptionQueueLimit)
            await MainActor.run { self.progressInfo = TranscriptionProgressInfo() }   // reset the panel for this run
            do {
                let rawText = try await transcriber.transcribe(samples, onProgress: onProgress)
                // The corrections/shell rules are deterministic, so they run on
                // every dictation, even in Terminal where the AI pass is skipped.
                var cleaned = TextCleaner.applyRules(rawText, corrections)
                if doCleanup, !rawText.isEmpty {
                    // Best-effort: TextCleaner streams with its own inactivity
                    // watchdog, so a stalled ANE falls back to the raw transcript
                    // while a legitimately long dictation still cleans fully.
                    cleaned = await TextCleaner.clean(rawText, systemPrompt: sysPrompt, profile: style, context: appContext.promptContext, corrections: corrections)
                }
                let finalText = cleaned
                if !finalText.isEmpty {
                    await self.injectRestoringFocus(finalText, to: target)
                }
                await MainActor.run {
                    if !finalText.isEmpty {
                        self.lastTranscript = finalText
                        self.history?.add(finalText, raw: rawText)
                    }
                    if self.endTranscription(transcription) {
                        self.overlay?.finish()
                        self.status = .idle
                    }
                }
            } catch {
                await MainActor.run {
                    self.log("transcription failed: \(error)")
                    if self.endTranscription(transcription) {
                        self.overlay?.hide()
                        self.status = .idle
                    }
                }
            }
        }
    }

    /// True if this was the newest clip and nothing has started since, so the
    /// session can go back to idle.
    private func endTranscription(_ transcription: UUID) -> Bool {
        guard activeTranscription == transcription else { return false }
        activeTranscription = nil
        return status == .transcribing && pendingTail == nil
    }

    /// Wait for `earlier` to finish, but no longer than `seconds`.
    private nonisolated static func wait(for earlier: Task<Void, Never>?, atMost seconds: TimeInterval) async {
        guard let earlier else { return }
        let (finished, continuation) = AsyncStream.makeStream(of: Void.self)
        Task { await earlier.value; continuation.finish() }
        Task { try? await Task.sleep(for: .seconds(seconds)); continuation.finish() }
        for await _ in finished {}
    }

    /// Inject `text` into the exact window that had focus when dictation began.
    /// If that window still holds focus, type immediately. Otherwise raise the
    /// captured window, restore focus to it, and give it a beat to become key
    /// before posting keystrokes so they can't race the switch into the wrong
    /// window (e.g. another Terminal running a different Claude Code session).
    private func injectRestoringFocus(_ text: String, to target: FocusTarget?) async {
        guard let target, let app = target.app, !app.isTerminated else {
            typeUnlessSecure(text)
            return
        }
        if target.isStillFocused() {
            typeUnlessSecure(text)
            return
        }
        target.restore()
        try? await Task.sleep(for: .milliseconds(120))
        typeUnlessSecure(text)
    }

    /// Checked right before typing because focus can land on a password field
    /// after the press: a click during transcription, or a restore that missed.
    private func typeUnlessSecure(_ text: String) {
        guard !FocusTarget.secureFieldIsFocused() else {
            log("a secure field has focus; transcript not typed")
            return
        }
        TextInjector.inject(text)
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

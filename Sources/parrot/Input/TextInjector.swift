import CoreGraphics
import Foundation

/// Posts a string of text at the current cursor location by synthesizing
/// keyboard events with `CGEventKeyboardSetUnicodeString`. Works in nearly
/// every text field on macOS; some Electron apps and secure password fields
/// can drop characters (platform constraint).
enum TextInjector {
    /// Tags our synthetic keystrokes so `HotkeyMonitor` can tell them from real
    /// ones. Otherwise a dictation still typing would cancel the next one.
    static let eventMarker: Int64 = 0x414D41

    /// Inject the given text at the current cursor location.
    /// Splits long strings into chunks because the underlying API has a
    /// per-event character limit (~20 chars).
    static func inject(_ text: String) {
        guard !text.isEmpty else { return }

        // A raw "\n" in the Unicode string is dropped by many apps, so multi-line
        // output (lists, emails) mashes together. Split on newlines and press the
        // Return key between lines instead.
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            if i > 0 { postReturn() }
            injectLine(line)
        }
    }

    private static func injectLine(_ line: String) {
        guard !line.isEmpty else { return }
        for var chunk in chunks(of: line) {
            postChunk(&chunk)
        }
    }

    /// Split into chunks of at most `limit` UTF-16 units, only at character
    /// boundaries. Cutting at a fixed offset can halve an emoji's surrogate pair
    /// and type garbage. A single character over the limit (rare: long combining
    /// sequences) splits between its scalars, which never halves a pair.
    static func chunks(of line: String, limit: Int = 20) -> [[UniChar]] {
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        func add(_ units: [UniChar]) {
            if current.count + units.count > limit, !current.isEmpty {
                chunks.append(current)
                current = []
            }
            current += units
        }
        for character in line {
            let units = Array(String(character).utf16)
            if units.count <= limit {
                add(units)
            } else {
                for scalar in character.unicodeScalars {
                    add(Array(String(scalar).utf16))
                }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func postReturn() {
        // 0x24 = kVK_Return.
        post(CGEvent(keyboardEventSource: nil, virtualKey: 0x24, keyDown: true))
        post(CGEvent(keyboardEventSource: nil, virtualKey: 0x24, keyDown: false))
    }

    private static func post(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: eventMarker)
        event?.post(tap: .cgSessionEventTap)
    }

    private static func postChunk(_ chunk: inout [UniChar]) {
        let length = chunk.count
        guard length > 0 else { return }

        let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
        down?.keyboardSetUnicodeString(stringLength: length, unicodeString: &chunk)
        post(down)

        let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
        up?.keyboardSetUnicodeString(stringLength: length, unicodeString: &chunk)
        post(up)
    }
}

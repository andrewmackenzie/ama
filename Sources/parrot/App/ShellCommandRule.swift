import Foundation

/// A `shell: becky` line in the word corrections turns any dictation that
/// starts with "Becky" into a shell command (`becky` is an alias in Andrew's
/// .zshrc that runs Claude Code in the rebecca repo). The transcriber writes
/// "Becky, what is Jason's email?", which zsh can't run: the alias is
/// lowercase, "Becky," isn't the alias name, and the apostrophe opens a quote
/// that never closes. So rewrite it to `becky what is Jasons email`.
enum ShellCommandRule {
    /// Characters kept after the trigger, besides letters, digits and spaces.
    /// None of them means anything to bash or zsh mid-word.
    private static let safePunctuation = Set(".,-_@/:+%")
    /// Apostrophes are deleted rather than spaced out, so "Jason's" stays one word.
    private static let apostrophes = Set("'\u{2018}\u{2019}`")

    /// `text` rewritten as a shell-safe `<trigger> ...` command, or unchanged
    /// if it doesn't start with the (lowercase) trigger word.
    static func apply(_ text: String, trigger: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(trigger) else { return text }
        let rest = trimmed.dropFirst(trigger.count)
        // "Beckyville" or "Becky's car" is an ordinary sentence, not the trigger.
        if let next = rest.first, next.isLetter || next.isNumber || apostrophes.contains(next) { return text }

        var safeRest = ""
        for character in rest {
            if apostrophes.contains(character) { continue }
            if character.isLetter || character.isNumber || safePunctuation.contains(character) {
                safeRest.append(character)
            } else {
                safeRest.append(" ")
            }
        }
        let words = safeRest.split(separator: " ")
        // Punctuation the transcriber puts right after the trigger ("Becky, ...").
        let promptWords = words.drop { $0.allSatisfy { safePunctuation.contains($0) } }
        return ([trigger] + promptWords.map(String.init)).joined(separator: " ")
    }
}

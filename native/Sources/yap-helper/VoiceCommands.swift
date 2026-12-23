import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A user-configurable trailing spoken command (e.g. saying "send message" at the end of a
/// dictation strips the trigger phrase and presses Return automatically).
struct VoiceCommandRule: Codable, Equatable, Identifiable, Sendable {
    enum Action: String, Codable, CaseIterable, Sendable {
        case pressReturn = "return"
        case pressCmdReturn = "cmd_return"
        case undo = "undo"
        case copy = "copy"
        case selectAll = "select_all"
        case clearField = "clear_field"
        case keyCombo = "shortcut"
        /// Fires the `voice.command` event hook (off the main thread, after the paste). No keys.
        case hook = "hook"

        var label: String {
            switch self {
            case .pressReturn: return "Press Return (Send)"
            case .pressCmdReturn: return "Press ⌘Return (Submit)"
            case .undo: return "Undo (⌘Z)"
            case .copy: return "Copy (⌘C)"
            case .selectAll: return "Select All (⌘A)"
            case .clearField: return "Clear Field (⌘A + ⌫)"
            case .keyCombo: return "Custom Shortcut"
            case .hook: return "Run Event Hook"
            }
        }

        var hudTitle: String {
            switch self {
            case .pressReturn: return "Sent"
            case .pressCmdReturn: return "Submitted"
            case .undo: return "Undo"
            case .copy: return "Copied"
            case .selectAll: return "Selected All"
            case .clearField: return "Cleared"
            case .keyCombo: return "Ran Shortcut"
            case .hook: return "Sent to Hook"
            }
        }

        var hudSymbol: String {
            switch self {
            case .pressReturn, .pressCmdReturn: return "paperplane.fill"
            case .undo: return "arrow.uturn.backward"
            case .copy: return "doc.on.doc"
            case .selectAll: return "selection.pin.in.out"
            case .clearField: return "delete.left"
            case .keyCombo: return "command"
            case .hook: return "bolt.horizontal"
            }
        }

        /// True when this action submits/sends the input (suppresses trailing space after pasted text).
        var suppressesTrailingSpace: Bool {
            switch self {
            case .pressReturn, .pressCmdReturn, .keyCombo: return true
            case .undo, .copy, .selectAll, .clearField, .hook: return false
            }
        }
    }

    var id: String
    var phrase: String
    var action: Action
    var shortcut: String?
    var enabled: Bool

    init(
        id: String = UUID().uuidString.lowercased(),
        phrase: String,
        action: Action,
        shortcut: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.phrase = phrase
        self.action = action
        self.shortcut = shortcut
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        phrase = try c.decodeIfPresent(String.self, forKey: .phrase) ?? ""
        action = try c.decodeIfPresent(Action.self, forKey: .action) ?? .pressReturn
        shortcut = try c.decodeIfPresent(String.self, forKey: .shortcut)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    static let defaults: [VoiceCommandRule] = [
        VoiceCommandRule(
            id: "default-send-message",
            phrase: "send message",
            action: .pressReturn,
            enabled: true
        ),
        VoiceCommandRule(
            id: "default-submit-message",
            phrase: "submit message",
            action: .pressCmdReturn,
            enabled: true
        ),
    ]
}

/// Concrete action dispatched after pasting (or immediately for standalone voice commands).
struct PostPasteAction: Equatable, Sendable {
    let action: VoiceCommandRule.Action
    let shortcut: String?
    let phrase: String?

    init(action: VoiceCommandRule.Action, shortcut: String? = nil, phrase: String? = nil) {
        self.action = action
        self.shortcut = shortcut
        self.phrase = phrase
    }

    static let pressReturn = PostPasteAction(action: .pressReturn)

    /// True when dispatching this presses keys (everything except `.hook`).
    var sendsKeys: Bool { action != .hook }
}

/// Where the voice command of a take is to be found.
enum TakeVoiceCommand: Equatable, Sendable {
    /// At the end of the text, which is what the user said.
    case inText
    /// It was looked for in what the user said, before that was translated. The text is not what
    /// they said, so whatever it ends in is only text: it presses no keys and runs no hook.
    case decided(VoiceCommandRule?)

    /// What to paste, and the command to follow. Nothing is followed while `isSuppressed`.
    func split(_ text: String, rules: [VoiceCommandRule], isSuppressed: Bool) -> (body: String, rule: VoiceCommandRule?) {
        guard !isSuppressed else { return (text, nil) }
        switch self {
        case .inText:
            let match = VoiceCommandMatcher.match(in: text, rules: rules)
            return (match?.remainingText ?? text, match?.rule)
        case .decided(let rule):
            return (text, rule)
        }
    }
}

/// Matches enabled trailing `VoiceCommandRule` phrases at the end of a dictation take, stripping
/// the trigger phrase cleanly while preserving punctuation on the preceding sentence.
enum VoiceCommandMatcher {
    struct Match: Equatable, Sendable {
        let remainingText: String
        let rule: VoiceCommandRule
    }

    private static let compiledCacheLock = NSLock()
    private static var compiledCache: (rules: [VoiceCommandRule], entries: [(rule: VoiceCommandRule, regex: NSRegularExpression)])?

    private static func compiledEntries(for rules: [VoiceCommandRule]) -> [(rule: VoiceCommandRule, regex: NSRegularExpression)] {
        compiledCacheLock.lock()
        if let cached = compiledCache, cached.rules == rules {
            compiledCacheLock.unlock()
            return cached.entries
        }
        compiledCacheLock.unlock()

        // Prefer longer phrases first so specific triggers beat shorter suffixes.
        let candidates = rules
            .filter { $0.enabled }
            .map { (rule: $0, words: normalizedWords($0.phrase)) }
            .filter { !$0.words.isEmpty }
            .sorted {
                if $0.words.count != $1.words.count { return $0.words.count > $1.words.count }
                return $0.rule.phrase.count > $1.rule.phrase.count
            }
        let entries: [(rule: VoiceCommandRule, regex: NSRegularExpression)] = candidates.compactMap { candidate in
            let pattern = #"(?:^|[\s,.;:!?\-–—])"#
                + candidate.words.map { NSRegularExpression.escapedPattern(for: $0) }
                    .joined(separator: #"[\s,\-–—]+"#)
                + #"$"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (candidate.rule, regex)
        }

        compiledCacheLock.lock()
        compiledCache = (rules, entries)
        compiledCacheLock.unlock()
        return entries
    }

    static func match(in input: String, rules: [VoiceCommandRule]) -> Match? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Peel trailing sentence punctuation from the utterance when matching the trigger phrase.
        var endIdx = trimmed.endIndex
        while endIdx > trimmed.startIndex {
            let prev = trimmed.index(before: endIdx)
            if ".!?,;:".contains(trimmed[prev]) || trimmed[prev].isWhitespace {
                endIdx = prev
            } else {
                break
            }
        }
        guard endIdx > trimmed.startIndex else { return nil }
        let core = String(trimmed[..<endIdx])
        let askedAtTheEnd = trimmed[endIdx...].contains("?")

        for candidate in compiledEntries(for: rules) {
            guard let found = candidate.regex.firstMatch(in: core, range: NSRange(core.startIndex..., in: core)),
                  let matchRange = Range(found.range, in: core)
            else { continue }

            // Compute exact boundary before the matched phrase (preserving real sentence-ending
            // punctuation `.!?` on the preceding text, while stripping trailing glue `,;:- `).
            var cutEnd = matchRange.lowerBound
            let matchedSlice = core[matchRange]
            if let firstChar = matchedSlice.first, ".!?".contains(firstChar) {
                cutEnd = core.index(after: matchRange.lowerBound)
            }
            var remaining = String(core[..<cutEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            while let last = remaining.last, ",;:-–—".contains(last) {
                remaining.removeLast()
                remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Said in one breath, the recognizer hangs the mark on the command: "Can you check this,
            // send message?" The "?" belongs to the question in front of it, when there is one.
            if askedAtTheEnd, let last = remaining.last, !".!?…\"”)".contains(last), Formatter.isDirectQuestion(remaining) {
                remaining.append("?")
            }
            return Match(remainingText: remaining, rule: candidate.rule)
        }
        return nil
    }

    static func isStandalonePrefix(_ input: String, rules: [VoiceCommandRule]) -> Bool {
        let words = normalizedWords(input)
        return !words.isEmpty && rules.contains { $0.enabled && normalizedWords($0.phrase).starts(with: words) }
    }

    private static func normalizedWords(_ phrase: String) -> [String] {
        phrase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace || ",.;:!?-–—".contains($0) })
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }
    }
}

/// Parses human-readable shortcut strings like `"cmd+return"`, `"cmd+shift+p"`, `"ctrl+c"`,
/// `"tab"`, `"escape"` into a macOS virtual key code and modifier flags for `CGEvent` dispatch.
enum ShortcutKeyParser {
    struct Keystroke: Equatable, Sendable {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    static func parse(_ raw: String?) -> Keystroke? {
        guard let raw else { return nil }
        let tokens = raw
            .lowercased()
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "⌥", with: "opt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        var flags: CGEventFlags = []
        var keyToken: String?
        for token in tokens {
            switch token {
            case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyToken = token
            }
        }
        guard let key = keyToken, let code = keyCode(for: key) else { return nil }
        return Keystroke(keyCode: code, flags: flags)
    }

    private static func keyCode(for token: String) -> CGKeyCode? {
        switch token {
        case "return", "enter", "↩", "⏎": return CGKeyCode(kVK_Return)
        case "tab", "⇥": return CGKeyCode(kVK_Tab)
        case "space": return CGKeyCode(kVK_Space)
        case "delete", "backspace", "⌫": return CGKeyCode(kVK_Delete)
        case "forwarddelete", "del", "⌦": return CGKeyCode(kVK_ForwardDelete)
        case "escape", "esc", "⎋": return CGKeyCode(kVK_Escape)
        case "up", "↑": return CGKeyCode(kVK_UpArrow)
        case "down", "↓": return CGKeyCode(kVK_DownArrow)
        case "left", "←": return CGKeyCode(kVK_LeftArrow)
        case "right", "→": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        default: return nil
        }
    }
}

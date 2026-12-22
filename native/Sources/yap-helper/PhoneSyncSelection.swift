import AppKit
import ApplicationServices

// Reach: a paired iPhone asks for the text selected on this Mac. It is read through accessibility
// alone: nothing is copied, no key is pressed, and the clipboard is neither read nor written.
// Passwords, codes, keys and card numbers stay here, and nothing selected is ever logged.

// MARK: - Wire types

/// Why no text was sent.
enum PhoneSyncSelectionDecline: String, Codable, CaseIterable, Sendable {
    /// Nothing is selected, or nothing has keyboard focus.
    case empty
    /// A password field, an app holding secure keyboard entry, or an element that will not say
    /// what it is and so could be one.
    case secureField
    /// Yap has no Accessibility access. It is never asked for on an iPhone's behalf.
    case noAccessibility
    /// A password manager, or an app the user excluded.
    case blockedApp
    /// The selection looks like a password, a key, a one-time code or a card number.
    case sensitiveText
    case screenLocked
    /// Yap is switched off on this Mac.
    case paused
    /// "Read the words on screen" is off.
    case disabled
    /// The selection is in Yap's own window and the Ambient Vault is on.
    case vaultLocked
}

/// `GET /v1/remote/selection` reply, always 200 for a paired iPhone: declining is an answer.
struct PhoneSyncRemoteSelectionResponse: Codable, Equatable, Sendable {
    /// There is text. The same as `text != nil`.
    var ok: Bool
    var text: String?
    var sourceMacName: String
    /// The characters in `text`, so 0 without one. How long a refused selection was is not said.
    var charCount: Int
    /// More was selected than `text` holds.
    var truncated: Bool
    /// Seconds since 1970.
    var capturedAt: TimeInterval
    /// A `PhoneSyncSelectionDecline`. Nil when there is text.
    var reason: String?

    /// Writes `text` and `reason` as `null` rather than leaving them out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(text, forKey: .text)
        try c.encode(sourceMacName, forKey: .sourceMacName)
        try c.encode(charCount, forKey: .charCount)
        try c.encode(truncated, forKey: .truncated)
        try c.encode(capturedAt, forKey: .capturedAt)
        try c.encode(reason, forKey: .reason)
    }
}

// MARK: - What is asked of this Mac

/// The element that has keyboard focus.
struct PhoneSyncSelectionElement {
    var focus: PhoneSyncPasteElement
    var parentRole: String?
    var parentSubrole: String?
    /// `AXProtectedContent`, on the element or its parent.
    var protected = false
    /// Reads the start of the selected text, `PhoneSyncSelection.maxFetch` of it at most. Called
    /// only once everything else about the element has passed.
    var selectedText: @MainActor () -> ScreenContext.SelectionPrefix?
}

/// Everything Reach asks this Mac, each question put only once the one before it passed.
struct PhoneSyncSelectionEnvironment {
    var sessionUnlocked: @MainActor () -> Bool
    var accessibilityTrusted: @MainActor () -> Bool
    var frontmostApp: @MainActor () -> PhoneSyncPasteApp?
    var focusedElement: @MainActor (PhoneSyncPasteApp) -> PhoneSyncSelectionElement?

    /// A Mac with nothing to read.
    static var nowhere: PhoneSyncSelectionEnvironment {
        PhoneSyncSelectionEnvironment(
            sessionUnlocked: { false }, accessibilityTrusted: { false }, frontmostApp: { nil },
            focusedElement: { _ in nil })
    }

    /// This Mac as it is right now.
    static func live() -> PhoneSyncSelectionEnvironment {
        let probe = PhoneSyncPasteProbe()
        return PhoneSyncSelectionEnvironment(
            sessionUnlocked: {
                PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any])
            },
            // Only looks. `AXIsProcessTrustedWithOptions` is the one that can show a prompt.
            accessibilityTrusted: { AXIsProcessTrusted() },
            frontmostApp: {
                NSWorkspace.shared.frontmostApplication.map {
                    PhoneSyncPasteApp(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            focusedElement: { front in
                guard let (element, description) = probe.focus(front: front) else { return nil }
                // Without a role nothing is read, so an app that is hung is asked nothing more.
                guard let element, description.role?.isEmpty == false else {
                    return PhoneSyncSelectionElement(focus: description, selectedText: { nil })
                }
                var result = PhoneSyncSelectionElement(
                    focus: description,
                    selectedText: {
                        ScreenContext.selectedPrefix(.live(element), maxLength: PhoneSyncSelection.maxFetch)
                    })
                result.protected = ScreenContext.attribute(element, "AXProtectedContent") as? Bool == true
                if let parent = ScreenContext.element(element, kAXParentAttribute) {
                    AXUIElementSetMessagingTimeout(parent, 0.3)
                    let values = ScreenContext.attributes(
                        parent, [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent"])
                    result.parentRole = values[0] as? String
                    result.parentSubrole = values[1] as? String
                    if values[2] as? Bool == true { result.protected = true }
                }
                return result
            })
    }
}

// MARK: - Decision

enum PhoneSyncSelection {
    static let maxCharacters = 500
    /// A character can be any number of combining marks, so bytes are capped as well.
    static let maxBytes = 8_000
    /// How far past the cut a selection is searched for secrets, so that one the cut runs through
    /// is found and its first half is not sent.
    static let secretMargin = 2_000
    /// UTF-16 units asked of the other app, whatever the size of the selection.
    static let maxFetch = maxCharacters + secretMargin
    /// Characters at the end of a clipped read that are never sent, not counting blanks and dashes:
    /// a secret cut in two there does not look like one. It only comes into play when blank space
    /// or emoji use up most of the read.
    static let clippedTail = 200

    enum Outcome: Equatable {
        case text(String, truncated: Bool)
        case declined(PhoneSyncSelectionDecline)
        /// Nothing found, but the app is still describing itself: worth another look shortly.
        case settling
    }

    /// The selected text, or why not, asked in a fixed order. The first check to fail answers, and
    /// the checks after it are never made. All in one turn of the main thread: Yap's own window can
    /// only be read there, and a switch flipped on this Mac cannot fall between two checks.
    @MainActor
    static func read(
        config: Config, vaultLocked: Bool, environment: PhoneSyncSelectionEnvironment
    ) -> Outcome {
        guard !config.paused else { return .declined(.paused) }
        guard config.screenContext else { return .declined(.disabled) }
        guard environment.sessionUnlocked() else { return .declined(.screenLocked) }
        guard environment.accessibilityTrusted() else { return .declined(.noAccessibility) }
        guard let front = environment.frontmostApp() else { return .declined(.empty) }
        if let refusal = refusal(of: front, config: config, vaultLocked: vaultLocked) { return .declined(refusal) }
        guard let element = environment.focusedElement(front) else { return .declined(.empty) }
        // A floating panel can hold the focus over another app's window.
        if let owner = element.focus.owner,
           let refusal = refusal(of: owner, config: config, vaultLocked: vaultLocked)
        {
            return .declined(refusal)
        }
        guard !isSecure(element) else { return .declined(.secureField) }
        guard element.focus.role?.isEmpty == false else {
            return element.focus.settling ? .settling : .declined(.secureField)
        }
        let outcome = outcome(for: element.selectedText())
        return outcome == .declined(.empty) && element.focus.settling ? .settling : outcome
    }

    private static func refusal(
        of app: PhoneSyncPasteApp, config: Config, vaultLocked: Bool
    ) -> PhoneSyncSelectionDecline? {
        if isBlocked(app, excluded: config.ambientExcludedApps) { return .blockedApp }
        // Yap's own window may be showing what the vault keeps, unlocked for whoever is at this Mac.
        if vaultLocked, app.pid == getpid() { return .vaultLocked }
        return nil
    }

    /// Parts of the bundle identifiers of password managers, for the helpers and builds that the
    /// list every other feature uses does not name.
    private static let passwordManagerMarks = [
        "1password", "onepassword", "bitwarden", "dashlane", "keepass", "lastpass", "enpass", "nordpass",
        "protonpass", "proton.pass", "strongbox", "keychain", "com.apple.passwords",
    ]
    private static let passwordManagerNames: Set<String> = [
        "1password", "keychain access", "passwords", "bitwarden", "dashlane", "keepassxc", "lastpass", "enpass",
        "nordpass", "proton pass", "strongbox",
    ]

    static func isBlocked(_ app: PhoneSyncPasteApp, excluded: [String] = []) -> Bool {
        if LylaControlPrivacy.isExcludedApp(bundleID: app.bundleID, extraExcluded: excluded) { return true }
        if let id = app.bundleID?.lowercased(), passwordManagerMarks.contains(where: id.contains) { return true }
        return app.name.map { passwordManagerNames.contains($0.lowercased()) } ?? false
    }

    static func isSecure(_ element: PhoneSyncSelectionElement) -> Bool {
        if element.protected || PhoneSyncPasteTarget.isSecure(element.focus) { return true }
        return [element.focus.role, element.focus.subrole, element.parentRole, element.parentSubrole].contains {
            guard let kind = $0?.lowercased() else { return false }
            return kind.contains("secure") || kind.contains("password")
        }
    }

    /// What may be sent of a selection: trimmed, without control characters, and capped.
    static func outcome(for selection: ScreenContext.SelectionPrefix?) -> Outcome {
        guard let selection else { return .declined(.empty) }
        // Where an image is selected the text has an object replacement character.
        let text = PhoneSyncText.pasteable(selection.text.replacingOccurrences(of: "\u{FFFC}", with: ""))
        guard !text.isEmpty else { return .declined(.empty) }
        // The selection as it was read, before anything is taken out of it.
        guard !PhoneSyncSecrets.isSensitive(selection.text, within: maxCharacters + secretMargin),
            !(selection.clipped && PhoneSyncSecrets.endsInsideCardNumber(text))
        else { return .declined(.sensitiveText) }
        let sendable = selection.clipped ? withoutTail(text) : text[...]
        let capped = PhoneSyncText.truncated(String(sendable.prefix(maxCharacters)), utf8Bytes: maxBytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !capped.isEmpty else { return .declined(.empty) }
        // And again as the iPhone would get it, cleaned and cut.
        if PhoneSyncSecrets.isSensitive(capped) || (capped != text && PhoneSyncSecrets.endsInsideCardNumber(capped)) {
            return .declined(.sensitiveText)
        }
        return .text(capped, truncated: selection.clipped || capped != text)
    }

    /// Without the last `clippedTail` characters that are more than padding. Padding is not counted,
    /// or enough of it would use up the tail and leave the first half of a number to be sent.
    private static func withoutTail(_ text: String) -> Substring {
        var end = text.endIndex
        var held = 0
        while held < clippedTail, end > text.startIndex {
            end = text.index(before: end)
            if !text[end].unicodeScalars.allSatisfy(PhoneSyncSecrets.isPadding) { held += 1 }
        }
        return text[..<end]
    }
}

// MARK: - Secrets

/// Text that is plainly a password, a key, a one-time code or a card number. Refusing something
/// harmless costs a copy and paste; sending a secret cannot be undone, so doubt refuses.
enum PhoneSyncSecrets {
    /// Looks at the first `limit` characters, not counting repeated whitespace: however far apart
    /// the halves of a number are, both are seen. An invisible character may be inside a secret or
    /// between a word and the secret after it, so the text is looked at both ways.
    static func isSensitive(_ raw: String, within limit: Int = .max) -> Bool {
        let joined = String(plain(raw).prefix(limit))
        let split = String(plain(raw, invisibleAsSpace: true).prefix(limit))
        return (joined == split ? [joined] : [joined, split]).contains { text in
            isOneTimeCode(text) || patterns.contains { matches($0, text) } || hasCardNumber(text)
        }
    }

    /// Whether text that was cut off ends in what could be the start of a card number: 7 to 18
    /// digits, so that 1 to 6 more would complete one, grouped the way `hasCardNumber` reads them.
    static func endsInsideCardNumber(_ raw: String) -> Bool {
        // A cut through a digit that takes two UTF-16 units leaves a replacement character.
        let run = plain(raw).unicodeScalars.reversed().prefix {
            ("0"..."9").contains($0) || $0 == " " || $0 == "-" || $0 == "\u{FFFD}"
        }
        let groups = String(String.UnicodeScalarView(run.reversed())).split { !("0"..."9").contains($0) }
        // Back from the cut. Only the group it runs through may be shorter than three digits.
        var digits = 0
        for (index, group) in groups.reversed().enumerated() {
            if index > 0, group.count < 3 { break }
            digits += group.count
            if digits > 18 { break }
            if digits >= 7, group.first != "0", group.first != "1" { return true }
        }
        return false
    }

    /// What can be between the digits of a number without ending it.
    static func isPadding(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return true }
        switch scalar.properties.generalCategory {
        case .format, .dashPunctuation: return true
        default: return false
        }
    }

    /// What is not sent, or cannot be seen in what is: control and format characters, and the mark
    /// that stands for an image.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format: return true
        default: return scalar == "\u{FFFC}"
        }
    }

    /// ASCII digits and hyphens in place of their look-alikes, one space for any run of whitespace
    /// or line breaks, and no invisible characters, so that how a number was typeset does not matter.
    /// Whitespace comes first: some of it, such as a vertical tab, is a control character as well.
    private static func plain(_ raw: String, invisibleAsSpace: Bool = false) -> String {
        var out = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || (invisibleAsSpace && isInvisible(scalar)) {
                if out.last != " " { out.append(" ") }
                continue
            }
            if isInvisible(scalar) { continue }
            switch scalar.properties.generalCategory {
            case .dashPunctuation: out.append("-")
            case .decimalNumber:
                out.append(contentsOf: String(Int(scalar.properties.numericValue ?? 0)).unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let patterns = [
        // OpenAI, Anthropic and Stripe.
        #"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{6,}"#,
        #"(?<![A-Za-z0-9])(?:sk|rk|pk|whsec)_[A-Za-z0-9_]{8,}"#,
        // GitHub, GitLab, npm, Hugging Face, Slack.
        #"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{4,}"#,
        #"(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{4,}"#,
        #"(?<![A-Za-z0-9])glpat-[A-Za-z0-9_-]{8,}"#,
        #"(?<![A-Za-z0-9])(?:npm|hf)_[A-Za-z0-9]{16,}"#,
        #"(?<![A-Za-z0-9])xox[a-z]-[A-Za-z0-9-]{8,}"#,
        #"(?<![A-Za-z0-9])xapp-[A-Za-z0-9-]{8,}"#,
        // AWS and Google.
        #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{12,}"#,
        #"(?<![A-Za-z0-9])AIza[A-Za-z0-9_-]{20,}"#,
        #"(?<![A-Za-z0-9])ya29\.[A-Za-z0-9_-]{10,}"#,
        // A JWT: `{"` in base64url.
        #"(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{6,}"#,
        // PEM. The dashes are plain hyphens by now, whatever the page made of them.
        #"-{3}\s?(?:BEGIN|END)\b"#,
        // HTTP credentials of any length.
        #"(?i)\bbearer\s+\S+"#,
        #"(?i)\bbasic\s+[A-Za-z0-9+/=]{6,}"#,
        #"(?i)\bauthorization["']?\s*[:=]\s*\S"#,
        // `password: hunter2`, `DB_PASSWORD=…`, `API_SECRET_KEY=…`, and so the `password: String`
        // of a program too. Whatever comes before the word does not matter.
        #"(?i)(?:password|passwd|passcode|passphrase|pwd|secret|token|(?:api|private|auth|access|signing|encryption)[ _-]?key)(?:[ _-]?key|[_-][a-z0-9_-]*)?["'\]]*\s*[:=]\s*\S"#,
        // `AUTH_PASS=…`, but not a compass or a bypass.
        #"(?i)(?<![a-z0-9])pass["'\]]*\s*[:=]\s*\S"#,
        // A one-time code with the words that go with one, on either side of it.
        codeWords + #"[\s\S]{0,40}?"# + codeDigits,
        codeDigits + #"[\s\S]{0,40}?"# + codeWords,
        // Any code or PIN right beside its digits, whatever it is for: an error code is refused too.
        #"(?i)\b(?:codes?|pins?|cvv2?|cvc)(?:\s+(?:code|number))?(?:\s+(?:is|was|are)\b)?[\s:=#"'“‘*(\[<-]{0,10}"#
            + codeDigitGroups,
        codeDigits + #"(?i)\s+(?:(?:is|as)\s+(?:your|the)\b[^.\n]{0,40}|(?:[\w-]+\s+){0,2})\b(?:code|pin)\b"#,
        // Google's.
        #"(?i)(?<![a-z0-9])g-[0-9]{4,8}(?![a-z0-9])"#,
        // A password inside an address.
        #"(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#,
    ]

    /// 4 to 8 digits, together or in the halves they are often shown in.
    private static let codeDigits = #"(?<![A-Za-z0-9])"# + codeDigitGroups
    private static let codeDigitGroups =
        #"(?:[0-9]{4,8}|[0-9]{2,4}[ -]{1,3}[0-9]{2,4}|[0-9](?:[ -]{1,3}[0-9]){3,7})(?![A-Za-z0-9])"#

    /// What a message calls the one-time code it brings.
    private static let codeWords =
        #"(?i)\b(?:t?otp|2fa|mfa|two[\s-]?(?:factor|step)|one[\s-]?time|pass[\s-]?code|"#
        + #"(?:verification|security|authentication|authorization|confirmation|activation|access|auth|"#
        + #"log[\s-]?in|sign[\s-]?in|sms|recovery|backup|reset)[\s_-]+(?:code|pin|number))\b"#

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 4 to 8 digits and nothing else, together or in the halves they are often shown in.
    private static func isOneTimeCode(_ text: String) -> Bool {
        matches("^(?:G-)?" + codeDigitGroups + "$", text)
    }

    /// 13 to 19 digits that pass the Luhn check, in one piece or in groups, on one line or
    /// several, anywhere in the text.
    /// Every row of groups is tried, so a phone number before the card does not hide it. Only
    /// the last group of a card is ever shorter than three digits; others are a table of numbers.
    private static func hasCardNumber(_ text: String) -> Bool {
        var rest = text[...]
        while let run = rest.range(of: #"[0-9](?:[ -]*[0-9]){12,}"#, options: .regularExpression) {
            let groups = rest[run].split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            for first in groups.indices {
                var digits = ""
                for group in groups[first...] {
                    digits += group
                    if digits.count > 19 { break }
                    if digits.count >= 13, isCardNumber(digits) { return true }
                    if group.count < 3 { break }
                }
            }
            rest = rest[run.upperBound...]
        }
        return false
    }

    /// No card starts with 0 or 1, and a time in milliseconds does start with 1.
    private static func isCardNumber(_ digits: String) -> Bool {
        guard let first = digits.first, first != "0", first != "1" else { return false }
        var sum = 0
        for (index, byte) in digits.utf8.reversed().enumerated() {
            let digit = Int(byte) - 0x30
            let doubled = digit * 2
            sum += index.isMultiple(of: 2) ? digit : (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum.isMultiple(of: 10)
    }
}

// MARK: - The endpoint

extension PhoneSyncEngine {
    /// `GET /v1/remote/selection` from a paired iPhone.
    func remoteSelection() async -> PhoneSyncHTTPResponse {
        var outcome = PhoneSyncSelection.Outcome.settling
        for attempt in 1...PhoneSyncProtocol.pasteSettleAttempts {
            let vaultLocked = await host.remote.session().vaultLocked
            outcome = await MainActor.run {
                let config = host.readConfig()
                return PhoneSyncSelection.read(
                    config: config, vaultLocked: vaultLocked || config.ambientEncryptWithSecureEnclave,
                    environment: host.selectionEnvironment)
            }
            guard outcome == .settling, attempt < PhoneSyncProtocol.pasteSettleAttempts, !Task.isCancelled else { break }
            try? await Task.sleep(nanoseconds: UInt64(max(0, host.pasteSettleDelay) * 1_000_000_000))
        }

        var response = PhoneSyncRemoteSelectionResponse(
            ok: false, text: nil, sourceMacName: macName, charCount: 0, truncated: false,
            capturedAt: host.now().timeIntervalSince1970, reason: nil)
        switch outcome {
        case .text(let text, let truncated):
            response.ok = true
            response.text = text
            response.charCount = text.count
            response.truncated = truncated
        case .declined(let reason):
            response.reason = reason.rawValue
        case .settling:
            response.reason = PhoneSyncSelectionDecline.empty.rawValue
        }
        // A count or a reason. Never the text, and never which app it was in.
        Log.info("phone sync: remote selection (\(response.reason ?? "\(response.charCount) chars"))")
        return .json(200, response)
    }
}

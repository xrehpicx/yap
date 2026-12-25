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
    /// what it is and so could be one. Also when an app fails to answer about its selection.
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

/// What an element and everything it is in say that would make its text a secret.
struct PhoneSyncSelectionGuards: Equatable {
    /// The roles, subroles and titles of all of them.
    var kinds: [String] = []
    /// `AXProtectedContent`, on any of them.
    var protected = false

    /// Any of them is a password field, or is called one.
    var isSecure: Bool { protected || kinds.contains(where: Self.namesASecret) }

    static func namesASecret(_ kind: String) -> Bool {
        let kind = kind.lowercased()
        return kind.contains("secure") || kind.contains("password")
    }

    /// Elements looked at, the first one included. Text in a web page is often 30 deep.
    static let maxDepth = 64

    /// Looks at the element, at what that is in, and so on to the top, or until one is secure.
    ///
    /// Nil unless every question got an answer. That an element has no parent, or no such attribute,
    /// is an answer. A question that failed or timed out is not: it could have said "password". Nor is
    /// a way up that never gets to the top, because it is too long or leads back to itself.
    static func read(
        _ element: AXUIElement, ask: (AXUIElement, [String]) -> [ScreenContext.SelectionReader.Answer]
    ) -> PhoneSyncSelectionGuards? {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, "AXProtectedContent", kAXParentAttribute]
        var result = PhoneSyncSelectionGuards()
        var seen: [AXUIElement] = []
        var current = element
        while seen.count < maxDepth, !seen.contains(where: { CFEqual($0, current) }) {
            seen.append(current)
            let answers = ask(current, names)
            guard answers.count == names.count, answers.dropLast().allSatisfy(ScreenContext.isAnswered) else { return nil }
            result.kinds += answers[..<3].compactMap { $0.value as? String }
            if answers[3].value as? Bool == true { result.protected = true }
            // An app is not in anything.
            if result.isSecure || answers[0].value as? String == kAXApplicationRole { return result }
            guard ScreenContext.isAnswered(answers[4]) else { return nil }
            guard let parent = answers[4].value else { return result }
            guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            current = parent as! AXUIElement
        }
        return nil
    }
}

/// The element that has keyboard focus.
struct PhoneSyncSelectionElement {
    var focus: PhoneSyncPasteElement
    /// Nil when they could not all be read, and then nor is the text.
    var guards: PhoneSyncSelectionGuards?
    /// Reads the start of the selected text, `PhoneSyncSelection.maxFetch` of it at most. Called
    /// only once everything else about the element has passed. Throws when the app failed to answer.
    var selectedText: @MainActor () throws -> ScreenContext.SelectionPrefix?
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
                // For all of them together: an app that is slow is not asked for ever.
                let deadline = ProcessInfo.processInfo.systemUptime + 0.7
                return PhoneSyncSelectionElement(
                    focus: description,
                    guards: PhoneSyncSelectionGuards.read(element) { target, names in
                        guard ProcessInfo.processInfo.systemUptime < deadline else { return [] }
                        AXUIElementSetMessagingTimeout(target, 0.3)
                        return ScreenContext.answers(target, names)
                    },
                    selectedText: {
                        try ScreenContext.selectedPrefix(.live(element), maxLength: PhoneSyncSelection.maxFetch)
                    })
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

    /// What was read on the main thread, before anyone has looked for secrets in it.
    enum Reading: Equatable {
        /// `settling` when the app may not have described all of itself yet.
        case selection(ScreenContext.SelectionPrefix?, settling: Bool)
        case declined(PhoneSyncSelectionDecline)
        /// Not read, but the app is still describing itself: worth another look shortly. With what to
        /// answer if that was the last one.
        case settling(PhoneSyncSelectionDecline)
    }

    enum Outcome: Equatable, Sendable {
        case text(String, truncated: Bool)
        case declined(PhoneSyncSelectionDecline)
        case settling(PhoneSyncSelectionDecline)
    }

    /// The selection, or why not, asked in a fixed order. The first check to fail answers, and
    /// the checks after it are never made. All in one turn of the main thread: Yap's own window can
    /// only be read there, and a switch flipped on this Mac cannot fall between two checks.
    @MainActor
    static func read(
        config: Config, vaultLocked: Bool, environment: PhoneSyncSelectionEnvironment
    ) -> Reading {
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
        let settling = element.focus.settling
        // Without a role yet, nothing may have focus.
        guard element.focus.role?.isEmpty == false else { return settling ? .settling(.empty) : .declined(.secureField) }
        let unreadable = settling ? Reading.settling(.secureField) : .declined(.secureField)
        guard element.guards != nil else { return unreadable }
        do {
            return .selection(try element.selectedText(), settling: settling)
        } catch {
            return unreadable
        }
    }

    /// What may be sent of what was read. The text is searched for secrets away from the main
    /// thread, which has a menu bar and a keyboard to answer to.
    static func outcome(of reading: Reading) async -> Outcome {
        switch reading {
        case .settling(let reason): return .settling(reason)
        case .declined(let reason): return .declined(reason)
        case .selection(let selection, let settling):
            let found = await Task.detached(priority: .userInitiated) { outcome(for: selection) }.value
            return found == .declined(.empty) && settling ? .settling(.empty) : found
        }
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
        if MakimaControlPrivacy.isExcludedApp(bundleID: app.bundleID, extraExcluded: excluded) { return true }
        if let id = app.bundleID?.lowercased(), passwordManagerMarks.contains(where: id.contains) { return true }
        return app.name.map { passwordManagerNames.contains($0.lowercased()) } ?? false
    }

    static func isSecure(_ element: PhoneSyncSelectionElement) -> Bool {
        if element.guards?.isSecure == true || PhoneSyncPasteTarget.isSecure(element.focus) { return true }
        return [element.focus.role, element.focus.subrole].compactMap { $0 }
            .contains(where: PhoneSyncSelectionGuards.namesASecret)
    }

    /// What may be sent of a selection: trimmed, without control characters, and capped.
    static func outcome(for selection: ScreenContext.SelectionPrefix?) -> Outcome {
        guard let selection else { return .declined(.empty) }
        // Where an image is selected the text has an object replacement character.
        let text = PhoneSyncText.pasteable(selection.text.replacingOccurrences(of: "\u{FFFC}", with: ""))
        guard !text.isEmpty else { return .declined(.empty) }
        // The selection as it was read, before anything is taken out of it.
        guard !PhoneSyncSecrets.isSensitive(selection.text),
            !(selection.clipped && PhoneSyncSecrets.endsInsideCardNumber(selection.text))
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

// MARK: - The endpoint

extension PhoneSyncEngine {
    /// `GET /v1/remote/selection` from a paired iPhone.
    func remoteSelection() async -> PhoneSyncHTTPResponse {
        var outcome = PhoneSyncSelection.Outcome.settling(.empty)
        for attempt in 1...PhoneSyncProtocol.pasteSettleAttempts {
            let vaultLocked = await host.remote.session().vaultLocked
            let reading = await MainActor.run {
                let config = host.readConfig()
                return PhoneSyncSelection.read(
                    config: config, vaultLocked: vaultLocked || config.ambientEncryptWithSecureEnclave,
                    environment: host.selectionEnvironment)
            }
            outcome = await PhoneSyncSelection.outcome(of: reading)
            guard case .settling = outcome, attempt < PhoneSyncProtocol.pasteSettleAttempts, !Task.isCancelled else { break }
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
        case .declined(let reason), .settling(let reason):
            response.reason = reason.rawValue
        }
        // A count or a reason. Never the text, and never which app it was in.
        Log.info("phone sync: remote selection (\(response.reason ?? "\(response.charCount) chars"))")
        return .json(200, response)
    }
}

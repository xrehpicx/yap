import Foundation

/// A command is fixed at approval time. Recognized speech is never interpolated
/// into a command, argument, URL, environment variable or stdin payload.
struct MakimaTrigger: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable { case exact, semantic }
    enum Action: String, Codable, CaseIterable {
        case shortcut, app, url, narrateScreen, speak, shell

        var isNarration: Bool { self == .narrateScreen || self == .speak }

        var label: String {
            switch self {
            case .shortcut: return "Run Apple Shortcut"
            case .app: return "Open app"
            case .url: return "Open website"
            case .narrateScreen: return "Narrate screen"
            case .speak: return "Read text aloud"
            case .shell: return "Run shell command"
            }
        }

        var placeholder: String {
            switch self {
            case .shortcut: return "Shortcut name"
            case .app: return "App name, e.g. Calendar"
            case .url: return "https://example.com"
            case .narrateScreen: return ""
            case .speak: return "Text to read aloud"
            case .shell: return "/absolute/path/to/script"
            }
        }
    }

    var phrase = ""
    var mode: Mode = .exact
    var threshold = MakimaMatcher.defaultThreshold
    var requiresWake = false
    var action: Action = .shortcut
    var value = ""
    var speaker: MakimaSpeaker? = nil

    var isSingleWordLauncher: Bool {
        action == .app && mode == .exact && !requiresWake &&
            phrase.split(whereSeparator: { $0.isWhitespace }).count == 1
    }

    static let minimumThreshold = 0.90
    static let maxCount = 100

    private func clean(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ||
                $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
            }
    }

    func hook(id: String) throws -> EventHook {
        if let speaker, !clean(speaker.id) || speaker.id.utf8.count > 256 {
            throw HookStoreError(message: "Choose an enrolled speaker.")
        }
        guard EventHook.isValidID(id) else { throw HookStoreError(message: "Use a short command ID with letters, digits, dots, dashes or underscores.") }
        guard clean(phrase), phrase.count <= 160, MakimaMatcher.normalizedPhrase(phrase) != nil else {
            throw HookStoreError(message: "Use one distinct phrase without “Hey Makima” or a built-in command.")
        }
        guard mode == .exact || (MakimaMatcher.semanticAvailable && MakimaMatcher.supportsSemantic(phrase)) else {
            throw HookStoreError(message: "Semantic matching needs a supported English action and target, such as “open Calendar”. Try Exact for this phrase.")
        }
        guard (Self.minimumThreshold...1).contains(threshold), (threshold * 100).rounded() / 100 == threshold else {
            throw HookStoreError(message: "Use a threshold from 0.90 to 1.00 in steps of 0.01.")
        }
        if action == .narrateScreen {
            guard value.isEmpty else { throw HookStoreError(message: "Screen narration takes no extra text.") }
        } else if action == .speak {
            guard clean(value.replacingOccurrences(of: "\n", with: " ")), value.utf8.count <= 2048 else {
                throw HookStoreError(message: "Enter up to 2,048 bytes of text to read aloud.")
            }
        } else if !clean(value) || value.utf8.count > 2048 {
            throw HookStoreError(message: "Enter a single line of up to 2,048 bytes for the action.")
        }
        let quoted = "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command: String
        switch action {
        case .app, .shortcut:
            guard !value.hasPrefix("-"), !value.contains("/") else {
                throw HookStoreError(message: "Enter a name, without flags or a file path.")
            }
            command = action == .shortcut ? "/usr/bin/shortcuts run " + quoted + " </dev/null" : "/usr/bin/open -a " + quoted
        case .url:
            guard let url = URLComponents(string: value), ["http", "https"].contains(url.scheme?.lowercased()),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                throw HookStoreError(message: "Enter an HTTP or HTTPS website without credentials.")
            }
            command = "/usr/bin/open " + quoted
        case .narrateScreen, .speak:
            // EventHook requires a nonempty command. Only the sealed makima fields
            // drive native playback and the shell dispatcher rejects these hooks.
            command = ":"
        case .shell: command = value
        }
        var result = EventHook(id: id, events: [.voiceCommand], command: command, timeoutSeconds: 30,
                               allowWhenHistoryOff: true, cooldownSeconds: 3)
        result.makima = self
        return result
    }

    func rule(id: String) -> MakimaMatchRule {
        MakimaMatchRule(id: id, phrase: phrase, semantic: mode == .semantic, threshold: threshold, requiresWake: requiresWake,
                      appName: action == .app ? value : nil)
    }

    static func rules(_ hooks: [EventHook]) -> [MakimaMatchRule] {
        hooks.compactMap { hook in
            guard hook.enabled, hook.autoDisabledReason == nil, let trigger = hook.makima,
                  let canonical = try? trigger.hook(id: hook.id),
                  canonical.securityFields == hook.securityFields,
                  canonical.timeoutSeconds == hook.timeoutSeconds else { return nil }
            return trigger.rule(id: hook.id)
        }
    }
}

extension HookStore {
    static var makimaCommands: HookStore {
        let dir = Paths.config.deletingLastPathComponent()
        return HookStore(url: dir.appendingPathComponent("lyla-commands.json"),
                         lockURL: dir.appendingPathComponent(".lyla-commands.lock"))
    }

    /// The UI seals exactly the action on screen. CLI submissions stay pending.
    /// Reject stale editor saves, including edits made while reviewing an agent proposal.
    func saveMakima(_ trigger: MakimaTrigger, id: String, replacing prior: EventHook?, approve: Bool) throws {
        var next = try trigger.hook(id: id)
        if approve { next.approvalSeal = try seal(for: next) }
        try mutate { doc in
            let index = doc.hooks.firstIndex { $0.id == id }
            guard index.map({ doc.hooks[$0] }) == prior else {
                throw HookStoreError(message: "This command changed. Reopen it and review the current action.")
            }
            guard !doc.hooks.contains(where: {
                $0.id != id && $0.makima.flatMap { MakimaMatcher.normalizedPhrase($0.phrase) } == MakimaMatcher.normalizedPhrase(trigger.phrase)
            }) else { throw HookStoreError(message: "A command already uses this phrase.") }
            if let index {
                next.enabled = doc.hooks[index].enabled
                doc.hooks[index] = next
            } else {
                guard doc.hooks.count < MakimaTrigger.maxCount else { throw HookStoreError(message: "You can save up to 100 commands.") }
                doc.hooks.append(next)
            }
        }
    }
}

extension HookEngineSnapshot {
    var activeMakimaCommands: [EventHook] {
        guard !failedClosed, document.enabled, invalidEntryCount == 0,
              document.hooks.count <= MakimaTrigger.maxCount else { return [] }
        return approvedHooks.filter { $0.makima != nil && $0.enabled && $0.autoDisabledReason == nil }
    }
}

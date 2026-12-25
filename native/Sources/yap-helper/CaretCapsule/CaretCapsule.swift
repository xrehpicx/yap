import AppKit

// MARK: - The dictation pill at the text caret

/// Puts the dictation pill beside the text caret for one take, keeps it there while the text
/// scrolls, and feeds it the last words heard. It looks for the caret only when a take begins:
/// moving between fields shows nothing.
///
/// Main thread only. The other app is asked on a queue of its own, so one that hangs delays
/// neither the microphone nor the keys.
final class CaretCapsule {
    /// How long the pill waits for the caret before it appears at the bottom of the screen.
    static let patience: TimeInterval = 0.08
    private static let interval: UInt64 = 350_000_000
    /// How often secure keyboard entry is looked for while the pill is beside a caret.
    private static let watchInterval: UInt64 = 50_000_000

    struct System {
        var trusted: () -> Bool = { AXIsProcessTrusted() }
        var secureInput: () -> Bool = { SecureInput.isOn }
        var primaryHeight: () -> CGFloat = { TypingCoordinateMapper.primaryScreenHeight() }
        var displays: () -> [CaretPlacement.Display] = { CaretPlacement.displays() }
        /// The caret of another app, off the main thread.
        var caret: (pid_t, CGFloat) -> CaretBounds.Answer = { CaretBounds.caret(ofApp: $0, primaryHeight: $1) }
        var ownCaret: () -> CaretBounds.Answer = { CaretBounds.ownCaret() }
    }

    private let hud: HUD
    private let system: System
    private let queue = DispatchQueue(label: "yap.caret-capsule", qos: .userInteractive)
    private var pid: pid_t?
    private var follow: Task<Void, Never>?
    private var hearing: Task<Void, Never>?
    /// Outlives the take: the pill is beside the field until the text lands.
    private var watch: Task<Void, Never>?
    /// The last words heard, shown once the field was looked at again.
    private var heard: String?
    /// Counts takes, so an answer about an earlier one is dropped.
    private var round: UInt64 = 0

    init(hud: HUD, system: System = System()) {
        self.hud = hud
        self.system = system
    }

    /// Called just before the recording pill is shown. `words` gives the last words heard, or nil
    /// when there is nothing new.
    func begin(pid: pid_t?, bundleID: String?, words: (@Sendable () async -> String?)?) {
        end()
        guard let pid, system.trusted(), !system.secureInput(),
              !CaretBounds.isKnownUnreliable(bundleID: bundleID),
              !MakimaControlPrivacy.isPasswordManager(bundleID: bundleID)
        else {
            hud.releaseCaret()
            return
        }
        self.pid = pid
        let token = hud.findCaret(), round = round
        if pid == getpid() {
            // The pill is not shown yet, so it is not held back: `show` finds the answer there.
            let placement = place(system.ownCaret().rect)
            DispatchQueue.main.async { [weak self] in self?.found(placement, token: token, round: round, words: words) }
            return
        }
        let height = system.primaryHeight(), caret = system.caret
        queue.async { [weak self] in
            let rect = caret(pid, height).rect
            DispatchQueue.main.async {
                guard let self else { return }
                self.found(self.place(rect), token: token, round: round, words: words)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            self?.found(nil, token: token, round: round, words: nil)
        }
    }

    /// The take is over, or its audio is all there is. The pill stays where it is until it is hidden.
    /// Its words go now: the field is not looked at any more, and may become a password field.
    func end() {
        round &+= 1
        follow?.cancel()
        follow = nil
        hearing?.cancel()
        hearing = nil
        heard = nil
        hud.showWords("")
        pid = nil
    }

    /// Another app came to the front: its caret is not the one the pill is at.
    func appActivated(pid: pid_t) {
        guard let current = self.pid, current != pid else { return }
        end()
        hud.releaseCaret()
    }

    private func place(_ caret: CGRect?) -> CaretPlacement? {
        guard !system.secureInput() else { return nil }
        return caret.flatMap { CaretPlacement.beside(caret: $0, size: HUD.caretSize, displays: system.displays()) }
    }

    private func found(
        _ placement: CaretPlacement?, token: UInt64, round: UInt64, words: (@Sendable () async -> String?)?
    ) {
        guard hud.resolveCaret(token, placement: placement) else { return }
        watchSecureInput()
        // A take that ended meanwhile still shows its pill, at the caret it was spoken at.
        guard round == self.round, let pid else { return }
        if let words {
            // On its own: recognizing words can take longer than the caret may go unwatched.
            hearing = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: Self.interval)
                    guard !Task.isCancelled else { return }
                    let latest = await words()
                    guard !Task.isCancelled, let self, self.hud.isAtCaret else { return }
                    if let latest { self.heard = CapsuleWords.tail(latest) }
                }
            }
        }
        follow = Task { @MainActor [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.interval)
                guard !Task.isCancelled, let self, self.hud.isAtCaret else { return }
                let answer = await self.look(pid)
                guard !Task.isCancelled else { return }
                if answer == .secure || self.system.secureInput() {
                    self.withdraw()
                    return
                }
                if let next = self.place(answer.rect) {
                    misses = 0
                    self.hud.moveCaret(to: next)
                    self.showWords()
                } else {
                    // Scrolled out of sight, or the field is gone. One slow answer does not move the
                    // pill, but what cannot be looked at gets no words.
                    misses += 1
                    self.hud.showWords("")
                    if misses >= 2 {
                        self.hud.releaseCaret()
                        return
                    }
                }
            }
        }
    }

    /// Only right after the field was found to be an ordinary one.
    private func showWords() {
        guard !system.secureInput() else { return withdraw() }
        if let heard { hud.showWords(heard) }
    }

    /// A password is being typed: the words go at once, and the pill leaves the field.
    private func withdraw() {
        end()
        hud.releaseCaret()
    }

    private func watchSecureInput() {
        watch?.cancel()
        guard hud.isAtCaret else { return }
        watch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.hud.isAtCaret else { return }
                if self.system.secureInput() { return self.withdraw() }
                try? await Task.sleep(nanoseconds: Self.watchInterval)
            }
        }
    }

    @MainActor
    private func look(_ pid: pid_t) async -> CaretBounds.Answer {
        if pid == getpid() { return system.ownCaret() }
        let height = system.primaryHeight(), caret = system.caret, queue = queue
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: caret(pid, height)) }
        }
    }
}

// MARK: - Words

enum CapsuleWords {
    static let limit = 34
    /// Only this much of the end of a take is recognized again for the pill.
    static let seconds = 8.0

    /// The end of what was heard, from the start of a word, on one line.
    static func tail(_ text: String, limit: Int = limit) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > limit else { return line }
        let end = line.suffix(limit)
        // Cut inside a word: start at the next one, unless this is one very long word.
        if line.dropLast(limit).last != " ", let space = end.firstIndex(of: " ") {
            return "…" + end[end.index(after: space)...]
        }
        return "…" + end.drop { $0 == " " }
    }

    /// The last `seconds` of a recording.
    static func tail(
        of segments: [(samples: [Float], sampleRate: Double)], seconds: Double = seconds
    ) -> [(samples: [Float], sampleRate: Double)] {
        var left = seconds
        var kept: [(samples: [Float], sampleRate: Double)] = []
        for segment in segments.reversed() where left > 0 && segment.sampleRate > 0 {
            let wanted = Int(left * segment.sampleRate)
            kept.append((Array(segment.samples.suffix(wanted)), segment.sampleRate))
            left -= Double(segment.samples.count) / segment.sampleRate
        }
        return kept.reversed()
    }
}

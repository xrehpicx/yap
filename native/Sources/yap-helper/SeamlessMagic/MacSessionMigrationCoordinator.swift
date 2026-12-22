import Foundation

// This Mac's side of `YapSessionMigrationEngine.swift` in YapCore, which yap-helper does not link. The types that
// cross the wire have the same fields and the same limits, and the tests of both packages read
// the same JSON. A change to one belongs in the other.

// Desk-to-walk handoff: a meeting or Ambient session that is being recorded on one device
// carries on, as the same session, on the other.
//
//   origin                                  destination
//   issue(...)  -- token -->                accept(...)       starts recording
//   confirm(...)  <-- receipt --            (receipt)
//   records 4 s more, then stops
//
// The origin never stops on its own account: until a receipt arrives it keeps recording, and
// if none arrives it simply carries on. So nothing is dropped, and for a few seconds both
// devices record. `stitch` puts the two halves together and folds what both heard into one.

// MARK: - Wire types

enum MacSessionMigrationMode: String, Codable, CaseIterable, Sendable {
    case meeting
    case ambient
}

/// What set a handoff off.
enum MacSessionMigrationTrigger: String, Codable, CaseIterable, Sendable {
    case airPodsRouteSwitched
    case macLidClosing
    case manualTransfer
}

/// Permission to carry on one live session on another device, once, within 45 seconds.
/// It says where the session stands and nothing of what was said in it.
struct MacLiveSessionMigrationToken: Codable, Equatable, Sendable {
    var tokenID: String
    var sessionID: String
    var mode: MacSessionMigrationMode
    var trigger: MacSessionMigrationTrigger
    var originDeviceID: String
    /// How far into the session the origin was when it issued this.
    var elapsedSeconds: Double
    /// Where the last finished utterance ended, in seconds from the start of the session.
    var lastUtteranceEndOffset: Double
    /// The number the next turn gets.
    var sequenceCursor: Int
    /// Seconds since 1970, by the origin's clock.
    var issuedAt: Double
    var expiresAt: Double

    init(
        tokenID: String = UUID().uuidString.lowercased(),
        sessionID: String,
        mode: MacSessionMigrationMode,
        trigger: MacSessionMigrationTrigger,
        originDeviceID: String,
        elapsedSeconds: Double,
        lastUtteranceEndOffset: Double,
        sequenceCursor: Int,
        issuedAt: Double,
        expiresAt: Double? = nil
    ) {
        self.tokenID = tokenID
        self.sessionID = sessionID
        self.mode = mode
        self.trigger = trigger
        self.originDeviceID = originDeviceID
        self.elapsedSeconds = elapsedSeconds
        self.lastUtteranceEndOffset = lastUtteranceEndOffset
        self.sequenceCursor = sequenceCursor
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt ?? issuedAt + MacSessionMigrationEngine.tokenLifetimeSeconds
    }

    var isWellFormed: Bool {
        MacSeamlessWire.isValidIdentifier(tokenID)
            && MacSeamlessWire.isValidIdentifier(sessionID)
            && MacSeamlessWire.isValidIdentifier(originDeviceID)
            && MacSeamlessWire.isValidOffset(elapsedSeconds)
            && MacSeamlessWire.isValidOffset(lastUtteranceEndOffset)
            && lastUtteranceEndOffset <= elapsedSeconds + 1
            && MacSeamlessWire.isValidSequence(sequenceCursor)
            && issuedAt.isFinite && expiresAt.isFinite && expiresAt > issuedAt
    }

    /// Never later than 45 seconds after it was issued, whatever `expiresAt` claims.
    var effectiveExpiry: Double {
        min(expiresAt, issuedAt + MacSessionMigrationEngine.tokenLifetimeSeconds)
    }
}

/// The destination's answer: it is recording, from this point of the session on.
struct MacSessionMigrationReceipt: Codable, Equatable, Sendable {
    var tokenID: String
    var sessionID: String
    var destinationDeviceID: String
    /// Where the destination's recording begins, in seconds from the start of the session.
    var continuationOffset: Double

    init(tokenID: String, sessionID: String, destinationDeviceID: String, continuationOffset: Double) {
        self.tokenID = tokenID
        self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID
        self.continuationOffset = continuationOffset
    }
}

// MARK: - Decisions

/// The live session, as the origin hands it over.
struct MacLiveSessionPosition: Equatable, Sendable {
    var sessionID: String
    var mode: MacSessionMigrationMode
    var elapsedSeconds: Double
    var lastUtteranceEndOffset: Double
    var sequenceCursor: Int

    init(
        sessionID: String,
        mode: MacSessionMigrationMode,
        elapsedSeconds: Double,
        lastUtteranceEndOffset: Double,
        sequenceCursor: Int
    ) {
        self.sessionID = sessionID
        self.mode = mode
        self.elapsedSeconds = elapsedSeconds
        self.lastUtteranceEndOffset = lastUtteranceEndOffset
        self.sequenceCursor = sequenceCursor
    }
}

/// Who is asking for a handoff, and how the locks stand.
struct MacSessionMigrationAuthorization: Equatable, Sendable {
    /// The other device is paired with this one, and the connection proved it.
    var isPairedPeer: Bool
    var privacy: MacSeamlessPrivacyState
    /// The user unlocked Yap on this device for this very handoff. Only this gets a session
    /// past Privacy Lock or the Vault; a trigger that fires by itself never does.
    var userAuthenticated: Bool

    init(isPairedPeer: Bool, privacy: MacSeamlessPrivacyState, userAuthenticated: Bool = false) {
        self.isPairedPeer = isPairedPeer
        self.privacy = privacy
        self.userAuthenticated = userAuthenticated
    }

    var refusal: MacSessionMigrationRefusal? {
        if !isPairedPeer { return .unpairedDevice }
        if privacy.isLocked && !userAuthenticated { return .privacyLocked }
        return nil
    }
}

enum MacSessionMigrationRefusal: String, Error, Equatable, Sendable, CaseIterable {
    case malformed
    case unpairedDevice
    case privacyLocked
    /// The token came back to the device that issued it.
    case sameDevice
    case alreadyConsumed
    /// A later handoff of the same session has been accepted since.
    case superseded
    case expired
    /// Issued in the future: the clocks disagree too much to place it.
    case clockMismatch
    /// Something is being recorded here already.
    case sessionAlreadyLive
}

/// What the destination does with an accepted token.
struct MacSessionContinuation: Equatable, Sendable {
    /// The origin's own session ID: the continuation is not a session of its own.
    var sessionID: String
    var mode: MacSessionMigrationMode
    /// Add this to a time in the destination's recording to get a time in the session.
    var continuationOffset: Double
    var nextSequence: Int
    var receipt: MacSessionMigrationReceipt
}

enum MacSessionMigrationConfirmation: Equatable, Sendable {
    /// Record up to this point of the session, then stop. When it has passed already, stop now
    /// and leave out what came after (`MacMigratedSession.trimmed`).
    case release(stopOffset: Double)
    /// Not a receipt for the handoff under way: keep recording.
    case unknownToken
    /// Another device took the session first. The one that sent this has to stop.
    case claimedByAnotherDevice
}

/// What the origin does about its own recording.
enum MacSessionMigrationOriginState: Equatable, Sendable {
    case notMigrating
    /// The token is out and nobody has taken it yet: keep recording.
    case awaitingDestination
    /// Nobody took it in time: keep recording, as if nothing had been asked.
    case keepsRecording
    /// Both devices record until this point of the session.
    case overlapping(untilOffset: Double)
    /// The session is the other device's now: stop.
    case released
}

// MARK: - Engine

/// Both ends of a handoff, for one device. It holds no audio and no words, and can be saved
/// and restored so a token stays consumed when the app restarts.
struct MacSessionMigrationEngine: Codable, Equatable, Sendable {
    static let tokenLifetimeSeconds = 45.0
    static let stitchOverlapWindowSeconds = 4.0
    /// How far ahead the other device's clock may be.
    static let clockToleranceSeconds = 5.0
    /// The largest measured difference between the two clocks that is believed. Paired devices
    /// both set their clocks by the network, so more than this is an error or an attack.
    static let maxClockOffsetSeconds = 30.0
    /// Consumed tokens are remembered well past the time they could still be used: even with
    /// the largest clock offset either way, that is under two minutes.
    static let ledgerRetentionSeconds = 600.0

    private struct Outgoing: Codable, Equatable, Sendable {
        var token: MacLiveSessionMigrationToken
        /// Tokens for the same session that ran out before this one. The other device may have
        /// taken one of them at the last moment, and its receipt still counts.
        var earlier: [MacLiveSessionMigrationToken] = []
        var receipt: MacSessionMigrationReceipt?
    }

    private struct Consumed: Codable, Equatable, Sendable {
        /// By the origin's clock.
        var issuedAt: Double
        /// By this device's own clock, so nothing the other device says can make it look old.
        var consumedAt: Double
        var receipt: MacSessionMigrationReceipt
    }

    let deviceID: String
    private var outgoing: Outgoing?
    private var consumed: [String: Consumed] = [:]

    init(deviceID: String) {
        self.deviceID = deviceID
    }

    // MARK: Origin

    /// Offers the live session to the other device. Recording goes on.
    ///
    /// Triggers come in bunches: closing the lid also moves the AirPods. While a token is
    /// still good the same one is returned, so one handoff is never offered twice.
    mutating func issue(
        _ position: MacLiveSessionPosition,
        trigger: MacSessionMigrationTrigger,
        authorization: MacSessionMigrationAuthorization,
        now: Date
    ) -> Result<MacLiveSessionMigrationToken, MacSessionMigrationRefusal> {
        if let refusal = authorization.refusal { return .failure(refusal) }
        let time = now.timeIntervalSince1970
        if let outgoing, outgoing.token.sessionID == position.sessionID {
            if outgoing.receipt != nil { return .failure(.alreadyConsumed) }
            if time <= outgoing.token.effectiveExpiry { return .success(outgoing.token) }
        }
        let token = MacLiveSessionMigrationToken(
            sessionID: position.sessionID,
            mode: position.mode,
            trigger: trigger,
            originDeviceID: deviceID,
            elapsedSeconds: position.elapsedSeconds,
            lastUtteranceEndOffset: position.lastUtteranceEndOffset,
            sequenceCursor: position.sequenceCursor,
            issuedAt: time
        )
        guard token.isWellFormed else { return .failure(.malformed) }
        var earlier: [MacLiveSessionMigrationToken] = []
        if let outgoing, outgoing.token.sessionID == position.sessionID {
            earlier = Array((outgoing.earlier + [outgoing.token]).suffix(8))
        }
        outgoing = Outgoing(token: token, earlier: earlier, receipt: nil)
        return .success(token)
    }

    /// The other device says it is recording. The same receipt again gets the same answer, and
    /// one that comes late still counts: the other device is recording either way.
    mutating func confirm(_ receipt: MacSessionMigrationReceipt) -> MacSessionMigrationConfirmation {
        guard let current = outgoing,
              let token = (current.earlier + [current.token]).first(where: { $0.tokenID == receipt.tokenID }),
              token.sessionID == receipt.sessionID,
              MacSeamlessWire.isValidIdentifier(receipt.destinationDeviceID),
              receipt.destinationDeviceID != deviceID,
              receipt.continuationOffset.isFinite,
              receipt.continuationOffset >= token.elapsedSeconds,
              receipt.continuationOffset
                  <= token.elapsedSeconds + Self.tokenLifetimeSeconds + Self.clockToleranceSeconds
        else { return .unknownToken }
        if let earlier = current.receipt, earlier.destinationDeviceID != receipt.destinationDeviceID {
            return .claimedByAnotherDevice
        }
        let accepted = current.receipt ?? receipt
        outgoing?.receipt = accepted
        return .release(stopOffset: accepted.continuationOffset + Self.stitchOverlapWindowSeconds)
    }

    /// - Parameter elapsedSeconds: how far into the session the origin is now.
    func originState(sessionID: String, elapsedSeconds: Double, now: Date) -> MacSessionMigrationOriginState {
        guard let outgoing, outgoing.token.sessionID == sessionID else { return .notMigrating }
        guard let receipt = outgoing.receipt else {
            return now.timeIntervalSince1970 <= outgoing.token.effectiveExpiry ? .awaitingDestination : .keepsRecording
        }
        let stop = receipt.continuationOffset + Self.stitchOverlapWindowSeconds
        return elapsedSeconds < stop ? .overlapping(untilOffset: stop) : .released
    }

    // MARK: Destination

    /// Takes a session over. A token works once: asked again, it is refused and nothing here
    /// changes. A refusal never uses the token up.
    ///
    /// - Parameters:
    ///   - liveSessionID: what this device is recording already, if anything.
    ///   - clockOffsetSeconds: this device's clock minus the origin's, when it was measured.
    ///     Refused beyond `maxClockOffsetSeconds`.
    mutating func accept(
        _ token: MacLiveSessionMigrationToken,
        liveSessionID: String?,
        authorization: MacSessionMigrationAuthorization,
        now: Date,
        clockOffsetSeconds: Double = 0
    ) -> Result<MacSessionContinuation, MacSessionMigrationRefusal> {
        guard token.isWellFormed, clockOffsetSeconds.isFinite else { return .failure(.malformed) }
        if let refusal = authorization.refusal { return .failure(refusal) }
        guard token.originDeviceID != deviceID else { return .failure(.sameDevice) }
        guard consumed[token.tokenID] == nil else { return .failure(.alreadyConsumed) }
        guard abs(clockOffsetSeconds) <= Self.maxClockOffsetSeconds else { return .failure(.clockMismatch) }

        // `time` is the origin's clock and only judges the token. What is remembered here, and
        // for how long, goes by `localTime`.
        let localTime = now.timeIntervalSince1970
        let time = localTime - clockOffsetSeconds
        guard time <= token.effectiveExpiry else { return .failure(.expired) }
        guard time >= token.issuedAt - Self.clockToleranceSeconds else { return .failure(.clockMismatch) }
        let isSuperseded = consumed.values.contains {
            $0.receipt.sessionID == token.sessionID && $0.issuedAt >= token.issuedAt
        }
        guard !isSuperseded else { return .failure(.superseded) }
        guard liveSessionID == nil else { return .failure(.sessionAlreadyLive) }

        let receipt = MacSessionMigrationReceipt(
            tokenID: token.tokenID,
            sessionID: token.sessionID,
            destinationDeviceID: deviceID,
            continuationOffset: token.elapsedSeconds + max(0, time - token.issuedAt)
        )
        consumed = consumed.filter { localTime - $0.value.consumedAt <= Self.ledgerRetentionSeconds }
        consumed[token.tokenID] = Consumed(issuedAt: token.issuedAt, consumedAt: localTime, receipt: receipt)
        // The session came back: what this device once handed over is its own again.
        if outgoing?.token.sessionID == token.sessionID { outgoing = nil }
        return .success(MacSessionContinuation(
            sessionID: token.sessionID,
            mode: token.mode,
            continuationOffset: receipt.continuationOffset,
            nextSequence: token.sequenceCursor,
            receipt: receipt
        ))
    }

    /// The receipt of a token accepted here, to send again when the first one got lost.
    func receipt(forTokenID tokenID: String) -> MacSessionMigrationReceipt? {
        consumed[tokenID]?.receipt
    }
}

// MARK: - Stitching

/// One turn of a session. Times are in seconds from the start of the session, on both devices.
struct MacMigratedTurn: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var id: String
    var sequence: Int
    var start: Double
    var end: Double
    var speakerID: String?
    var text: String

    init(id: String, sequence: Int = 0, start: Double, end: Double, speakerID: String? = nil, text: String) {
        self.id = id
        self.sequence = sequence
        self.start = start
        self.end = max(start, end)
        self.speakerID = speakerID
        self.text = text
    }

    /// Decoding does not go through `init`, so this is asked before the turn is used.
    var isWellFormed: Bool {
        MacSeamlessWire.isValidOffset(start) && MacSeamlessWire.isValidOffset(end) && end >= start
            && MacSeamlessWire.isValidSequence(sequence)
    }

    /// Without the words.
    var description: String { "MacMigratedTurn(\(id), \(text.count) characters)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id]) }
}

/// A session as it stands, in one piece however many devices recorded it.
struct MacMigratedSession: Codable, Equatable, Sendable {
    var sessionID: String
    var turns: [MacMigratedTurn]
    /// How far the recording goes.
    var capturedThrough: Double
    /// Turns that were folded into another, so stitching the same half in again adds nothing.
    var absorbedTurnIDs: Set<String>
    /// Time nobody recorded, when the origin had to stop before the destination began.
    var gapSeconds: Double

    init(
        sessionID: String,
        turns: [MacMigratedTurn],
        capturedThrough: Double,
        absorbedTurnIDs: Set<String> = [],
        gapSeconds: Double = 0
    ) {
        self.sessionID = sessionID
        self.turns = turns
        self.capturedThrough = capturedThrough
        self.absorbedTurnIDs = absorbedTurnIDs
        self.gapSeconds = gapSeconds
    }

    /// Without what the origin recorded after it should have stopped, because the receipt
    /// reached it late. A turn that began before `stopOffset` stays whole.
    func trimmed(toStopOffset stopOffset: Double) -> MacMigratedSession {
        var copy = self
        copy.turns.removeAll { $0.start >= stopOffset }
        copy.capturedThrough = min(capturedThrough, stopOffset)
        return copy
    }
}

/// What the destination recorded, in session time.
struct MacSessionContinuationRecording: Codable, Equatable, Sendable {
    var sessionID: String
    var continuationOffset: Double
    var turns: [MacMigratedTurn]
    var capturedThrough: Double

    init(sessionID: String, continuationOffset: Double, turns: [MacMigratedTurn], capturedThrough: Double) {
        self.sessionID = sessionID
        self.continuationOffset = continuationOffset
        self.turns = turns
        self.capturedThrough = capturedThrough
    }
}

extension MacSessionMigrationEngine {
    /// Puts the two halves of a session together under its one ID. Nil when they are not
    /// halves of the same session, or when a time or sequence number in either makes no sense.
    ///
    /// Only turns that begin in the first 4 seconds of the continuation can be something the
    /// origin heard too. Such a pair has to overlap in time and share its words, and becomes
    /// one turn holding the words of both. Two people talking at once stay two turns, and so
    /// does a turn that claims to have begun before the continuation did.
    static func stitch(
        _ session: MacMigratedSession,
        with continuation: MacSessionContinuationRecording
    ) -> MacMigratedSession? {
        guard session.sessionID == continuation.sessionID,
              MacSeamlessWire.isValidOffset(continuation.continuationOffset),
              MacSeamlessWire.isValidOffset(continuation.capturedThrough),
              MacSeamlessWire.isValidOffset(session.capturedThrough),
              session.turns.allSatisfy(\.isWellFormed),
              continuation.turns.allSatisfy(\.isWellFormed)
        else { return nil }
        let known = Set(session.turns.map(\.id)).union(session.absorbedTurnIDs)
        let added = continuation.turns
            .filter { !known.contains($0.id) }
            .sorted { ($0.start, $0.end) < ($1.start, $1.end) }

        struct Entry {
            var turn: MacMigratedTurn
            /// The part of it the origin recorded. Nil for a turn only the destination has.
            var originSpan: ClosedRange<Double>?
        }
        var entries = session.turns.map { Entry(turn: $0, originSpan: $0.start...max($0.start, $0.end)) }
        var absorbed = session.absorbedTurnIDs
        var takenIDs = known
        let windowStart = continuation.continuationOffset - MacTurnOverlap.timeTolerance
        let windowEnd = continuation.continuationOffset + stitchOverlapWindowSeconds

        for turn in added where takenIDs.insert(turn.id).inserted {
            var current = Entry(turn: turn, originSpan: nil)
            if turn.start >= windowStart, turn.start < windowEnd {
                // One turn here can be several on the origin, so keep folding until none is left.
                while let match = entries.lazy.indices.compactMap({ index -> (Int, String)? in
                    guard let span = entries[index].originSpan,
                          span.upperBound > windowStart,
                          let text = MacTurnOverlap.merge(
                              origin: entries[index].turn, originSpan: span,
                              other: current.turn, otherSpan: turn.start...max(turn.start, turn.end)
                          )
                    else { return nil }
                    return (index, text)
                }).first {
                    let origin = entries.remove(at: match.0)
                    absorbed.insert(current.turn.id)
                    var merged = origin.turn
                    merged.start = min(origin.turn.start, current.turn.start)
                    merged.end = max(origin.turn.end, current.turn.end)
                    merged.text = match.1
                    let span = origin.originSpan!
                    let lower = min(span.lowerBound, current.originSpan?.lowerBound ?? span.lowerBound)
                    let upper = max(span.upperBound, current.originSpan?.upperBound ?? span.upperBound)
                    current = Entry(turn: merged, originSpan: lower...upper)
                }
            }
            entries.append(current)
        }

        var turns = entries.map(\.turn)
        turns.sort { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }
        if !added.isEmpty {
            let first = session.turns.map(\.sequence).min() ?? 0
            guard turns.count - 1 <= MacSeamlessWire.maxSequence - first else { return nil }
            for index in turns.indices { turns[index].sequence = first + index }
        }
        let gap = max(0, continuation.continuationOffset - session.capturedThrough)
        return MacMigratedSession(
            sessionID: session.sessionID,
            turns: turns,
            capturedThrough: max(session.capturedThrough, continuation.capturedThrough),
            absorbedTurnIDs: absorbed,
            gapSeconds: session.gapSeconds + gap
        )
    }
}

/// Whether two turns are the same speech heard by two devices, and what it says in full.
enum MacTurnOverlap {
    /// How far apart two devices may place the same word.
    static let timeTolerance = 0.35
    /// Words around the shared stretch that are compared too: speech is not evenly paced.
    private static let wordSlack = 2
    private static let requiredShare = 0.5
    private static let maxComparedWords = 400

    struct Word: Equatable {
        var display: String
        var key: String
        var spaceBefore: Bool
    }

    /// The words of both as one text, or nil when they are not the same speech.
    static func merge(
        origin: MacMigratedTurn, originSpan: ClosedRange<Double>,
        other: MacMigratedTurn, otherSpan: ClosedRange<Double>
    ) -> String? {
        let overlapStart = max(originSpan.lowerBound, otherSpan.lowerBound)
        let overlapEnd = min(originSpan.upperBound, otherSpan.upperBound)
        guard overlapEnd - overlapStart > -timeTolerance else { return nil }

        let a = words(origin.text), b = words(other.text)
        guard !a.isEmpty, !b.isEmpty else { return nil }
        // A single shared word is only the same word when it was said at the same time.
        let needed = min(2, a.count, b.count)
        if needed < 2, overlapEnd <= overlapStart { return nil }

        let regionA = region(of: origin, wordCount: a.count, from: overlapStart, to: overlapEnd)
        let regionB = region(of: other, wordCount: b.count, from: overlapStart, to: overlapEnd)
        guard let common = commonWords(a, regionA, b, regionB) else { return nil }
        guard common.count >= needed else { return nil }
        // Half the words around the shared stretch. When that stretch is short, the words next to
        // it outweigh it, and an unbroken run that covers it is enough.
        let share = Double(common.count) / Double(min(regionA.count, regionB.count))
        let isUnbroken = common.lastA - common.firstA == common.count - 1
            && common.lastB - common.firstB == common.count - 1
        let spoken = min(
            expectedWords(in: origin, wordCount: a.count, seconds: overlapEnd - overlapStart),
            expectedWords(in: other, wordCount: b.count, seconds: overlapEnd - overlapStart)
        )
        guard share >= requiredShare || (isUnbroken && Double(common.count) >= spoken * requiredShare) else { return nil }

        // Before, between and after the shared words, whichever device caught more.
        func fuller(_ x: ArraySlice<Word>, _ y: ArraySlice<Word>, preferY: Bool) -> ArraySlice<Word> {
            x.count == y.count ? (preferY ? y : x) : (x.count > y.count ? x : y)
        }
        let head = fuller(a[..<common.firstA], b[..<common.firstB], preferY: other.start < origin.start)
        let middle = fuller(a[common.firstA...common.lastA], b[common.firstB...common.lastB], preferY: false)
        let tail = fuller(a[(common.lastA + 1)...], b[(common.lastB + 1)...], preferY: other.end > origin.end)
        return text(Array(head) + Array(middle) + Array(tail))
    }

    static func words(_ text: String) -> [Word] {
        var result: [Word] = []
        for chunk in text.split(whereSeparator: \.isWhitespace) {
            // Chinese, Japanese and Thai are written without spaces: each character is a word.
            var pieces: [(String, Bool)] = []
            var run = ""
            for character in chunk {
                if isUnspaced(character) {
                    if !run.isEmpty { pieces.append((run, false)); run = "" }
                    pieces.append((String(character), true))
                } else {
                    run.append(character)
                }
            }
            if !run.isEmpty { pieces.append((run, false)) }
            for (index, piece) in pieces.enumerated() {
                let key = String(String.UnicodeScalarView(
                    piece.0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                        .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
                ))
                if key.isEmpty, !result.isEmpty {
                    let last = result.count - 1
                    result[last].display += (index == 0 ? " " : "") + piece.0
                    continue
                }
                let isFirst = result.isEmpty
                result.append(Word(
                    display: piece.0,
                    key: key.isEmpty ? piece.0 : key,
                    spaceBefore: isFirst ? !piece.1 : index == 0
                ))
            }
        }
        return result
    }

    private static func text(_ words: [Word]) -> String {
        words.enumerated().reduce(into: "") { text, item in
            if item.offset > 0, item.element.spaceBefore { text += " " }
            text += item.element.display
        }
    }

    private static func isUnspaced(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x0E00...0x0E7F, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }

    private static func expectedWords(in turn: MacMigratedTurn, wordCount: Int, seconds: Double) -> Double {
        let duration = turn.end - turn.start
        return duration > 0 ? Double(wordCount) * min(max(seconds / duration, 0), 1) : Double(wordCount)
    }

    /// The words of `turn` that fall in the stretch both devices recorded, going by an even pace.
    private static func region(of turn: MacMigratedTurn, wordCount: Int, from: Double, to: Double) -> Range<Int> {
        let duration = turn.end - turn.start
        guard duration > 0 else { return 0..<min(wordCount, maxComparedWords) }
        let count = Double(wordCount)
        func position(_ time: Double) -> Double { min(max((time - turn.start) / duration, 0), 1) * count }
        let first = Int(position(min(from, to) - timeTolerance).rounded(.down)) - wordSlack
        let last = Int(position(max(from, to) + timeTolerance).rounded(.up)) + wordSlack
        let lower = min(max(0, first), wordCount - 1)
        let upper = min(max(last, lower + 1), wordCount)
        return max(lower, upper - maxComparedWords)..<upper
    }

    /// The longest run of words both have in the same order, gaps allowed.
    private static func commonWords(
        _ a: [Word], _ regionA: Range<Int>, _ b: [Word], _ regionB: Range<Int>
    ) -> (count: Int, firstA: Int, lastA: Int, firstB: Int, lastB: Int)? {
        let x = Array(a[regionA]), y = Array(b[regionB])
        var table = [[Int]](repeating: [Int](repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            for j in stride(from: y.count - 1, through: 0, by: -1) {
                table[i][j] = x[i].key == y[j].key
                    ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var i = 0, j = 0
        var pairs: [(Int, Int)] = []
        while i < x.count, j < y.count {
            if x[i].key == y[j].key {
                pairs.append((i, j)); i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        guard let first = pairs.first, let last = pairs.last else { return nil }
        return (
            pairs.count,
            regionA.lowerBound + first.0, regionA.lowerBound + last.0,
            regionB.lowerBound + first.1, regionB.lowerBound + last.1
        )
    }
}

// MARK: - Coordinator

/// Something that happened on this Mac and may mean the user is walking away.
enum MacHandoffSignal: Equatable, Sendable {
    /// The AirPods this Mac was using are playing for the iPhone now.
    case airPodsMovedToPhone
    /// With an external display the Mac stays awake with its lid closed, and goes on recording.
    case lidClosing(staysAwake: Bool)
    case manual

    var trigger: MacSessionMigrationTrigger? {
        switch self {
        case .airPodsMovedToPhone: return .airPodsRouteSwitched
        case .lidClosing(let staysAwake): return staysAwake ? nil : .macLidClosing
        case .manual: return .manualTransfer
        }
    }
}

/// Runs a handoff from this Mac's side: which events start one, how long to put off sleep for
/// it, and when this Mac's recording ends.
struct MacSessionMigrationCoordinator: Codable, Equatable, Sendable {
    /// macOS waits up to 30 seconds for an app before it sleeps. Stay clear of that.
    static let maxSleepHoldSeconds = 20.0

    private(set) var engine: MacSessionMigrationEngine
    private var lidClosedAt: Double?

    init(deviceID: String) {
        engine = MacSessionMigrationEngine(deviceID: deviceID)
    }

    /// The token to send to the iPhone. Nil when the signal does not call for a handoff.
    mutating func handle(
        _ signal: MacHandoffSignal,
        position: MacLiveSessionPosition,
        authorization: MacSessionMigrationAuthorization,
        now: Date
    ) -> Result<MacLiveSessionMigrationToken, MacSessionMigrationRefusal>? {
        guard let trigger = signal.trigger else { return nil }
        let result = engine.issue(position, trigger: trigger, authorization: authorization, now: now)
        if trigger == .macLidClosing, case .success = result { lidClosedAt = now.timeIntervalSince1970 }
        return result
    }

    mutating func lidOpened() { lidClosedAt = nil }

    mutating func confirm(_ receipt: MacSessionMigrationReceipt) -> MacSessionMigrationConfirmation {
        engine.confirm(receipt)
    }

    mutating func accept(
        _ token: MacLiveSessionMigrationToken,
        liveSessionID: String?,
        authorization: MacSessionMigrationAuthorization,
        now: Date,
        clockOffsetSeconds: Double = 0
    ) -> Result<MacSessionContinuation, MacSessionMigrationRefusal> {
        engine.accept(
            token, liveSessionID: liveSessionID, authorization: authorization,
            now: now, clockOffsetSeconds: clockOffsetSeconds
        )
    }

    /// Only a receipt ends this Mac's recording, and then not before the overlap is recorded.
    func shouldStopRecording(sessionID: String, elapsedSeconds: Double, now: Date) -> Bool {
        engine.originState(sessionID: sessionID, elapsedSeconds: elapsedSeconds, now: now) == .released
    }

    /// The lid is closed and the iPhone has not taken over yet, or both still record.
    func shouldHoldSleep(sessionID: String, elapsedSeconds: Double, now: Date) -> Bool {
        guard let lidClosedAt, now.timeIntervalSince1970 - lidClosedAt < Self.maxSleepHoldSeconds else { return false }
        switch engine.originState(sessionID: sessionID, elapsedSeconds: elapsedSeconds, now: now) {
        case .awaitingDestination, .overlapping: return true
        case .notMigrating, .keepsRecording, .released: return false
        }
    }
}

import CryptoKit
import Foundation

// This Mac's side of `YapProofByEar.swift` in YapCore, which yap-helper does not link. A change to one
// belongs in the other, and the tests of both packages ask the same of them.

// Proof by Ear: every quote, decision and promise leads back to the seconds of the recording
// it was said in.
//
// An anchor is made when the words are saved, and checked each time somebody wants to hear
// them. Where it points is not to be read off it: the only way to the seconds is `check`,
// which asks how the locks stand.
//
// Times in an anchor are those of the recording as it was made. What has been cut out of it
// since is given with the source, and `check` works out where the words are now.

enum MacProofKind: String, Codable, Equatable, Sendable, CaseIterable {
    case quote
    case decision
    case promise
}

/// The recording as it is now.
struct MacProofSource: Equatable, Sendable {
    var id: String
    /// How long the recording was when it was made.
    var recordedSeconds: Double
    /// How long the file is that would be played.
    var playableSeconds: Double
    /// What was cut out of it, in the time of the recording as it was made.
    var removed: [MacSoundSpan]

    /// - Parameter playableSeconds: the same as `recordedSeconds` for one that was never cut.
    init(id: String, recordedSeconds: Double, playableSeconds: Double? = nil, removed: [MacSoundSpan] = []) {
        self.id = id
        self.recordedSeconds = recordedSeconds
        self.playableSeconds = playableSeconds ?? recordedSeconds
        self.removed = removed
    }
}

/// Which seconds of which recording some words were said in. It holds none of the words, and
/// describes itself without the seconds.
///
/// Encoded, it has the seconds in it: it belongs where the words themselves are kept.
struct MacProofAnchor: Equatable, Sendable {
    /// What was saved: the id of the quote, the decision or the promise.
    let claimID: String
    let kind: MacProofKind

    fileprivate let sourceID: String
    fileprivate let startMilliseconds: Int64
    fileprivate let endMilliseconds: Int64
    fileprivate let leadInMilliseconds: Int64
    fileprivate let recordedMilliseconds: Int64
    /// SHA-256, in hexadecimal, of everything above and the words. It shows that they still
    /// belong together. It has no key, so it does not show who put them together.
    fileprivate let seal: String
}

/// Where to play, in seconds of the file as it is now. Given out only while nothing is
/// locked, and not to be kept: ask again before playing.
struct MacProofClip: Equatable, Sendable {
    /// A little before the words.
    let playFromSeconds: Double
    let startSeconds: Double
    let endSeconds: Double
    /// Where the words begin on a scrubber, 0 to 1.
    let scrubFraction: Double
}

enum MacProofRefusal: String, Error, Equatable, Sendable, CaseIterable {
    /// An id or the words are missing, too long, or have control characters in the id.
    case invalidClaim = "invalid_claim"
    /// The times are no times, or not in the recording.
    case outsideRecording = "outside_recording"
    /// The words are not the ones the anchor was made for, or the anchor was changed.
    case altered
    /// It was made for another recording.
    case otherRecording = "other_recording"
    /// The file is not as long as it should be after what was cut: nobody can say where the
    /// words are in it.
    case recordingChanged = "recording_changed"
    /// The words, or some of them, were cut out.
    case removed
}

enum MacProofBinding: Equatable, Sendable {
    case bound(MacProofAnchor)
    case locked
    case refused(MacProofRefusal)

    var anchor: MacProofAnchor? {
        if case .bound(let anchor) = self { return anchor }
        return nil
    }
}

enum MacProofCheck: Equatable, Sendable {
    case verified(MacProofClip)
    /// Something is locked, or it is not known whether it is. Nothing else is said, not even
    /// whether the proof would hold.
    case locked
    case refused(MacProofRefusal)

    var clip: MacProofClip? {
        if case .verified(let clip) = self { return clip }
        return nil
    }
}

enum MacProofByEar {
    static let standardLeadIn = 1.5
    static let leadIns = 0.0...10.0
    static let longestExcerpt = 600.0
    static let longestQuoteBytes = 32_768
    /// More cuts than this in one recording are not made by a person.
    static let mostRemovedSpans = 4_096
    /// How far a file's length may be off, from encoding it.
    static let lengthTolerance = 0.5

    fileprivate static let longestMilliseconds = Int64(MacSeamlessWire.maxSessionSeconds * 1_000)

    /// Ties words that are being saved to where they were said.
    ///
    /// - Parameters:
    ///   - start: in the time of the recording as it was made, like `end`.
    ///   - locks: how the locks stand right now, `nil` when that is not known.
    static func bind(
        claimID: String,
        kind: MacProofKind,
        quote: String,
        from start: Double,
        to end: Double,
        in source: MacProofSource,
        leadIn: Double = standardLeadIn,
        locks: MacSeamlessPrivacyState?
    ) -> MacProofBinding {
        guard isOpen(locks) else { return .locked }
        guard MacSeamlessWire.isValidIdentifier(claimID), MacSeamlessWire.isValidIdentifier(source.id),
              isValidQuote(quote) else { return .refused(.invalidClaim) }
        guard let recorded = milliseconds(source.recordedSeconds), recorded > 0,
              let from = milliseconds(start), let asked = milliseconds(end),
              // The last word may end a little after the file does. It cannot begin there.
              asked <= recorded + Int64(lengthTolerance * 1_000) else { return .refused(.outsideRecording) }
        let to = min(asked, recorded)
        guard from < to, to - from <= Int64(longestExcerpt * 1_000) else { return .refused(.outsideRecording) }
        let leadIn = leadIn.isFinite ? min(max(leadIn, leadIns.lowerBound), leadIns.upperBound) : standardLeadIn
        let lead = Int64((leadIn * 1_000).rounded())
        let anchor = MacProofAnchor(
            claimID: claimID, kind: kind, sourceID: source.id,
            startMilliseconds: from, endMilliseconds: to, leadInMilliseconds: lead,
            recordedMilliseconds: recorded,
            seal: seal(
                claimID: claimID, kind: kind, sourceID: source.id, start: from, end: to,
                leadIn: lead, recorded: recorded, quote: quote
            )
        )
        // What cannot be played now is no proof to begin with.
        if case .refused(let reason) = locate(anchor, in: source) { return .refused(reason) }
        return .bound(anchor)
    }

    /// Whether `quote` can still be heard where `anchor` says, and where that is by now.
    static func check(
        _ anchor: MacProofAnchor,
        quote: String,
        in source: MacProofSource,
        locks: MacSeamlessPrivacyState?
    ) -> MacProofCheck {
        guard isOpen(locks) else { return .locked }
        guard isValidQuote(quote), anchor.seal == seal(
            claimID: anchor.claimID, kind: anchor.kind, sourceID: anchor.sourceID,
            start: anchor.startMilliseconds, end: anchor.endMilliseconds,
            leadIn: anchor.leadInMilliseconds, recorded: anchor.recordedMilliseconds, quote: quote
        ) else { return .refused(.altered) }
        return locate(anchor, in: source)
    }

    // MARK: Locating

    private static func locate(_ anchor: MacProofAnchor, in source: MacProofSource) -> MacProofCheck {
        guard source.id.utf8.elementsEqual(anchor.sourceID.utf8) else { return .refused(.otherRecording) }
        guard let recorded = milliseconds(source.recordedSeconds),
              let playable = milliseconds(source.playableSeconds), playable > 0,
              recorded == anchor.recordedMilliseconds,
              let cuts = merged(source.removed, within: recorded) else { return .refused(.recordingChanged) }

        var before: Int64 = 0
        var removed: Int64 = 0
        var isCut = false
        for cut in cuts {
            removed += cut.upperBound - cut.lowerBound
            if cut.upperBound <= anchor.startMilliseconds {
                before += cut.upperBound - cut.lowerBound
            } else if cut.lowerBound < anchor.endMilliseconds {
                isCut = true
            }
        }
        guard !isCut else { return .refused(.removed) }
        guard abs(recorded - removed - playable) <= Int64(lengthTolerance * 1_000) else {
            return .refused(.recordingChanged)
        }
        let start = anchor.startMilliseconds - before
        let end = min(anchor.endMilliseconds - before, playable)
        guard start < end else { return .refused(.recordingChanged) }
        return .verified(MacProofClip(
            playFromSeconds: seconds(max(0, start - anchor.leadInMilliseconds)),
            startSeconds: seconds(start),
            endSeconds: seconds(end),
            scrubFraction: Double(start) / Double(playable)
        ))
    }

    /// The cuts in order, those that touch joined. `nil` when one of them makes no sense.
    private static func merged(_ spans: [MacSoundSpan], within recorded: Int64) -> [Range<Int64>]? {
        guard spans.count <= mostRemovedSpans else { return nil }
        var cuts: [Range<Int64>] = []
        cuts.reserveCapacity(spans.count)
        for span in spans {
            guard let start = milliseconds(span.start), let end = milliseconds(span.end), start <= end else { return nil }
            if start < min(end, recorded) { cuts.append(start..<min(end, recorded)) }
        }
        cuts.sort { $0.lowerBound < $1.lowerBound }
        var out: [Range<Int64>] = []
        for cut in cuts {
            if let last = out.last, cut.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, cut.upperBound)
            } else {
                out.append(cut)
            }
        }
        return out
    }

    // MARK: Checks

    private static func isOpen(_ locks: MacSeamlessPrivacyState?) -> Bool {
        guard let locks else { return false }
        return !locks.isLocked
    }

    private static func isValidQuote(_ quote: String) -> Bool {
        quote.utf8.count <= longestQuoteBytes && quote.contains { !$0.isWhitespace }
    }

    private static func milliseconds(_ seconds: Double) -> Int64? {
        guard MacSeamlessWire.isValidOffset(seconds) else { return nil }
        return Int64((seconds * 1_000).rounded())
    }

    private static func seconds(_ milliseconds: Int64) -> Double {
        Double(milliseconds) / 1_000
    }

    /// Each part goes in with its length in front, so that no two different anchors read the
    /// same. The Mac and the iPhone make the same seal of the same anchor.
    private static func seal(
        claimID: String, kind: MacProofKind, sourceID: String, start: Int64, end: Int64,
        leadIn: Int64, recorded: Int64, quote: String
    ) -> String {
        var hash = SHA256()
        // An accent is the same whether it is a character of its own or not.
        let words = quote.precomposedStringWithCanonicalMapping
        for part in [
            "yap.proof.v1", claimID, kind.rawValue, sourceID,
            String(start), String(end), String(leadIn), String(recorded), words
        ] {
            hash.update(data: Data("\(part.utf8.count):".utf8))
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }
}

// MARK: - Keeping an Anchor

extension MacProofAnchor: Codable {
    private enum CodingKeys: String, CodingKey {
        case claimID, kind, sourceID, startMilliseconds, endMilliseconds, leadInMilliseconds
        case recordedMilliseconds, seal
    }

    /// An anchor read back is held to what a new one is.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claimID = try c.decode(String.self, forKey: .claimID)
        kind = try c.decode(MacProofKind.self, forKey: .kind)
        sourceID = try c.decode(String.self, forKey: .sourceID)
        startMilliseconds = try c.decode(Int64.self, forKey: .startMilliseconds)
        endMilliseconds = try c.decode(Int64.self, forKey: .endMilliseconds)
        leadInMilliseconds = try c.decode(Int64.self, forKey: .leadInMilliseconds)
        recordedMilliseconds = try c.decode(Int64.self, forKey: .recordedMilliseconds)
        seal = try c.decode(String.self, forKey: .seal)
        let isValid = MacSeamlessWire.isValidIdentifier(claimID) && MacSeamlessWire.isValidIdentifier(sourceID)
            && startMilliseconds >= 0 && startMilliseconds < endMilliseconds
            && endMilliseconds <= recordedMilliseconds
            && recordedMilliseconds <= MacProofByEar.longestMilliseconds
            && endMilliseconds - startMilliseconds <= Int64(MacProofByEar.longestExcerpt * 1_000)
            && leadInMilliseconds >= 0
            && leadInMilliseconds <= Int64(MacProofByEar.leadIns.upperBound * 1_000)
            && seal.utf8.count == 64
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a proof anchor"))
        }
    }
}

extension MacProofAnchor: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "MacProofAnchor(\(kind.rawValue))" }
    var debugDescription: String { description }
    /// `dump` and a failed test go by this, and would print the seconds.
    var customMirror: Mirror { Mirror(self, children: ["kind": kind.rawValue]) }
}

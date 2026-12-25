import Foundation

/// 16 kHz microphone only. Level is evidence of a nearby voice, never identity or intent.
struct MakimaUtterance {
    private var lead = [Float]()
    private var samples = [Float]()
    private var quiet = 0
    private var near = 0
    private var clear = 0
    private var strongSyllable = false
    private var speechStart = 0
    private(set) var speechRange = 0..<0
    private var previousHalfEnergy: Float?
    private var shiftedNear = 0
    private(set) var foregroundOnly = false
    private(set) var singleWordOnly = false
    private(set) var appLaunchOnly = false
    private(set) var exceededLimit = false
    private var overflow = false
    private var floor: Float = 0.002
    var active: Bool { !samples.isEmpty || overflow }

    mutating func feed(_ chunk: [Float], speech: Bool, allowQuietAppLaunch: Bool = false) -> [Float]? {
        foregroundOnly = false
        appLaunchOnly = false
        singleWordOnly = false
        guard !chunk.isEmpty else { return nil }
        let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        guard rms.isFinite else { self = Self(); return nil }
        if !speech && !active {
            floor = 0.9 * floor + 0.1 * rms
            lead = chunk
            return nil
        }
        if !active { speechStart = lead.count; samples = lead; lead = [] }
        quiet = speech ? 0 : quiet + chunk.count
        if speech && rms >= max(0.012, 4 * floor) { near += chunk.count }
        // Short app names may be clear against the local floor but below the
        // normal near-speech cutoff. Never use these takes for other actions.
        if speech && rms >= max(0.0045, 4 * floor) { clear += chunk.count }
        if speech && rms >= max(0.014, 3 * floor) { strongSyllable = true }
        // A short, distinct voice can straddle fixed DSP boundaries. Check the
        // same two near-level windows offset by half a block. Both halves must
        // be inside speech, and only exact foreground commands can use this.
        if speech, allowQuietAppLaunch, !overflow, chunk.count == TwoStageSpeechGate.chunkSamples {
            let half = chunk.count / 2
            if let previousHalfEnergy {
                let energy = previousHalfEnergy + chunk.prefix(half).reduce(Float(0)) { $0 + $1 * $1 }
                if sqrt(energy / Float(chunk.count)) >= max(0.012, 4 * floor) {
                    shiftedNear += chunk.count
                }
            }
            previousHalfEnergy = chunk.suffix(half).reduce(Float(0)) { $0 + $1 * $1 }
        } else {
            previousHalfEnergy = nil
        }
        if !overflow { samples.append(contentsOf: chunk) }
        if samples.count > 16_000 * 15 { overflow = true; samples.removeAll() }
        guard quiet >= 8_000 else { return nil }
        defer {
            samples = []
            quiet = 0
            near = 0
            clear = 0
            strongSyllable = false
            shiftedNear = 0
            previousHalfEnergy = nil
            overflow = false
        }
        exceededLimit = overflow
        guard !overflow else { return nil }
        speechRange = speechStart..<(samples.count - quiet)
        if near >= 8000 { return samples }
        guard allowQuietAppLaunch, samples.count <= 16_000 * 4 else { return nil }
        if shiftedNear >= 8000 {
            foregroundOnly = true
            return samples
        }
        if clear < 8000 {
            guard samples.count <= 5 * TwoStageSpeechGate.chunkSamples else { return nil }
            // Check the whole short take, including pre-roll. A single syllable
            // can straddle two chunks with only one classified as speech.
            let frame = 160 // 10 ms at 16 kHz
            // If neither block was strong on average, require the entire
            // 100 ms run to be within the detected voice, at the higher level.
            let threshold = strongSyllable ? max(0.012, 3 * floor) : max(0.014, 4 * floor)
            let start = strongSyllable ? 0 : speechStart
            let end = strongSyllable ? samples.count : samples.count - quiet
            var consecutive = 0
            for i in stride(from: start, through: end - frame, by: frame) {
                let energy = samples[i..<(i + frame)].reduce(Float(0)) { $0 + $1 * $1 }
                consecutive = energy >= threshold * threshold * Float(frame) ? consecutive + 1 : 0
                if consecutive >= 10 { break }
            }
            guard consecutive >= 10 else { return nil } // 100 ms, rejects clicks
            singleWordOnly = true
        }
        appLaunchOnly = true
        return samples
    }
}

enum MakimaIntent: Equatable {
    case dictate(String), requestSend, confirmSend, cancel, stop, read

    static func admitted(_ transcript: String?, duringPlayback: Bool) -> Self? {
        guard let intent = transcript.flatMap(Self.init) else { return nil }
        return !duringPlayback || intent == .stop || intent == .cancel ? intent : nil
    }

    init?(_ transcript: String) {
        let utterance = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // Accept "Hey Makima" and common ASR phonetic spellings ("Makeema", "Mackima", "Makema").
        guard let wake = utterance.range(of: #"^hey[ ,]+ma(?:k|ck)(?:i|ee|e)ma[ ,.!?:]+"#,
                                         options: [.regularExpression, .caseInsensitive]) else { return nil }
        let rest = String(utterance[wake.upperBound...])
        if let prefix = rest.range(of: #"^dictate[ ,:]+"#, options: [.regularExpression, .caseInsensitive]) {
            let body = String(rest[prefix.upperBound...])
            guard !body.isEmpty, body.count <= 1000, !body.contains(where: { $0.isNewline }) else { return nil }
            self = .dictate(body)
            return
        }
        switch rest.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".?! ")) {
        case "send message": self = .requestSend
        case "confirm send": self = .confirmSend
        case "cancel": self = .cancel
        case "stop": self = .stop
        case "what's going on", "what is going on", "read this": self = .read
        default: return nil
        }
    }
}

/// A draft belongs to exactly one window and field. A confirmation never supplies its own target.
struct MakimaCommands<Target: Equatable> {
    enum Effect: Equatable {
        case insert(String), ask, submit(String), stop, read, cancelled, none
    }
    private var draft: (target: Target, body: String, expires: TimeInterval, armed: Bool)?
    var pending: Bool { draft != nil }
    var expiresAt: TimeInterval? { draft?.expires }

    mutating func invalidate(unless target: Target?, now: TimeInterval) {
        if let draft, draft.target != target || now >= draft.expires { self.draft = nil }
    }

    mutating func receive(_ intent: MakimaIntent?, target: Target?, value: String?,
                          now: TimeInterval, allowSend: Bool) -> Effect {
        let prior = draft
        draft = nil
        guard let target, let intent else { return .none }
        switch intent {
        case .cancel: return .cancelled
        case .stop: return .stop
        case .read: return .read
        case .dictate(let body):
            guard value == "" else { return .none }
            if allowSend { draft = (target, body, now + 30, false) }
            return .insert(body)
        case .requestSend, .confirmSend:
            guard allowSend, let prior, prior.target == target, now < prior.expires,
                  let value, value.utf8.elementsEqual(prior.body.utf8) else { return .none }
            if intent == .requestSend && !prior.armed {
                draft = (target, prior.body, now + 8, true)
                return .ask
            }
            return intent == .confirmSend && prior.armed ? .submit(prior.body) : .none
        }
    }
}

import Foundation
import Observation

/// Main-thread, process-local feedback. Never retain audio, transcripts, app names or rule IDs.
@Observable final class MakimaDiagnostics {
    enum Outcome: String {
        case blocked = "Audio playback, a nearby mute or unavailable microphone timing blocked commands."
        case focus = "Couldn’t verify a safe focused window. Switch to another window and try again."
        case interrupted = "The audio or focus changed before recognition finished."
        case tooLong = "Continuous speech. Wait for a pause and say the command on its own."
        case unclear = "Speech was too short or too quiet against the background."
        case limited = "Only app launches are available for this speech level or window."
        case failed = "The speech model couldn’t transcribe this audio."
        case noMatch = "No whole phrase matched an active command."
        case speakerShort = "Too little clear speech for Voice ID. Try a longer command phrase."
        case speakerUnavailable = "Voice ID unavailable. Check the enrolled speaker and local speaker model."
        case speakerMismatch = "The voice didn’t clearly match the chosen speaker."
        case matched = "Matched a command. Yap still checks its permissions before running it."
        case reading = "Started narration."
        case declined = "Narration couldn’t start. Check the focused window and reading permissions."
    }

    private(set) var last: Outcome?
    @ObservationIgnored private(set) var counts: [String: Int] = [:]
    @ObservationIgnored private(set) var lastAt: Date?

    func record(_ outcome: Outcome) {
        counts[outcome.rawValue, default: 0] += 1
        lastAt = Date()
        if last != outcome { last = outcome }
    }
}

import Foundation

// This Mac's side of `YapIntercomWhisperProtocol.swift` in YapCore, which yap-helper does not link. The types that
// cross the wire have the same fields and the same limits, and the tests of both packages read
// the same JSON. A change to one belongs in the other.

// Intercom whispers: a line of text sent from one device and spoken softly by the other. From
// the Mac it is spoken into the AirPods and nowhere else; from the iPhone it is spoken by the
// Mac. The device that is going to speak decides, right before it does and again while it does.

// MARK: - Message

enum MacIntercomDirection: String, Codable, CaseIterable, Sendable {
    case macToAirPods
    case phoneToMacSpeaker
}

enum MacIntercomEngine: String, Codable, CaseIterable, Sendable {
    case caramel
    case phonon
}

enum MacIntercomPriority: String, Codable, CaseIterable, Sendable {
    case gentle
    case normal

    /// 0...1.
    var volume: Double { self == .gentle ? 0.35 : 0.6 }
}

/// One whisper. Its limits hold however it was made, coming in over the wire included, and
/// describing or dumping it never shows the message.
struct MacIntercomWhisper: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let maxMessageLength = 240
    static let ttlRange = 5...60
    static let defaultTTLSeconds = 20

    let whisperID: String
    let direction: MacIntercomDirection
    /// One line, at most 240 characters.
    let message: String
    let preferredEngine: MacIntercomEngine
    let priority: MacIntercomPriority
    /// How long after `issuedAt` it may still be spoken: 5 to 60 seconds.
    let ttlSeconds: Int
    /// Seconds since 1970.
    let issuedAt: Double

    init(
        whisperID: String = UUID().uuidString,
        direction: MacIntercomDirection,
        message: String,
        preferredEngine: MacIntercomEngine = .phonon,
        priority: MacIntercomPriority = .gentle,
        ttlSeconds: Int = MacIntercomWhisper.defaultTTLSeconds,
        issuedAt: Double
    ) {
        self.whisperID = whisperID.lowercased()
        self.direction = direction
        self.message = Self.bounded(message)
        self.preferredEngine = preferredEngine
        self.priority = priority
        self.ttlSeconds = min(max(ttlSeconds, Self.ttlRange.lowerBound), Self.ttlRange.upperBound)
        self.issuedAt = issuedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            whisperID: try c.decode(String.self, forKey: .whisperID),
            direction: try c.decode(MacIntercomDirection.self, forKey: .direction),
            message: try c.decode(String.self, forKey: .message),
            preferredEngine: try c.decode(MacIntercomEngine.self, forKey: .preferredEngine),
            priority: try c.decode(MacIntercomPriority.self, forKey: .priority),
            ttlSeconds: try c.decode(Int.self, forKey: .ttlSeconds),
            issuedAt: try c.decode(Double.self, forKey: .issuedAt)
        )
    }

    /// Line breaks and control characters become spaces. A character can be made of any number
    /// of combining marks, so those are limited too.
    static func bounded(_ message: String) -> String {
        var result = ""
        var length = 0, scalars = 0
        for character in message {
            let isBreak = character.isWhitespace
                || character.unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) }
            if isBreak, result.isEmpty || result.last == " " { continue }
            let size = isBreak ? 1 : character.unicodeScalars.count
            guard length < maxMessageLength, scalars + size <= maxMessageLength * 4 else { break }
            result.append(isBreak ? " " : character)
            length += 1
            scalars += size
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    var isWellFormed: Bool {
        MacSeamlessWire.isValidIdentifier(whisperID) && !message.isEmpty && issuedAt.isFinite
    }

    var description: String {
        "MacIntercomWhisper(\(whisperID), \(direction.rawValue), \(message.count) characters)"
    }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["whisperID": whisperID, "direction": direction.rawValue])
    }
}

enum MacIntercomWhisperCodec {
    enum Failure: Error, Equatable, Sendable {
        case tooLarge
        /// Says nothing about the contents: a decoding error can quote them.
        case unreadable
    }

    static let maxFrameBytes = 16 * 1024

    /// - Parameter privacy: the locks on the device that sends. While one is on, nothing leaves.
    static func encode(_ whisper: MacIntercomWhisper, privacy: MacSeamlessPrivacyState) throws -> Data {
        guard !privacy.isLocked else { throw MacIntercomRefusal.privacyLocked }
        guard whisper.isWellFormed else { throw MacIntercomRefusal.malformed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(whisper)
    }

    static func decode(_ data: Data) throws -> MacIntercomWhisper {
        guard data.count <= maxFrameBytes else { throw Failure.tooLarge }
        guard let whisper = try? JSONDecoder().decode(MacIntercomWhisper.self, from: data), whisper.isWellFormed else {
            throw Failure.unreadable
        }
        return whisper
    }
}

// MARK: - Gate

/// Where sound comes out right now.
enum MacIntercomRoute: String, Codable, CaseIterable, Sendable {
    case airPods
    case bluetoothHeadphones
    case wiredHeadphones
    case builtInSpeaker
    case externalSpeaker
    case airPlay
    case car
    case unknown

    /// Heard by the person wearing it and by nobody else. Bluetooth alone does not make it so:
    /// a Bluetooth device that may be a loudspeaker is `.unknown`.
    var isPrivate: Bool {
        switch self {
        case .airPods, .bluetoothHeadphones, .wiredHeadphones: return true
        case .builtInSpeaker, .externalSpeaker, .airPlay, .car, .unknown: return false
        }
    }
}

/// How things stand on the device that is to speak.
struct MacIntercomContext: Equatable, Sendable {
    var route: MacIntercomRoute
    /// The headphones are in or on the ears. False when that is not known.
    var isActivelyWorn: Bool
    /// A phone, FaceTime or other call is going on.
    var isCallActive: Bool
    var privacy: MacSeamlessPrivacyState

    init(route: MacIntercomRoute, isActivelyWorn: Bool, isCallActive: Bool, privacy: MacSeamlessPrivacyState) {
        self.route = route
        self.isActivelyWorn = isActivelyWorn
        self.isCallActive = isCallActive
        self.privacy = privacy
    }
}

enum MacIntercomRefusal: String, Error, Equatable, Sendable, CaseIterable {
    case privacyLocked
    case malformed
    case duplicate
    case expired
    /// Issued in the future: the clocks disagree too much to tell how old it is.
    case clockMismatch
    case callActive
    /// It would come out of a loudspeaker.
    case routeNotPrivate
    case headphonesNotWorn
}

/// Decides whether a whisper is spoken here. Used on whichever device is to speak.
struct MacIntercomWhisperGate: Equatable, Sendable {
    /// How far ahead the other device's clock may be.
    static let clockToleranceSeconds = 5.0
    /// Well past the time a whisper could still be spoken.
    static let rememberedSeconds = 600.0

    /// When each whisper was let through, by its ID.
    private var spoken: [String: Double] = [:]

    init() {}

    /// Lets a whisper through once. One that is refused can be tried again until it expires,
    /// say when the AirPods go in.
    mutating func admit(
        _ whisper: MacIntercomWhisper, context: MacIntercomContext, now: Date
    ) -> Result<MacIntercomWhisper, MacIntercomRefusal> {
        if context.privacy.isLocked { return .failure(.privacyLocked) }
        guard whisper.isWellFormed else { return .failure(.malformed) }
        guard spoken[whisper.whisperID] == nil else { return .failure(.duplicate) }
        let time = now.timeIntervalSince1970
        guard time >= whisper.issuedAt - Self.clockToleranceSeconds else { return .failure(.clockMismatch) }
        guard time <= whisper.issuedAt + Double(whisper.ttlSeconds) else { return .failure(.expired) }
        if let refusal = Self.refusal(for: whisper.direction, context: context) { return .failure(refusal) }

        spoken = spoken.filter { time - $0.value <= Self.rememberedSeconds }
        spoken[whisper.whisperID] = time
        return .success(whisper)
    }

    /// Why nothing may be spoken in this direction as things stand, or nil.
    ///
    /// Ask again whenever the route, the ears, a call or a lock changes while a whisper is
    /// being spoken, and stop at once when there is an answer: with the AirPods out, the rest
    /// of it would come from the loudspeaker.
    static func refusal(
        for direction: MacIntercomDirection, context: MacIntercomContext
    ) -> MacIntercomRefusal? {
        if context.privacy.isLocked { return .privacyLocked }
        if context.isCallActive { return .callActive }
        switch direction {
        case .phoneToMacSpeaker:
            return nil
        case .macToAirPods:
            if !context.route.isPrivate { return .routeNotPrivate }
            return context.isActivelyWorn ? nil : .headphonesNotWorn
        }
    }
}

// MARK: - Handler

/// Speaks the whispers this Mac receives, one after the other. What it needs from the app is
/// handed in: how things stand, and a voice that can be stopped.
@MainActor
final class MacIntercomWhisperHandler {
    enum Outcome: Equatable {
        case speaking
        /// Another whisper is being spoken. This one is checked again when its turn comes.
        case waiting
        case refused(MacIntercomRefusal)
    }

    static let maxWaiting = 4

    private let context: () -> MacIntercomContext
    private let now: () -> Date
    private let speak: (MacIntercomWhisper) -> Void
    private let stop: () -> Void
    private var gate = MacIntercomWhisperGate()
    private var waiting: [MacIntercomWhisper] = []
    private(set) var speakingID: String?

    /// - Parameters:
    ///   - speak: starts speaking. The app calls `finishedSpeaking` when it is done, and
    ///     `contextChanged` right before the first sound, since a voice can take a while to load.
    ///   - stop: silences it at once.
    init(
        context: @escaping () -> MacIntercomContext,
        now: @escaping () -> Date = Date.init,
        speak: @escaping (MacIntercomWhisper) -> Void,
        stop: @escaping () -> Void
    ) {
        self.context = context
        self.now = now
        self.speak = speak
        self.stop = stop
    }

    func receive(_ data: Data) -> Outcome {
        guard let whisper = try? MacIntercomWhisperCodec.decode(data) else { return .refused(.malformed) }
        return receive(whisper)
    }

    func receive(_ whisper: MacIntercomWhisper) -> Outcome {
        guard speakingID != nil else { return begin(whisper) }
        // Asked of a copy: nothing counts as spoken until it is.
        var trial = gate
        if case .failure(let refusal) = trial.admit(whisper, context: context(), now: now()) { return .refused(refusal) }
        if waiting.contains(where: { $0.whisperID == whisper.whisperID }) { return .refused(.duplicate) }
        if waiting.count == Self.maxWaiting { waiting.removeFirst() }
        waiting.append(whisper)
        return .waiting
    }

    private func begin(_ whisper: MacIntercomWhisper) -> Outcome {
        switch gate.admit(whisper, context: context(), now: now()) {
        case .failure(let refusal):
            return .refused(refusal)
        case .success(let admitted):
            speakingID = admitted.whisperID
            speakingDirection = admitted.direction
            speak(admitted)
            return .speaking
        }
    }

    private var speakingDirection = MacIntercomDirection.macToAirPods

    /// The route, the ears, a call or a lock changed. Stops what may no longer be heard, and
    /// forgets what is waiting when a lock is on.
    func contextChanged() {
        let context = context()
        if context.privacy.isLocked { waiting.removeAll() }
        guard speakingID != nil,
              MacIntercomWhisperGate.refusal(for: speakingDirection, context: context) != nil else { return }
        speakingID = nil
        stop()
        speakNext()
    }

    func finishedSpeaking(_ whisperID: String) {
        guard whisperID == speakingID else { return }
        speakingID = nil
        speakNext()
    }

    private func speakNext() {
        while speakingID == nil, !waiting.isEmpty { _ = begin(waiting.removeFirst()) }
    }
}

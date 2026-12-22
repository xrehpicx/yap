import Foundation

// Intercom whispers: a line of text sent from one device and spoken softly by the other. From
// the Mac it is spoken into the AirPods and nowhere else; from the iPhone it is spoken by the
// Mac. The device that is going to speak decides, right before it does and again while it does.

// MARK: - Message

public enum YapIntercomDirection: String, Codable, CaseIterable, Sendable {
    case macToAirPods
    case phoneToMacSpeaker
}

public enum YapIntercomEngine: String, Codable, CaseIterable, Sendable {
    case caramel
    case phonon
}

public enum YapIntercomPriority: String, Codable, CaseIterable, Sendable {
    case gentle
    case normal

    /// 0...1.
    public var volume: Double { self == .gentle ? 0.35 : 0.6 }
}

/// One whisper. Its limits hold however it was made, coming in over the wire included, and
/// describing or dumping it never shows the message.
public struct YapIntercomWhisper: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let maxMessageLength = 240
    public static let ttlRange = 5...60
    public static let defaultTTLSeconds = 20

    public let whisperID: String
    public let direction: YapIntercomDirection
    /// One line, at most 240 characters.
    public let message: String
    public let preferredEngine: YapIntercomEngine
    public let priority: YapIntercomPriority
    /// How long after `issuedAt` it may still be spoken: 5 to 60 seconds.
    public let ttlSeconds: Int
    /// Seconds since 1970.
    public let issuedAt: Double

    public init(
        whisperID: String = UUID().uuidString,
        direction: YapIntercomDirection,
        message: String,
        preferredEngine: YapIntercomEngine = .phonon,
        priority: YapIntercomPriority = .gentle,
        ttlSeconds: Int = YapIntercomWhisper.defaultTTLSeconds,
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            whisperID: try c.decode(String.self, forKey: .whisperID),
            direction: try c.decode(YapIntercomDirection.self, forKey: .direction),
            message: try c.decode(String.self, forKey: .message),
            preferredEngine: try c.decode(YapIntercomEngine.self, forKey: .preferredEngine),
            priority: try c.decode(YapIntercomPriority.self, forKey: .priority),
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
        YapSeamlessWire.isValidIdentifier(whisperID) && !message.isEmpty && issuedAt.isFinite
    }

    public var description: String {
        "YapIntercomWhisper(\(whisperID), \(direction.rawValue), \(message.count) characters)"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["whisperID": whisperID, "direction": direction.rawValue])
    }
}

public enum YapIntercomWhisperCodec {
    public enum Failure: Error, Equatable, Sendable {
        case tooLarge
        /// Says nothing about the contents: a decoding error can quote them.
        case unreadable
    }

    public static let maxFrameBytes = 16 * 1024

    /// - Parameter privacy: the locks on the device that sends. While one is on, nothing leaves.
    public static func encode(_ whisper: YapIntercomWhisper, privacy: YapSeamlessPrivacyState) throws -> Data {
        guard !privacy.isLocked else { throw YapIntercomRefusal.privacyLocked }
        guard whisper.isWellFormed else { throw YapIntercomRefusal.malformed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(whisper)
    }

    public static func decode(_ data: Data) throws -> YapIntercomWhisper {
        guard data.count <= maxFrameBytes else { throw Failure.tooLarge }
        guard let whisper = try? JSONDecoder().decode(YapIntercomWhisper.self, from: data), whisper.isWellFormed else {
            throw Failure.unreadable
        }
        return whisper
    }
}

// MARK: - Gate

/// Where sound comes out right now.
public enum YapIntercomRoute: String, Codable, CaseIterable, Sendable {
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
    public var isPrivate: Bool {
        switch self {
        case .airPods, .bluetoothHeadphones, .wiredHeadphones: return true
        case .builtInSpeaker, .externalSpeaker, .airPlay, .car, .unknown: return false
        }
    }
}

/// How things stand on the device that is to speak.
public struct YapIntercomContext: Equatable, Sendable {
    public var route: YapIntercomRoute
    /// The headphones are in or on the ears. False when that is not known.
    public var isActivelyWorn: Bool
    /// A phone, FaceTime or other call is going on.
    public var isCallActive: Bool
    public var privacy: YapSeamlessPrivacyState

    public init(route: YapIntercomRoute, isActivelyWorn: Bool, isCallActive: Bool, privacy: YapSeamlessPrivacyState) {
        self.route = route
        self.isActivelyWorn = isActivelyWorn
        self.isCallActive = isCallActive
        self.privacy = privacy
    }
}

public enum YapIntercomRefusal: String, Error, Equatable, Sendable, CaseIterable {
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
public struct YapIntercomWhisperGate: Equatable, Sendable {
    /// How far ahead the other device's clock may be.
    public static let clockToleranceSeconds = 5.0
    /// Well past the time a whisper could still be spoken.
    static let rememberedSeconds = 600.0

    /// When each whisper was let through, by its ID.
    private var spoken: [String: Double] = [:]

    public init() {}

    /// Lets a whisper through once. One that is refused can be tried again until it expires,
    /// say when the AirPods go in.
    public mutating func admit(
        _ whisper: YapIntercomWhisper, context: YapIntercomContext, now: Date
    ) -> Result<YapIntercomWhisper, YapIntercomRefusal> {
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
    public static func refusal(
        for direction: YapIntercomDirection, context: YapIntercomContext
    ) -> YapIntercomRefusal? {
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

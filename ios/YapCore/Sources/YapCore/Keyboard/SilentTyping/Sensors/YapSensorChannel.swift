import Foundation
import notify

// Yap has the microphone and the motion sensors, and the keyboard has neither. What the two say to
// each other about Murmur and Backbeat goes over Darwin notifications, each with one number to it.
// The words of a Murmur are never in one: they go through a file in the App Group
// (`YapMurmurHandoff`), which takes Full Access.

/// One number, from one process to the other, about a field: what is asked for or going on, and
/// until when that holds if nothing more is heard.
///
/// Every one runs out by itself. A keyboard that iOS ended leaves no sensor on, and a Yap that was
/// ended leaves no key dead.
public struct YapSensorSignal: Equatable, Sendable {
    /// Which field it is about, by a number the keyboard made up for it. It says nothing of the field.
    public let tag: UInt32
    /// 0 to 3.
    public let flags: UInt8
    /// By `ProcessInfo.systemUptime`, which is the same in both, to a tenth of a second.
    public let until: TimeInterval

    private static let latest = TimeInterval((1 << 30) - 1) / 10

    public init(tag: UInt32, flags: UInt8, until: TimeInterval) {
        self.tag = tag
        self.flags = flags & 3
        self.until = YapBounds.clamp((until * 10).rounded() / 10, to: 0...Self.latest, or: 0)
    }

    public init(rawValue: UInt64) {
        self.init(
            tag: UInt32(truncatingIfNeeded: rawValue >> 32), flags: UInt8(truncatingIfNeeded: (rawValue >> 30) & 3),
            until: TimeInterval(rawValue & ((1 << 30) - 1)) / 10
        )
    }

    public var rawValue: UInt64 {
        UInt64(tag) << 32 | UInt64(flags) << 30 | UInt64((until * 10).rounded())
    }

    /// - Parameter longest: one that claims to hold for longer than anybody asks for is not believed.
    public func holds(at now: TimeInterval, longest: TimeInterval) -> Bool {
        flags != 0 && until > now && until - now <= longest + 0.1
    }
}

/// What the keyboard asks Yap to listen for, for as long as it is up in a field where that may be
/// done. Asked again every couple of seconds.
public struct YapSensorLease: Equatable, Sendable {
    public static let duration: TimeInterval = 5
    public static let renewal: TimeInterval = 2

    public struct Wants: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let backbeat = Wants(rawValue: 1)
        public static let murmur = Wants(rawValue: 2)
    }

    public var field: UInt32
    public var wants: Wants
    public var until: TimeInterval

    public init(field: UInt32, wants: Wants, until: TimeInterval) {
        self.field = field
        self.wants = wants
        self.until = until
    }

    /// `nil` for one that is over, or asks for nothing.
    public init?(_ rawValue: UInt64, now: TimeInterval) {
        let signal = YapSensorSignal(rawValue: rawValue)
        guard signal.holds(at: now, longest: Self.duration) else { return nil }
        self.init(field: signal.tag, wants: Wants(rawValue: signal.flags), until: signal.until)
    }

    public var rawValue: UInt64 { YapSensorSignal(tag: field, flags: wants.rawValue, until: until).rawValue }

    /// What of the suite's sensors a keyboard may ask for.
    ///
    /// Both take Full Access: without it Yap has no word from the App Group that a keyboard is up,
    /// and listens for none. And both take a Privacy Lock that is known to be off: under it Yap reads
    /// no sensor for a keyboard.
    public static func wants(allowedBy gate: YapSilentGate) -> Wants {
        var wants: Wants = []
        guard gate.hasFullAccess, !gate.isPrivacyLocked else { return wants }
        if gate.allows(YapSilentFeature.backbeat) { wants.insert(.backbeat) }
        if gate.allows(YapSilentFeature.murmur) { wants.insert(.murmur) }
        return wants
    }
}

/// How a Murmur stands, as Yap tells the keyboard.
public struct YapMurmurSignal: Equatable, Sendable {
    public enum Phase: UInt8, Sendable {
        case none = 0
        /// The iPhone is at the ear, and Yap is listening.
        case listening = 1
        /// The words are in the file.
        case ready = 2
    }

    /// Said again before it runs out, for as long as it goes on.
    public static let duration: TimeInterval = 5
    public static let renewal: TimeInterval = 2

    public var field: UInt32
    public var phase: Phase
    public var until: TimeInterval

    public init(field: UInt32, phase: Phase, until: TimeInterval) {
        self.field = field
        self.phase = phase
        self.until = until
    }

    /// One that has run out says that there is none.
    public init(_ rawValue: UInt64, now: TimeInterval) {
        let signal = YapSensorSignal(rawValue: rawValue)
        let phase = signal.holds(at: now, longest: Self.duration) ? Phase(rawValue: signal.flags) ?? .none : .none
        self.init(field: signal.tag, phase: phase, until: signal.until)
    }

    public var rawValue: UInt64 { YapSensorSignal(tag: field, flags: phase.rawValue, until: until).rawValue }
}

/// A Darwin notification that carries one number. Both processes see the last one that was said.
@MainActor
public final class YapSensorChannel {
    public enum Name: String, CaseIterable, Sendable {
        /// `YapSensorLease`, from the keyboard.
        case lease = "com.yap-dictate.ios.darwin.sensorLease"
        /// `YapMurmurSignal`, from Yap.
        case murmur = "com.yap-dictate.ios.darwin.sensorMurmur"
        /// When the back of the iPhone was tapped, from Yap: a `Double`, by the uptime.
        case backbeat = "com.yap-dictate.ios.darwin.sensorBackbeat"
    }

    private let name: String
    /// `nil` when the system would not have it: nothing is then said or heard.
    private nonisolated(unsafe) var token: Int32?

    public convenience init(_ name: Name) { self.init(name: name.rawValue) }

    init(name: String) {
        self.name = name
        var token: Int32 = 0
        self.token = notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
    }

    deinit {
        if let token { notify_cancel(token) }
    }

    public var value: UInt64 {
        var value: UInt64 = 0
        guard let token, notify_get_state(token, &value) == NOTIFY_STATUS_OK else { return 0 }
        return value
    }

    public func post(_ value: UInt64) {
        guard let token, notify_set_state(token, value) == NOTIFY_STATUS_OK else { return }
        notify_post(name)
    }

    /// Tells `take` each number that is said from here on, on the main thread.
    public func observe(_ take: @escaping @MainActor (UInt64) -> Void) {
        if let token { notify_cancel(token) }
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, .main) { token in
            var value: UInt64 = 0
            guard notify_get_state(token, &value) == NOTIFY_STATUS_OK else { return }
            MainActor.assumeIsolated { take(value) }
        }
        self.token = status == NOTIFY_STATUS_OK ? token : nil
    }
}

/// The words of a Murmur on their way to the keyboard: one file, read once.
///
/// Two processes share no memory, so the words are on the disk for the moment it takes the keyboard
/// to fetch them, and it is told at once that they are there. They are for the field that the iPhone
/// was lifted from and for no other. The file goes as it is read, whatever comes of it, and Yap takes
/// it away as it starts, as it goes to the background, when Privacy Lock goes on and after `lifetime`;
/// the keyboard does as it goes, and before it first listens.
public struct YapMurmurHandoff: Sendable {
    /// Older than this, the words were not fetched in time.
    public static let lifetime: TimeInterval = 5

    private struct Words: Codable {
        var field: UInt32
        var savedAt: Date
        var text: String
    }

    private let file: URL

    public init(directory: URL) {
        file = directory.appendingPathComponent("yap.shared.murmurWords.v1.json")
    }

    /// - Parameter isPrivacyLockConfirmedOff: asked right before the words are written, and again
    ///   after: a lock that went on in between finds none.
    /// - Returns: whether the words are there to be fetched.
    public func leave(_ text: String, for field: UInt32, now: Date = Date(), isPrivacyLockConfirmedOff: () -> Bool) -> Bool {
        remove()
        // Not `.atomic`: that writes another file first, which nobody would take away if Yap were ended
        // in the middle of it. Nobody reads this one before it is told that it is whole.
        guard !text.isEmpty, let data = try? JSONEncoder().encode(Words(field: field, savedAt: now, text: text)),
              isPrivacyLockConfirmedOff(),
              (try? data.write(to: file, options: .completeFileProtection)) != nil, isPrivacyLockConfirmedOff() else {
            remove()
            return false
        }
        return true
    }

    /// The words, when they are for `field`. The file goes first, whoever they are for.
    public func take(for field: UInt32, isPrivacyLocked: Bool, now: Date = Date()) -> String? {
        let data = isPrivacyLocked ? nil : try? Data(contentsOf: file)
        remove()
        guard let data, let words = try? JSONDecoder().decode(Words.self, from: data), words.field == field,
              (-1...Self.lifetime).contains(now.timeIntervalSince(words.savedAt)) else { return nil }
        return words.text
    }

    public func remove() { try? FileManager.default.removeItem(at: file) }
}

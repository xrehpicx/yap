import Foundation

// What every touch on the keyboard feels like, in one table, and the rules that keep it from
// turning into a buzz. This decides; the keyboard extension owns the generators and the timer.
//
// Ask it only about haptics the user has switched on, and prepare the generators it names.

// MARK: - Commands

/// The generators the keyboard plays. There is no heavy one and no notification: those belong
/// to the system.
public enum YapHapticGeneratorKind: String, CaseIterable, Sendable {
    case light
    case medium
    case soft
    case rigid
    /// A selection change. It has one strength, and `intensity` means nothing to it.
    case selection
}

/// A second tick, some time after the first.
public struct YapHapticFollowUp: Equatable, Sendable {
    public var delayMs: Int
    public var generator: YapHapticGeneratorKind
    public var intensity: Double
    /// Hand this back to `followUpDue` when the delay is over. It is refused by then if another
    /// key went down in the meantime. No two are ever the same, not even from two engines, so a
    /// timer that outlives its engine cannot set off a tick of the next one.
    public var cancelToken: UUID

    public init(delayMs: Int, generator: YapHapticGeneratorKind, intensity: Double, cancelToken: UUID) {
        self.delayMs = delayMs
        self.generator = generator
        self.intensity = YapHapticCommand.clamped(intensity)
        self.cancelToken = cancelToken
    }
}

/// One thing to play now.
public struct YapHapticCommand: Equatable, Sendable {
    public var generator: YapHapticGeneratorKind
    /// From 0 to 1.
    public var intensity: Double
    public var followUp: YapHapticFollowUp?

    public init(generator: YapHapticGeneratorKind, intensity: Double, followUp: YapHapticFollowUp? = nil) {
        self.generator = generator
        self.intensity = Self.clamped(intensity)
        self.followUp = followUp
    }

    static func clamped(_ intensity: Double) -> Double {
        intensity.isFinite ? min(max(intensity, 0), 1) : 0
    }
}

// MARK: - Surfaces

/// What the keys are made of, as far as a fingertip can tell.
public enum YapHapticSurface: String, CaseIterable, Sendable {
    case standard
    case glass
    /// Glass with no letters on it.
    case glassBlank
    /// Glass with no keys on it.
    case phantom
    /// Sculpted keycaps.
    case hardwareDeck

    /// - Parameters:
    ///   - themeRawValue: `YapKeyboardThemeID.rawValue`. A string, so that a theme need not
    ///     exist in this build.
    ///   - keycap: The theme's `YapKeyboardThemeVariant.surface`.
    public init(themeRawValue: String, keycap: YapKeycapSurfaceStyle) {
        switch themeRawValue {
        case "phantomGlass": self = .phantom
        case "glassBlank": self = .glassBlank
        default:
            switch keycap {
            case .flatGlass: self = .glass
            case .sculptedBevel, .pbtDish: self = .hardwareDeck
            default: self = .standard
            }
        }
    }

    /// F and J have a ridge to find by touch, because there is nothing to find by eye.
    var hasHomeRowAnchors: Bool { self == .phantom || self == .glassBlank }

    fileprivate var characterFeel: Feel {
        switch self {
        case .standard: return Feel(.light, 0.6)
        case .glass, .glassBlank, .phantom: return Feel(.soft, 0.6)
        case .hardwareDeck: return Feel(.rigid, 0.45)
        }
    }
}

private struct Feel {
    var generator: YapHapticGeneratorKind
    var intensity: Double

    init(_ generator: YapHapticGeneratorKind, _ intensity: Double) {
        self.generator = generator
        self.intensity = intensity
    }
}

// MARK: - Events

/// Where a gesture can go no further.
public enum YapHapticWall: String, CaseIterable, Sendable {
    case documentEnd
    case tapeEnd
    /// The app changed the text, and Tape will not touch it.
    case tapeAbort
}

/// Something the finger did, or did to the text.
public enum YapHapticEvent: Equatable, Sendable {
    // Keys, as they go down.
    case character(Character)
    case space
    /// Space, and autocorrect changed the word before it. See `YapSpaceTell`.
    case spaceAutocorrected
    /// Space, and autocorrect left alone a word it very nearly changed. See `YapSpaceTell`.
    case spaceNearMiss
    case delete
    case returnKey
    case send
    case shiftArm
    case capsLock
    /// Any key coming up. Never felt.
    case keyUp

    // Glide.
    case glideStart
    case glideCrossing
    case glideCommit(isLowConfidence: Bool)

    // The cursor. One movement is one event: see `cursorMoved`.
    case trackpadEngage
    case cursorTick
    case cursorWordBoundary
    case cursorLineJump
    case wall(YapHapticWall)

    // Deleting.
    case deleteSwipeWordOut
    case deleteSwipeWordRestored
    case sentenceSeam

    // Tape and Stretch.
    case tapeCheckpoint
    /// A checkpoint where dictation or a paste went in.
    case tapeInsertCheckpoint
    /// Stretch took one more letter, the `step`th of this pull. The first is 1.
    case stretchLetter(step: Int)

    // The microphone.
    case micPress
    case micLatch
    case micRelease

    /// The event for one movement of the cursor. The largest thing it crossed is felt in place
    /// of the others.
    public static func cursorMoved(crossedWord: Bool, crossedLine: Bool) -> YapHapticEvent {
        crossedLine ? .cursorLineJump : crossedWord ? .cursorWordBoundary : .cursorTick
    }

    /// A key typed one after another, whose strength follows the typing speed.
    var isTypingKey: Bool {
        switch self {
        case .character, .space, .spaceAutocorrected, .spaceNearMiss, .delete, .returnKey, .send, .shiftArm,
             .capsLock:
            return true
        default:
            return false
        }
    }

    /// The start of something new, which a tick still owed from before must not run into.
    var isTouchDown: Bool {
        isTypingKey || self == .glideStart || self == .trackpadEngage || self == .micPress
    }

    /// Comes as fast as the finger moves.
    var isGestureMovement: Bool {
        isGestureTick || self == .cursorWordBoundary || self == .cursorLineJump
    }

    /// The least of those movements, and the first to go when there are too many.
    var isGestureTick: Bool {
        switch self {
        case .cursorTick, .stretchLetter: return true
        default: return false
        }
    }
}

// MARK: - Tells

/// What Space has to say about the word it finished.
public enum YapSpaceTell: String, CaseIterable, Sendable {
    case none
    case autocorrected
    case nearMiss

    public var event: YapHapticEvent {
        switch self {
        case .none: return .space
        case .autocorrected: return .spaceAutocorrected
        case .nearMiss: return .spaceNearMiss
        }
    }

    /// A correction that scored from here up to `YapKeyboardEditDistance.autoApplyScore` was a
    /// near miss: two slips onto the next key, say. One that scored higher was held back for a
    /// better reason, such as the word looking like a name.
    public static let nearMissScore = 0.85

    /// A word autocorrect does not know is not a mistake: it may be a name, slang, or Hindi in
    /// Latin letters. So being unknown is never enough. There must be one correction that came
    /// very close with no rival, and the word must not be one people type on purpose.
    ///
    /// - Parameters:
    ///   - typed: The word as the user typed it.
    ///   - committed: The word as it stands in the text now.
    ///   - isKnownWord: `typed` is in a dictionary, learned, or was put back by the user.
    ///   - declinedCorrection: The best correction that was not applied, if there was one.
    ///   - declinedScore: Its score, from `YapKeyboardEditDistance.score`.
    ///   - declinedMargin: How far it scored ahead of the next best.
    public static func resolve(
        typed: String,
        committed: String,
        isKnownWord: Bool,
        declinedCorrection: String? = nil,
        declinedScore: Double = 0,
        declinedMargin: Double = 0
    ) -> YapSpaceTell {
        let word = YapKeyboardEditDistance.normalized(typed)
        // Capitals and curly apostrophes are put right all the time. That is not another word.
        if word != YapKeyboardEditDistance.normalized(committed) { return .autocorrected }
        guard !isKnownWord, word.count >= 4, !hinglish.contains(word), let declinedCorrection,
              YapKeyboardEditDistance.normalized(declinedCorrection) != word,
              declinedScore >= nearMissScore, declinedScore < YapKeyboardEditDistance.autoApplyScore,
              declinedMargin >= YapKeyboardEditDistance.autoApplyMargin
        else { return .none }
        return .nearMiss
    }

    /// Hindi as it is typed in Latin letters, of four letters and more, where an English word
    /// is a key or two away. Not a dictionary: the words most often typed.
    static let hinglish: Set<String> = Set("""
        aana aaja aaya aaye aaiye aage aaram aapka aapko aapki aapke aisa aise aisi abhi accha acha achha achhe \
        achhi achi ache agar agla apna apne apni apka apko apki arre arey aram atta baad baar baat baatein baap \
        badhiya bahut bahot baith baki bana banao banaya bande batao batana bata bataya bech beta beti bhai bhaiya \
        bhej bhejo bhejna bhejdo bhee bhen bhej bilkul bola bole bolo bolna boli bura chal chale chalo chalna \
        chalta chalega chahiye chaiye chai chhod chhodo chod chodo chota choti chup daal dekh dekha dekho dekhna \
        dena dete deta dhanyavad dhyan didi dikha dikhao dilli dono dost doston dusra dusre fikar gaana gaya gayi \
        gaye ghar ghumne haan haanji hain hafta hamara hamare hamesha hogaya hoga hogi honge hota hote hoti hona \
        hojayega hume humko isko iska iske iski itna itne jaana jaane jaao jaate jaata jaati jaisa jaise jaldi jana \
        jata jate jati jayega jayenge jeeja jhoot jitna jyada zyada kaam kahan kaha kahin kahi kaisa kaise kaisi \
        kabhi karna karne karo karke karta karte karti karega karenge karunga karungi karwa khana khaana khaya \
        khush khud kitna kitne kitni kiya kisi kisko kiska kuch kuchh kyun kyon kyunki kyuki lagta laga lagega lena \
        lekin liya liye likh likho lunga maine mera mere meri mein mila milo milna milte milenge mujhe mujhko \
        mujhse matlab maza mast mausam naam nahi nahin nahee nashta neend paani paisa paise pata padha padhai padta \
        pehle pehla phir pyaar pyar raat rahe raha rahi rakh rakho rehna roti ruko ruk saath saari saara sabhi \
        sabko sahi sakta sakte sakti samajh samjha samjhe samjho shaadi shayad shukriya subah suno sunna tak tera \
        tere teri theek thik thoda thodi thode tujhe tumhara tumhari tumko unka unko unki uska usko uski uske waala \
        wala wale wali waha wahan wahi waise waisa waqt yaad yaar yahan yaha yahi yeh zaroor zaruri zindagi
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}

// MARK: - Engine

/// Decides what is felt, and when nothing is. The same calls always give the same commands, but
/// for the tokens: it reads no clock and plays nothing.
///
/// Times are seconds on any clock that only goes forward, the same one for every call:
/// `UITouch.timestamp` and `ProcessInfo.systemUptime` agree. A time that is negative, not finite
/// or behind the last one is refused, and nothing is felt. `reset` starts the clock afresh.
public struct YapHapticChoreographyEngine: Equatable, Sendable {
    /// No two ticks are closer together than this, or they smear into one.
    public static let minimumSpacing: TimeInterval = 0.045
    /// A finger that moves faster than this many ticks a second is felt at words and lines only.
    public static let gestureTicksPerSecond = 20.0
    /// How far back its speed is measured.
    private static let gestureRateWindow: TimeInterval = 0.250
    /// Between the two ticks of a correction: far enough apart to be counted as two.
    public static let autocorrectDelayMs = 75
    /// A second tick later than this belongs to nothing any more.
    static let followUpGrace: TimeInterval = 0.050
    /// Nothing that can come again and again is stronger than this. Only a wall is 1.0.
    public static let repeatingCeiling = 0.85
    public static let soundPackTrim = 0.85
    public static let relaxedInterval: TimeInterval = 0.250
    public static let fastInterval: TimeInterval = 0.090
    public static let fastTypingScale = 0.6
    /// The letter of a pull at which Stretch is as strong as it gets.
    public static let stretchFullStep = 8
    /// A selection tick has no strength of its own. This only keeps it under the ceiling.
    static let selectionIntensity = 0.5
    private static let clockTolerance: TimeInterval = 1e-6

    private struct PendingFollowUp: Equatable, Sendable {
        var token: UUID
        var dueAt: TimeInterval
        var generator: YapHapticGeneratorKind
        var intensity: Double
    }

    public var surface: YapHapticSurface
    /// A sound pack is playing key sounds. Heard and felt together, less has to be felt.
    public var isSoundPackActive: Bool

    /// The last event that was believed, felt or not.
    private var lastEventAt: TimeInterval?
    private var lastPlayedAt: TimeInterval?
    private var lastKeyAt: TimeInterval?
    /// Walls already felt, until the finger moves away.
    private var walls: Set<YapHapticWall> = []
    private var pending: PendingFollowUp?
    /// The movements of the last quarter second, felt or not.
    private var movements: [TimeInterval] = []

    public init(surface: YapHapticSurface = .standard, isSoundPackActive: Bool = false) {
        self.surface = surface
        self.isSoundPackActive = isSoundPackActive
    }

    /// The keyboard went away, or another field came up. Tokens handed out before stay refused.
    public mutating func reset() {
        lastEventAt = nil
        lastPlayedAt = nil
        lastKeyAt = nil
        walls = []
        pending = nil
        movements = []
    }

    // MARK: Playing

    /// What to play for `event`, or `nil` for nothing.
    ///
    /// - Parameter isTouch: A finger on the keyboard caused it. Text that arrives by itself, a
    ///   hardware keyboard and an assistive action are never felt.
    public mutating func command(
        for event: YapHapticEvent, at now: TimeInterval, isTouch: Bool = true
    ) -> YapHapticCommand? {
        guard isTouch, event != .keyUp else { return nil }
        // The key did go down, whatever time it says it was.
        if event.isTouchDown { pending = nil }
        guard YapPolishClock.isValid(now, after: lastEventAt) else { return nil }
        lastEventAt = now

        // Typing speed is that of the keys, felt or not.
        var scale = 1.0
        if event.isTypingKey {
            scale = lastKeyAt.map { Self.velocityScale(interval: now - $0) } ?? 1
            lastKeyAt = now
        }
        if case let .wall(wall) = event {
            if walls.contains(wall) { return nil }
        } else {
            walls.removeAll()
        }

        // Ticks step aside altogether in a fast movement. Thinned out instead, they would take
        // the 45 ms that a word or a line needs to itself.
        let isTooFast = event.isGestureMovement && noteMovement(at: now)
        guard let feel = feel(for: event), !(isTooFast && event.isGestureTick), hasPassedFloor(at: now) else {
            return nil
        }
        lastPlayedAt = now

        var command = YapHapticCommand(generator: feel.generator, intensity: trimmed(feel.intensity))
        switch event {
        case let .wall(wall):
            walls.insert(wall)
        case .spaceNearMiss:
            // It says something, so it is as strong in fast typing as in slow.
            break
        default:
            command.intensity = trimmed(min(feel.intensity * scale, Self.repeatingCeiling))
        }
        if event == .spaceAutocorrected { command.followUp = scheduleFollowUp(at: now) }
        return command
    }

    /// The delay of a second tick is over.
    ///
    /// - Returns: `nil` when another key went down in the meantime, the tick is too late to be
    ///   understood, or the time is refused.
    public mutating func followUpDue(cancelToken: UUID, at now: TimeInterval) -> YapHapticCommand? {
        guard YapPolishClock.isValid(now, after: lastEventAt), let due = pending, due.token == cancelToken,
              now >= due.dueAt - Self.clockTolerance
        else { return nil }
        lastEventAt = now
        pending = nil
        guard now <= due.dueAt + Self.followUpGrace, hasPassedFloor(at: now) else { return nil }
        lastPlayedAt = now
        return YapHapticCommand(generator: due.generator, intensity: due.intensity)
    }

    /// A key this engine is not asked about went down, such as 123 or Globe.
    public mutating func cancelFollowUp() {
        pending = nil
    }

    /// The finger moved back from the end it was at. Any other event says so too.
    public mutating func movedAwayFromWall() {
        walls.removeAll()
    }

    private mutating func scheduleFollowUp(at now: TimeInterval) -> YapHapticFollowUp {
        let followUp = YapHapticFollowUp(
            delayMs: Self.autocorrectDelayMs, generator: .rigid, intensity: trimmed(0.6), cancelToken: UUID()
        )
        pending = PendingFollowUp(
            token: followUp.cancelToken, dueAt: now + Double(followUp.delayMs) / 1000,
            generator: followUp.generator, intensity: followUp.intensity
        )
        return followUp
    }

    private func hasPassedFloor(at now: TimeInterval) -> Bool {
        lastPlayedAt.map { now - $0 >= Self.minimumSpacing - Self.clockTolerance } ?? true
    }

    /// Returns whether the finger is moving faster than `gestureTicksPerSecond`.
    private mutating func noteMovement(at now: TimeInterval) -> Bool {
        let limit = Int(Self.gestureTicksPerSecond * Self.gestureRateWindow)
        movements.removeAll { now - $0 >= Self.gestureRateWindow - Self.clockTolerance }
        movements.append(now)
        // One more than the limit says as much as a hundred more would.
        if movements.count > limit + 1 { movements.removeFirst() }
        return movements.count > limit
    }

    private func trimmed(_ intensity: Double) -> Double {
        isSoundPackActive ? intensity * Self.soundPackTrim : intensity
    }

    /// 1 for keys a quarter of a second apart or more, falling in a straight line to 0.6 at 90
    /// milliseconds.
    public static func velocityScale(interval: TimeInterval) -> Double {
        guard !interval.isNaN else { return 1 }
        let progress = (interval - fastInterval) / (relaxedInterval - fastInterval)
        return fastTypingScale + (1 - fastTypingScale) * min(max(progress, 0), 1)
    }

    // MARK: The table

    private func feel(for event: YapHapticEvent) -> Feel? {
        switch event {
        case let .character(character):
            if surface.hasHomeRowAnchors, "fFjJ".contains(character) { return Feel(.rigid, 0.55) }
            return surface.characterFeel
        case .space, .spaceAutocorrected: return Feel(.soft, 0.6)
        case .spaceNearMiss: return Feel(.medium, 0.9)
        case .delete: return Feel(.rigid, 0.5)
        case .returnKey: return Feel(.medium, 0.7)
        case .send: return Feel(.medium, 0.85)
        case .shiftArm: return Feel(.light, 0.4)
        case .capsLock: return Feel(.rigid, 0.7)
        case .keyUp, .glideStart, .glideCrossing: return nil
        case let .glideCommit(isLowConfidence): return isLowConfidence ? Feel(.soft, 0.4) : Feel(.light, 0.7)
        case .trackpadEngage: return Feel(.medium, 0.8)
        case .cursorTick: return Feel(.selection, Self.selectionIntensity)
        case .cursorWordBoundary: return Feel(.light, 0.5)
        case .cursorLineJump: return Feel(.rigid, 0.8)
        case .wall: return Feel(.soft, 1.0)
        case .deleteSwipeWordOut: return Feel(.rigid, 0.45)
        case .deleteSwipeWordRestored: return Feel(.soft, 0.6)
        case .sentenceSeam: return Feel(.medium, 0.7)
        case .tapeCheckpoint: return Feel(.rigid, 0.6)
        case .tapeInsertCheckpoint: return Feel(.medium, 0.8)
        case let .stretchLetter(step):
            let progress = Double(min(max(step, 1), Self.stretchFullStep) - 1) / Double(Self.stretchFullStep - 1)
            return Feel(.light, 0.3 + 0.5 * progress)
        case .micPress: return Feel(.light, 0.5)
        case .micLatch: return Feel(.medium, 0.8)
        case .micRelease: return Feel(.soft, 0.6)
        }
    }
}

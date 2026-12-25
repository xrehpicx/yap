import Combine
import UIKit
import YapCore

/// The keyboard's root input view. Conforming to `UIInputViewAudioFeedback` is what lets
/// `UIDevice.current.playInputClick()` make a sound at all, and the system then plays it
/// only when the user has Keyboard Clicks switched on.
public final class YapAudibleInputView: UIInputView, UIInputViewAudioFeedback {
    public var enableInputClicksWhenVisible: Bool { true }
}

/// Key clicks and haptics for the whole keyboard.
///
/// The generators are made once and kept warm, never in the tap path: one made there arrives
/// late, after the finger has already felt nothing.
///
/// What a key press and a swipe feel like is `felt`: the theme's own feel, or the user's
/// (`YapKeyboardTheme.resolvedHaptics`). `typist` plays it on Core Haptics while there is an
/// engine, and on a generator whenever there is none. Neither is ever waited for. What was
/// typed is not known here, and nothing here is logged.
///
/// Every haptic asks `settings` for what is really felt (`effectiveKeyPressHaptics`,
/// `effectiveModifierHaptics`, `effectiveTrackpadHaptics`), never for a kind's own switch:
/// with "Haptic Feedback" off, nothing is felt whatever the three under it say.
@MainActor
public final class YapKeyboardFeedbackController {
    /// Selection haptics come no closer together than this.
    public static let selectionInterval: TimeInterval = 0.045
    /// Clicks while Delete repeats come no closer together than this.
    public static let repeatClickInterval: TimeInterval = 0.085
    /// Taptic Engine stays warm for ~1–2 s after a prepare or impact, so skip redundant
    /// `prepareSoon()` bursts during continuous fast typing.
    private static let prepareCooldown: TimeInterval = 0.75

    public var settings: YapKeyboardRuntimeSettings {
        didSet {
            if settings.customization.switchVoice != oldValue.customization.switchVoice { voiceDidChange() }
            if hasSpoken { speaker.settingsDidChange() }
            resolve()
        }
    }
    /// Haptic Strength, which is kept beside the settings.
    var hapticProfile = YapKeyboardHapticProfile.defaultProfile {
        didSet { if hapticProfile != oldValue { resolve() } }
    }
    /// What Yap has the microphone for just now. The keys' own voices are not heard over it.
    public var conditions = YapKeySoundGate.Conditions()
    /// The sound pack chosen for the rest of Yap, for a keyboard that has none of its own.
    public var soundPack = YapSoundPack.default {
        didSet { if soundPack != oldValue { voiceDidChange() } }
    }

    /// Plays the keys' own voices. Made when the user first asks for them.
    private var player: YapKeySwitchPlayer?
    private var flow = YapFlowFade()
    private var take = 0
    private var geiger: Task<Void, Never>?
    private var deleteWentDownAt: TimeInterval?

    private let light = UIImpactFeedbackGenerator(style: .light)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let selection = UISelectionFeedbackGenerator()
    /// The other styles, each made the first time a feel asks for it.
    private var impacts: [YapKeyboardHapticStyle: UIImpactFeedbackGenerator] = [:]

    /// What keys and swipes feel like now, with every switch counted.
    private(set) var felt: YapResolvedKeyboardHaptics
    private var ticker: YapSwipeHapticTicker
    private var release = YapKeyUpHapticGate()
    /// Settings → Battery. Asked as the keyboard warms up: it may change at any time.
    var isLowPowerMode: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    private lazy var typist = YapTypingHapticPlayer(
        makeEngine: { YapCoreHapticsEngine() },
        fallback: { [weak self] in self?.strike($0) },
        now: { ProcessInfo.processInfo.systemUptime },
        after: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
        }
    )
    /// Says the three words. It has a haptic engine only while it says one, and none is made
    /// before the first.
    private lazy var speaker = YapTactileSpeaker(
        mayBeFelt: { [weak self] in self?.mayBeFelt ?? false },
        makeEngine: { YapCoreHapticsEngine() },
        tap: { [weak self] in self?.play($0) },
        after: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
        }
    )
    private var hasSpoken = false
    /// Reduce Motion goes on in the middle of a word. Listened for from the first one on.
    private var motionSink: AnyCancellable?
    /// Settings → Accessibility → Motion. Asked for every word: it may change at any time.
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    private var mayBeFelt: Bool { settings.effectiveModifierHaptics && !reducesMotion() }
    private var lastSelectionAt: TimeInterval = -.infinity
    private var lastRepeatClickAt: TimeInterval = -.infinity
    private var lastSweepClickAt: TimeInterval = -.infinity
    private var lastPreparedAt: TimeInterval = -.infinity
    private var prepareScheduled = false
    /// The keyboard went away. What a last touch asked for is not warmed up any more.
    private var isAtRest = false

    public init(settings: YapKeyboardRuntimeSettings = .default) {
        self.settings = settings
        felt = YapKeyboardTheme.resolvedHaptics(for: settings.themeID, settings: settings)
        ticker = YapSwipeHapticTicker(spec: felt.swipe)
        voiceDidChange()
    }

    // MARK: How it feels

    private func resolve() {
        let next = YapKeyboardTheme.resolvedHaptics(
            for: settings.themeID, settings: settings, profile: hapticProfile,
            conditions: YapHapticConditions(supportsCoreHaptics: typist.supportsHaptics, isLowPowerMode: isLowPowerMode())
        )
        guard next != felt else { return }
        felt = next
        if next.feelsSwipe { ticker.spec = next.swipe } else { ticker.cancelled() }
        if next.route != .coreHaptics { typist.rest() }
    }

    private func feel(_ tap: YapHapticTap?) {
        guard let tap else { return }
        onFeel?(tap)
        if felt.route == .coreHaptics { typist.play(tap) } else { strike(tap) }
    }

    /// Plays a tap on UIKit's generators.
    private func strike(_ tap: YapHapticTap) {
        // One that failed in the engine comes back a moment later. Haptics may be off by then.
        guard felt.route != .silent else { return }
        guard let generator = impact(tap.fallbackStyle) else { return selection.selectionChanged() }
        generator.impactOccurred(intensity: CGFloat(tap.fallbackIntensity))
    }

    /// `nil` for a selection tick, which is another kind of generator.
    private func impact(_ style: YapKeyboardHapticStyle) -> UIImpactFeedbackGenerator? {
        let made: UIImpactFeedbackGenerator.FeedbackStyle
        switch style {
        case .selection: return nil
        case .light: return light
        case .medium: return medium
        case .soft: made = .soft
        case .rigid: made = .rigid
        case .heavy: made = .heavy
        }
        if let generator = impacts[style] { return generator }
        let generator = UIImpactFeedbackGenerator(style: made)
        impacts[style] = generator
        return generator
    }

    /// Whether a haptic engine is held for typing just now. For the tests.
    var holdsTypingEngine: Bool { typist.holdsEngine }
    /// Hears of each tap of a key or a swipe as it is played. For the tests.
    var onFeel: ((YapHapticTap) -> Void)?

    private var voice: YapKeySwitchVoiceConfig { settings.customization.switchVoice }

    /// The Studio's switch voices were turned on or off, or changed. The commonest strokes are
    /// made ahead of the first key, off the main thread.
    private func voiceDidChange() {
        flow.reset()
        guard voice.isEnabled else {
            player = nil
            return
        }
        let player = player ?? YapKeySwitchPlayer()
        self.player = player
        player.prepare(pack: voice.pack ?? soundPack, config: voice)
    }

    /// The keyboard is going away: no tick outlives it, and no sound is held.
    func rest() {
        isAtRest = true
        lastPreparedAt = -.infinity
        deleteEnded()
        flow.reset()
        player?.release()
        glideCancelled()
        typist.rest()
        if hasSpoken { speaker.rest() }
    }

    /// Warms the generators. Call when the keyboard appears, after a finger lifts or is
    /// cancelled, and before a burst such as the trackpad or a row of alternates.
    public func prepare() {
        player?.prepare(pack: voice.pack ?? soundPack, config: voice)
        isAtRest = false
        lastPreparedAt = ProcessInfo.processInfo.systemUptime
        resolve()
        if felt.route == .coreHaptics { typist.wake() }
        if settings.effectiveKeyPressHaptics || settings.effectiveModifierHaptics {
            light.prepare()
            if let generator = impact(felt.click.fallbackStyle) { generator.prepare() } else { selection.prepare() }
        }
        if felt.feelsSwipe { impact(felt.swipe.fallbackStyle)?.prepare() }
        if settings.effectiveTrackpadHaptics {
            medium.prepare()
            selection.prepare()
        }
    }

    /// Warms the generators on the next turn of the run loop, once however often it is
    /// asked. For the end of a touch: the character and the keycap's release are on screen
    /// before anything is done for the key press after this one.
    public func prepareSoon() {
        guard !prepareScheduled else { return }
        if !isAtRest, ProcessInfo.processInfo.systemUptime - lastPreparedAt < Self.prepareCooldown {
            return
        }
        prepareScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.prepareScheduled = false
            if !self.isAtRest { self.prepare() }
        }
    }

    /// A key went down: one click and one tap, as the theme or the user has it.
    ///
    /// - Parameters:
    ///   - x: where the key is across the deck, -1 to 1: a key on the left is heard there.
    ///   - radius: `UITouch.majorRadius`, which says something of how hard it was hit.
    ///   - isReturn: Return sounds longer than the other keys that do not type.
    public func keyDown(_ kind: YapKeyFeedbackKind, x: Double = 0, radius: CGFloat? = nil, isReturn: Bool = false) {
        isAtRest = false
        if kind == .delete { deleteWentDownAt = ProcessInfo.processInfo.systemUptime }
        // Steady typing is felt and heard less and less, where the user asked for that.
        let level = voice.flowFade
            ? flow.keyPressed(at: ProcessInfo.processInfo.systemUptime, isCorrection: kind == .delete) : 1
        click(isReturn ? .return : Self.zone(of: kind), x: x, level: level)
        let force = voice.strikeProxy ? radius.map { YapStrikeProxy.intensity(majorRadius: Double($0)) } ?? 1 : 1
        release.keyWentDown(at: ProcessInfo.processInfo.systemUptime)
        feel(felt.keyDown(kind)?.scaled(by: force * level))
    }

    /// The key came up again: a quieter sound, where the keys have voices of their own.
    func keyUp(_ role: YapKeyRole, x: Double) {
        guard voice.playsUpStroke, isVoiceAudible else { return }
        player?.play(YapKeySwitchPlayer.Stroke(zone: YapKeyZone(role: role), stroke: .up, x: x, level: flow.level, take: nextTake()))
    }

    /// The finger that pressed a key lifted: a small tick, where the feel has one.
    func keyReleased(_ kind: YapKeyFeedbackKind) {
        guard !isAtRest, felt.feelsKeyUp, release.allowsKeyUp(at: ProcessInfo.processInfo.systemUptime) else { return }
        feel(felt.keyUp(kind)?.scaled(by: voice.flowFade ? flow.level : 1))
    }

    // MARK: Swipe typing

    /// A finger turned out to be sliding from letter to letter.
    ///
    /// - Parameters:
    ///   - key: the key it is over. Only ever compared with the next one.
    ///   - time: when it was there, as its touch says.
    func glideBegan(at point: CGPoint, over key: YapKeyID?, time: TimeInterval) {
        guard felt.feelsSwipe else { return }
        ticker.began(at: point, key: key, time: time, now: ProcessInfo.processInfo.systemUptime)
    }

    func glideMoved(to point: CGPoint, over key: YapKeyID?, time: TimeInterval) {
        guard ticker.isActive else { return }
        feel(ticker.moved(to: point, key: key, time: time, now: ProcessInfo.processInfo.systemUptime))
    }

    /// The finger lifted and its word went in.
    func glideCommitted() { feel(ticker.committed()) }

    /// The swipe was cancelled, or was no word.
    func glideCancelled() { ticker.cancelled() }

    /// Whether a finger that slides is being followed.
    var followsGlide: Bool { ticker.isActive }

    private static func zone(of kind: YapKeyFeedbackKind) -> YapKeyZone {
        switch kind {
        case .character: return .alphas
        case .space: return .space
        case .delete: return .delete
        case .modifier: return .modifiers
        }
    }

    // MARK: What the Studio adds

    /// The words went in, were thrown away, or came from a picture. Felt where the keys with
    /// a job of their own are, and never on a key press: those click, as they always have. Not
    /// felt at all with Reduce Motion on: each is a small movement, and none says anything that
    /// is not seen as well.
    public func say(_ word: YapTactileWord) {
        if !hasSpoken {
            hasSpoken = true
            motionSink = NotificationCenter.default
                .publisher(for: UIAccessibility.reduceMotionStatusDidChangeNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.speaker.settingsDidChange() } }
        }
        speaker.say(word)
    }

    /// Whether a haptic engine is held just now. For the tests.
    var holdsHapticEngine: Bool { hasSpoken && speaker.holdsEngine }

    private func play(_ tap: YapTactileTap) {
        let intensity = CGFloat(tap.intensity)
        switch tap.generator {
        case .light: light.impactOccurred(intensity: intensity)
        case .medium: medium.impactOccurred(intensity: intensity)
        case .soft: UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: intensity)
        case .rigid: UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: intensity)
        case .selection: selection.selectionChanged()
        }
    }

    /// Reed was not sure of the word it put in: two quick taps, worth a glance at the bar.
    func confidenceTick() {
        click(.space)
        guard settings.effectiveKeyPressHaptics else { return }
        light.impactOccurred(intensity: 0.7)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self] in
            guard let self, self.settings.effectiveKeyPressHaptics else { return }
            self.light.impactOccurred(intensity: 0.9)
        }
    }

    /// Reed's Loupe opened under a finger.
    func loupeOpened() {
        if settings.effectiveTrackpadHaptics { medium.impactOccurred(intensity: 0.7) }
        selection.prepare()
    }

    /// A gesture of the user's own was made, and does its work now.
    func gestureRecognized() {
        guard settings.effectiveModifierHaptics else { return }
        medium.impactOccurred(intensity: 0.8)
        light.prepare()
    }

    /// Asked for something that cannot be done here: a dull tap, and nothing changed.
    func refused() {
        guard settings.effectiveModifierHaptics else { return }
        medium.impactOccurred(intensity: 0.4)
    }

    /// The finger passed over one of the two home keys.
    func homingTick() {
        guard settings.effectiveTrackpadHaptics else { return }
        light.impactOccurred(intensity: 0.45)
        light.prepare()
        ticker.gaveWay(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Delete was let go of.
    func deleteEnded() {
        geiger?.cancel()
        geiger = nil
        deleteWentDownAt = nil
    }

    /// A held Delete ticks by itself, faster and higher the longer it is held, at a rate of its
    /// own and not that of the letters going.
    private func startGeiger() {
        guard geiger == nil, let began = deleteWentDownAt else { return }
        geiger = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isVoiceAudible else { return }
                let held = ProcessInfo.processInfo.systemUptime - began
                let tick = YapDeleteGeiger.tick(at: held)
                self.player?.play(YapKeySwitchPlayer.Stroke(
                    zone: .delete, stroke: .down, x: 0.8, level: tick.level, pitchFactor: tick.pitch
                ))
                try? await Task.sleep(for: .seconds(YapDeleteGeiger.interval(held: held)))
            }
        }
    }

    /// A QuickType slot or the bar's mode toggle was tapped: a click and a light tap.
    public func barTap() {
        click()
        if settings.effectiveModifierHaptics { light.impactOccurred() }
    }

    /// One of Yap's own controls was pressed: the voice key, Catch-Up, Undo. A light tap
    /// and no click, which the microphone would otherwise pick up as a dictation starts.
    public func tap() {
        guard settings.effectiveModifierHaptics else { return }
        light.impactOccurred()
        light.prepare()
    }

    /// The Mic key has been held long enough to start push-to-talk: one medium tap, and no
    /// click for the microphone to pick up as it opens.
    public func holdBegan() {
        guard settings.effectiveModifierHaptics else { return }
        medium.impactOccurred()
        light.prepare()
    }

    /// Space became the trackpad: one medium tap, no click.
    public func trackpadActivated() {
        if settings.effectiveTrackpadHaptics { medium.impactOccurred() }
        selection.prepare()
    }

    /// Space was slid sideways and moves the cursor from here: one light tap, no click.
    public func caretSlideActivated() {
        if settings.effectiveTrackpadHaptics { light.impactOccurred() }
        selection.prepare()
    }

    /// A Delete swipe took out one more character or word: a selection tick and a click, like a
    /// key. Characters come thick and fast, and click no more often than a held Delete.
    public func sweepDeleted(_ unit: YapDeleteScrubEngine.Unit = .word) {
        clickSweep(unit)
        guard settings.effectiveModifierHaptics else { return }
        selection.selectionChanged()
        selection.prepare()
    }

    private func clickSweep(_ unit: YapDeleteScrubEngine.Unit) {
        let now = ProcessInfo.processInfo.systemUptime
        guard unit == .word || now - lastSweepClickAt >= Self.repeatClickInterval else { return }
        lastSweepClickAt = now
        click(.delete, x: 0.8)
    }

    /// Sliding back put some of it back: one light tap for a word, a tick for a character.
    public func sweepRestored(_ unit: YapDeleteScrubEngine.Unit = .word) {
        guard settings.effectiveModifierHaptics else { return }
        guard unit == .word else {
            selection.selectionChanged()
            return selection.prepare()
        }
        light.impactOccurred()
        light.prepare()
    }

    /// The cursor moved a character, or another alternate is selected.
    public func selectionChanged(now: TimeInterval) {
        guard settings.effectiveTrackpadHaptics, now - lastSelectionAt >= Self.selectionInterval else { return }
        lastSelectionAt = now
        selection.selectionChanged()
        selection.prepare()
    }

    // MARK: The Emoji Ribbon

    /// The favourites rolled out from under the held key: one medium tap, no click.
    func ribbonOpened() {
        if settings.effectiveModifierHaptics { medium.impactOccurred(intensity: 0.7) }
        selection.prepare()
        medium.prepare()
    }

    /// A pin came all the way down onto an emoji, or off it.
    func pinChanged(_ isPinned: Bool) {
        guard settings.effectiveModifierHaptics else { return }
        if isPinned { medium.impactOccurred() } else { light.impactOccurred(intensity: 0.7) }
    }

    // MARK: Drags from Delete and along Space

    /// A Delete swipe took out a little more, or put some back, with a feel of the style that is
    /// drawn. The end of a word is heavier than a character, and that of a sentence than either.
    func dragDeleted(_ detent: YapDragAnimationState.Detent, style: YapDragAnimationStyle, restoring: Bool) {
        if !restoring { clickSweep(detent == .character ? .character : .word) }
        guard settings.effectiveModifierHaptics else { return }
        strike(detent == .sentence ? .sentence : .word, style: style, softly: restoring)
    }

    /// The cursor went on under a finger on Space.
    func dragSlid(_ detent: YapDragAnimationState.Detent, style: YapDragAnimationStyle, now: TimeInterval) {
        guard settings.effectiveTrackpadHaptics else { return }
        // Letters come thick and fast. The end of a sentence is never lost among them.
        guard detent == .sentence || now - lastSelectionAt >= Self.selectionInterval else { return }
        lastSelectionAt = now
        strike(detent, style: style, softly: false)
    }

    private func strike(_ detent: YapDragAnimationState.Detent, style: YapDragAnimationStyle, softly: Bool) {
        let ease: CGFloat = softly ? 0.7 : 1
        switch (detent, style) {
        case (.sentence, .frost):
            medium.impactOccurred(intensity: 0.6 * ease)
            medium.prepare()
        case (.sentence, _):
            medium.impactOccurred(intensity: ease)
            medium.prepare()
        case (_, .frost):
            // Glass has next to no feel to it.
            light.impactOccurred(intensity: (detent == .word ? 0.4 : 0.25) * ease)
            light.prepare()
        case (.word, .beads):
            medium.impactOccurred(intensity: 0.65 * ease)
            medium.prepare()
        case (.word, .rule):
            light.impactOccurred(intensity: ease)
            light.prepare()
        case (.word, .spool) where softly:
            light.impactOccurred()
            light.prepare()
        default:
            selection.selectionChanged()
            selection.prepare()
        }
    }

    /// The finger went up or down a gear in the Lens.
    func gearChanged() {
        guard settings.effectiveTrackpadHaptics else { return }
        light.impactOccurred(intensity: 0.8)
        light.prepare()
    }

    /// The Lens stopped at a doubtful word, or a word came up out of the text or went back in.
    func canvasCaught() {
        guard settings.effectiveTrackpadHaptics else { return }
        medium.impactOccurred(intensity: 0.8)
        medium.prepare()
    }

    /// Delete repeated. Clicks are rate-limited, and only a move from letters to whole
    /// words is felt.
    public func deleteRepeated(now: TimeInterval, isWordTransition: Bool) {
        if voice.deleteGeiger, isVoiceAudible {
            startGeiger()
        } else if now - lastRepeatClickAt >= Self.repeatClickInterval {
            lastRepeatClickAt = now
            click(.delete, x: 0.8)
        }
        if isWordTransition, settings.effectiveModifierHaptics {
            light.impactOccurred()
            light.prepare()
        }
    }

    /// Whether the keys' own voices may be heard now.
    ///
    /// Which way the sound goes is only known to an audio framework this keyboard does not
    /// link, so with "Headphones Only" on it is never known to be headphones, and is silent.
    private var isVoiceAudible: Bool { YapKeySoundGate.isAudible(voice, in: conditions) }

    private func click(_ zone: YapKeyZone = .modifiers, x: Double = 0, level: Double = 1) {
        if voice.isEnabled {
            guard isVoiceAudible else { return }
            player?.play(YapKeySwitchPlayer.Stroke(zone: zone, stroke: .down, x: x, level: level, take: nextTake()))
            return
        }
        guard settings.keyboardClicks else { return }
        UIDevice.current.playInputClick()
    }

    private func nextTake() -> Int {
        take = voice.humanizesPitch ? (take + 1) % YapKeySwitchPlayer.takes : 0
        return take
    }
}

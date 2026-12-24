import UIKit
import YapCore

/// What the open space of a keyboard with no letters on it shows (`YapBlankCanvasMode`): a
/// line that follows a voice, a wash of today's colors, the time, a row of ticks or a few
/// contour lines.
///
/// It lies behind the letter keys and never takes a touch. Everything in it is a handful of
/// layers Core Animation draws by itself: no bitmap, no blur, no display link. Nothing in it
/// moves unless a voice or a key has just moved it, each time by one animation that ends; at
/// rest the only thing it ever does is change the time once a minute. With Reduce Motion on
/// it does not move at all.
@MainActor
public final class YapBlankCanvasOverlayView: UIView {
    /// Everything it is drawn from but its size.
    struct Look: Equatable {
        var mode: YapBlankCanvasMode
        /// The letter keys' ink: black on light glass and white on dark.
        var ink: UIColor
        /// Today's colors, for the wash.
        var wash: [UIColor]
        var reduceMotion: Bool
    }

    private(set) var look: Look?

    private var line: CAShapeLayer?
    private var washes: [CAGradientLayer] = []
    private var timeLabel: YapStaticTextLayer?
    private var dayLabel: YapStaticTextLayer?
    private var ticks: [YapStaticLayer] = []

    private var clock: YapBlankCanvasClock?
    private(set) var clockTimer: Timer?
    private var cadence = YapTypingCadence()
    private var isListening = false
    private var level = 0.0
    private var phase = 0.0
    private var drawnSize = CGSize.zero

    static let tickCount = 9
    private static let moveKey = "yap.canvas.move"

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        clockTimer?.invalidate()
    }

    func show(_ look: Look) {
        guard look != self.look else { return }
        self.look = look
        rebuild()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != drawnSize else { return }
        layOut()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard look?.mode == .minimalClock else { return }
        if window == nil {
            stopClock()
        } else {
            tellTime()
        }
    }

    // MARK: What it answers to

    /// The microphone is live, or no longer is.
    func setListening(_ listening: Bool) {
        guard isListening != listening else { return }
        isListening = listening
        // Listening shows before the first word: the line stands a little off flat.
        level = listening ? 0.15 : 0
        moveLine()
    }

    /// How loud the voice is, 0 to 1.
    func setLevel(_ level: Double) {
        guard isListening, look?.mode == .voiceWave, look?.reduceMotion == false, level.isFinite else { return }
        self.level = min(max(level, 0.15), 1)
        phase += 0.9
        moveLine()
    }

    /// A key was typed. Which one is not said, and not asked.
    func noteKeystroke(at time: TimeInterval) {
        guard let look, look.mode == .rhythmPulse else { return }
        cadence.note(at: time)
        guard !look.reduceMotion else { return }
        let lit = cadence.litTicks(of: ticks.count, at: time)
        // From the middle outward.
        let middle = ticks.count / 2
        for (index, tick) in ticks.enumerated() where abs(index - middle) * 2 < lit {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = look.mode.liveOpacity
            fade.toValue = look.mode.restOpacity
            fade.duration = 0.9
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            tick.add(fade, forKey: Self.moveKey)
        }
    }

    // MARK: Drawing

    private func rebuild() {
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        line = nil
        washes = []
        timeLabel = nil
        dayLabel = nil
        ticks = []
        stopClock()
        guard let look else { return }

        switch look.mode {
        case .clean:
            break
        case .voiceWave, .topographic:
            let line = CAShapeLayer()
            line.fillColor = nil
            line.lineWidth = look.mode == .voiceWave ? 1 : 0.75
            line.lineJoin = .round
            line.lineCap = .round
            line.actions = ["path": NSNull(), "strokeColor": NSNull(), "position": NSNull(), "bounds": NSNull()]
            layer.addSublayer(line)
            self.line = line
        case .vibesWash:
            washes = look.wash.prefix(3).map { color in
                let wash = CAGradientLayer()
                wash.type = .radial
                wash.startPoint = CGPoint(x: 0.5, y: 0.5)
                wash.endPoint = CGPoint(x: 1, y: 1)
                let peak = CGFloat(look.mode.restOpacity)
                wash.colors = [1, 0.5, 0].map { color.withAlphaComponent(peak * $0).cgColor }
                wash.locations = [0, 0.5, 1]
                wash.actions = ["position": NSNull(), "bounds": NSNull()]
                layer.addSublayer(wash)
                return wash
            }
        case .minimalClock:
            timeLabel = makeLabel(look)
            dayLabel = makeLabel(look)
        case .rhythmPulse:
            ticks = (0..<Self.tickCount).map { _ in
                let tick = YapStaticLayer()
                tick.backgroundColor = look.ink.cgColor
                tick.opacity = Float(look.mode.restOpacity)
                layer.addSublayer(tick)
                return tick
            }
        }
        layOut()
    }

    private func makeLabel(_ look: Look) -> YapStaticTextLayer {
        let label = YapStaticTextLayer()
        label.alignmentMode = .center
        label.truncationMode = .end
        label.isWrapped = false
        label.foregroundColor = look.ink.withAlphaComponent(CGFloat(look.mode.restOpacity)).cgColor
        layer.addSublayer(label)
        return label
    }

    private func layOut() {
        drawnSize = bounds.size
        guard let look, bounds.width > 1, bounds.height > 1 else { return }
        let scale = max(traitCollection.displayScale, 1)
        switch look.mode {
        case .clean:
            break
        case .voiceWave:
            line?.frame = bounds
            line?.contentsScale = scale
            line?.path = Self.path(through: wave())
            line?.strokeColor = lineColor(look)
        case .topographic:
            line?.frame = bounds
            line?.contentsScale = scale
            let path = CGMutablePath()
            for contour in YapBlankCanvasGeometry.contours(in: bounds.size) {
                path.addLines(between: contour)
                path.closeSubpath()
            }
            line?.path = path
            line?.strokeColor = lineColor(look)
        case .vibesWash:
            // Each has faded out by the edge of its own frame, and no frame leaves the view:
            // there is no line where the wash ends.
            let (width, height) = (bounds.width, bounds.height)
            let places = washes.count == 1
                ? [CGRect(x: 0, y: 0, width: width, height: height)]
                : [
                    CGRect(x: 0, y: 0, width: width * 0.68, height: height),
                    CGRect(x: width * 0.32, y: 0, width: width * 0.68, height: height),
                    CGRect(x: width * 0.2, y: height * 0.2, width: width * 0.6, height: height * 0.8)
                ]
            for (wash, place) in zip(washes, places) { wash.frame = place }
        case .minimalClock:
            let time = UIFont.monospacedDigitSystemFont(ofSize: min(48, bounds.height * 0.3), weight: .thin)
            let day = UIFont.systemFont(ofSize: min(12, bounds.height * 0.08), weight: .medium)
            // The marks on F and J are halfway down: the time stands above them and the day is
            // written below, and neither runs into one.
            let places = [
                (timeLabel, time, bounds.midY - bounds.height * 0.08 - time.ascender),
                (dayLabel, day, bounds.midY + bounds.height * 0.08)
            ]
            for (label, font, y) in places {
                label?.contentsScale = scale
                label?.font = font as CTFont
                label?.fontSize = font.pointSize
                label?.frame = CGRect(
                    x: 0, y: y.rounded(toScale: scale), width: bounds.width, height: ceil(font.lineHeight)
                )
            }
            tellTime()
        case .rhythmPulse:
            let size = CGSize(width: 1.5, height: 12)
            let pitch: CGFloat = 14
            let left = bounds.midX - pitch * CGFloat(ticks.count - 1) / 2
            // Between the second row and the third, clear of the marks on F and J.
            let middle = bounds.height * 2 / 3
            for (index, tick) in ticks.enumerated() {
                tick.cornerRadius = size.width / 2
                tick.frame = CGRect(
                    x: left + pitch * CGFloat(index) - size.width / 2, y: middle - size.height / 2,
                    width: size.width, height: size.height
                )
            }
        }
    }

    // MARK: The voice line

    private func wave() -> [CGPoint] {
        YapBlankCanvasGeometry.wave(in: bounds.size, level: level, phase: phase)
    }

    private func lineColor(_ look: Look) -> CGColor {
        // The accent is for what is live, here as on the microphone key.
        let isLive = look.mode == .voiceWave && isListening
        let color = isLive ? YapKeyboardVoiceAccent.fill : look.ink
        return color.withAlphaComponent(CGFloat(isLive ? look.mode.liveOpacity : look.mode.restOpacity)).cgColor
    }

    /// Takes the line to where the voice is now, in one short move from where it is seen.
    private func moveLine() {
        guard let line, let look, look.mode == .voiceWave else { return }
        let seen = line.presentation()
        let (path, color) = (seen?.path ?? line.path, seen?.strokeColor ?? line.strokeColor)
        line.path = Self.path(through: wave())
        line.strokeColor = lineColor(look)
        guard !look.reduceMotion, window != nil else { return }
        let move = CABasicAnimation(keyPath: "path")
        move.fromValue = path
        let shade = CABasicAnimation(keyPath: "strokeColor")
        shade.fromValue = color
        let both = CAAnimationGroup()
        both.animations = [move, shade]
        both.duration = isListening ? 0.24 : 0.5
        both.timingFunction = CAMediaTimingFunction(name: .easeOut)
        line.add(both, forKey: Self.moveKey)
    }

    private static func path(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        return path
    }

    // MARK: The clock

    private func tellTime() {
        guard let timeLabel, let dayLabel else { return }
        let clock = self.clock ?? YapBlankCanvasClock()
        self.clock = clock
        let now = Date()
        timeLabel.string = clock.timeText(now)
        dayLabel.string = clock.dayText(now)
        clockTimer?.invalidate()
        clockTimer = nil
        guard window != nil else { return }
        let timer = Timer(fire: clock.nextMinute(after: now), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tellTime() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    private func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
        // Made again with the region and the time zone of that moment.
        clock = nil
    }
}

// MARK: - The Choices Behind It

/// What the user has chosen for the trail and for the open space, read from Yap's shared
/// store. Off the main thread, and again whenever Settings saves one of them while the
/// keyboard is up.
@MainActor
final class YapKeyboardLookLoader {
    struct Choices: Equatable, Sendable {
        var trail = YapGlideTrailStyle.default
        /// The trail is the theme's own, and `trail` is not drawn.
        var trailFollowsTheme = true
        var canvas = YapBlankCanvasMode.clean
        /// Today's colors. Only read for the wash, and `nil` on a day without any.
        var wash: [YapThemeColor]?
    }

    private(set) var choices = Choices()
    var onChange: (() -> Void)?
    /// The voice's level, 0 to 1, while `followsVoice` is on.
    var onLevel: ((Double) -> Void)?

    private let store: YapSharedStore?
    private let queue = DispatchQueue(label: "app.yap.keyboard.look", qos: .utility)
    private var preferencesToken: UUID?
    private var voiceToken: UUID?
    private var generation = 0

    /// - Parameter store: `nil` for a keyboard that reads nothing: it keeps the defaults.
    init(store: YapSharedStore?) {
        self.store = store
    }

    deinit {
        if let preferencesToken {
            YapDarwinNotifier.shared.removeObserver(preferencesToken, for: .keyboardPreferencesChanged)
        }
        if let voiceToken {
            YapDarwinNotifier.shared.removeObserver(voiceToken, for: .sessionUpdated)
        }
    }

    func start() {
        guard store != nil else { return }
        if preferencesToken == nil {
            preferencesToken = YapDarwinNotifier.shared.observe(.keyboardPreferencesChanged) { [weak self] in
                Task { @MainActor [weak self] in self?.reload() }
            }
        }
        reload()
    }

    func stop() {
        generation += 1
        if let preferencesToken {
            YapDarwinNotifier.shared.removeObserver(preferencesToken, for: .keyboardPreferencesChanged)
            self.preferencesToken = nil
        }
        followsVoice = false
    }

    private func reload() {
        guard let store else { return }
        generation += 1
        let asked = generation
        queue.async { [weak self] in
            var loaded = Choices()
            let powerPack = store.loadKeyboardPowerPackPreferences()
            loaded.trail = powerPack.glideTrail
            loaded.trailFollowsTheme = powerPack.trailFollowsTheme
            loaded.canvas = store.loadBlankCanvasStyle().mode
            if loaded.canvas == .vibesWash {
                loaded.wash = YapBlankCanvasWash.colors(from: store.loadVibesSnapshot())
            }
            let choices = loaded
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == asked, self.choices != choices else { return }
                self.choices = choices
                self.onChange?()
            }
        }
    }

    /// Follows the level Yap reports while it listens. On only while there is a line to move.
    var followsVoice = false {
        didSet {
            guard followsVoice != oldValue, let store else { return }
            if let voiceToken {
                YapDarwinNotifier.shared.removeObserver(voiceToken, for: .sessionUpdated)
                self.voiceToken = nil
            }
            guard followsVoice else { return }
            let queue = self.queue
            voiceToken = YapDarwinNotifier.shared.observe(.sessionUpdated) { [weak self] in
                queue.async {
                    let level = store.loadKeyboardSession().audioLevel
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.followsVoice else { return }
                        self.onLevel?(level)
                    }
                }
            }
        }
    }
}

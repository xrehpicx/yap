import CoreText
import QuartzCore
import UIKit
import YapCore

/// The main guess on the bar, written letter by letter in a weight that says how sure Yap is of
/// it. `YapWordMorph` has the timing. It is given what the bar would show anyway and no more.
///
/// One small view that is drawn again only while its letters move. It never takes a touch and is
/// not read out: the button it is in is.
@MainActor
final class YapMorphingWordView: UIView {
    private var morph = YapWordMorph()
    private(set) var text = ""
    private var weight = 0.0
    private var color = UIColor.label
    private var pointSize: CGFloat = 16
    private var link: CADisplayLink?

    /// A word too long for its place is squeezed this far, and then cut off.
    private static let smallestScale: CGFloat = 0.7

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { link?.invalidate() }

    /// Letters are on their way.
    var isMoving: Bool { link != nil }

    func show(_ text: String, confidence: YapGuessConfidence, color: UIColor, pointSize: CGFloat, reduceMotion: Bool) {
        // With Bold Text on, every weight is that much heavier.
        let weight = confidence.weight + (UIAccessibility.isBoldTextEnabled ? 120 : 0)
        if color != self.color || pointSize != self.pointSize {
            self.color = color
            self.pointSize = pointSize
            setNeedsDisplay()
        }
        guard text != self.text || weight != self.weight else { return }
        self.text = text
        self.weight = weight
        let now = CACurrentMediaTime()
        if reduceMotion || window == nil {
            // As it will be, at once.
            morph = YapWordMorph()
            morph.set(text, weight: weight, at: now - 1)
            _ = morph.settle(at: now)
            stop()
        } else {
            morph.set(text, weight: weight, at: now)
            start()
        }
        setNeedsDisplay()
    }

    // MARK: Moving

    /// The display link holds what it calls, and a view must not be kept by it.
    private final class Ticker: NSObject {
        weak var view: YapMorphingWordView?
        @MainActor @objc func tick() { view?.tick() }
    }

    private func start() {
        guard link == nil else { return }
        let ticker = Ticker()
        ticker.view = self
        let link = CADisplayLink(target: ticker, selector: #selector(Ticker.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    private func tick() {
        if morph.settle(at: CACurrentMediaTime()) { stop() }
        setNeedsDisplay()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stop() }
    }

    // MARK: Drawing

    /// One font for each step of weight, so that no frame has to make one.
    private struct FontKey: Hashable {
        var pointSize: CGFloat
        var step: Int
    }

    private static var fonts: [FontKey: CTFont] = [:]
    private static let weightStep = 20.0
    /// 'wght', of the system font's own axes.
    private static let weightAxis = 0x7767_6874

    private static func font(weight: Double, pointSize: CGFloat) -> CTFont {
        let key = FontKey(pointSize: pointSize, step: min(max(Int((weight / weightStep).rounded()), 1), 50))
        if let made = fonts[key] { return made }
        let variation = [kCTFontVariationAttribute: [weightAxis: Double(key.step) * weightStep]] as CFDictionary
        let made = CTFontCreateCopyWithAttributes(
            UIFont.systemFont(ofSize: pointSize) as CTFont, pointSize, nil, CTFontDescriptorCreateWithAttributes(variation)
        )
        fonts[key] = made
        return made
    }

    /// Memory is short: they are made again when they are wanted.
    static func purge() { fonts = [:] }

    private struct Letter {
        var glyph: CGGlyph
        var font: CTFont
        var presence: CGFloat
        var width: CGFloat
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let now = CACurrentMediaTime()
        let letters = morph.glyphs.map { letter -> Letter in
            let font = Self.font(weight: letter.weight.value(at: now), pointSize: pointSize)
            var characters = Array(letter.text.utf16), glyphs = [CGGlyph](repeating: 0, count: characters.count)
            CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count)
            let presence = CGFloat(min(max(letter.presence.value(at: now), 0), 1))
            let advance = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, nil, 1)
            return Letter(glyph: glyphs[0], font: font, presence: presence, width: CGFloat(advance) * presence)
        }
        let total = letters.reduce(0) { $0 + $1.width }
        guard total > 0 else { return }
        guard total * Self.smallestScale <= bounds.width else { return drawCutOff() }
        let scale = min(bounds.width / total, 1)
        let middle = UIFont.systemFont(ofSize: pointSize)
        context.translateBy(x: max((bounds.width - total * scale) / 2, 0), y: bounds.midY)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(color.cgColor)
        context.textMatrix = .identity
        let baseline = -(middle.ascender + middle.descender) / 2
        var x: CGFloat = 0
        for letter in letters {
            if letter.presence > 0.04 {
                context.saveGState()
                context.translateBy(x: x, y: baseline)
                // Squeezed into the room it has, so that letters that come and go never overlap.
                context.scaleBy(x: letter.presence, y: 1)
                context.setAlpha(letter.presence)
                var glyph = letter.glyph, origin = CGPoint.zero
                CTFontDrawGlyphs(letter.font, &glyph, &origin, 1, context)
                context.restoreGState()
            }
            x += letter.width
        }
    }

    /// Too long for its place however it is squeezed: the end of it is left out.
    private func drawCutOff() {
        let line = NSMutableParagraphStyle()
        line.alignment = .center
        line.lineBreakMode = .byTruncatingTail
        let font = Self.font(weight: weight, pointSize: pointSize * Self.smallestScale) as UIFont
        (text as NSString).draw(
            in: CGRect(x: 0, y: bounds.midY - font.lineHeight / 2, width: bounds.width, height: font.lineHeight),
            withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: line]
        )
    }
}

import Observation
import SwiftUI
import UIKit
import YapCore

// Choosing the camera's theme: a dark stage with the camera on it as a small phone, a page for
// each theme to swipe through, and a rail of icons under it with the one shown in the middle.
//
// In the camera the phone is the camera itself. Its whole screen is scaled down and the stage is
// drawn over it with a hole where the phone is, so the picture in there is the live one and the
// session never hears of it. In Settings (`YapCameraThemeSettingsView`) a drawn evening is behind
// the same controls: opening a page of Settings does not switch the camera on.
//
// A theme is applied as its page comes to rest, as in Settings › Action Button. There is nothing
// to confirm, and going back is swiping back.
//
// Nothing on the stage can be pressed but the stage's own controls, and it shows nothing that is
// stored but what the camera's deck was given: none of it under Privacy Lock.

// MARK: - Where the Swipe Is

/// The page the stage is on, and how far it is on its way to the next. Only what reads `progress`
/// is drawn again as a finger moves.
@MainActor
@Observable
final class YapCameraThemeBrowser {
    static let themes = YapCameraThemeID.allCases

    /// In pages: 1.4 is on its way from the second to the third.
    private(set) var progress = 0.0
    /// The page nearest to the middle.
    private(set) var page = 0
    /// Where the pages are scrolled to, and are sent to.
    var target: Int? = 0

    /// The pages have been scrolled to where they begin. Until then where they are says nothing.
    @ObservationIgnored private(set) var isSettledIn = false
    @ObservationIgnored private var pageWidth = 0.0
    @ObservationIgnored private let detent = UISelectionFeedbackGenerator()

    var theme: YapCameraThemeID { Self.themes[page] }

    init(theme: YapCameraThemeID = .default) {
        open(on: theme)
    }

    static func index(of theme: YapCameraThemeID) -> Int {
        themes.firstIndex(of: theme) ?? 0
    }

    /// Opens on `theme`, without a tick for getting there.
    func open(on theme: YapCameraThemeID) {
        let index = Self.index(of: theme)
        page = index
        progress = Double(index)
        target = index
        isSettledIn = false
        detent.prepare()
    }

    /// Where the pages are, and how wide one is. Turned on its side the iPhone has wider ones, and
    /// what was a page is a part of one: the page shown is gone back to, and stays the theme.
    func scrolled(to next: Double, pageWidth: Double) {
        guard next.isFinite, pageWidth > 0 else { return }
        if pageWidth != self.pageWidth {
            self.pageWidth = pageWidth
            isSettledIn = false
            progress = Double(page)
        }
        guard isSettledIn else {
            // The pages are at their first one until they have been sent to the one shown.
            isSettledIn = abs(next - progress) < 0.02
            return
        }
        guard next != progress else { return }
        progress = next
        let nearest = YapCameraStageCurve.page(at: next, count: Self.themes.count)
        guard nearest != page else { return }
        page = nearest
        detent.selectionChanged()
        detent.prepare()
    }

    /// Wherever the pages are by now is where they begin.
    func settleIn() {
        isSettledIn = true
    }

    func go(to index: Int, animated: Bool) {
        guard Self.themes.indices.contains(index), index != target else { return }
        withAnimation(animated ? .snappy(duration: 0.36) : nil) { target = index }
    }

    func distance(_ index: Int) -> Double { Double(index) - progress }
}

// MARK: - The Phone's Screen

/// The housings of all themes inside the small screen, each a page of its own. Only the one shown
/// and those beside it are there at all.
struct YapCameraThemeDecks: View {
    let browser: YapCameraThemeBrowser
    let width: CGFloat
    let state: (YapCameraThemeID) -> YapCameraDeckState

    var body: some View {
        let near = (browser.page - 1)...(browser.page + 1)
        ZStack(alignment: .bottom) {
            ForEach(Array(YapCameraThemeBrowser.themes.enumerated()), id: \.element) { index, theme in
                if near.contains(index) {
                    YapCameraStagePage(browser: browser, index: index, width: width) {
                        YapCameraDeck(state: state(theme), actions: .none)
                    }
                    .transition(.identity)
                }
            }
        }
        .frame(width: width, alignment: .bottom)
    }
}

/// One housing on its way in or out.
private struct YapCameraStagePage<Content: View>: View {
    let browser: YapCameraThemeBrowser
    let index: Int
    let width: CGFloat
    @ViewBuilder var content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let distance = browser.distance(index)
        content
            .scaleEffect(reduceMotion ? 1 : YapCameraStageCurve.deckScale(distance), anchor: .bottom)
            .offset(x: reduceMotion ? 0 : distance * width)
            .opacity(reduceMotion ? YapCameraStageCurve.presence(distance) : YapCameraStageCurve.deckOpacity(distance))
    }
}

/// What the camera has at the top of its screen in each theme, to look at.
struct YapCameraThemeTopRow: View {
    let browser: YapCameraThemeBrowser
    let deck: YapHardwareDeckStyle
    let hasLook: Bool

    var body: some View {
        HStack(spacing: 10) {
            glyph("xmark")
            Spacer(minLength: 0)
            key("camera.filters") { $0.look == .chrome && hasLook }
            key("photo.on.rectangle") { $0.importKey == .chrome }
            glyph("camera.aperture")
            glyph("swatchpalette")
        }
        .padding(.horizontal, 16)
        .accessibilityHidden(true)
    }

    private func key(_ symbol: String, isShown: @escaping (YapCameraThemeSpec) -> Bool) -> some View {
        let shown = YapCameraThemeBrowser.themes.enumerated()
            .filter { isShown(.spec(for: $0.element, deck: deck)) }
            .map { YapCameraStageCurve.presence(browser.distance($0.offset)) }
        return glyph(symbol).opacity(min(1, shown.reduce(0, +)))
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .yapCameraGlass(in: Circle())
    }
}

extension YapCameraDeckActions {
    /// For a deck that is only looked at.
    static let none = YapCameraDeckActions(
        shutter: { _ in }, recordHandsFree: {}, toggleSound: {}, setSurface: { _ in }, selectLens: { _ in },
        zoom: { _ in }, flip: {}, openLast: {}, scanPages: {}
    )
}

// MARK: - Stage

extension View {
    /// The camera's whole screen, scaled down to where the phone on the stage is. For a view as big
    /// as the screen itself.
    func yapCameraOnStage(_ layout: YapCameraStageLayout, openness: Double, container: CGSize) -> some View {
        scaleEffect(layout.scale(openness: openness))
            .offset(
                x: (layout.centreX - container.width / 2) * openness,
                y: (layout.centreY - container.height / 2) * openness)
    }
}

/// The dark round the phone, which has a hole where the phone's screen is. Fully closed the hole
/// is the whole screen.
private struct YapCameraStageHole: Shape {
    let layout: YapCameraStageLayout
    var openness: Double

    /// The corner of an iPhone's own screen.
    static let screenCorner = 55.0

    var animatableData: Double {
        get { openness }
        set { openness = newValue }
    }

    static func screen(in rect: CGRect, layout: YapCameraStageLayout, openness: Double) -> (rect: CGRect, radius: CGFloat) {
        let scale = layout.scale(openness: openness)
        let width = layout.screenWidth * scale, height = layout.screenHeight * scale
        let x = rect.midX + (layout.centreX - rect.midX) * openness
        let y = rect.midY + (layout.centreY - rect.midY) * openness
        // Square again only in the last moment, where it is the phone's own glass that is round.
        let radius = screenCorner * scale * min(1, openness * 6)
        return (CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height), radius)
    }

    func path(in rect: CGRect) -> Path {
        let screen = Self.screen(in: rect, layout: layout, openness: openness)
        var path = Path(rect.insetBy(dx: -2, dy: -2))
        path.addPath(Path(roundedRect: screen.rect, cornerRadius: screen.radius, style: .continuous))
        return path
    }
}

/// The phone round the hole: its black border, its metal band, and its keys.
private struct YapCameraPhoneFrame: View {
    let layout: YapCameraStageLayout
    let hasIsland: Bool

    var body: some View {
        let width = layout.phoneWidth, height = layout.phoneHeight, scale = layout.scale
        let corner = YapCameraStageHole.screenCorner * scale
        let border = 9 * scale, band = 4.5 * scale
        let metal = LinearGradient(
            stops: [
                .init(color: Color(hex: 0x8E8E90), location: 0), .init(color: Color(hex: 0x4A4A4D), location: 0.12),
                .init(color: Color(hex: 0x6D6D70), location: 0.5), .init(color: Color(hex: 0x3A3A3D), location: 0.88),
                .init(color: Color(hex: 0x7C7C7F), location: 1)
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing)
        ZStack {
            ZStack {
                // Action button and volume on the left, the side button and the camera's on the right.
                key(metal, height: 32, at: 0.19, side: -1)
                key(metal, height: 62, at: 0.27, side: -1)
                key(metal, height: 62, at: 0.36, side: -1)
                key(metal, height: 100, at: 0.30, side: 1)
            }
            RoundedRectangle(cornerRadius: corner + border + band, style: .continuous)
                .strokeBorder(metal, lineWidth: band + 0.5)
                .frame(width: width + 2 * (border + band), height: height + 2 * (border + band))
            RoundedRectangle(cornerRadius: corner + border, style: .continuous)
                .strokeBorder(Color.black, lineWidth: border + 0.75)
                .frame(width: width + 2 * border, height: height + 2 * border)
            if hasIsland {
                Capsule().fill(Color.black)
                    .frame(width: 125 * scale, height: 37 * scale)
                    .offset(y: -height / 2 + 32 * scale)
            }
        }
        .position(x: layout.centreX, y: layout.centreY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func key(_ metal: LinearGradient, height: CGFloat, at place: CGFloat, side: CGFloat) -> some View {
        let scale = layout.scale
        return RoundedRectangle(cornerRadius: 1.5 * scale, style: .continuous)
            .fill(metal)
            .frame(width: 5 * scale, height: height * scale)
            .offset(x: side * (layout.phoneWidth / 2 + 15 * scale), y: (place - 0.5) * layout.phoneHeight)
    }
}

/// There once the phone has cleared its place, and gone first on the way back.
private struct YapCameraLateFade: ViewModifier, Animatable {
    var openness: Double

    var animatableData: Double {
        get { openness }
        set { openness = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(min(1, max(0, (openness - 0.72) / 0.26)))
    }
}

/// The frame grows and moves with the screen in it.
private struct YapCameraFrameTravel: ViewModifier {
    let layout: YapCameraStageLayout
    let openness: Double

    func body(content: Content) -> some View {
        GeometryReader { geo in
            let size = geo.size
            content
                .scaleEffect(
                    layout.scale(openness: openness) / layout.scale,
                    anchor: UnitPoint(x: layout.centreX / max(1, size.width), y: layout.centreY / max(1, size.height)))
                .offset(
                    x: (size.width / 2 - layout.centreX) * (1 - openness),
                    y: (size.height / 2 - layout.centreY) * (1 - openness))
        }
        .allowsHitTesting(false)
    }
}

/// The light on the stage: a little of the shown theme's own colour behind the phone.
private struct YapCameraStageLight: View {
    let browser: YapCameraThemeBrowser
    let layout: YapCameraStageLayout

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x131315), Color(hex: 0x070708)], startPoint: .top, endPoint: .bottom)
            GeometryReader { geo in
                ForEach(Array(YapCameraThemeBrowser.themes.enumerated()), id: \.element) { index, theme in
                    let presence = YapCameraStageCurve.presence(browser.distance(index))
                    if presence > 0 {
                        RadialGradient(
                            colors: [theme.stageLight.opacity(0.42), theme.stageLight.opacity(0.1), .clear],
                            center: UnitPoint(x: layout.centreX / max(1, geo.size.width), y: layout.centreY / max(1, geo.size.height)),
                            startRadius: 40, endRadius: max(280, layout.phoneHeight * 0.85))
                        .opacity(presence)
                    }
                }
            }
        }
    }
}

private extension YapCameraThemeID {
    var stageLight: Color {
        switch self {
        case .classic: return Color(hex: 0x5C6470)
        case .plate: return Color(hex: 0xA13E1E)
        case .slipstream: return Color(hex: 0x8D9198)
        case .lightMeter: return Color(hex: 0xA97516)
        case .limeGrid: return Color(hex: 0x6C8F22)
        case .glass: return Color(hex: 0x2F6E92)
        case .dataBack: return Color(hex: 0xA5A29A)
        }
    }
}

/// Everything on the stage but the phone's screen, which is under it.
struct YapCameraThemeStage: View {
    let browser: YapCameraThemeBrowser
    let layout: YapCameraStageLayout
    /// 0 while it is the camera, 1 with the phone on the stage.
    var openness = 1.0
    var hasIsland = true
    /// The space over the phone Done is in, below the top of the screen. `nil` where a navigation
    /// bar goes back.
    var headerTop: CGFloat?
    let applied: YapCameraThemeID
    let apply: (YapCameraThemeID) -> Void
    var done: (() -> Void)?
    /// How tall the caption is at this text size, for the layout.
    let captionHeight: (CGFloat) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            YapCameraStageLight(browser: browser, layout: layout)
                .mask { YapCameraStageHole(layout: layout, openness: openness).fill(style: FillStyle(eoFill: true)) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            YapCameraPhoneFrame(layout: layout, hasIsland: hasIsland)
                // Round the screen all the way from where that begins.
                .modifier(YapCameraFrameTravel(layout: layout, openness: openness))
                .opacity(openness)
            Group {
                YapCameraThemePages(browser: browser, layout: layout, tapped: done)
                if let headerTop, let done {
                    header(done)
                        .padding(.top, headerTop)
                }
                caption
                    .frame(maxWidth: .infinity)
                    .padding(.leading, layout.panelLeading)
                    .offset(y: layout.captionTop)
                YapCameraThemeRail(browser: browser)
                    .frame(height: YapCameraStageLayout.railHeight)
                    .padding(.leading, layout.panelLeading)
                    .offset(y: layout.railTop)
            }
            .modifier(YapCameraLateFade(openness: openness))
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_theme_stage")
        // A page that has come to rest is the theme. One that is only passed is not.
        .task(id: browser.page) {
            let theme = browser.theme
            guard theme != applied else { return }
            repeat {
                try? await Task.sleep(for: .milliseconds(160))
                if Task.isCancelled { return }
            } while !YapCameraStageCurve.isSettled(browser.progress)
            apply(theme)
        }
    }

    private func header(_ done: @escaping () -> Void) -> some View {
        ZStack {
            Text("Camera Theme")
                .font(.headline)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Spacer(minLength: 0)
                Button(action: done) {
                    Text("Done")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .yapCameraGlass(in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(YapDeckPressStyle())
                .accessibilityIdentifier("camera_theme_done")
            }
        }
        // Two things on one line, as in a navigation bar, which does not grow either.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .frame(height: 44)
        .padding(.horizontal, 16)
    }

    // MARK: Caption

    private var caption: some View {
        VStack(spacing: 10) {
            YapCameraThemeNames(browser: browser)
            // The page on its way in is not the theme yet, for as long as that takes.
            let isApplied = applied == browser.theme
            Button {
                YapHaptics.light()
                apply(browser.theme)
            } label: {
                HStack(spacing: 5) {
                    if isApplied { Image(systemName: "checkmark").font(.footnote.weight(.bold)) }
                    Text(isApplied ? "Active" : "Apply")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isApplied ? Color.white.opacity(0.85) : Color.black)
                .padding(.horizontal, 15)
                .padding(.vertical, 6)
                .frame(minWidth: 92)
                .background(isApplied ? Color.white.opacity(0.13) : Color.white, in: Capsule())
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not disabled, which would dim what it says.
            .allowsHitTesting(!isApplied)
            .accessibilityRemoveTraits(isApplied ? .isButton : [])
            // One word or the other, and never both on the way.
            .transaction { $0.animation = nil }
            .accessibilityLabel(isApplied ? "\(browser.theme.displayName), active" : "Apply \(browser.theme.displayName)")
            .accessibilityIdentifier("camera_theme_apply")
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 6)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size.height, initial: true) { _, height in captionHeight(height) }
            }
        }
    }
}

/// The names, each with its line, sliding past each other. As tall as the tallest of them.
private struct YapCameraThemeNames: View {
    let browser: YapCameraThemeBrowser

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ForEach(Array(YapCameraThemeBrowser.themes.enumerated()), id: \.element) { index, theme in
                let distance = browser.distance(index)
                VStack(spacing: 3) {
                    Text(theme.displayName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    Text(theme.tagline)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .offset(x: reduceMotion ? 0 : min(max(distance, -1), 1) * 150)
                .opacity(YapCameraStageCurve.captionOpacity(distance))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(browser.theme.displayName)
        .accessibilityValue(browser.theme.tagline)
        .accessibilityHint("Swipe up or down for another theme")
        .accessibilityAdjustableAction { direction in
            browser.go(to: browser.page + (direction == .increment ? 1 : -1), animated: !reduceMotion)
        }
        .accessibilityIdentifier("camera_theme_name")
    }
}

// MARK: - Pages

/// Nothing to see: the pages a finger scrolls, over the whole stage. A tap on the phone goes back
/// to the camera.
private struct YapCameraThemePages: View {
    @Bindable var browser: YapCameraThemeBrowser
    let layout: YapCameraStageLayout
    let tapped: (() -> Void)?

    private static let space = "yap.camera.themes"

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                tracked(width: geo.size.width) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(YapCameraThemeBrowser.themes.indices, id: \.self) { index in
                                Color.clear
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .overlay {
                                        Color.clear
                                            .frame(width: layout.phoneWidth, height: layout.phoneHeight)
                                            .contentShape(Rectangle())
                                            .onTapGesture { tapped?() }
                                            .allowsHitTesting(tapped != nil)
                                            .position(x: layout.centreX, y: layout.centreY)
                                    }
                                    .id(index)
                            }
                        }
                        .scrollTargetLayout()
                        .background { legacyOffset(width: geo.size.width) }
                    }
                    .coordinateSpace(.named(Self.space))
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $browser.target)
                }
                // The position is only followed as it changes: the first page is gone to here, and
                // once more should the pages not have been laid out for it yet.
                .task(id: geo.size.width) {
                    for _ in 0..<10 where !browser.isSettledIn {
                        proxy.scrollTo(browser.page, anchor: .leading)
                        try? await Task.sleep(for: .milliseconds(30))
                        if Task.isCancelled { return }
                    }
                    browser.settleIn()
                }
            }
        }
        // There is nothing under the pages for a bar to be told apart from.
        .modifier(YapCameraNoScrollEdges())
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func tracked<Pages: View>(width: CGFloat, @ViewBuilder _ pages: () -> Pages) -> some View {
        if #available(iOS 18.0, *) {
            // The offset and the width, in one value: they change together as the iPhone is turned.
            pages().onScrollGeometryChange(for: CGSize.self) { geometry in
                CGSize(width: geometry.containerSize.width, height: geometry.contentOffset.x + geometry.contentInsets.leading)
            } action: { _, now in
                browser.scrolled(to: Double(now.height / max(1, now.width)), pageWidth: Double(now.width))
            }
        } else {
            pages()
        }
    }

    /// iOS 17 has no `onScrollGeometryChange`: where the pages are says the same.
    @ViewBuilder
    private func legacyOffset(width: CGFloat) -> some View {
        if #unavailable(iOS 18.0) {
            GeometryReader { geo in
                Color.clear.onChange(of: geo.frame(in: .named(Self.space)).minX, initial: true) { _, x in
                    browser.scrolled(to: Double(-x / max(1, width)), pageWidth: Double(width))
                }
            }
        }
    }
}

private struct YapCameraNoScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

// MARK: - Rail

/// The themes as icons in a row that moves with the pages, the one shown in a white disc in the
/// middle. A tap goes to one, and a finger along the rail runs through them.
struct YapCameraThemeRail: View {
    let browser: YapCameraThemeBrowser

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pageAtStart: Int?

    private static let pitch: CGFloat = 56
    private static let disc: CGFloat = 48

    var body: some View {
        ZStack {
            Circle().fill(Color.white)
                .frame(width: Self.disc, height: Self.disc)
                .shadow(color: .white.opacity(0.25), radius: 12)
                .accessibilityHidden(true)
            ZStack {
                ForEach(Array(YapCameraThemeBrowser.themes.enumerated()), id: \.element) { index, theme in
                    icon(theme, at: index)
                }
            }
            .frame(maxWidth: .infinity)
            // They come and go at the edges of the screen, not at a line.
            .mask(LinearGradient(
                stops: [
                    .init(color: .clear, location: 0), .init(color: .black, location: 0.16),
                    .init(color: .black, location: 0.84), .init(color: .clear, location: 1)
                ],
                startPoint: .leading, endPoint: .trailing))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    let start = pageAtStart ?? browser.page
                    pageAtStart = start
                    let page = start - Int((value.translation.width / Self.pitch).rounded())
                    browser.go(to: min(max(page, 0), YapCameraThemeBrowser.themes.count - 1), animated: !reduceMotion)
                }
                .onEnded { _ in pageAtStart = nil }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_theme_rail")
    }

    private func icon(_ theme: YapCameraThemeID, at index: Int) -> some View {
        let distance = browser.distance(index)
        let presence = YapCameraStageCurve.presence(distance)
        let isShown = index == browser.page
        return Button {
            browser.go(to: index, animated: !reduceMotion)
        } label: {
            ZStack {
                YapCameraThemeGlyph(theme: theme, ink: .white).opacity(1 - presence)
                YapCameraThemeGlyph(theme: theme, ink: .black).opacity(presence)
            }
            .frame(width: 27, height: 27)
            .scaleEffect(reduceMotion ? 1 : YapCameraStageCurve.railScale(distance))
            .opacity(YapCameraStageCurve.railOpacity(distance))
            .frame(width: Self.pitch, height: YapCameraStageLayout.railHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(x: distance * Self.pitch)
        .accessibilityLabel(theme.displayName)
        .accessibilityHint(theme.tagline)
        .accessibilityAddTraits(isShown ? [.isSelected] : [])
        .accessibilityIdentifier("camera_theme_\(theme.rawValue)")
    }
}

/// A theme in one ink: its housing in small.
struct YapCameraThemeGlyph: View {
    let theme: YapCameraThemeID
    let ink: Color

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 24
            ctx.scaleBy(x: s, y: s)
            let ink = GraphicsContext.Shading.color(ink)
            let line = StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round)
            func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            func segment(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> Path {
                Path { $0.move(to: CGPoint(x: x1, y: y1)); $0.addLine(to: CGPoint(x: x2, y: y2)) }
            }
            switch theme {
            case .classic:
                // The lens dial round its hub.
                ctx.stroke(disc(12, 12, 9.5), with: ink, style: line)
                ctx.fill(disc(12, 12, 4), with: ink)
                ctx.stroke(segment(12, 2.8, 12, 5.4), with: ink, style: line)
            case .plate:
                let plate = YapCameraScoopedPlate(scoopCentre: 0, scoopRadius: 5.4, shoulder: 1.6, topRadius: 1.5, bottomRadius: 6)
                ctx.fill(plate.path(in: CGRect(x: 1.5, y: 8, width: 21, height: 12.5)), with: ink)
                ctx.fill(disc(12, 7.6, 3.4), with: ink)
            case .slipstream:
                let outline = Path(roundedRect: CGRect(x: 1.8, y: 5, width: 20.4, height: 14), cornerRadius: 4, style: .continuous)
                ctx.stroke(outline, with: ink, style: line)
                var silver = Path()
                silver.addLines([CGPoint(x: 2, y: 8), CGPoint(x: 11, y: 8), CGPoint(x: 15.5, y: 19), CGPoint(x: 2, y: 19)])
                silver.closeSubpath()
                ctx.clip(to: outline)
                ctx.fill(silver, with: ink)
            case .lightMeter:
                ctx.fill(Path(roundedRect: CGRect(x: 2, y: 3.5, width: 20, height: 6), cornerRadius: 1.8, style: .continuous), with: ink)
                ctx.stroke(disc(7, 16.5, 3.6), with: ink, style: line)
                ctx.stroke(disc(17, 16.5, 3.6), with: ink, style: line)
                ctx.fill(disc(7, 16.5, 1), with: ink)
                ctx.fill(disc(17, 16.5, 1), with: ink)
            case .limeGrid:
                let thin = StrokeStyle(lineWidth: 1.2)
                ctx.stroke(segment(8.5, 2, 8.5, 22), with: ink, style: thin)
                ctx.stroke(segment(2, 8.5, 22, 8.5), with: ink, style: thin)
                ctx.stroke(segment(15.5, 2, 15.5, 8.5), with: ink, style: thin)
                ctx.stroke(segment(2, 15.5, 8.5, 15.5), with: ink, style: thin)
                ctx.fill(disc(15.7, 15.7, 5), with: ink)
            case .glass:
                ctx.stroke(disc(12, 12, 9.5), with: ink, style: line)
                ctx.stroke(
                    Path { $0.addArc(center: CGPoint(x: 12, y: 12), radius: 5.6, startAngle: .degrees(185), endAngle: .degrees(275), clockwise: false) },
                    with: ink, style: line)
            case .dataBack:
                ctx.stroke(
                    Path(roundedRect: CGRect(x: 4, y: 1.8, width: 16, height: 20.4), cornerRadius: 4, style: .continuous), with: ink, style: line)
                ctx.fill(Path(roundedRect: CGRect(x: 6.6, y: 4.4, width: 10.8, height: 6), cornerRadius: 1.3, style: .continuous), with: ink)
                ctx.fill(disc(12, 16, 2.9), with: ink)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Settings

/// Settings › Camera: the stage on a page of its own, with a drawn evening in the viewfinder.
struct YapCameraThemeSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @State private var browser = YapCameraThemeBrowser()
    @State private var caption: CGFloat = 116
    @State private var hasOpened = false
    @State private var evening: UIImage?
    @Namespace private var zoom

    /// The phone on the stage, whatever this is being looked at on.
    private static let screen = CGSize(width: 393, height: 852)
    private static let topInset: CGFloat = 59
    private static let bottomInset: CGFloat = 34

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let container = CGSize(
                width: geo.size.width + insets.leading + insets.trailing, height: geo.size.height + insets.top + insets.bottom)
            let layout = YapCameraStageLayout(
                screenWidth: Self.screen.width, screenHeight: Self.screen.height,
                containerWidth: container.width, containerHeight: container.height,
                topInset: insets.top, bottomInset: insets.bottom, header: 0, caption: caption)
            ZStack(alignment: .topLeading) {
                if hasOpened {
                    phone
                        .frame(width: Self.screen.width, height: Self.screen.height)
                        .scaleEffect(layout.scale)
                        .position(x: layout.centreX, y: layout.centreY)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityHidden(true)
                    YapCameraThemeStage(
                        browser: browser, layout: layout, applied: model.settings.cameraTheme,
                        apply: { model.setCameraTheme($0) }, captionHeight: { caption = $0 }
                    )
                }
            }
            .frame(width: container.width, height: container.height)
            .ignoresSafeArea()
        }
        .background(Color(hex: 0x070708), ignoresSafeAreaEdges: .all)
        .navigationTitle("Camera Theme")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            guard !hasOpened else { return }
            browser.open(on: model.settings.cameraTheme)
            hasOpened = true
        }
        // Left before the page had come to rest: it is what was being looked at.
        .onDisappear { model.setCameraTheme(browser.theme) }
        .task { evening = await YapCameraShowcase.evening() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_theme_settings")
    }

    private var phone: some View {
        ZStack(alignment: .bottom) {
            YapCameraShowcaseScene(browser: browser, image: evening)
            VStack(spacing: 0) {
                YapCameraThemeTopRow(browser: browser, deck: model.deck.style, hasLook: true)
                    .padding(.top, Self.topInset + 8)
                Spacer(minLength: 0)
                YapCameraThemeDecks(browser: browser, width: Self.screen.width) { theme in
                    YapCameraShowcase.state(
                        theme: theme, base: model.deck, sample: evening, zoom: zoom, width: Self.screen.width, bottomInset: Self.bottomInset)
                }
            }
        }
        .background(Color.black)
        .clipped()
        .environment(\.colorScheme, .dark)
    }
}

/// The evening behind the controls. It moves a little against them.
private struct YapCameraShowcaseScene: View {
    let browser: YapCameraThemeBrowser
    let image: UIImage?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let middle = Double(YapCameraThemeBrowser.themes.count - 1) / 2
        Color(hex: 0x14161C)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(1.12)
                        .offset(x: reduceMotion ? 0 : (middle - browser.progress) * 6)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.25), value: image == nil)
    }
}

/// What a camera nobody is holding shows.
enum YapCameraShowcase {
    private static let zoom = YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 10], minZoom: 1, maxZoom: 60)

    @MainActor
    static func state(
        theme: YapCameraThemeID, base: YapDeck, sample: UIImage?, zoom namespace: Namespace.ID, width: CGFloat, bottomInset: CGFloat
    ) -> YapCameraDeckState {
        YapCameraDeckState(
            theme: theme, deck: YapDeck(camera: theme, base: base), surface: .capture,
            sound: YapClipSound(wantsSound: true, isMeetingActive: false, isMicrophoneInUse: false, isMicrophoneDenied: false),
            isRecording: false, isHandsFree: false, recordingStartedAt: nil, isBusy: false, isOperable: true, isBackCamera: true,
            lenses: zoom.options, zoomSetup: zoom, rawZoom: zoom.wideRawFactor,
            readout: YapCameraReadout.line(displayFactor: 1, isVideo: false, videoQuality: .uhd4K),
            last: nil, sampleLast: sample, zoom: namespace, canScanPages: true, levels: [],
            quality: YapCameraReadout.VideoQuality.uhd4K.rawValue, look: .showcase, width: width, bottomInset: bottomInset
        )
    }

    // MARK: The Evening

    private static let drawing = Task.detached(priority: .userInitiated) { draw(CGSize(width: 440, height: 956)) }

    /// Mountains behind a lake after sunset, drawn once.
    static func evening() async -> UIImage {
        await drawing.value
    }

    private static func draw(_ size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            let w = size.width, h = size.height
            // The deck covers the lower third or so of the screen: the shore is above that.
            let shore = h * 0.56
            func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> UIColor {
                UIColor(
                    red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
            }
            func fade(_ stops: [(UIColor, CGFloat)], from: CGFloat, to: CGFloat) {
                guard let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { $0.0.cgColor } as CFArray, locations: stops.map { $0.1 }
                ) else { return }
                ctx.drawLinearGradient(
                    gradient, start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: to),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            func glow(_ centre: CGPoint, _ radius: CGFloat, _ stops: [(UIColor, CGFloat)]) {
                guard let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { $0.0.cgColor } as CFArray, locations: stops.map { $0.1 }
                ) else { return }
                ctx.drawRadialGradient(gradient, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: radius, options: [])
            }
            /// Height that wanders as a ridge does: a few octaves of smooth noise, always the same.
            func ridge(_ x: CGFloat, seed: Double, roughness: Double) -> CGFloat {
                func hash(_ n: Double) -> Double {
                    let v = sin(n * 127.1 + seed * 311.7) * 43_758.545
                    return v - v.rounded(.down)
                }
                var sum = 0.0, reach = 1.0, frequency = 2.1
                for octave in 0..<7 {
                    let p = Double(x / w) * frequency + Double(octave) * 17
                    let cell = p.rounded(.down), t = p - cell
                    let smooth = t * t * (3 - 2 * t)
                    // Folded, so that the tops are sharp and the valleys are not.
                    let value = 1 - abs(2 * (hash(cell) * (1 - smooth) + hash(cell + 1) * smooth) - 1)
                    sum += value * reach
                    reach *= roughness
                    frequency *= 2.03
                }
                return CGFloat(sum)
            }

            // Land and sky, which the lake shows again upside down.
            func land() {
                fade([
                    (color(0x1B2A44), 0), (color(0x3D4E74), 0.3), (color(0x8A7793), 0.56),
                    (color(0xE0906F), 0.8), (color(0xF8C38B), 1)
                ], from: 0, to: shore * 0.94)
                glow(CGPoint(x: w * 0.64, y: shore * 0.83), w * 0.75, [
                    (color(0xFFE7BC, 0.95), 0), (color(0xFFC27F, 0.5), 0.2), (color(0xFF9A66, 0.16), 0.55), (color(0xFF9A66, 0), 1)
                ])
                // Thin cloud, lit from below.
                let banks: [(x: CGFloat, y: CGFloat, width: CGFloat)] = [
                    (0.16, 0.30, 0.62), (0.86, 0.39, 0.55), (0.34, 0.505, 0.74), (0.92, 0.56, 0.4), (0.08, 0.62, 0.42)
                ]
                for (number, bank) in banks.enumerated() {
                    // Each is a drift of many small wisps, thickest in its middle.
                    for index in 0..<70 {
                        let a = (CGFloat(index) * 0.6180 + CGFloat(number) * 0.31).truncatingRemainder(dividingBy: 1)
                        let b = (CGFloat(index) * 0.7549 + CGFloat(number) * 0.57).truncatingRemainder(dividingBy: 1)
                        let along = (a - 0.5) * bank.width
                        let thick = 1 - abs(2 * a - 1)
                        ctx.saveGState()
                        ctx.translateBy(x: (bank.x + along) * w, y: (bank.y + (b - 0.5) * 0.05 * thick - along * 0.045) * shore)
                        ctx.scaleBy(x: 1, y: 0.12 + 0.07 * b)
                        glow(.zero, w * (0.05 + 0.09 * thick), [
                            (color(index % 4 == 0 ? 0xFFE0BE : 0xE9A08F, 0.13), 0), (color(0xE9A08F, 0), 1)
                        ])
                        ctx.restoreGState()
                    }
                }
                let layers: [(base: CGFloat, height: CGFloat, seed: Double, rough: Double, top: UInt32, foot: UInt32)] = [
                    (0.80, 0.150, 1.3, 0.46, 0x8D7C96, 0xD79C86), (0.87, 0.135, 2.9, 0.5, 0x665F80, 0xB08386),
                    (0.93, 0.115, 5.1, 0.52, 0x41435F, 0x7D6675), (0.985, 0.085, 7.7, 0.56, 0x22283C, 0x3F3C50)
                ]
                for layer in layers {
                    let path = CGMutablePath()
                    path.move(to: CGPoint(x: 0, y: shore + 1))
                    for step in stride(from: 0, through: w, by: 0.5) {
                        path.addLine(to: CGPoint(
                            x: step, y: shore * layer.base - (ridge(step, seed: layer.seed, roughness: layer.rough) - 0.9) * h * layer.height * 0.62))
                    }
                    path.addLine(to: CGPoint(x: w, y: shore + 1))
                    path.closeSubpath()
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.clip()
                    // Haze gathers at the foot of each.
                    fade([(color(layer.top), 0), (color(layer.top), 0.35), (color(layer.foot), 1)],
                         from: shore * layer.base - h * layer.height, to: shore)
                    ctx.restoreGState()
                }
                // A wood along the shore.
                ctx.setFillColor(color(0x10131D).cgColor)
                for index in 0..<240 {
                    let place = (CGFloat(index) * 0.6180).truncatingRemainder(dividingBy: 1)
                    let own = (CGFloat(index) * 0.7549).truncatingRemainder(dividingBy: 1)
                    let x = place * w
                    // Tall on the two points of land, low between them.
                    let land = pow(abs(place - 0.44) * 2, 1.6)
                    let tall = 5 + (4 + 30 * land) * (0.35 + 0.65 * own)
                    let half = 1.4 + tall * 0.13
                    ctx.move(to: CGPoint(x: x - half, y: shore + 1))
                    ctx.addLine(to: CGPoint(x: x, y: shore - tall))
                    ctx.addLine(to: CGPoint(x: x + half, y: shore + 1))
                    ctx.fillPath()
                }
                ctx.fill(CGRect(x: 0, y: shore - 3.5, width: w, height: 4.5))
            }

            land()
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: shore, width: w, height: h - shore))
            ctx.translateBy(x: 0, y: 2 * shore)
            ctx.scaleBy(x: 1, y: -1)
            land()
            ctx.restoreGState()
            // The lake is darker than the sky, more so towards the viewer, and not quite still.
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: shore, width: w, height: h - shore))
            fade([(color(0x0D1220, 0.24), 0), (color(0x0A0E19, 0.62), 0.5), (color(0x05070D, 0.9), 1)], from: shore, to: h)
            for index in 0..<190 {
                let t = CGFloat(index) / 190
                let y = shore + 3 + (h - shore) * t * t
                let x = (CGFloat(index) * 0.6180).truncatingRemainder(dividingBy: 1) * w
                let long = 14 + 90 * t
                ctx.setFillColor(color(index % 3 == 0 ? 0xFFD2A4 : 0x0B1020, index % 3 == 0 ? 0.11 : 0.16).cgColor)
                ctx.fillEllipse(in: CGRect(x: x - long / 2, y: y, width: long, height: 0.6 + 1.8 * t))
            }
            ctx.restoreGState()

            // The lens: darker at the edges.
            glow(CGPoint(x: w / 2, y: h * 0.42), h * 0.68, [(color(0x000000, 0), 0), (color(0x000000, 0), 0.5), (color(0x000000, 0.5), 1)])
        }
    }
}

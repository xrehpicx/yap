import AVKit
import SwiftUI
import UIKit
import YapCore

// The Day Look on the screen: the lamp in the camera and the strip it opens, the row on a photo's
// page, and what is shared.

// MARK: - Camera

/// Which look the camera takes photos in.
enum YapLookSelection: Equatable {
    /// Today's, as it is by then.
    case today
    /// That of one of the days before.
    case day(String)
    case original

    /// As it is kept between two times the camera is open.
    init(stored: String) {
        switch stored {
        case "": self = .today
        case "original": self = .original
        default: self = .day(stored)
        }
    }

    var stored: String {
        switch self {
        case .today: return ""
        case .day(let day): return day
        case .original: return "original"
        }
    }

    /// The look out of `looks`, newest first. A day that is no longer among them is today again.
    func look(in looks: [YapLookRecipe], today: String) -> YapLookRecipe? {
        let ofToday = looks.first { $0.day == today }
        switch self {
        case .original: return nil
        case .today: return ofToday
        case .day(let day): return looks.first { $0.day == day } ?? ofToday
        }
    }
}

/// The viewfinder as a look will draw the photo, near enough: the picture is the system's own, which
/// no table can be put on, so the split of the two hues is left out. The photo itself is drawn with
/// all of it.
struct YapViewfinderLook: ViewModifier {
    let look: YapLookRecipe?

    func body(content: Content) -> some View {
        let warmth = (look?.temperature ?? 0) * 0.3
        // No channel above one, which would do nothing: the others come down instead.
        let red = 1 + warmth, blue = 1 - warmth, high = max(red, blue)
        content
            .saturation(1 + (look?.saturation ?? 0))
            .contrast(1 + (look?.contrast ?? 0))
            .colorMultiply(Color(.sRGB, red: red / high, green: 1 / high, blue: blue / high))
    }
}

/// The lamp opposite Close: lit while photos are taken in a look. A tap switches it; touching and
/// holding it opens the strip.
struct YapLookLamp: View {
    let isLit: Bool
    /// What it is lit in: `Today`, `Monday`.
    let label: String
    let onTap: () -> Void
    let onHold: () -> Void

    @GestureState private var isDown = false

    var body: some View {
        Image(systemName: "camera.filters")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white.opacity(isLit ? 1 : 0.5))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .scaleEffect(isDown ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: isDown)
            .onTapGesture(perform: onTap)
            .gesture(
                LongPressGesture(minimumDuration: 0.35)
                    .updating($isDown) { down, state, _ in state = down }
                    .onEnded { _ in onHold() }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Look")
            .accessibilityValue(isLit ? label : "Off")
            .accessibilityHint("Switches the day's look for new photos")
            .accessibilityAction(.default, onTap)
            .accessibilityAction(named: "Choose a Look", onHold)
            .accessibilityIdentifier("camera_look_lamp")
    }
}

/// One row: Today, the days before it that have a look, and Original. It goes as one is picked.
struct YapLookStripView: View {
    let looks: [YapLookRecipe]
    let palettes: [String: YapVibesPalette]
    let current: YapLookRecipe?
    let onPick: (YapLookRecipe?) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(looks, id: \.day) { look in
                    chip(YapDayLook.label(forDay: look.day), isOn: look.day == current?.day) {
                        if let palette = palettes[look.day] { VibePaletteGradient(palette: palette) } else { Color.white.opacity(0.3) }
                    } action: { onPick(look) }
                    .accessibilityIdentifier("camera_look_\(look.day)")
                }
                chip("Original", isOn: current == nil) {
                    Image(systemName: "circle.slash").resizable().foregroundStyle(.white.opacity(0.7))
                } action: { onPick(nil) }
                .accessibilityIdentifier("camera_look_original")
            }
            .padding(.horizontal, 6)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 44)
        .clipShape(Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Looks")
        .accessibilityIdentifier("camera_look_strip")
    }

    private func chip<Swatch: View>(
        _ title: String, isOn: Bool, @ViewBuilder swatch: () -> Swatch, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                swatch()
                    .frame(width: 18, height: 18)
                    .clipShape(Circle())
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Color.white.opacity(isOn ? 0.22 : 0), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - A Photo's Page

/// `Look`, and how the photo is shown: its day, `Off · Document` or `Original`.
struct YapLookRow: View {
    let state: YapLookState
    let options: [YapLookState]
    let onPick: (YapLookState) -> Void

    var body: some View {
        HStack {
            Label("Look", systemImage: "camera.filters")
            Spacer(minLength: 12)
            Menu {
                Picker("Look", selection: Binding(get: { state }, set: { if $0 != state { onPick($0) } })) {
                    ForEach(options, id: \.self) { Text($0.label()).tag($0) }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(state.label())
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.75))
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Look")
            .accessibilityValue(state.label())
            .accessibilityIdentifier("visual_detail_look")
        }
    }
}

/// Share, for a photo that is shown in a look: that picture, or the photo as it was taken. Both are
/// copies, made for this and deleted with the page.
struct YapLookShareMenu<Label: View>: View {
    let moment: YapVisualMoment
    let drawn: YapStagedMoment
    let original: YapStagedMoment
    @ViewBuilder var label: Label

    var body: some View {
        Menu {
            ShareLink(item: drawn.url) { SwiftUI.Label("Share Photo", systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("visual_detail_share_photo")
            ShareLink(item: original.url) { SwiftUI.Label("Share Original", systemImage: "photo") }
                .accessibilityIdentifier("visual_detail_share_original")
            if YapPostcardComposer.isOffered(for: moment) { YapPostcardComposer(moment: moment) }
        } label: {
            label
        }
    }
}

/// `Original`, for as long as a picture is held.
struct YapLookPeekBadge: View {
    var body: some View {
        Text("Original")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Color.black.opacity(0.62), in: Capsule())
            .allowsHitTesting(false)
            .accessibilityIdentifier("visual_detail_original_badge")
    }
}

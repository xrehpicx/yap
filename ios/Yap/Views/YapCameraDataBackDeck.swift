import SwiftUI
import YapCore

/// Data Back: a white compact with embossed keys in thin grey rings, and a black data screen over
/// them. The screen says what the camera is set to; the keys under it set it. The shutter is a
/// plain white disc with the lenses round its side, and a black knob next to it zooms finely.
struct YapCameraDataBackDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private static let knob: CGFloat = 58

    var body: some View {
        let width = min(state.width, 460)
        VStack(spacing: 12) {
            screen
                .frame(height: 80)
            keys
            controls
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, max(state.bottomInset - 4, 12))
        .frame(width: width)
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(shell)
    }

    private var shell: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
        return shape
            .fill(state.deck.chassis)
            .overlay(YapCameraGrain(strength: 0.1).clipShape(shape))
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white, .white.opacity(0.2)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.2)),
                    lineWidth: 1.25)
            )
            .shadow(color: .black.opacity(0.4), radius: 16, y: -5)
            .ignoresSafeArea(.container, edges: .bottom)
            .accessibilityHidden(true)
    }

    // MARK: Screen

    private var screen: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return HStack(spacing: 12) {
            graph
                .frame(width: 78)
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    YapCameraZoomed { Text(state.isBackCamera ? state.zoomLabel : "1×") }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.white, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    Text(state.quality)
                    Spacer(minLength: 0)
                    YapCameraZoomed {
                        pair("MM", state.isBackCamera ? state.readout.components(separatedBy: " ").first ?? "24" : "Front")
                    }
                }
                HStack(spacing: 8) {
                    if state.isRecording {
                        YapCameraClipClock(since: state.recordingStartedAt) { clock in
                            HStack(spacing: 5) {
                                Circle().fill(YapDeckInk.red).frame(width: 7, height: 7)
                                Text(clock)
                            }
                        }
                    } else {
                        pair("LOOK", state.look.map { $0.isLit ? $0.current.engraving : "OFF" } ?? "–")
                    }
                    if state.isPrivacyLocked {
                        // The lock's lamp: what is so, and nothing to press.
                        Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold))
                    }
                    Spacer(minLength: 0)
                    // The frame counter of a camera with film: what is left of the longest clip.
                    YapCameraClipProgress(state: state) { _, left in
                        HStack(spacing: 4) {
                            Image(systemName: "film").font(.system(size: 11, weight: .medium)).opacity(0.6)
                            Text(left)
                        }
                    }
                }
            }
            .font(.system(size: 15.5, weight: .medium).width(.condensed).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x050506), in: shape)
        .overlay(
            LinearGradient(colors: [.white.opacity(0.1), .clear], startPoint: .topLeading, endPoint: UnitPoint(x: 0.5, y: 0.7))
                .clipShape(shape)
                .allowsHitTesting(false)
        )
        .yapRecessedEdge(shape, light: 0.9, dark: 0.5, width: 1.25)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private func pair(_ name: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(name).foregroundStyle(.white.opacity(0.42))
            Text(value)
        }
        .accessibilityHidden(true)
    }

    /// The microphone's level while Yap is listening, and otherwise the colours of the look.
    private var graph: some View {
        ZStack {
            if state.isListening {
                YapCameraLevels { YapDeckLevelBars(levels: $0, color: .white, accent: .white, barWidth: 1.6, gap: 1.2) }
                    .padding(.horizontal, 3)
            } else if let palette = state.look?.palette, !palette.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(palette.enumerated()), id: \.offset) { _, color in color }
                }
                .padding(4)
            }
            Canvas { ctx, size in
                for third in 1..<3 {
                    let x = size.width * CGFloat(third) / 3, y = size.height * CGFloat(third) / 3
                    ctx.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)), with: .color(.white.opacity(0.2)))
                    ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(.white.opacity(0.2)))
                }
            }
        }
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.36), lineWidth: 0.75))
        .accessibilityHidden(true)
    }

    // MARK: Keys

    private var keys: some View {
        HStack(spacing: 0) {
            YapCameraSoundSwitch(state: state, action: actions.toggleSound) {
                YapCameraEmbossedKey(size: 46) {
                    Image(systemName: state.sound.symbolName)
                        .foregroundStyle(state.sound.hasSound ? state.deck.ink : state.deck.engrave)
                }
            }
            Spacer(minLength: 4)
            YapCameraLookKey(state: state, actions: actions) { filmDoor($0) }
            Spacer(minLength: 4)
            record
            Spacer(minLength: 4)
            YapCameraFlipKey(state: state, actions: actions) {
                YapCameraEmbossedKey(size: 46) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(state.isBackCamera ? state.deck.ink : YapDeckInk.orangeDeep)
                }
            }
        }
        .font(.system(size: 16, weight: .semibold))
        .padding(.horizontal, 4)
    }

    /// `LOOK AUTO` over the film that is loaded, half of its name seen through the door.
    private func filmDoor(_ look: YapCameraLookState?) -> some View {
        let isLit = look?.isLit ?? false
        return VStack(spacing: 1) {
            HStack(spacing: 6) {
                Text("LOOK").foregroundStyle(state.deck.engrave)
                Text(isLit ? "ON" : "OFF").foregroundStyle(isLit ? state.deck.ink : state.deck.engrave)
            }
            .font(.system(size: 13, weight: .semibold).width(.condensed))
            Text((look?.current.label ?? "None").uppercased())
                .font(.system(size: 12, weight: .heavy).width(.expanded))
                .foregroundStyle(state.deck.ink.opacity(isLit ? 0.55 : 0.22))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .mask(LinearGradient(colors: [.black, .black.opacity(0.25)], startPoint: .top, endPoint: .bottom))
        }
        .padding(.horizontal, 14)
        .frame(width: 122, height: 46)
        .background(Capsule().fill(LinearGradient(colors: [Color(hex: 0xFBFBFA), Color(hex: 0xE6E6E3)], startPoint: .top, endPoint: .bottom)))
        .overlay(Capsule().strokeBorder(Color(hex: 0xA9A9A6), lineWidth: 1.75))
        .contentShape(Capsule())
    }

    /// The red key: a clip that runs with the hands off, and the end of one that does.
    private var record: some View {
        Button {
            if state.isRecording {
                actions.shutter(.began)
                actions.shutter(.ended)
            } else if !state.isPrivacyLocked {
                actions.recordHandsFree()
            }
        } label: {
            YapCameraEmbossedKey(size: 46) {
                RoundedRectangle(cornerRadius: state.isRecording ? 3 : 8, style: .continuous)
                    .fill(RadialGradient(
                        colors: [Color(hex: 0xFF5A4A), Color(hex: 0xD3150F)], center: UnitPoint(x: 0.4, y: 0.3), startRadius: 0, endRadius: 11))
                    .frame(width: 16, height: 16)
            }
        }
        .buttonStyle(YapDeckPressStyle())
        // One begun by holding the shutter ends as the finger comes up.
        .disabled(!state.isOperable || state.isPrivacyLocked || (state.isRecording && !state.isHandsFree))
        .accessibilityLabel(state.isRecording ? "Stop Recording" : "Record Clip")
        .accessibilityHint(state.isRecording ? "" : "Records until it is pressed again")
        .accessibilityIdentifier("camera_record_key")
    }

    // MARK: Shutter and Knob

    private var controls: some View {
        ZStack {
            shutter
            HStack(alignment: .bottom, spacing: 0) {
                // The surfaces are clear of the shutter up here, where it is narrow.
                VStack(alignment: .leading, spacing: 54) {
                    surfaces
                    filmPocket
                }
                Spacer(minLength: 0)
                zoomKnob
            }
        }
        .frame(height: YapCameraLensFan.rowHeight)
    }

    private var surfaces: some View {
        YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { _, symbol, isSelected in
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSelected ? state.deck.ink : state.deck.engrave.opacity(0.75))
                    .frame(height: 16)
                YapCameraEmbossedKey(size: 21, ring: 1.5) {
                    if isSelected { Circle().fill(YapDeckInk.orange).frame(width: 6, height: 6) }
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
    }

    /// The last capture, seen in the pocket the film's box end goes in.
    private var filmPocket: some View {
        YapCameraLastCapture(
            state: state, action: actions.openLast, width: 90, height: 40, radius: 20, shape: Capsule(),
            touchOutset: EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        )
            .padding(2)
            .background(Color(hex: 0x1B1B1C), in: Capsule())
            .yapRecessedEdge(Capsule(), light: 0.95, dark: 0.55, width: 1.25)
            .padding(.leading, 2)
    }

    private var shutter: some View {
        let ring: CGFloat = 100
        return YapCameraShutter(state: state, actions: actions, ring: ring, showsSound: false) {
            ZStack {
                Circle().fill(Color(hex: 0xA7A7A4)).frame(width: 98, height: 98)
                    .shadow(color: .black.opacity(0.24), radius: 9, y: 7)
                    .shadow(color: .white, radius: 6, y: -4)
                YapCameraShutterCap(state: state, diameter: 91, colors: [Color(hex: 0xFFFFFE), Color(hex: 0xE3E3E0)])
            }
        }
        .overlay {
            // The lenses down its right side, with a dot at the one in use.
            ForEach(Array(state.lenses.enumerated()), id: \.element.id) { index, option in
                let place = YapCameraLensFan.offset(index, of: state.lenses.count)
                YapCameraLensKey(state: state, actions: actions, option: option) { isActive, _ in
                    HStack(spacing: 3) {
                        Circle().fill(state.deck.ink).frame(width: 4, height: 4).opacity(isActive ? 1 : 0)
                        Text(option.label)
                            .font(.system(size: 14, weight: isActive ? .bold : .medium).width(.condensed))
                            .foregroundStyle(isActive ? state.deck.ink : state.deck.engrave.opacity(0.8))
                            .fixedSize()
                    }
                    .frame(width: 34, height: 25, alignment: .leading)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .offset(x: place.x, y: place.y)
            }
        }
    }

    private var zoomKnob: some View {
        VStack(spacing: 4) {
            YapCameraZoomed {
                Text(state.isBackCamera ? (state.readout.components(separatedBy: " · ").first ?? "").replacingOccurrences(of: " ", with: "").uppercased() : "FRONT")
            }
                .font(.system(size: 13, weight: .semibold).width(.condensed).monospacedDigit())
                .foregroundStyle(state.deck.ink)
                .fixedSize()
                .accessibilityHidden(true)
            Circle().fill(state.deck.ink).frame(width: 3.5, height: 3.5)
                .accessibilityHidden(true)
            YapCameraZoomControl(state: state, actions: actions, motion: .index(size: Self.knob), namesLenses: false) { angle in
                YapCameraKnurledKnob(angle: angle, size: Self.knob)
            }
            .frame(width: Self.knob, height: Self.knob)
        }
        .padding(.trailing, 2)
    }
}

/// A white key that is part of the shell, in a thin grey ring.
private struct YapCameraEmbossedKey<Glyph: View>: View {
    let size: CGFloat
    var ring: CGFloat = 1.75
    @ViewBuilder var glyph: Glyph

    var body: some View {
        // The key is there with nothing on it as well.
        Color.clear
            .overlay { glyph }
            .frame(width: size, height: size)
            .background(Circle().fill(LinearGradient(
                colors: [Color(hex: 0xFCFCFB), Color(hex: 0xE4E4E1)], startPoint: .top, endPoint: .bottom)))
            .overlay(Circle().strokeBorder(Color(hex: 0xA9A9A6), lineWidth: ring))
            .shadow(color: .black.opacity(0.1), radius: 1.5, y: 1.5)
            .contentShape(Circle())
    }
}

/// The black knob: a knurled skirt, and one white line on its cap.
private struct YapCameraKnurledKnob: View {
    let angle: Double
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color(hex: 0x3A3A3C), Color(hex: 0x0C0C0D)], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.35), radius: 5, y: 4)
            Canvas { ctx, canvas in
                let dial = YapDeckDial(ctx: ctx, centre: CGPoint(x: canvas.width / 2, y: canvas.height / 2))
                let r = canvas.width / 2
                for step in 0..<72 { dial.tick(Double(step) * 5 + angle, from: r - 4.5, to: r - 1, .white.opacity(0.2), width: 0.9) }
                dial.tick(angle, from: r * 0.32, to: r * 0.66, .white, width: 2)
                for side in [-1.0, 1] {
                    for step in 1...2 {
                        dial.tick(angle + side * Double(step) * 38, from: r * 0.52, to: r * 0.66, .white.opacity(0.35), width: 1.2)
                    }
                }
            }
            Circle()
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center), lineWidth: 1)
                .padding(size * 0.1)
        }
        .frame(width: size, height: size)
    }
}

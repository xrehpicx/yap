import SwiftUI
import YapCore

// What the viewfinder shows of a QR code: four corners round it, and a pill above the deck that
// opens it.

// MARK: - Round the Code

/// The four corners of a rectangle, and nothing between them.
private struct YapQRCodeCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width, rect.height) * 0.22
        let radius = min(8, arm)
        var path = Path()
        // One corner, and the same turned to the other three.
        for (x, y, dx, dy) in [
            (rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
            (rect.maxX, rect.maxY, -1.0, -1.0), (rect.minX, rect.maxY, 1.0, -1.0)
        ] {
            path.move(to: CGPoint(x: x, y: y + arm * dy))
            path.addLine(to: CGPoint(x: x, y: y + radius * dy))
            path.addQuadCurve(to: CGPoint(x: x + radius * dx, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x + arm * dx, y: y))
        }
        return path
    }
}

struct YapQRCodeReticle: View {
    @ObservedObject var outline: YapQRCodeOutline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let frame = outline.frame?.insetBy(dx: -8, dy: -8) {
                YapQRCodeCorners()
                    .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.35), radius: 3)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: outline.frame)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The deck's glass, with some dark of its own: a code is, as often as not, on white paper.
private struct YapQRCodeGlass: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .background(Color.black.opacity(0.5), in: shape)
            .yapCameraGlass(in: shape)
    }
}

// MARK: - The Pill

/// The pill, or the payment apps in its place once it is held down. Apart from the camera, which is
/// not drawn again for a code.
struct YapQRCodeOffer: View {
    @ObservedObject var live: YapLiveQRCode
    let defaultUPIApp: YapUPIApp
    let onOpen: (YapQRCodeAction, _ scanned: String, YapUPIApp) -> Void
    let onSetDefault: (YapUPIApp) -> Void
    let onCopyID: (String) -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            if let payload = live.choosing {
                YapUPIAppCard(
                    payload: payload, defaultApp: defaultUPIApp,
                    onOpen: { app in
                        live.endChoice()
                        onOpen(.upi(payload), "", app)
                    },
                    onSetDefault: onSetDefault,
                    onCopyID: {
                        live.endChoice()
                        onCopyID(payload.payeeAddress)
                    },
                    onClose: { live.endChoice() }
                )
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                YapQRCodePill(
                    live: live, preferredUPIApp: defaultUPIApp,
                    onOpen: { onOpen($0.action, $0.payload, defaultUPIApp) },
                    onChooseApp: {
                        YapHaptics.medium()
                        live.choose()
                    }
                )
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: live.choosing)
    }
}

/// The code in view, in a few words. A tap opens it. A hold on a payment offers the other apps.
struct YapQRCodePill: View {
    @ObservedObject var live: YapLiveQRCode
    @ObservedObject private var launcher = YapQRCodeLauncher.shared
    let preferredUPIApp: YapUPIApp
    let onOpen: (YapLiveQRCode.Offer) -> Void
    let onChooseApp: () -> Void

    var body: some View {
        ZStack {
            if let offer = live.offer {
                pill(offer)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    // Another code is another pill: a touch on this one is not a touch on that.
                    .id(offer.payload)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: live.offer)
        .onChange(of: live.offer) { _, offer in
            guard let offer else { return }
            AccessibilityNotification.Announcement("QR code. \(offer.action.title)").post()
        }
    }

    private func pill(_ offer: YapLiveQRCode.Offer) -> some View {
        HStack(spacing: 4) {
            YapQRCodePillBody(
                action: offer.action, app: app(for: offer.action),
                onTap: { onOpen(offer) },
                onHold: offer.action.kind == .upi ? onChooseApp : nil
            )
            Button {
                YapHaptics.light()
                live.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("camera_qr_dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .modifier(YapQRCodeGlass())
        .frame(maxWidth: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_qr_pill")
    }

    private func payment(_ action: YapQRCodeAction) -> YapUPIPayload? {
        if case .upi(let payload) = action { return payload }
        return nil
    }

    private func app(for action: YapQRCodeAction) -> YapUPIApp? {
        payment(action).flatMap { launcher.app(for: $0, preferred: preferredUPIApp) }
    }
}

private struct YapQRCodePillBody: View {
    let action: YapQRCodeAction
    /// Where a payment would go.
    let app: YapUPIApp?
    let onTap: () -> Void
    let onHold: (() -> Void)?

    @GestureState private var isDown = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: action.symbolName)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 0) {
                    Text(action.name)
                        .truncationMode(cut)
                    if let amount = action.amountLabel { Text(" · \(amount)").fixedSize() }
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                Text(action.subtitle(upiApp: app))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(cut)
            }
            Spacer(minLength: 4)
            HStack(spacing: 3) {
                Text(badge)
                Image(systemName: action.opensSomething ? "arrow.up.right" : "doc.on.doc")
                    .imageScale(.small)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(Color.white, in: Capsule())
            .fixedSize()
        }
        .foregroundStyle(.white)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .scaleEffect(isDown ? 0.98 : 1)
        .animation(.easeOut(duration: 0.12), value: isDown)
        .onTapGesture(perform: onTap)
        .gesture(
            LongPressGesture(minimumDuration: 0.35)
                .updating($isDown) { down, state, _ in state = down }
                .onEnded { _ in onHold?() },
            including: onHold == nil ? .subviews : .all
        )
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(action.title). \(action.subtitle(upiApp: app))")
        .accessibilityHint(onHold == nil ? "" : "Touch and hold for other payment apps")
        .accessibilityAction(.default, onTap)
        .accessibilityActions {
            if let onHold { Button("Choose a Payment App", action: onHold) }
        }
        .accessibilityIdentifier("camera_qr_open")
    }

    /// What is left out of a line that is too long: never the end of a site's name, which says whose
    /// it is.
    private var cut: Text.TruncationMode { action.kind == .web ? .head : .tail }

    private var badge: String {
        if action.kind == .upi { return (app ?? .systemUPI).badge }
        return action.opensSomething ? "Open" : "Copy"
    }
}

// MARK: - Another Payment App

/// The payment apps on this iPhone, for one payment. It stays until something is chosen, wherever
/// the camera points meanwhile, and goes with the viewfinder or when Privacy Lock comes on.
struct YapUPIAppCard: View {
    let payload: YapUPIPayload
    let defaultApp: YapUPIApp
    @ObservedObject private var launcher = YapQRCodeLauncher.shared
    let onOpen: (YapUPIApp) -> Void
    let onSetDefault: (YapUPIApp) -> Void
    let onCopyID: () -> Void
    let onClose: () -> Void

    var body: some View {
        let apps = launcher.apps(for: payload)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(YapQRCodeAction.upi(payload).title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(payload.payeeAddress)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 8)
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("camera_upi_close")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if apps.isEmpty {
                        Text("No UPI app was found on this iPhone.")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(minHeight: 44)
                    }
                    ForEach(apps) { row($0) }
                    Button(action: onCopyID) {
                        Label("Copy UPI ID", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("camera_upi_copy_id")
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 226)
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .modifier(YapQRCodeGlass())
        .frame(maxWidth: 440)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_upi_card")
    }

    private func row(_ app: YapUPIApp) -> some View {
        HStack(spacing: 8) {
            Button { onOpen(app) } label: {
                Text("Open in \(app.name)")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("camera_upi_open_\(app.rawValue)")
            if app == defaultApp {
                Label("Default", systemImage: "checkmark")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.trailing, 8)
            } else {
                Button { onSetDefault(app) } label: {
                    Text("Set as Default")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.white.opacity(0.16), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Set \(app.name) as Default")
                .accessibilityIdentifier("camera_upi_default_\(app.rawValue)")
            }
        }
    }
}

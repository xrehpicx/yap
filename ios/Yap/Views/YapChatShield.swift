import SwiftUI
import UIKit
import YapCore
import YapMesh

/// Keeps what is in a chat out of screenshots, recordings and mirrored screens.
///
/// iOS leaves the contents of a secure text field out of every picture it makes of the screen. This puts the messages
/// into the layer of one. There is no public way to ask for that, so it is not the only thing that is done: while the
/// screen is recorded or shown elsewhere the messages are not drawn at all, and a screenshot is told to everybody in
/// the chat. A photo of the screen, taken with something else, nobody can prevent.
struct YapChatShield<Content: View>: View {
    let isOn: Bool
    /// The person took a screenshot, and whether this was on the screen then: a page under another one, or in another tab,
    /// hears of it too.
    var onScreenshot: (Bool) -> Void = { _ in }
    @ViewBuilder let content: () -> Content
    @State private var isCaptured = false
    @State private var place = YapShieldPlace()

    var body: some View {
        Group {
            if isOn, isCaptured { YapChatCapturedView() } else { YapSecureContainer(isOn: isOn, content: content) }
        }
        .background { YapCaptureProbe(isCaptured: $isCaptured, place: place).allowsHitTesting(false).accessibilityHidden(true) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in if isOn { onScreenshot(place.isShown) } }
    }
}

/// Where a shield is. What another tab holds, and what lies under a pushed page, is in no window. Yap's camera is over
/// all of it.
@MainActor
private final class YapShieldPlace {
    weak var view: UIView?
    var isShown: Bool { view?.window != nil && !YapVisualCaptureService.shared.isCameraPresented }
}

/// In place of the messages while the screen is recorded, mirrored or shared.
private struct YapChatCapturedView: View {
    var body: some View {
        ContentUnavailableView(
            "Messages Are Hidden", systemImage: "eye.slash", description: Text("The screen is being recorded or shown somewhere else."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .accessibilityIdentifier("chat_captured")
    }
}

/// Asked of the scene this is in: another window may be on another screen.
private struct YapCaptureProbe: UIViewRepresentable {
    @Binding var isCaptured: Bool
    let place: YapShieldPlace

    final class Probe: UIView {
        var told: ((Bool) -> Void)?
        private var last: Bool?

        override init(frame: CGRect) {
            super.init(frame: frame)
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (probe: Probe, _: UITraitCollection) in probe.look() }
            NotificationCenter.default.addObserver(self, selector: #selector(look), name: UIScreen.capturedDidChangeNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            look()
        }

        /// Either of the two is enough.
        @objc func look() {
            guard let window else { return }
            var now = window.traitCollection.sceneCaptureState == .active || window.screen.isCaptured
            #if DEBUG && targetEnvironment(simulator)
            // Nothing records the screen of a Simulator from inside. `-YapSampleCaptured 1` shows what would be there.
            now = now || UserDefaults.standard.bool(forKey: "YapSampleCaptured")
            #endif
            guard now != last else { return }
            last = now
            DispatchQueue.main.async { [weak self] in self?.told?(now) }
        }
    }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        place.view = probe
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.told = { if isCaptured != $0 { isCaptured = $0 } }
        probe.look()
    }
}

/// The content in the canvas of a secure text field that nobody can write in.
private struct YapSecureContainer<Content: View>: UIViewControllerRepresentable {
    let isOn: Bool
    let content: () -> Content

    private struct Inherited: View {
        let content: Content
        let environment: EnvironmentValues
        /// All of it, with the models in it: a hosting controller by itself begins with none.
        var body: some View { content.environment(\.self, environment) }
    }

    final class Controller: UIViewController {
        let field = UITextField()
        var host: UIHostingController<AnyView>?

        /// Where iOS draws what must not be seen. Looked for by what it is for, whatever its class is called.
        var canvas: UIView { field.subviews.first ?? view }

        override func loadView() {
            // Without a window it lays its canvas out all the same, and takes no touches of its own.
            field.isSecureTextEntry = true
            field.isUserInteractionEnabled = false
            let root = UIView()
            root.backgroundColor = .clear
            view = root
            _ = field.layoutIfNeeded()
        }

        func show(_ content: AnyView) {
            if let host {
                host.rootView = content
                return
            }
            let host = UIHostingController(rootView: content)
            host.view.backgroundColor = .clear
            self.host = host
            addChild(host)
            let holder = canvas
            // The canvas alone: the field itself takes the keyboard, and has a caret.
            if holder !== view {
                holder.subviews.forEach { $0.removeFromSuperview() }
                holder.isUserInteractionEnabled = true
                holder.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(holder)
                pin(holder, to: view)
            }
            host.view.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(host.view)
            pin(host.view, to: holder)
            host.didMove(toParent: self)
        }

        private func pin(_ view: UIView, to other: UIView) {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: other.topAnchor), view.bottomAnchor.constraint(equalTo: other.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: other.leadingAnchor), view.trailingAnchor.constraint(equalTo: other.trailingAnchor)
            ])
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.loadViewIfNeeded()
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        if controller.field.isSecureTextEntry != isOn { controller.field.isSecureTextEntry = isOn }
        controller.show(AnyView(Inherited(content: content(), environment: context.environment)))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: Controller, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 320))
    }
}

import Combine
import UIKit
import UniformTypeIdentifiers
import YapCore

/// Does what the user has tapped a QR code for. The viewfinder's pill and Scan both come here, and
/// nothing is opened or copied without a tap. What may be opened at all is `YapQRCodeAction`'s to say.
@MainActor
final class YapQRCodeLauncher: ObservableObject {
    static let shared = YapQRCodeLauncher()

    enum Outcome: Equatable {
        case opened
        /// What to tell the user.
        case copied(String)
        case failed(String)
        /// Another is being opened.
        case ignored
    }

    /// The payment schemes some app on this iPhone opens. Asked for once each time Yap comes forward,
    /// and not as each frame is drawn.
    @Published private(set) var paymentSchemes: Set<String> = []
    private var isOpening = false
    private var returns: AnyCancellable?

    private init() {
        refresh()
        returns = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    private func refresh() {
        let found = Set(YapUPIApp.queriedSchemes.filter { scheme in
            URL(string: "\(scheme)://").map(UIApplication.shared.canOpenURL) ?? false
        })
        if found != paymentSchemes { paymentSchemes = found }
    }

    // MARK: Payment Apps

    func isInstalled(_ app: YapUPIApp) -> Bool { app.isInstalled(canOpen: canOpen) }

    /// The app `payload` would be opened in.
    func app(for payload: YapUPIPayload, preferred: YapUPIApp) -> YapUPIApp? {
        YapUPIApp.targetURL(for: payload, preferredApp: preferred, canOpen: canOpen)?.app
    }

    func apps(for payload: YapUPIPayload) -> [YapUPIApp] {
        YapUPIApp.installedAlternatives(for: payload, canOpen: canOpen).map(\.app)
    }

    private func canOpen(_ url: URL) -> Bool {
        url.scheme.map { paymentSchemes.contains($0.lowercased()) } ?? false
    }

    // MARK: A Tap

    /// Opens `action`, or copies it when there is nothing to open. `scanned` is the code itself.
    func perform(_ action: YapQRCodeAction, scanned: String, upiApp: YapUPIApp) async -> Outcome {
        guard action.opensSomething else { return copy(action, scanned: scanned) }
        guard !isOpening else { return .ignored }
        isOpening = true
        defer { isOpening = false }
        var didOpen = false
        for opening in action.openings(preferredUPIApp: upiApp, canOpen: canOpen) where !didOpen {
            didOpen = await UIApplication.shared.open(
                opening.url, options: opening.universalLinksOnly ? [.universalLinksOnly: true] : [:]
            )
        }
        // Only what kind of code it was. Never what is in it, or which payment app.
        yapLog(.app, "camera.qr_opened", ["kind": action.kind.rawValue, "opened": didOpen])
        guard !didOpen else { return .opened }
        return .failed(action.kind == .upi ? "No UPI app could open this code" : "This iPhone couldn't open that")
    }

    private func copy(_ action: YapQRCodeAction, scanned: String) -> Outcome {
        yapLog(.app, "camera.qr_copied", ["kind": action.kind.rawValue])
        YapHaptics.success()
        if case .wifi(let name, _, _) = action {
            guard let password = YapQRCodeAction.wifiPassword(in: scanned) else {
                UIPasteboard.general.string = name
                return .copied("Name copied. Join it in Settings › Wi-Fi.")
            }
            copySecret(password)
            return .copied("Password copied. Join in Settings › Wi-Fi.")
        }
        if case .contactAction(_, let value) = action {
            // What the pill says, without a message or a subject the code may bring along.
            UIPasteboard.general.string = value
        } else if YapQRCodeAction.holdsSecret(scanned) {
            copySecret(scanned)
        } else {
            UIPasteboard.general.string = scanned
        }
        return .copied("Copied")
    }

    /// Stays on this iPhone, and is gone from the clipboard in five minutes.
    private func copySecret(_ text: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(5 * 60)]
        )
    }
}

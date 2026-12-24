import SwiftUI
import YapCore
import YapMesh

/// The same twenty digits on both screens mean that nobody is in between. One code for all devices of both.
struct YapChatCodesView: View {
    @ObservedObject var yapper: YapperModel
    let contact: YapperContact
    @EnvironmentObject private var model: YapAppModel
    @State private var isScanning = false
    @State private var isSomebodyElse = false

    private var current: YapperContact { yapper.snapshot.book.contact(contact.id) ?? contact }

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { yapper.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group { if isLocked { YapChatsLockedView() } else { page } }
            .navigationTitle(isLocked ? "" : "Compare Codes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .onChange(of: isLocked) { _, isLocked in if isLocked { isScanning = false } }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 18) {
                if isScanning {
                    YapYapperScanner(isLocked: { model.yapperLock.isLocked }, onCode: saw)
                        .aspectRatio(1, contentMode: .fit).frame(maxWidth: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous)).accessibilityLabel("Camera")
                } else if let share = yapper.snapshot.share, let code = YapQRCodeImage.make(share.link.absoluteString) {
                    Image(decorative: code, scale: 1).interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
                        .padding(12).frame(maxWidth: 240)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .accessibilityElement().accessibilityLabel("QR code of your Yapper ID")
                }
                if let digits = try? yapper.vault.safetyCode(with: current) {
                    Text(digits).font(.yap(20, .medium, mono: true, relativeTo: .title3, limit: 1.7)).multilineTextAlignment(.center)
                        .textSelection(.enabled).accessibilityIdentifier("chat_codes_digits")
                }
                Text("Read these out. If \(current.name) sees the same numbers, nobody is in between.")
                    .font(.yap(15, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if isSomebodyElse { YapPeopleProblem(text: "That is somebody else’s code.") }
                if current.trust == .verifiedInPerson {
                    Label("Verified in Person", systemImage: "checkmark.seal.fill").font(.yap(16, .semibold, relativeTo: .callout, limit: 2))
                    Button("They Don’t Match Any More", role: .destructive) { verify(false) }.frame(minHeight: 44)
                } else {
                    Button("They Match") { verify(true) }.buttonStyle(YapPrimaryButtonStyle()).accessibilityIdentifier("chat_codes_match")
                }
                Button(isScanning ? "Show My Code" : "Scan \(current.name)’s Code") {
                    isSomebodyElse = false
                    isScanning.toggle()
                }
                .buttonStyle(YapSecondaryButtonStyle())
            }
            .padding(YapEditorialPalette.margin)
            .frame(maxWidth: .infinity)
        }
        .yapEditorialCanvas()
    }

    private func verify(_ isSame: Bool) {
        yapper.attempt { try $0.changeBook { try $0.setVerified(isSame, contact.id) } }
        if isSame { YapHaptics.success() }
    }

    private func saw(_ text: String) -> Bool {
        guard let found = yapper.scanned(text) else { return false }
        isSomebodyElse = found.id != contact.id
        isScanning = false
        if !isSomebodyElse { YapHaptics.success() }
        return true
    }
}

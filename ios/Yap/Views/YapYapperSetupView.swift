import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

// Making a Yapper ID: three short steps, the same from wherever it is opened. The setup guide has the first
// of them as a step of its own.

/// What step 1 asks for, and what the setup guide asks for: a name, a colour, and a photo for those who want one.
struct YapYapperSetupFields: View {
    @ObservedObject var yapper: YapperModel
    @Binding var name: String
    @Binding var color: Int
    @Binding var photoWork: Task<Void, Never>?
    let isLocked: () -> Bool
    /// What the name and the colours sit on.
    var surface = YapEditorialPalette.card
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: 18) {
            YapYapperPhotoButton(
                yapper: yapper, isLocked: isLocked, work: $photoWork, hasPhoto: yapper.draft?.picture != nil,
                onPick: { await yapper.draft(photo: $0) }, onRemove: { yapper.draftNoPhoto() }
            ) {
                YapYapperFace(
                    monogram: YapYapperMonogram(text: YapperName.initials(of: name).isEmpty ? "?" : YapperName.initials(of: name), color: color, size: 88),
                    picture: yapper.draftPicture)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Your Name").font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.secondary)
                    .padding(.leading, 4).accessibilityHidden(true)
                TextField("Your name", text: $name)
                    .textContentType(.name)
                    .submitLabel(.done)
                    .focused($isTyping)
                    .onSubmit { isTyping = false }
                    .font(.yap(17, relativeTo: .body))
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                    .background(surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityIdentifier("yapper_name")
                Text("Colour").font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.secondary)
                    .padding(.leading, 4).padding(.top, 8).accessibilityHidden(true)
                HStack(spacing: 0) {
                    ForEach(YapperCard.palette.indices, id: \.self) { index in
                        Button { color = index } label: {
                            Circle()
                                .fill(YapperCard.tint(index))
                                .frame(width: 26, height: 26)
                                .overlay { if color == index { Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.white) } }
                                .frame(maxWidth: .infinity, minHeight: 52)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Colour \(index + 1)")
                        .accessibilityAddTraits(color == index ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 6)
                .background(surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            Text("Your photo goes to your own devices, and is never in your card or its code.")
                .font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension YapperModel {
    /// Makes the ID, with the photo that was picked for it. Whether there is one now.
    @MainActor
    func setUp(name: String, color: Int) async -> Bool {
        guard attempt({ try $0.create(name: name, color: color) }) != nil, let card = snapshot.card else { return false }
        // The card is there whatever becomes of the photo: it can be added again from the card.
        if draft != nil { _ = await edit(name: card.name, tagline: card.tagline, color: card.color, monogram: card.monogram) }
        return true
    }
}

/// Your Card, Who Can Find You, You're Set. Opened from the avatar in Meetings and Chats, the You card, the
/// empty My Yapper ID page and "Chat With People Too".
struct YapYapperSetupView: View {
    @ObservedObject var yapper: YapperModel
    @ObservedObject var autoSync: YapperAutoSync
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(YapYapperSetup.dismissedKey) private var isSetupDismissed = false

    enum Step: Int { case card, reach, done }

    private enum Sheet: String, Identifiable {
        case mac, restore, kit, add
        var id: String { rawValue }
    }

    @State private var step = Step.card
    @State private var name = ""
    @State private var color = 0
    @State private var photoWork: Task<Void, Never>?
    @State private var isWorking = false
    @State private var chosenReach: YapperReach = .everyone
    @State private var sheet: Sheet?
    @State private var isSwapping = false
    /// It was made in this run of the setup, and did not come from another device.
    @State private var madeHere = false
    /// The device it came from.
    @State private var foundOn: String?
    /// What was picked in Add Contact, done once that sheet is gone.
    @State private var picked: YapYapperAddContactView.Pick?

    private var isLocked: Bool { yapper.isLocked || model.settings.privacyLockEnabled }
    private var handoffMacs: [YapPairedMac] { sync.pairedMacs.filter(YapperHandoffClient.canHandOff) }

    var body: some View {
        NavigationStack {
            Group {
                if isLocked {
                    YapYapperLockedView(isHolding: false)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            switch step {
                            case .card: card
                            case .reach: reach
                            case .done: done
                            }
                            if let problem = yapper.problem { YapPeopleProblem(text: problem) }
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, 6)
                        .padding(.bottom, 24)
                        .frame(maxWidth: 560)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .safeAreaInset(edge: .bottom) { primary }
                }
            }
            .yapEditorialCanvas()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if step != .done {
                        Button("Not Now") {
                            isSetupDismissed = true
                            dismiss()
                        }
                        .accessibilityIdentifier("yapper_setup_later")
                    }
                }
                ToolbarItem(placement: .principal) { dots }
            }
        }
        .interactiveDismissDisabled(isWorking)
        .onAppear {
            // Asked again: when the lock went off, saving that may have taken a second try.
            model.setYapperLocked(model.settings.privacyLockEnabled)
            yapper.reload()
            yapper.dropDraft()
            if yapper.snapshot.card != nil { step = .done }
            // A paired Mac may be somebody already.
            autoSync.request(always: true)
        }
        .onChange(of: yapper.snapshot.card?.yapperID) { _, id in
            // It came from another device while this was open: there is nothing left to ask.
            guard id != nil, step == .card, !madeHere else { return }
            foundOn = (sync.pairedMacs.first(where: \.isPrimarySync) ?? sync.pairedMacs.first)?.macName ?? "your Mac"
            go(to: .done)
        }
        .onChange(of: isLocked) { _, locked in
            guard locked else { return }
            (sheet, isSwapping, name) = (nil, false, "")
            photoWork?.cancel()
        }
        .onDisappear {
            photoWork?.cancel()
            yapper.dropDraft()
        }
        .sheet(item: $sheet, onDismiss: afterSheet) { sheet in
            switch sheet {
            case .mac: YapYapperHandoffView(yapper: yapper, macs: handoffMacs, isLocked: model.yapperLock) { autoSync.settled(with: $0) }
            case .restore: YapYapperRestoreView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
            case .kit: YapYapperKitView(yapper: yapper)
            case .add: YapYapperAddContactView(yapper: yapper) { picked = $0 }
            }
        }
        .fullScreenCover(isPresented: $isSwapping) {
            YapYapperSwapView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
        }
    }

    /// Where in the three this is.
    private var dots: some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { index in
                Capsule()
                    .fill(index <= step.rawValue ? YapEditorialPalette.ink : YapEditorialPalette.ink.opacity(0.18))
                    .frame(width: index == step.rawValue ? 22 : 8, height: 4)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: step)
        .accessibilityElement()
        .accessibilityLabel("Step \(step.rawValue + 1) of 3")
    }

    /// In the middle: a symbol where the step has no face of its own, what it is, and a line about it.
    private func heading(_ title: String, _ text: String, symbol: String? = nil) -> some View {
        VStack(spacing: 8) {
            if let symbol { YapSoftSymbol(name: symbol, size: 64).padding(.bottom, 6) }
            Text(title).font(.yap(26, .bold, relativeTo: .title1, limit: 1.4)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text(text).font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func go(to next: Step) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { step = next }
    }

    // MARK: 1 Your Card

    @ViewBuilder private var card: some View {
        heading(
            "Your Card",
            yapper.snapshot.hasForgottenIdentity
                ? "This iPhone still has the ID you had before. It is used again."
                : "What you hand to people you meet. No account and no server: it is made on this iPhone and stays with you.")
        YapYapperSetupFields(
            yapper: yapper, name: $name, color: $color, photoWork: $photoWork, isLocked: { model.yapperLock.isLocked })
        if autoSync.status == .asking {
            HStack(spacing: 10) {
                ProgressView()
                Text("Looking on your Mac…").font(.yap(14, relativeTo: .subheadline)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("yapper_looking")
        }
        Menu {
            if !handoffMacs.isEmpty {
                Button("From My Mac", systemImage: "desktopcomputer") { sheet = .mac }
            }
            Button("From a Recovery Kit", systemImage: "key") { sheet = .restore }
        } label: {
            Text("I already have one").font(.yap(15, .medium, relativeTo: .subheadline))
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .tint(YapEditorialPalette.ink2)
        .accessibilityIdentifier("yapper_setup_have_one")
        if yapper.snapshot.wasErased, !handoffMacs.isEmpty {
            Text("You deleted your ID on this iPhone, so the one on your Mac doesn’t come back by itself.")
                .font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func create() {
        guard !isWorking else { return }
        isWorking = true
        madeHere = true
        Task {
            let made = await yapper.setUp(name: name, color: color)
            isWorking = false
            if made { go(to: .reach) } else { madeHere = false }
        }
    }

    // MARK: 2 Who Can Find You

    @ViewBuilder private var reach: some View {
        heading(
            "Who Can Find You",
            "Yap has no server. Messages go straight between your devices and nearby Yaps. Everyone is on by default so people nearby can find you right away, with no extra battery use.",
            symbol: "antenna.radiowaves.left.and.right")
        VStack(spacing: 10) {
            choice("Everyone", "Anyone nearby with Yap can see your name and connect.", "antenna.radiowaves.left.and.right", isOn: chosenReach == .everyone) { chosenReach = .everyone }
                .accessibilityIdentifier("yapper_setup_everyone")
            choice("Contacts Only", "Only people whose card you have can tell when you’re near.", "person.2", isOn: chosenReach == .contactsOnly) { chosenReach = .contactsOnly }
                .accessibilityIdentifier("yapper_setup_contacts")
            choice("Nobody for Now", "You stay hidden. Messages wait until you change this.", "eye.slash", isOn: chosenReach == .nobody) { chosenReach = .nobody }
                .accessibilityIdentifier("yapper_setup_nobody")
        }
        if chosenReach.givesConsent {
            Text("iOS will ask to find devices on your network. Yap uses it only for this.")
                .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
        }
    }

    private func choice(_ title: String, _ text: String, _ symbol: String, isOn: Bool, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(width: 26)
                    .foregroundStyle(YapEditorialPalette.ink)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.yap(16, .semibold, relativeTo: .body)).foregroundStyle(YapEditorialPalette.ink)
                    Text(text).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isOn ? YapEditorialPalette.accent : Color.secondary.opacity(0.5))
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .frame(minHeight: 64)
            .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                if isOn { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(YapEditorialPalette.accent, lineWidth: 1.5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// Continue with Everyone or Contacts Only says this iPhone may be looked for.
    private func settleReach() {
        if chosenReach.givesConsent { model.chats.choose(chosenReach) } else { model.chats.answerNearby() }
        go(to: .done)
    }

    // MARK: 3 You're Set

    @ViewBuilder private var done: some View {
        heading(
            "You’re Set",
            foundOn.map { "Found your Yapper ID on \($0). Your contacts and teams come with it." }
                ?? "This is your card. Hand it to somebody and you can chat when you’re near each other.")
        if let card = yapper.snapshot.card {
            YapYapperHero(yapper: yapper, card: card)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        VStack(spacing: 10) {
            Button { sheet = .add } label: { Label("Add Your First Contact", systemImage: "person.badge.plus").frame(maxWidth: .infinity) }
                .buttonStyle(YapCardActionStyle())
                .accessibilityIdentifier("yapper_setup_add")
            Button { sheet = .kit } label: { Label("Make a Recovery Kit", systemImage: "key").frame(maxWidth: .infinity) }
                .buttonStyle(YapCardActionStyle())
                .accessibilityIdentifier("yapper_setup_kit")
        }
        Text("There’s no account, so nobody can reset this for you. A recovery kit is the way back if every device is gone.")
            .font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }

    private func afterSheet() {
        yapper.dropDraft()
        autoSync.request()
        // It was restored, or came from the Mac.
        if step == .card, yapper.snapshot.card != nil { go(to: .done) }
        guard let picked else { return }
        self.picked = nil
        guard !model.yapperLock.isLocked else { return }
        switch picked {
        case .scan: isSwapping = true
        // Whether to add them is asked on a sheet of its own, so this one makes room for it first.
        case .paste(let text):
            model.afterYapperSetup = { [yapper] in yapper.paste(text) }
            finish()
        case .file(let data):
            model.afterYapperSetup = { [yapper] in yapper.open(file: data) }
            finish()
        }
    }

    private func finish() {
        isSetupDismissed = true
        dismiss()
    }

    // MARK: The button

    @ViewBuilder private var primary: some View {
        Group {
            switch step {
            case .card:
                Button(isWorking ? "Making It…" : "Continue", action: create)
                    .disabled(isWorking || YapperName.name(name).isEmpty)
                    .accessibilityIdentifier("yapper_create")
            case .reach: Button("Continue", action: settleReach).accessibilityIdentifier("yapper_setup_continue")
            case .done: Button("Done", action: finish).accessibilityIdentifier("yapper_setup_done")
            }
        }
        .buttonStyle(YapCardActionStyle(isAccent: true))
        .padding(.horizontal, 22)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(YapEditorialPalette.canvas)
    }
}

/// Somebody's card as its owner sees it: the face, the name, the line under it and the pattern of the key.
struct YapYapperHero: View {
    @ObservedObject var yapper: YapperModel
    let card: YapperCard
    var onEdit: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            // A button only where there is something to edit: a disabled one would be drawn faded.
            if let onEdit {
                Button(action: onEdit) { YapYapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 64) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit Photo")
            } else {
                YapYapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 64)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(card.name).font(.yap(22, .bold, relativeTo: .title2, limit: 1.3)).lineLimit(2)
                    .accessibilityIdentifier("yapper_card_name")
                if !card.tagline.isEmpty {
                    Text(card.tagline).font(.yap(14, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.secondary).lineLimit(2)
                }
                YapYapperBadgeView(badge: card.badge, size: 26).padding(.top, 5)
            }
            Spacer(minLength: 4)
            if let onEdit {
                Button("Edit", action: onEdit)
                    .buttonStyle(YapPillStyle())
                    .accessibilityIdentifier("yapper_edit")
            }
        }
    }
}

/// The three ways to take in somebody's card.
struct YapYapperAddContactView: View {
    enum Pick {
        case scan
        case paste(String)
        case file(Data)
    }

    @ObservedObject var yapper: YapperModel
    /// What was picked. The sheet is gone by the time anything is done about it.
    let onPick: (Pick) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isImporting = false

    var body: some View {
        NavigationStack {
            Group {
                if yapper.isLocked {
                    YapYapperLockedView(isHolding: yapper.isHolding)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        row("Scan Their Code", "Read it off their screen. Nobody is in between.", "qrcode.viewfinder", "yapper_add_scan") { pick(.scan) }
                        VStack(alignment: .leading, spacing: 8) {
                            label("Paste Link", "A link somebody sent you.", "link")
                            // The system's own, so nothing is read before the tap and iOS asks nobody. `PasteButton`
                            // is as wide as its word: this one is as wide as the row.
                            YapPasteControl { text in pick(.paste(text)) }
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .accessibilityIdentifier("yapper_paste")
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        row("Open a .yapper File", "From AirDrop or Files. Works with no internet.", "doc", "yapper_add_file") { isImporting = true }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.top, 8)
                }
            }
            .yapEditorialCanvas()
            .navigationTitle("Add Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium])
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.yapperCard]) { result in
            guard case .success(let url) = result, !yapper.isLocked else { return }
            pick(.file(YapAppModel.readYapperFile(url)))
        }
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
    }

    private func pick(_ pick: Pick) {
        guard !yapper.isLocked else { return }
        onPick(pick)
        dismiss()
    }

    private func label(_ title: String, _ text: String, _ symbol: String) -> some View {
        HStack(spacing: 14) {
            YapSoftSymbol(name: symbol, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.yap(16, .semibold, relativeTo: .body)).foregroundStyle(YapEditorialPalette.ink)
                Text(text).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func row(_ title: String, _ text: String, _ symbol: String, _ id: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 0) {
                label(title, text, symbol)
                Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// The system's paste button, at whatever width it is given. What is pasted comes only with a tap on it.
struct YapPasteControl: UIViewRepresentable {
    /// On the main thread, with the text or the link that was pasted. Not called for anything else.
    let onPaste: (String) -> Void

    final class Target: NSObject, UIPasteConfigurationSupporting {
        var pasteConfiguration: UIPasteConfiguration? = UIPasteConfiguration(
            acceptableTypeIdentifiers: [UTType.url.identifier, UTType.plainText.identifier])
        var onPaste: (String) -> Void = { _ in }

        func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
            itemProviders.contains { $0.canLoadObject(ofClass: URL.self) || $0.canLoadObject(ofClass: String.self) }
        }

        func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) || $0.canLoadObject(ofClass: URL.self) })
            else { return }
            if provider.canLoadObject(ofClass: String.self) {
                _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
                    guard let text else { return }
                    DispatchQueue.main.async { self?.onPaste(text) }
                }
            } else {
                _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { self?.onPaste(url.absoluteString) }
                }
            }
        }
    }

    func makeCoordinator() -> Target { Target() }

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconAndLabel
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = .label
        configuration.baseForegroundColor = .systemBackground
        let control = UIPasteControl(configuration: configuration)
        control.target = context.coordinator
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) { context.coordinator.onPaste = onPaste }
}

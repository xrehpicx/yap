import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import os
import SwiftUI
import UniformTypeIdentifiers

// What My Yapper ID needs of the Mac app: the People lock, the question from an iPhone, the pictures
// and the files, and what the beacon that is there already may say.

/// Holds the one `YapperModel` to the lock of People & Voices, and asks what a paired iPhone wants to
/// know. Main thread but for `host`.
final class YapperDesk: ObservableObject, @unchecked Sendable {
    let model: YapperModel
    @Published private(set) var handoff: YapperHandoffQuestion?
    /// The paired iPhones that keep in step with this Mac, as they last described themselves, by device.
    /// Nothing is known of one until it has asked since Yap was opened, or since the lock was last on.
    @Published private(set) var phones: [String: YapperPhone] = [:]
    /// The page is to open in People.
    @Published var wantsPage = false
    /// The setup is to open in People.
    @Published var wantsSetup = false

    /// Something on this Mac must not be interrupted by a question.
    var isBusy: () -> Bool = { false }
    /// The contact book changed, here or on the user's iPhone: who is whose voice is held against it again.
    var onBookChanged: () -> Void = {}
    private var bookWatch: AnyCancellable?
    /// A question has come: whoever is at this Mac has to see it.
    var onQuestion: () -> Void = {}
    /// Whether, and as what, this Mac may be seen has changed.
    var onPresenceChanged: () -> Void = {}

    private let gate: PeoplePrivacyGate
    /// Privacy Mute as it is right now, on any thread: names stay, as everywhere in People, and photos
    /// do not. Set when the app starts, before anything is read.
    var isPrivacyMuted: @Sendable () -> Bool {
        get { mute.withLock { $0 } }
        set {
            mute.withLock { $0 = newValue }
            model.photoPrivacyChanged()
        }
    }
    private let mute: OSAllocatedUnfairLock<@Sendable () -> Bool>
    /// The gate as it is, for threads that cannot ask the main one. Shut until it has been asked.
    private let isShut = PhoneSyncLiveFlag(true)
    private let approvals = PhoneSyncApprovals<YapperHandoffQuestion>()
    private var publicEnds: Timer?
    private var afterBusy: Timer?
    private let stamp = YapperStamp()
    private let savedVault: @Sendable () -> Bool?

    /// - Parameter savedVault: whether the Ambient Vault is on in the settings as they are saved. Nil when
    ///   that cannot be told, which counts as locked.
    init(
        gate: PeoplePrivacyGate, vault: ((@escaping @Sendable () -> Bool) -> YapperVault)? = nil,
        savedVault: @escaping @Sendable () -> Bool? = {
            TestDataGuard.isRunningUnderXCTest ? false : YapperDesk.isVaultOn(savedIn: Paths.config)
        }
    ) {
        self.gate = gate
        self.savedVault = savedVault
        let isShut = isShut
        // On until the app says how to tell.
        let mute = OSAllocatedUnfairLock<@Sendable () -> Bool>(initialState: { true })
        self.mute = mute
        let locked: @Sendable () -> Bool = { isShut.isOn }
        // A test must never read or change who the user of this Mac is.
        model = YapperModel(vault: vault?(locked) ?? YapperVault(
            secrets: TestDataGuard.isRunningUnderXCTest ? YapperMemorySecrets() : YapperKeychain() as YapperSecretStoring,
            file: YapperFile(), photos: YapperPhotoFolder(), kind: .mac, isLocked: locked,
            arePhotosShut: { mute.withLock { $0 }() }))
        model.onChanged = { [weak self] in self?.presenceChanged() }
        model.onEdited = { [weak self] in self?.ask() }
        approvals.onChange = { [weak self] in DispatchQueue.main.async { self?.questionChanged() } }
        // Published before it is set, so a turn later.
        bookWatch = model.$snapshot.map(\.book).removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.onBookChanged() }
        gate.watch { [weak self] in self?.apply(isShut: $0) }
        apply(isShut: gate.isShut)
    }

    deinit {
        afterBusy?.invalidate()
        publicEnds?.invalidate()
    }

    private func apply(isShut shut: Bool) {
        isShut.set(shut)
        if shut {
            approvals.answer(false)
            // Now, and not when the main thread gets round to it: it says whose ID is asked about.
            handoff = nil
            phones = [:]
            // The iPhones are asked back when it opens.
            afterBusy?.invalidate()
            afterBusy = nil
        }
        model.setLocked(shut)
        // One that asked meanwhile was sent away.
        if !shut { ask() }
    }

    /// The vault as the settings file has it. Nil when that cannot be told: a file that cannot be read, that
    /// says it twice, or that says anything but yes or no. Off when no settings were ever saved, or when they
    /// are from before there was a vault: nobody switched it on.
    static func isVaultOn(savedIn url: URL) -> Bool? {
        struct Saved: Decodable {
            let isOn: Bool
            private enum CodingKeys: String, CodingKey { case ambientEncryptWithSecureEnclave }
            init(from decoder: Decoder) throws {
                let saved = try decoder.container(keyedBy: CodingKeys.self), key = CodingKeys.ambientEncryptWithSecureEnclave
                // `null` is there, and says nothing.
                isOn = saved.contains(key) ? try saved.decode(Bool.self, forKey: key) : false
            }
        }
        let data: Data
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile {
            // A link that leads nowhere is not the same as no settings.
            var info = stat()
            return lstat(url.path, &info) != 0 && errno == ENOENT ? false : nil
        } catch { return nil }
        guard StrictJSON.hasOneReading(data) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data).isOn
    }

    /// Reads who this Mac is, when it is anybody: the beacon has to know. Opens no Keychain otherwise.
    func start() {
        guard model.vault.isInUse else { return }
        refresh()
    }

    private func refresh() {
        let before = model.snapshot
        model.reload()
        // One iPhone brought it, and another may be paired. The first finds that there is nothing new.
        if before.share != model.snapshot.share || before.book != model.snapshot.book || before.avatar != model.snapshot.avatar { ask() }
        presenceChanged()
    }

    // MARK: The iPhone

    /// For `PhoneSyncEngine`, on any thread.
    var host: YapperHandoffHost {
        YapperHandoffHost(
            vault: model.vault, approve: { [approvals] in await approvals.ask($0) },
            isBusy: { [weak self] in await MainActor.run { [weak self] in self?.isBusyForNow() ?? true } },
            onCompleted: { [weak self] in DispatchQueue.main.async { self?.refresh() } },
            isLockedOnDisk: { [savedVault, vaultSwitch = gate.vaultSwitch] in
                guard let isOn = savedVault() else { return true }
                // On in the file, and Yap has not heard of it. When it has, the gate says who may look.
                return isOn && !vaultSwitch.isOn
            },
            onPhone: { [weak self] phone in DispatchQueue.main.async { self?.heard(from: phone) } },
            stamp: { [stamp] in stamp.value })
    }

    private func heard(from phone: YapperPhone) {
        guard !isShut.isOn, phones[phone.deviceID] != phone else { return }
        phones[phone.deviceID] = phone
    }

    /// Has the paired iPhones ask, at once when Yap is open on one.
    func ask() { stamp.next() }

    /// Whoever was sent away because of it is told when it is over.
    private func isBusyForNow() -> Bool {
        guard isBusy() else { return false }
        if afterBusy == nil, !isShut.isOn {
            afterBusy = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] timer in
                guard let self else { return timer.invalidate() }
                guard !self.isBusy() else { return }
                timer.invalidate()
                self.afterBusy = nil
                self.ask()
            }
        }
        return true
    }

    /// The owner deleted their ID here, and wants the one of their iPhone after all.
    func useThePhones() {
        guard model.attempt({ try $0.takeBackErasure() }) != nil else { return }
        ask()
    }

    /// A paired iPhone that is somebody else than this Mac.
    func other(among devices: [PhoneSyncDevice]) -> YapperPhone? {
        guard let mine = model.snapshot.card else { return nil }
        return devices.lazy.compactMap { self.phones[$0.deviceId] }.first { $0.card.map { $0.identityKey != mine.identityKey } ?? false }
    }

    func answer(_ approved: Bool) {
        guard let handoff else { return }
        approvals.answer(approved, to: handoff.id)
    }

    private func questionChanged() {
        // One that came while this Mac was being locked is not shown either.
        guard !isShut.isOn else {
            handoff = nil
            return approvals.answer(false)
        }
        let old = handoff
        handoff = approvals.current
        if handoff != nil, old == nil { onQuestion() }
    }

    // MARK: Links and files

    /// Whether it was a Yapper ID. The page opens, also while it is locked: it says that a card waits.
    func open(_ url: URL) -> Bool {
        if url.isFileURL {
            guard url.pathExtension.lowercased() == YapperShare.fileExtension else { return false }
            wantsPage = true
            model.open(file: Self.read(url, upTo: YapperShare.maxFileBytes))
            return true
        }
        guard YapperShare.isLink(url) else { return false }
        wantsPage = true
        return model.open(url)
    }

    /// Only what is a file itself. A pipe with that name would hold up the main thread until somebody
    /// writes to it, and a link may lead anywhere.
    static func read(_ url: URL, upTo limit: Int) -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return Data() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return Data() }
        return (try? file.read(upToCount: limit + 1)) ?? Data()
    }

    // MARK: The beacon

    /// What this Mac may say of itself nearby. Nil without a Yapper ID: nothing was chosen, and
    /// everything is as it was before there was one.
    func broadcast(isAmbientRecording: Bool, now: Date = Date()) -> YapperBroadcast? {
        guard model.vault.isInUse else { return nil }
        // An ID that has not been read, or cannot be, is one that hides.
        let isKnown = !model.isLocked && model.snapshot.card != nil
        return model.snapshot.visibility.broadcast(
            isPrivacyLocked: isKnown ? false : nil, isAmbientRecording: isAmbientRecording, now: now)
    }

    private func presenceChanged() {
        publicEnds?.invalidate()
        publicEnds = model.snapshot.visibility.publicUntil().map { end in
            Timer.scheduledTimer(withTimeInterval: max(0, end.timeIntervalSinceNow) + 0.1, repeats: false) { [weak self] _ in
                self?.presenceChanged()
            }
        }
        onPresenceChanged()
    }
}

// MARK: - Whose voice a contact is

/// Who in People & Voices is which contact. The contact book has it, sealed, for the user's own devices: no
/// voice that is kept, synced or shared in a room says anything of it.
enum YapperVoiceLinks {
    private static let dismissedKey = "people.contactSuggestions.dismissed"
    private static let dismissedLimit = 400

    /// The people as the contact book is held against them. Not this Mac's own user.
    static func voices(_ entries: [SpeakerVoiceprintStore.Entry]) -> [YapperLinkedVoice] {
        entries.filter { !$0.isSelfProfile }.map { YapperLinkedVoice(key: $0.id, ids: [$0.id], linked: $0.linkedYapperID) }
    }

    /// Brings the people and the book in step, and tells the book once of a link from before links were
    /// synced. Whether a person changed.
    @discardableResult
    static func reconcile(_ model: YapperModel, root: URL = MeetingStore.rootDirectory) -> Bool {
        guard !model.isLocked, model.isRead, model.snapshot.card != nil,
              let entries = try? SpeakerVoiceprintStore.loadThrowing(root: root) else { return false }
        let plan = model.snapshot.book.voiceLinks(for: voices(entries))
        guard !plan.isEmpty else { return false }
        let changed = (try? SpeakerVoiceprintStore.setYapperLinks(link: plan.link, unlink: plan.unlink, root: root)) ?? false
        if !plan.publish.isEmpty {
            model.attempt { vault in
                try vault.changeBook { book in
                    for (contact, ids) in plan.publish.sorted(by: { $0.key < $1.key }) { try? book.setVoice(ids, contact) }
                }
            }
        }
        return changed
    }

    /// Says that a person is a contact, here and in the book, which takes it to the user's iPhone.
    static func link(_ profile: String, to contact: YapperContact, in model: YapperModel, root: URL = MeetingStore.rootDirectory) throws {
        try SpeakerVoiceprintStore.linkYapperID(contact.id, toProfile: profile, known: contact.allIDs, root: root)
        model.attempt { try $0.changeBook { try $0.setVoice([profile], contact.id) } }
    }

    /// Says that a contact is nobody in People & Voices, here and on the user's iPhone.
    static func unlink(_ contact: YapperContact, from profile: String?, in model: YapperModel, root: URL = MeetingStore.rootDirectory) throws {
        if let profile { try SpeakerVoiceprintStore.linkYapperID(nil, toProfile: profile, known: contact.allIDs, root: root) }
        // Only when it was said before: there is nothing to take back otherwise.
        if contact.voice?.isLinked == true { model.attempt { try $0.changeBook { try $0.setVoice([], contact.id) } } }
    }

    /// Who may be which contact, going by their names, less those the user said no to.
    static func suggestions(_ people: [QuickSortDesk.Person], in book: YapperBook, defaults: UserDefaults = .standard) -> [YapPeopleContactMatch.Suggestion] {
        YapPeopleContactMatch.suggestions(
            people: people.map {
                .init(id: $0.id, name: $0.name, isYou: $0.entry.isSelfProfile, hasVoice: $0.entry.hasVoiceprint, isLinked: $0.entry.linkedYapperID != nil)
            },
            contacts: book.contacts, linked: Set(people.compactMap(\.entry.linkedYapperID)),
            dismissed: Set(defaults.stringArray(forKey: dismissedKey) ?? []))
    }

    /// "Not Them". What is kept names nobody.
    static func dismiss(_ suggestion: YapPeopleContactMatch.Suggestion, defaults: UserDefaults = .standard) {
        var kept = defaults.stringArray(forKey: dismissedKey) ?? []
        guard !kept.contains(suggestion.dismissalKey) else { return }
        kept.append(suggestion.dismissalKey)
        defaults.set(Array(kept.suffix(dismissedLimit)), forKey: dismissedKey)
    }
}

/// A number that says "ask again" by being another one. It starts somewhere else each time Yap is opened.
final class YapperStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var number = Int(Date().timeIntervalSince1970)
    var value: Int { lock.withLock { number } }
    func next() { lock.withLock { number += 1 } }
}

/// What the page says about the paired iPhone while this Mac is nobody.
enum YapperPhoneNote: Equatable {
    /// Its pairing is from before Yap could hand an identity over it.
    case pairAgain(String)
    /// It has one, and it is on its way.
    case coming(String)
    /// It has not asked since Yap was opened.
    case waiting(String)
    case nobodyEither(String)
    /// It was deleted here, so nothing comes by itself. Whether the iPhone has one that could: nil when it
    /// has not said since Yap was opened.
    case deleted(String, phoneHasOne: Bool?)
    /// The seed of an earlier ID is still here, and the iPhone is somebody else.
    case another(String)

    /// Nil without a paired iPhone, or with iPhone Sync off.
    static func of(
        _ devices: [PhoneSyncDevice], isRunning: Bool, phones: [String: YapperPhone], snapshot: YapperSnapshot
    ) -> Self? {
        guard isRunning, !devices.isEmpty else { return nil }
        let able = devices.filter(\.canCarryYapperID)
        guard let device = able.first(where: { phones[$0.deviceId]?.card != nil })
            ?? able.first(where: { phones[$0.deviceId] != nil }) ?? able.max(by: { ($0.lastSyncedAt ?? 0) < ($1.lastSyncedAt ?? 0) })
        else { return .pairAgain(devices[0].deviceName) }
        if snapshot.wasErased { return .deleted(device.deviceName, phoneHasOne: phones[device.deviceId].map { $0.card != nil }) }
        guard let phone = phones[device.deviceId] else { return .waiting(device.deviceName) }
        guard let card = phone.card else { return .nobodyEither(device.deviceName) }
        if let kept = snapshot.forgottenID, kept != card.yapperID { return .another(device.deviceName) }
        return .coming(device.deviceName)
    }

    var text: String {
        switch self {
        case .pairAgain(let name):
            return "Pair \(name) again once, and your Yapper ID syncs by itself. This pairing is from before Yap could do that encrypted."
        case .coming(let name): return "Syncing from \(name)…"
        case .waiting(let name): return "Have one on \(name)? Open Yap there and it comes here by itself."
        case .nobodyEither(let name): return "\(name) has none yet either. Make one here or there, and it’s on both."
        case .deleted(let name, false): return "You deleted your ID on this Mac, and \(name) has none either."
        case .deleted(let name, _): return "You deleted your ID on this Mac, so it doesn’t come back from \(name) by itself."
        case .another(let name):
            return "\(name) has another ID than the one this Mac still has. To use it here, open Settings → My Yapper ID → Use on My Mac there."
        }
    }
}

extension CollabDiscovery.Settings {
    /// Takes out what the user's visibility does not allow. In a live room, which was joined on purpose
    /// and whose members find this Mac by its beacon, it stays up and says no name.
    func limited(to broadcast: YapperBroadcast?) -> Self {
        guard let broadcast, broadcast != .everyone else { return self }
        var limited = self
        limited.displayName = nil
        guard broadcast != .contacts, !freezeToken else { return limited }
        // Whoever has seen the key knows this Mac by its tag, so a ghost does not send that.
        limited.staticPublicKey = nil
        limited.appVersion = nil
        limited.status = .idle
        if broadcast == .nothing || !ambientListening {
            limited.visible = false
            limited.peerToPeerAdvertise = false
            limited.ambientListening = false
            limited.ambientSessionToken = nil
        }
        return limited
    }
}

// MARK: - Codes and files

enum YapperQRCode {
    /// One pixel for each square, to be drawn larger without smoothing. Nil when it is too much for one.
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent)
    }
}

extension UTType {
    static let yapperCard = UTType(exportedAs: YapperShare.typeIdentifier, conformingTo: .data)
}

/// The card as a file, for AirDrop.
struct YapperCardFile: Transferable {
    let share: YapperShare

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .yapperCard) { $0.share.file }
            .suggestedFileName { $0.share.fileName }
    }
}

enum YapperKitPage {
    /// The recovery kit on a page, to be printed. Sealed with a passphrase, which is not on it.
    static func pdf(_ kit: Data, name: String, now: Date = Date()) -> Data {
        let text = YapperRecovery.text(kit), data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &page, nil)
        else { return Data() }
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        /// `y` from the top.
        func draw(_ text: String, _ font: NSFont, y: CGFloat, height: CGFloat) {
            (text as NSString).draw(
                in: CGRect(x: 56, y: page.height - y - height, width: page.width - 112, height: height),
                withAttributes: [.font: font, .foregroundColor: NSColor.black])
        }
        draw("Yapper ID Recovery Kit", .systemFont(ofSize: 24, weight: .bold), y: 56, height: 34)
        draw("\(name) · \(now.formatted(date: .long, time: .omitted))", .systemFont(ofSize: 13), y: 92, height: 20)
        draw(
            "Lost your devices? Open Yap on a new one, choose Restore from a Recovery Kit, and scan this code. "
                + "It opens only with your passphrase. Write the passphrase down somewhere else.",
            .systemFont(ofSize: 12), y: 124, height: 50)
        if let code = YapperQRCode.image(text) {
            context.interpolationQuality = .none
            context.draw(code, in: CGRect(x: (page.width - 340) / 2, y: page.height - 530, width: 340, height: 340))
        }
        draw(text, .monospacedSystemFont(ofSize: 8, weight: .regular), y: 556, height: 220)
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

import AppKit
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
    /// The page is to open in People.
    @Published var wantsPage = false

    /// Something on this Mac must not be interrupted by a question.
    var isBusy: () -> Bool = { false }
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

    init(gate: PeoplePrivacyGate, vault: ((@escaping @Sendable () -> Bool) -> YapperVault)? = nil) {
        self.gate = gate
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
        approvals.onChange = { [weak self] in DispatchQueue.main.async { self?.questionChanged() } }
        gate.watch { [weak self] in self?.apply(isShut: $0) }
        apply(isShut: gate.isShut)
    }

    private func apply(isShut shut: Bool) {
        isShut.set(shut)
        if shut {
            approvals.answer(false)
            // Now, and not when the main thread gets round to it: it says whose ID is asked about.
            handoff = nil
        }
        model.setLocked(shut)
    }

    /// Reads who this Mac is, when it is anybody: the beacon has to know. Opens no Keychain otherwise.
    func start() {
        guard model.vault.isInUse else { return }
        refresh()
    }

    private func refresh() {
        model.reload()
        presenceChanged()
    }

    // MARK: The iPhone

    /// For `PhoneSyncEngine`, on any thread.
    var host: YapperHandoffHost {
        YapperHandoffHost(
            vault: model.vault, approve: { [approvals] in await approvals.ask($0) },
            isBusy: { [weak self] in await MainActor.run { [weak self] in self?.isBusy() ?? true } },
            onCompleted: { [weak self] in DispatchQueue.main.async { self?.refresh() } })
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

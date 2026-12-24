import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

// What My Yapper ID needs of the app: where it is kept, the lock, the pictures and the files.

/// Privacy Lock for the vault, from any thread. What is saved is read every time, and what the app
/// has said since counts as well: either one locks.
final class YapYapperLock: @unchecked Sendable {
    private let store: YapSharedStore
    private let lock = NSLock()
    private var said = true

    init(store: YapSharedStore) { self.store = store }

    var isLocked: Bool { lock.withLock { said } || store.loadPrivacyLockEnabled() }
    func say(_ locked: Bool) { lock.withLock { said = locked } }
}

extension YapperModel {
    static func app(lock: YapYapperLock) -> YapperModel {
        // The app's own container: the keyboard and the widgets have no use for who somebody is.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YapYapperID", isDirectory: true)
        let kind: YapperDeviceKind = UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        return YapperModel(vault: YapperVault(
            secrets: YapperKeychain(), file: YapperFile(directory: folder), photos: YapperPhotoFolder(directory: folder), kind: kind,
            isLocked: { lock.isLocked }))
    }
}

/// Keeps the ID, contacts and photos of this iPhone and its Primary Sync Mac in step, without anybody
/// asking for it. Says nothing when it fails: the next sync tries again.
@MainActor
final class YapYapperStep {
    private let yapper: YapperModel
    private let client: YapperHandoffClient
    private let mac: () -> YapPairedMac?
    private var last: (mac: UUID, step: YapperHandoffClient.Step)?
    private var isRunning = false
    private var goesAgain = false

    init(yapper: YapperModel, lock: YapYapperLock, mac: @escaping () -> YapPairedMac?) {
        self.yapper = yapper
        self.mac = mac
        client = YapperHandoffClient(vault: yapper.vault, isPrivacyLocked: { lock.isLocked })
    }

    func run() async {
        guard !isRunning else {
            goesAgain = true
            return
        }
        isRunning = true
        defer { isRunning = false }
        repeat {
            goesAgain = false
            // Opens no Keychain and calls no Mac for somebody who has no Yapper ID, or while it is locked.
            // Both are read from files, and not on the main thread. Something may be asked for meanwhile.
            let vault = yapper.vault
            guard !yapper.isLocked, await Task.detached(priority: .utility, operation: { !vault.isShut && vault.isInUse }).value,
                  !yapper.isLocked, let mac = mac() else { continue }
            let background = YapBackgroundHold(name: "YapYapperStep")
            defer { background.end() }
            let before = last?.mac == mac.id ? last?.step : nil
            guard let step = try? await client.keepInStep(with: mac, last: before) else { continue }
            last = (mac.id, step)
            if step != before, !yapper.isLocked, yapper.hasLoaded { yapper.reload() }
        } while goesAgain
    }
}

extension YapAppModel {
    /// A `yap://id` or `https://yap.raj.how/id` link, or a `.yapper` file. Whether it was one of them.
    ///
    /// With Privacy Lock on it waits in memory, and the page says no more than that.
    func openYapperID(_ url: URL) -> Bool {
        if url.isFileURL {
            guard url.pathExtension.lowercased() == YapperShare.fileExtension else { return false }
            yapLog(.app, "yapper.open", ["kind": "file"])
            openSettings(.yapperID)
            yapper.open(file: Self.readYapperFile(url))
            return true
        }
        guard YapperShare.isLink(url) else { return false }
        yapLog(.app, "yapper.open", ["kind": "link"])
        openSettings(.yapperID)
        return yapper.open(url)
    }

    /// Never more than a card can be. The copy iOS made for Yap is not kept.
    private static func readYapperFile(_ url: URL) -> Data {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let data = (try? FileHandle(forReadingFrom: url)).flatMap { file -> Data? in
            defer { try? file.close() }
            return try? file.read(upToCount: YapperShare.maxFileBytes + 1)
        }
        let inbox = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox")
        if url.deletingLastPathComponent().standardizedFileURL == inbox.standardizedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        return data ?? Data()
    }

    /// The page and the lock change together. A card that waited is shown where it can be answered.
    func setYapperLocked(_ locked: Bool) {
        yapperLock.say(locked)
        // Before the page lets go: nobody is written to or heard from while it does.
        mesh?.setLocked(yapperLock.isLocked)
        let wasHolding = yapper.isHolding
        yapper.setLocked(locked)
        if wasHolding, !yapper.isLocked, !yapper.isHolding { openSettings(.yapperID) }
    }
}

// MARK: - Codes and files

enum YapQRCodeImage {
    /// One pixel for each square, to be drawn larger without smoothing. Nil when it is too much for one.
    static func make(_ text: String) -> CGImage? {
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
struct YapYapperCardFile: Transferable {
    let share: YapperShare

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .yapperCard) { $0.share.file }
            .suggestedFileName { $0.share.fileName }
    }
}

/// The recovery kit on a page, to be printed. Sealed with a passphrase, which is not on it.
struct YapYapperKitPage: Transferable {
    let kit: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { page in await page.pdf() }
            .suggestedFileName("Yapper ID Recovery Kit.pdf")
    }

    @MainActor
    func pdf() -> Data {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842), margin: CGFloat = 56
        let text = YapperRecovery.text(kit)
        return UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            context.beginPage()
            func draw(_ text: String, _ font: UIFont, y: CGFloat, height: CGFloat) {
                (text as NSString).draw(
                    in: CGRect(x: margin, y: y, width: page.width - 2 * margin, height: height),
                    withAttributes: [.font: font, .foregroundColor: UIColor.black])
            }
            draw("Yapper ID Recovery Kit", .systemFont(ofSize: 24, weight: .bold), y: 56, height: 34)
            draw("\(name) · \(Date().formatted(date: .long, time: .omitted))", .systemFont(ofSize: 13), y: 92, height: 20)
            draw(
                "Lost your devices? Open Yap on a new one, choose Restore from a Recovery Kit, and scan this code. "
                    + "It opens only with your passphrase. Write the passphrase down somewhere else.",
                .systemFont(ofSize: 12), y: 124, height: 50)
            if let code = YapQRCodeImage.make(text) {
                context.cgContext.interpolationQuality = .none
                UIImage(cgImage: code).draw(in: CGRect(x: (page.width - 340) / 2, y: 190, width: 340, height: 340))
            }
            draw(text, .monospacedSystemFont(ofSize: 8, weight: .regular), y: 556, height: 220)
        }
    }
}

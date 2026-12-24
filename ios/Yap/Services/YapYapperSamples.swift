#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit
import YapCore

/// The Simulator has no Mac with another Yapper ID, and has heard nobody. Debug builds on the Simulator only.
///
///   `-YapSampleYapperConflict 1`   a paired Mac that is somebody else: the banner, and the sheet that settles it
///   `-YapSamplePeople 1`           four voices in People & Voices: two linked to contacts, one that may be a
///                                  contact, and one that is nobody's. With `-YapSampleChats 1`, which makes the contacts
///   `-YapSamplePhoto 1`            a photo for the user and for one contact, drawn here: no library is asked
@MainActor
enum YapYapperSamples {
    /// The card of the Mac that is somebody else.
    private(set) static var conflict: YapperCard?
    private static var hasAdded = false

    static func addIfAsked(to app: YapAppModel) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "YapSampleYapperConflict"), conflict == nil {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sample-mac-id", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            let vault = YapperVault(secrets: YapperMemorySecrets(), file: YapperFile(directory: folder), kind: .mac, isLocked: { false })
            try? vault.create(name: "Ada Lovelace", color: 3)
            conflict = try? vault.snapshot().card
            app.objectWillChange.send()
        }
        guard defaults.bool(forKey: "YapSamplePeople") || defaults.bool(forKey: "YapSamplePhoto"), !hasAdded, !app.yapper.isLocked else { return }
        // The contacts are made a moment after Yap opens.
        let book = app.yapper.snapshot.book
        guard !book.contacts.isEmpty else {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { addIfAsked(to: app) }
        }
        hasAdded = true
        if defaults.bool(forKey: "YapSamplePhoto") { Task { await addPhotos(to: app) } }
        guard defaults.bool(forKey: "YapSamplePeople") else { return }
        func contact(_ name: String) -> YapperContact? { book.contacts.first { $0.name == name } }
        app.people.addSamples(["Maya Rao", "Sana", "Dev", "Priya"])
        for name in ["Maya Rao", "Sana"] {
            guard let person = app.people.contents.people.first(where: { $0.name == name }), person.linkedYapperID == nil,
                  let contact = contact(name) else { continue }
            app.people.link(person, to: contact, in: app.yapper)
        }
    }
}

extension YapYapperSamples {
    /// A face that is nobody's: two tones and a figure.
    private static func picture(_ top: UIColor, _ bottom: UIColor) -> Data {
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size, format: { let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format }()).image { context in
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            UIColor.white.withAlphaComponent(0.92).setFill()
            UIBezierPath(ovalIn: CGRect(x: 176, y: 108, width: 160, height: 160)).fill()
            UIBezierPath(ovalIn: CGRect(x: 76, y: 300, width: 360, height: 360)).fill()
        }.jpegData(compressionQuality: 0.9) ?? Data()
    }

    private static func addPhotos(to app: YapAppModel) async {
        guard let card = app.yapper.snapshot.card, app.yapper.snapshot.avatar?.hash == nil else { return }
        await app.yapper.draft(photo: picture(UIColor(red: 1, green: 0.47, blue: 0.2, alpha: 1), UIColor(red: 0.72, green: 0.2, blue: 0.36, alpha: 1)))
        _ = await app.yapper.edit(name: card.name, tagline: "Building Yap", color: card.color, monogram: card.monogram)
        if let maya = app.yapper.snapshot.book.contacts.first(where: { $0.name == "Maya Rao" }) {
            await app.yapper.setPhoto(picture(UIColor(red: 0.2, green: 0.55, blue: 0.9, alpha: 1), UIColor(red: 0.16, green: 0.3, blue: 0.62, alpha: 1)), ofContact: maya.id)
        }
    }
}

extension YapPeopleModel {
    /// Voices with these names, each with a vector of its own.
    func addSamples(_ names: [String]) {
        for (index, name) in names.enumerated() where !contents.people.contains(where: { $0.name == name }) {
            var vector = [Float](repeating: 0.01, count: 256)
            vector[index * 7 % 256] = 1
            addSample(name, vector)
        }
        reload()
    }
}
#endif

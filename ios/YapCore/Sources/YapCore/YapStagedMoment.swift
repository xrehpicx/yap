import Foundation

/// A copy of a photo or a clip in Yap's own temporary folder, for the players and share sheets
/// that open a file by its path themselves and would follow a link in its place.
///
/// Made by `YapSharedStore.stageVisualMoment`. The file is deleted by `remove()`, and at the
/// latest when nobody has this any more.
public final class YapStagedMoment: Sendable {
    public static let directoryName = "yap-staged-moments"

    public let url: URL

    /// Copies the file `name` out of an open folder. `nil` when there is none.
    ///
    /// - Parameter pathExtension: what the copy is, for a file whose own name does not say.
    init?(
        copying name: String, as pathExtension: String? = nil, from folder: YapDrawerDirectory, inTemporary temporary: URL
    ) throws {
        let directory = temporary.appendingPathComponent(Self.directoryName, isDirectory: true)
        guard let descriptor = try YapDrawerFolder.descriptor(of: directory, creating: true) else { return nil }
        defer { close(descriptor) }
        // A name of its own each time: the same clip can be open in two windows.
        let copy = "\(UUID().uuidString.lowercased()).\(pathExtension ?? (name as NSString).pathExtension)"
        url = directory.appendingPathComponent(copy, isDirectory: false)
        let staging = YapDrawerDirectory(descriptor: descriptor, protector: .sameAsFolder)
        guard try folder.copyOut(name, to: staging, as: copy) else { return nil }
    }

    /// A picture made for sharing, such as a photo in its look, as a file for the share sheet. `nil`
    /// when it cannot be written.
    public init?(jpegData: Data, inTemporary temporary: URL = FileManager.default.temporaryDirectory) {
        let directory = temporary.appendingPathComponent(Self.directoryName, isDirectory: true)
        guard !jpegData.isEmpty, let found = try? YapDrawerFolder.descriptor(of: directory, creating: true) else { return nil }
        defer { close(found) }
        let name = "\(UUID().uuidString.lowercased()).jpg"
        url = directory.appendingPathComponent(name, isDirectory: false)
        let staging = YapDrawerDirectory(descriptor: found, protector: .sameAsFolder)
        guard (try? staging.save(jpegData, as: name)) != nil else { return nil }
    }

    /// A card made for sharing (`YapDayCards`). `name` is what whoever gets it sees: letters, digits and
    /// `-`, with something after it so that no two are the same file.
    public init?(card data: Data, name: String, as kind: CardKind, inTemporary temporary: URL = FileManager.default.temporaryDirectory) {
        let isPlain = !name.isEmpty && name.utf8.count <= 40 && name.utf8.allSatisfy { byte in
            byte == 0x2D || (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        }
        let directory = temporary.appendingPathComponent(Self.directoryName, isDirectory: true)
        guard isPlain, !data.isEmpty, let found = try? YapDrawerFolder.descriptor(of: directory, creating: true) else { return nil }
        defer { close(found) }
        let file = "\(name)-\(UUID().uuidString.lowercased().prefix(8)).\(kind.rawValue)"
        url = directory.appendingPathComponent(file, isDirectory: false)
        let staging = YapDrawerDirectory(descriptor: found, protector: .sameAsFolder)
        guard (try? staging.save(data, as: file)) != nil else { return nil }
    }

    public enum CardKind: String, Sendable {
        case png, pdf
    }

    deinit { remove() }

    public func remove() {
        unlink(url.path)
    }

    /// Deletes the copies Yap had when it was last ended. Only at launch, before there are any.
    public static func removeLeftovers(inTemporary temporary: URL = FileManager.default.temporaryDirectory) {
        guard let descriptor = try? YapDrawerFolder.descriptor(of: temporary) else { return }
        defer { close(descriptor) }
        try? YapDrawerDirectory(descriptor: descriptor, protector: .sameAsFolder).removeAll(directoryName)
    }
}

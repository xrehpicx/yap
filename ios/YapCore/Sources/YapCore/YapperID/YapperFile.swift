import Foundation

// Not the same as the file of this name on the Mac, which has another way of keeping a private file.

/// The sealed file of `YapperVault`, in a folder of its own in the app's container: not in a backup,
/// and closed while the iPhone is locked.
public struct YapperFile: YapperFileStoring {
    static let name = "yapper-id.sealed"
    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func read() throws -> Data? {
        try YapPrivateFolder.open(directory)?.read(Self.name, protection: .unlessOpen)
    }

    public func write(_ data: Data) throws {
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapPrivateFolder.Problem.unusable }
        try folder.removeDrafts(of: Self.name)
        try? folder.excludeFromBackup()
        try folder.write(data, to: Self.name, protection: .unlessOpen)
    }

    public func remove() throws {
        guard let folder = try YapPrivateFolder.open(directory) else { return }
        try folder.removeDrafts(of: Self.name)
        try folder.remove(Self.name)
    }
}

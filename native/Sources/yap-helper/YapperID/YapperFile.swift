import Foundation

// Not the same as the file of this name on the iPhone, which has another way of keeping a private file.

/// The sealed file of `YapperVault`, in a folder that only this user can open.
struct YapperFile: YapperFileStoring {
    static let name = "yapper-id.sealed"
    static let maxBytes = 8 * 1024 * 1024
    var directory: URL = Paths.support.appendingPathComponent("yapper-id", isDirectory: true)

    /// A test must never touch who the user of this Mac is.
    private func folder(creating: Bool) throws -> PrivateFolder? {
        guard !TestDataGuard.refusesToTouch(directory) else { throw PrivateFolder.Problem.badAddress }
        return try PrivateFolder.open(directory, creating: creating)
    }

    func read() throws -> Data? { try folder(creating: false)?.read(Self.name, maxBytes: Self.maxBytes) }

    func write(_ data: Data) throws {
        guard data.count <= Self.maxBytes else { throw PrivateFolder.Problem.tooLarge }
        guard let folder = try folder(creating: true) else { throw PrivateFolder.Problem.badAddress }
        try folder.withLock(waiting: 2) { _ = try folder.write(data, to: Self.name) }
    }

    func remove() throws { try folder(creating: false)?.remove(Self.name) }
}

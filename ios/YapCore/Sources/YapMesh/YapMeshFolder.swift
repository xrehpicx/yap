import Foundation
import YapCore

// Not on the Mac, which has another way of keeping a private folder (`MeshFolder`).

/// `YapMesh/mesh.db` in the app's own container, where no extension can read it: not in a backup, closed
/// to everybody else, and not to be opened while the iPhone is locked.
public struct YapMeshFolder: YapMeshFolderProviding {
    static let name = "mesh.db"
    static let blobs = "Blobs"
    private let directory: URL

    /// - Parameter directory: the folder that is made for it, in the app's own Application Support.
    public init(directory: URL) { self.directory = directory }

    public func prepare() throws -> URL {
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapMesh.Failure.unreadable }
        try Self.close(directory)
        try folder.excludeFromBackup()
        if try !folder.names().contains(Self.name) { try folder.write(Data(), to: Self.name, protection: .unlessOpen) }
        return try Self.resolved(directory).appendingPathComponent(Self.name)
    }

    /// What is made in it takes the folder's class.
    private static func close(_ folder: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: folder.path)
    }

    /// Nothing is to go through a link, and `/var` is one. Foundation leaves that one out of its paths.
    private static func resolved(_ folder: URL) throws -> URL {
        guard let path = realpath(folder.path, nil) else { throw YapMesh.Failure.unreadable }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    public func blobs(creating: Bool) throws -> URL? {
        let url = directory.appendingPathComponent(Self.blobs, isDirectory: true)
        // Reached without a link, however far up it is.
        guard let folder = try YapPrivateFolder.open(url, creating: creating) else { return nil }
        if creating {
            try Self.close(url)
            try folder.excludeFromBackup()
        }
        return try Self.resolved(url)
    }

    public func exists() throws -> Bool {
        try YapPrivateFolder.open(directory)?.names().contains(Self.name) ?? false
    }

    public func remove() throws {
        if let blobs = try YapPrivateFolder.open(directory.appendingPathComponent(Self.blobs, isDirectory: true)) {
            for name in try blobs.names() { try blobs.remove(name) }
        }
        guard let folder = try YapPrivateFolder.open(directory) else { return }
        for suffix in ["", "-wal", "-shm", "-journal"] { try folder.remove(Self.name + suffix) }
    }
}

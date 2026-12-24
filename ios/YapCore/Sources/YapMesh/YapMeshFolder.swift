import Foundation
import YapCore

// Not on the Mac, which has another way of keeping a private folder (`MeshFolder`).

/// `YapMesh/mesh.db` in the app's own container, where no extension can read it: not in a backup, closed
/// to everybody else, and not to be opened while the iPhone is locked.
public struct YapMeshFolder: YapMeshFolderProviding {
    static let name = "mesh.db"
    private let directory: URL

    /// - Parameter directory: the folder that is made for it, in the app's own Application Support.
    public init(directory: URL) { self.directory = directory }

    public func prepare() throws -> URL {
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapMesh.Failure.unreadable }
        // What SQLite puts beside the file takes the folder's class, and the modes of the file.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: directory.path)
        try folder.excludeFromBackup()
        if try !folder.names().contains(Self.name) { try folder.write(Data(), to: Self.name, protection: .unlessOpen) }
        // SQLite is not to go through a link, and `/var` is one. Foundation leaves that one out of its paths.
        guard let path = realpath(directory.path, nil) else { throw YapMesh.Failure.unreadable }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path)).appendingPathComponent(Self.name)
    }

    public func exists() throws -> Bool {
        try YapPrivateFolder.open(directory)?.names().contains(Self.name) ?? false
    }

    public func remove() throws {
        guard let folder = try YapPrivateFolder.open(directory) else { return }
        for suffix in ["", "-wal", "-shm", "-journal"] { try folder.remove(Self.name + suffix) }
    }
}

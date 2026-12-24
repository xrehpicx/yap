import Foundation

// Not on the iPhone, which has another way of keeping a private folder (`YapMeshFolder`).

/// `~/Library/Application Support/yap/Mesh/mesh.db`, in a folder that only this user can open and that is
/// in no backup.
struct MeshFolder: YapMeshFolderProviding {
    static let name = "mesh.db"
    var directory: URL = Paths.support.appendingPathComponent("Mesh", isDirectory: true)

    /// A test must never touch the chats of the user of this Mac.
    private func folder(creating: Bool) throws -> PrivateFolder? {
        guard !TestDataGuard.refusesToTouch(directory) else { throw PrivateFolder.Problem.badAddress }
        return try PrivateFolder.open(directory, creating: creating)
    }

    func prepare() throws -> URL {
        guard let folder = try folder(creating: true) else { throw PrivateFolder.Problem.badAddress }
        if try !folder.contains(Self.name) { try folder.write(Data(), to: Self.name) }
        return try Self.closed(directory).appendingPathComponent(Self.name)
    }

    /// Out of backups, and where it really is: nothing is to go through a link.
    private static func closed(_ folder: URL) throws -> URL {
        var values = URLResourceValues(), url = folder
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        guard let path = realpath(folder.path, nil) else { throw YapMesh.Failure.unreadable }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    private var blobs: URL { directory.appendingPathComponent("Blobs", isDirectory: true) }

    func blobs(creating: Bool) throws -> URL? {
        guard !TestDataGuard.refusesToTouch(blobs) else { throw PrivateFolder.Problem.badAddress }
        guard try PrivateFolder.open(blobs, creating: creating) != nil else { return nil }
        return try Self.closed(blobs)
    }

    func exists() throws -> Bool { try folder(creating: false)?.contains(Self.name) ?? false }

    func remove() throws {
        guard let folder = try folder(creating: false) else { return }
        if let files = try PrivateFolder.open(blobs, creating: false) {
            for name in try FileManager.default.contentsOfDirectory(atPath: blobs.path) { try files.remove(name) }
        }
        for suffix in ["", "-wal", "-shm", "-journal"] { try folder.remove(Self.name + suffix) }
    }
}

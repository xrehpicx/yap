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
        var values = URLResourceValues(), url = directory
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        // SQLite is not to go through a link.
        guard let path = realpath(directory.path, nil) else { throw YapMesh.Failure.unreadable }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path)).appendingPathComponent(Self.name)
    }

    func exists() throws -> Bool { try folder(creating: false)?.contains(Self.name) ?? false }

    func remove() throws {
        guard let folder = try folder(creating: false) else { return }
        for suffix in ["", "-wal", "-shm", "-journal"] { try folder.remove(Self.name + suffix) }
    }
}

import Foundation

/// The names in a workspace, for `CodeTokenIndex`: the branch, what the open files declare, and
/// the source files.
///
/// It runs no program, git included: a repository can tell git to run others. No link is
/// followed, no hidden file is opened, and there is a limit to everything that is counted.
struct CodeWorkspaceScanner {
    static let maximumDepth = 8
    /// How many names in folders are looked at.
    static let maximumVisited = 20_000
    static let maximumFiles = 1_000
    static let maximumOpenFiles = 16
    static let maximumFileBytes = 256 * 1_024
    static let maximumSymbols = 900

    /// - Parameters:
    ///   - root: the folder of the workspace.
    ///   - openFiles: paths in it, the one in front first. One that leads out of it is left out.
    /// - Returns: the likeliest names first. Empty when there is no such folder.
    static func tokens(root: URL, openFiles: [String]) throws -> [CodeToken] {
        let place = try YapEditLearnPath.names(of: root)
        guard let folder = try YapEditLearnPath.openFolder(place) else { return [] }
        defer { close(folder) }
        var tokens = branch(in: folder, at: place).map { [CodeToken($0, kind: .branch)] } ?? []
        var symbols: [String] = [], seen = Set<String>()
        for path in openFiles.prefix(maximumOpenFiles) {
            guard let source = source(path, in: folder) else { continue }
            symbols += declaredNames(in: source).filter { seen.insert($0).inserted }
        }
        tokens += symbols.prefix(maximumSymbols).map { CodeToken($0) }
        var files: [String] = [], visited = 0
        list(folder, depth: 0, into: &files, visited: &visited)
        return tokens + files.map { CodeToken($0, kind: .file) }
    }

    // MARK: The branch

    /// `nil` when it is not a repository, or no branch is checked out.
    private static func branch(in root: Int32, at place: [String]) -> String? {
        if let git = open(".git", in: root, O_DIRECTORY) {
            defer { close(git) }
            return read("HEAD", in: git, limit: 4_096).flatMap(branchName)
        }
        // In a worktree or a submodule it is a file that says where the folder is.
        guard let path = read(".git", in: root, limit: 4_096).flatMap({ line($0, after: "gitdir: ") }),
              let git = gitFolder(path, of: place) else { return nil }
        defer { close(git) }
        return read("HEAD", in: git, limit: 4_096).flatMap(branchName)
    }

    /// Opens the folder that a ".git" file names. The file came with the repository, which can be
    /// anybody's, so what it says is not enough: the folder has to be in the workspace, or be a
    /// worktree's in the ".git" of another one and name this workspace in turn. Git writes both.
    private static func gitFolder(_ path: String, of place: [String]) -> Int32? {
        let isWhole = path.utf8.first == UInt8(ascii: "/")
        guard !YapEditLearnPath.parts(path).contains("..") else { return nil }
        let names = isWhole ? self.names(path) : place + YapEditLearnPath.parts(path).filter { $0 != "." }
        guard let names, let git = try? YapEditLearnPath.openFolder(names) else { return nil }
        var info = stat()
        let isInside = names.count > place.count && names.starts(with: place)
        if fstat(git, &info) == 0, info.st_uid == getuid(), isInside || isWorktree(git, names, of: place) { return git }
        close(git)
        return nil
    }

    private static func isWorktree(_ git: Int32, _ names: [String], of place: [String]) -> Bool {
        guard names.count > 3, names.suffix(3).starts(with: [".git", "worktrees"]),
              let back = read("gitdir", in: git, limit: 4_096).flatMap({ line($0) }),
              back.utf8.first == UInt8(ascii: "/"), back.utf8.last != UInt8(ascii: "/") else { return false }
        // `place` was opened with no link on the way, so the same names are the same file.
        return self.names(back) == place + [".git"]
    }

    private static func names(_ path: String) -> [String]? {
        try? YapEditLearnPath.names(of: URL(fileURLWithPath: path))
    }

    /// The rest of the only line there is. Checked for a NUL here, because a URL leaves out one at
    /// the end.
    private static func line(_ data: Data, after prefix: String = "") -> String? {
        guard var text = String(data: data, encoding: .utf8), text.utf8.starts(with: prefix.utf8) else { return nil }
        text = String(decoding: text.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        if text.utf8.last == 0x0A { text = String(decoding: text.utf8.dropLast(), as: UTF8.self) }
        return text.isEmpty || text.utf8.contains(where: { $0 < 0x20 }) ? nil : text
    }

    static func branchName(fromHead head: Data) -> String? {
        let prefix = Array("ref: refs/heads/".utf8)
        guard head.starts(with: prefix) else { return nil }
        var name = Array(head.dropFirst(prefix.count))
        if name.last == 0x0A { name.removeLast() }
        let parts = name.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard !name.isEmpty, name.count <= CodeTokenIndex.maximumTokenBytes,
              name.allSatisfy({ CodeTokenBytes.isWordy($0) || "._-/+#".utf8.contains($0) }),
              parts.allSatisfy({ !$0.isEmpty && $0.first != UInt8(ascii: ".") && $0.first != UInt8(ascii: "-") }),
              !zip(name, name.dropFirst()).contains(where: { $0 == 0x2E && $1 == 0x2E }) else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    // MARK: Declarations

    private static let declaring: Set<String> = [
        "class", "struct", "enum", "protocol", "actor", "interface", "type", "typealias", "trait", "func", "function",
        "def", "fn", "const", "let", "var", "case",
    ]

    /// The names that stand right after a word such as "class" or "func". One walk over the bytes.
    static func declaredNames(in source: Data) -> [String] {
        var names: [String] = [], seen = Set<String>(), word: [UInt8] = [], isDeclared = false
        for byte in source.prefix(maximumFileBytes) + [0x0A] {
            if CodeTokenBytes.isWordy(byte) || byte == UInt8(ascii: "_") {
                // One longer than any name is cut, and then left out.
                if word.count <= CodeTokenIndex.maximumTokenBytes { word.append(byte) }
                continue
            }
            if !word.isEmpty {
                let text = String(decoding: word, as: UTF8.self)
                if isDeclared, word.count <= CodeTokenIndex.maximumTokenBytes, !declaring.contains(text), seen.insert(text).inserted {
                    names.append(text)
                    if names.count == maximumSymbols { return names }
                }
                isDeclared = declaring.contains(text)
                word = []
            }
            if byte != 0x20, byte != 0x09 { isDeclared = false }
        }
        return names
    }

    /// What is in an open file. `nil` for a path that leads out of the workspace, passes a link
    /// or a hidden folder, or is not a source file.
    private static func source(_ path: String, in root: Int32) -> Data? {
        guard path.utf8.count <= 4_096, let names = relativeNames(path), names.count <= 32, let file = names.last,
              isSource(file) else { return nil }
        var folder = root
        defer { if folder != root { close(folder) } }
        for name in names.dropLast() {
            guard let next = open(name, in: folder, O_DIRECTORY) else { return nil }
            if folder != root { close(folder) }
            folder = next
        }
        return read(file, in: folder, limit: maximumFileBytes)
    }

    /// The names in a path inside the workspace, by its bytes. `nil` when it is a whole one,
    /// goes up, or has a hidden or an empty name or a NUL in it.
    static func relativeNames(_ path: String) -> [String]? {
        let parts = path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard !path.utf8.contains(0), parts.allSatisfy({ !$0.isEmpty && $0.first != UInt8(ascii: ".") }) else { return nil }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Files

    static let endings: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "rb", "java", "kt", "c", "h", "m", "mm", "cpp",
        "hpp", "cs", "php", "lua", "zig", "vue", "svelte", "css", "scss", "html", "sql", "sh", "md", "json", "yml",
        "yaml", "toml", "graphql", "proto",
    ]
    private static let skippedFolders: Set<String> = [
        "node_modules", "DerivedData", "Pods", "Carthage", "build", "dist", "out", "target", "vendor", "venv", "__pycache__",
    ]

    private static func isSource(_ name: String) -> Bool {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.utf8.startIndex else { return false }
        return endings.contains(String(name[name.utf8.index(after: dot)...]).lowercased())
    }

    private static func list(_ folder: Int32, depth: Int, into files: inout [String], visited: inout Int) {
        // Opened again: the place reached in the list belongs to the open folder.
        let opened = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard opened >= 0 else { return }
        guard let entries = fdopendir(opened) else { close(opened); return }
        var folders: [String] = [], found: [String] = []
        while visited < maximumVisited, let entry = readdir(entries) {
            visited += 1
            let type = Int32(entry.pointee.d_type)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingCString: $0) }
            }
            guard let name, name.utf8.first != UInt8(ascii: ".") else { continue }
            if type == DT_REG, isSource(name) { found.append(name) }
            if type == DT_DIR, !skippedFolders.contains(name) { folders.append(name) }
        }
        closedir(entries)
        // In the same order every time, whatever order the disk has them in.
        files += found.sorted().prefix(maximumFiles - files.count)
        guard depth < maximumDepth else { return }
        for name in folders.sorted() where files.count < maximumFiles && visited < maximumVisited {
            guard let next = open(name, in: folder, O_DIRECTORY) else { continue }
            list(next, depth: depth + 1, into: &files, visited: &visited)
            close(next)
        }
    }

    private static func open(_ name: String, in folder: Int32, _ flags: Int32) -> Int32? {
        try? YapEditLearnCall.require { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | flags) }
    }

    /// `nil` when it is no plain file, or is larger than `limit`.
    private static func read(_ name: String, in folder: Int32, limit: Int) -> Data? {
        guard let file = open(name, in: folder, 0) else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count <= limit else { return nil }
        return data
    }
}

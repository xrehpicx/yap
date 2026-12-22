import XCTest

@testable import yap_helper

final class SessionFolderTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("yap-folder-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func testNamesAndPathsAreCheckedAsBytes() {
        // The second has a `/` that a `Character` comparison does not see.
        for name in ["", ".", "..", "a/b", "a/\u{301}b", "a\0b"] {
            XCTAssertFalse(SessionFolder.isSafeName(name), name.debugDescription)
        }
        for name in ["transcript.json", ".hidden", "..a", "é.md"] { XCTAssertTrue(SessionFolder.isSafeName(name)) }
        for path in ["", "/a/../b", "..", "/a/..", "/a\0/b"] {
            XCTAssertFalse(SessionFolder.isSafePath(path), path.debugDescription)
        }
        XCTAssertTrue(SessionFolder.isSafePath("/a/..b/c"))
    }

    func testUnsafeNamesReachNothing() throws {
        let folder = try SessionFolder(root)
        XCTAssertThrowsError(try folder.write(Data("x".utf8), to: "../escaped"))
        XCTAssertThrowsError(try folder.append(Data("x".utf8), to: "../escaped", sync: false))
        XCTAssertThrowsError(try folder.read("../escaped"))
        XCTAssertThrowsError(try folder.remove("../escaped"))
        XCTAssertFalse(fm.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("escaped").path))
    }

    func testWritingReplacesAppendingAddsAndAFailureLeavesNothing() throws {
        let folder = try SessionFolder(root)
        try folder.write(Data("one".utf8), to: "a")
        try folder.write(Data("two".utf8), to: "a")
        try folder.append(Data("+".utf8), to: "a", sync: true)
        XCTAssertEqual(try folder.read("a"), Data("two+".utf8))
        let mode = try fm.attributesOfItem(atPath: root.appendingPathComponent("a").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try fm.createDirectory(at: root.appendingPathComponent("taken"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try folder.write(Data("x".utf8), to: "taken"))
        XCTAssertEqual(try folder.names().sorted(), ["a", "taken"])
    }

    func testRemovingATreeDoesNotFollowALinkOutOfIt() throws {
        let outside = root.appendingPathComponent("outside"), tree = root.appendingPathComponent("tree")
        for dir in [outside, tree.appendingPathComponent("mic")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: dir.appendingPathComponent("f"))
        }
        try fm.createSymbolicLink(at: tree.appendingPathComponent("link"), withDestinationURL: outside)
        try SessionFolder.removeTree(at: tree)
        XCTAssertFalse(fm.fileExists(atPath: tree.path))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("f").path))
    }
}

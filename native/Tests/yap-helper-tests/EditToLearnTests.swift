import XCTest

@testable import yap_helper

/// Edit-to-learn on the Mac. The engine and the store are the iPhone's, file for file, and are
/// tested in full by `ios/YapCore/Tests/YapCoreTests/YapEditToLearnTests.swift`. Here: that they
/// are the same, and that they work with the Mac's own list of ordinary English.
final class EditToLearnTests: XCTestCase {
    private let open = YapEditLearnGate(isPrivacyLocked: false, isPrivacyMuted: false, isVaultLocked: false, isSecureField: false)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-edit-learn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func learned(_ dictated: String, _ committed: String) -> [String] {
        YapEditToLearnEngine.compare(dictated: dictated, committed: committed, gate: open).corrections.map(\.meant)
    }

    func testTheSourcesAreTheSameAsTheIPhones() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for name in ["YapEditLearnSafety", "YapEditToLearnEngine", "YapEditLearnFile", "YapEditLearnVocabularyStore"] {
            let mac = try Data(contentsOf: repository.appendingPathComponent("native/Sources/yap-helper/EditLearn/\(name).swift"))
            let phone = try Data(contentsOf: repository.appendingPathComponent("ios/YapCore/Sources/YapCore/EditLearn/\(name).swift"))
            XCTAssertEqual(mac, phone, "\(name).swift differs. Change both.")
        }
    }

    func testLearnsNamesAndTerms() {
        XCTAssertEqual(learned("ask clod to fix it", "ask Claude to fix it"), ["Claude"])
        XCTAssertEqual(learned("open the yap core package", "open the YapCore package"), ["YapCore"])
        XCTAssertEqual(learned("move it to super base today", "move it to Supabase today"), ["Supabase"])
        XCTAssertEqual(learned("we wrote it in re act", "we wrote it in React"), ["React"])
        XCTAssertEqual(learned("deploy to cooper netties now", "deploy to Kubernetes now"), ["Kubernetes"])
    }

    func testLearnsNothingFromOrdinaryEdits() {
        for (dictated, committed) in [
            ("see you at five", "see you at six"), ("send it to him today", "send it to her today"),
            ("we deploy it today", "we deployed it today"), ("ship it today", "ship it today!"),
            ("can not do that today", "cannot do that today"), ("push it to broad now", "push it to prod now"),
            ("ask clod to look at the build", "Claude should really check why everything failed"),
            ("the password is clod today", "the password is Claude today")
        ] { XCTAssertEqual(learned(dictated, committed), [], dictated) }
    }

    func testLockedNothingIsLearnedOrKept() throws {
        let store = YapEditLearnVocabularyStore(directory: root)
        let corrections = YapEditToLearnEngine.compare(dictated: "ask clod now", committed: "ask Claude now", gate: open).corrections
        XCTAssertEqual(corrections.count, 1)
        for change in [
            { $0.isPrivacyLocked = true }, { $0.isPrivacyMuted = true }, { $0.isVaultLocked = true }, { $0.isSecureField = true },
            { $0.isPrivacyMuted = nil }
        ] as [(inout YapEditLearnGate) -> Void] {
            var gate = open
            change(&gate)
            XCTAssertEqual(
                YapEditToLearnEngine.compare(dictated: "ask clod now", committed: "ask Claude now", gate: gate), .none(.locked))
            XCTAssertEqual(try store.record(corrections, gate: gate), [])
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(try store.record(corrections, gate: open).map(\.meant), ["Claude"])
        XCTAssertEqual(try YapEditLearnVocabularyStore(directory: root).vocabulary(gate: open), ["Claude"])
    }

    func testAPathThatHidesWhereItLeadsIsRefused() {
        for path in ["file:///tmp/%00a", "file:///tmp/%FFa", "file:///tmp/../a", "file:///tmp/a%2F..%2Fb"] {
            XCTAssertThrowsError(try YapEditLearnPath.names(of: URL(string: path)!), path) {
                XCTAssertEqual($0 as? YapEditLearnStorageError, .badPath)
            }
        }
    }

    func testALinkIsNotFollowed() throws {
        let link = root.appendingPathComponent("link"), outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try YapEditLearnVocabularyStore(directory: link).vocabulary(gate: open)) {
            XCTAssertEqual($0 as? YapEditLearnStorageError, .notAPlainFile)
        }
    }
}

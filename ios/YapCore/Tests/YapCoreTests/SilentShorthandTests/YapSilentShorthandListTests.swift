import XCTest
@testable import YapCore

/// "Your Stubs" in Yap: a read that comes late shows nothing that Privacy Lock has put away since.
@MainActor
final class YapSilentShorthandListTests: XCTestCase {
    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }
    }

    /// Reads that end when the test says so, in the order it says.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [DispatchSemaphore] = [], books: [YapStubBook?] = [], ended = 0

        func read() -> YapStubBook? {
            let gate = DispatchSemaphore(value: 0)
            let place = lock.withLock {
                gates.append(gate)
                books.append(nil)
                return gates.count - 1
            }
            gate.wait()
            return lock.withLock {
                ended += 1
                return books[place]
            }
        }

        var begun: Int { lock.withLock { gates.count } }
        var done: Int { lock.withLock { ended } }
        func end(_ place: Int, with book: YapStubBook?) {
            lock.withLock {
                books[place] = book
                return gates[place]
            }.signal()
        }
    }

    private var folder: URL!
    private let lock = Lock()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-stub-list-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private var store: YapStubStore {
        YapStubStore(containerURL: folder, protector: .sameAsFolder, isPrivacyLocked: { [lock] in lock.isOn })
    }

    private func book(_ text: String) throws -> YapStubBook {
        var book = YapStubBook()
        try book.set("adr", to: text)
        return book
    }

    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async {
        for _ in 0..<1_000 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what, line: line)
    }

    /// Long enough for a read that has ended to have shown what it found, if it were to.
    private func settle() async { try? await Task.sleep(nanoseconds: 50_000_000) }

    func testAReadFromBeforeTheLockIsNotShownAfterIt() async throws {
        let reads = Reads(), list = YapStubListModel(store: store) { reads.read() }
        list.refresh()
        await wait("reading") { reads.begun == 1 }
        lock.isOn = true
        list.refresh()
        XCTAssertEqual(list.state, .locked, "at once")
        reads.end(0, with: try book("Main Street"))
        await wait("read") { reads.done == 1 }
        await settle()
        XCTAssertEqual(list.state, .locked)

        // Off again before the first read ended would be no reason to show that one either.
        lock.isOn = false
        list.refresh()
        await wait("reading") { reads.begun == 2 }
        list.lock()
        reads.end(1, with: try book("Main Street"))
        await wait("read") { reads.done == 2 }
        await settle()
        XCTAssertEqual(list.state, .locked, "Yap said so, whatever is saved")
    }

    /// Nobody told the page: the lock is only saved.
    func testTheLockIsAskedForAgainWhenTheStubsAreToBeShown() async throws {
        let reads = Reads(), list = YapStubListModel(store: store) { reads.read() }
        list.refresh()
        await wait("reading") { reads.begun == 1 }
        lock.isOn = true
        reads.end(0, with: try book("Main Street"))
        await wait("locked") { list.state != .loading }
        XCTAssertEqual(list.state, .locked)
        XCTAssertTrue(list.book.isEmpty)
    }

    func testTheLastReadCountsInWhateverOrderTheyEnd() async throws {
        let reads = Reads(), list = YapStubListModel(store: store) { reads.read() }
        list.refresh()
        await wait("first") { reads.begun == 1 }
        list.refresh()
        await wait("second") { reads.begun == 2 }
        reads.end(1, with: try book("New Street"))
        await wait("shown") { list.book.text(for: "adr") == "New Street" }
        reads.end(0, with: try book("Old Street"))
        await wait("read") { reads.done == 2 }
        await settle()
        XCTAssertEqual(list.book.text(for: "adr"), "New Street")
    }

    func testAChangeIsNotUndoneByAReadFromBeforeIt() async throws {
        let reads = Reads(), list = YapStubListModel(store: store) { reads.read() }
        list.refresh()
        await wait("reading") { reads.begun == 1 }
        try list.change { try $0.set("adr", to: "New Street") }
        XCTAssertEqual(list.book.text(for: "adr"), "New Street")
        reads.end(0, with: YapStubBook())
        await wait("read") { reads.done == 1 }
        await settle()
        XCTAssertEqual(list.book.text(for: "adr"), "New Street")
    }

    func testTheLockTakesTheStubsOffThePageAndKeepsTheFile() async throws {
        let list = YapStubListModel(store: store)
        try list.change { try $0.set("adr", to: "Main Street") }
        lock.isOn = true
        XCTAssertThrowsError(try list.change { try $0.set("qq", to: "more") }) { XCTAssertEqual($0 as? YapDraftRejection, .privacyLocked) }
        XCTAssertEqual(list.state, .locked)
        XCTAssertTrue(list.book.isEmpty)
        lock.isOn = false
        list.refresh()
        await wait("back") { list.book.text(for: "adr") == "Main Street" }
        XCTAssertEqual(list.book.own.count, 1)
    }

    func testAFileThatMakesNoSenseIsOnlyClearedWhenAsked() async throws {
        let list = YapStubListModel(store: store)
        try list.change { try $0.set("adr", to: "Main Street") }
        try Data("{\"stubs\":7}".utf8).write(to: store.fileURL)
        list.refresh()
        await wait("damaged") { list.state == .damaged }
        XCTAssertThrowsError(try list.change { try $0.set("qq", to: "more") })
        try list.clear()
        await wait("open") { list.state == .open(YapStubBook()) }
    }
}

import XCTest
@testable import YapCore

/// What follow-ups do on the disk, as iOS lets the keyboard run on for it.
final class YapExpiringWorkTests: XCTestCase {
    /// Stands in for iOS: keeps what it was asked, and answers when told to.
    private final class System: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [@Sendable (Bool) -> Void] = []
        private var log: [String] = []

        var count: Int { lock.withLock { asked.count } }
        var said: [String] { lock.withLock { log } }
        func say(_ text: String) { lock.withLock { log.append(text) } }
        func ask(_ block: @escaping @Sendable (Bool) -> Void) { lock.withLock { asked.append(block) } }

        /// Lets one start, on a thread of its own as iOS does. Fulfilled once it is over.
        func start(_ place: Int) -> XCTestExpectation {
            let over = XCTestExpectation(description: "activity \(place)")
            let block = lock.withLock { asked[place] }
            Thread.detachNewThread {
                block(false)
                self.say("over \(place)")
                over.fulfill()
            }
            return over
        }

        func expire(_ place: Int) { lock.withLock { asked[place] }(true) }
    }

    private let system = System()
    private lazy var work = YapExpiringWork(label: "app.yap.tests.expiring") { [system] in system.ask($0) }

    func testIOSIsAskedBeforeTheCallReturnsAndTheJobWaitsForIt() {
        work.run { [system] in system.say("job") }
        XCTAssertEqual(system.count, 1)
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(system.said, [], "not without time for it")
        wait(for: [system.start(0)], timeout: 10)
        XCTAssertEqual(system.said, ["job", "over 0"], "the activity lasts as long as the job")
    }

    func testJobsKeepTheirOrderWhateverStartsFirst() {
        work.run { [system] in system.say("count") }
        work.run { [system] in system.say("save") }
        XCTAssertEqual(system.count, 2, "one for each, both at once")
        let second = system.start(1)
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(system.said, [])
        wait(for: [system.start(0), second], timeout: 10)
        XCTAssertEqual(system.said.filter { !$0.hasPrefix("over") }, ["count", "save"])
    }

    func testAJobThatGetsNoTimeIsLeftOutAndTheNextIsNot() {
        work.run { [system] in system.say("refused") }
        work.run { [system] in system.say("next") }
        system.expire(0)
        wait(for: [system.start(1)], timeout: 10)
        XCTAssertEqual(system.said, ["next", "over 1"])
    }

    /// Time ran out behind a job that takes long: this one takes no lock any more.
    func testAJobWhoseTimeIsUpBeforeItsTurnIsLeftOut() {
        let gate = DispatchSemaphore(value: 0), started = expectation(description: "started")
        work.run {
            started.fulfill()
            gate.wait()
        }
        work.run { [system] in system.say("too late") }
        let first = system.start(0), second = system.start(1)
        wait(for: [started], timeout: 10)
        // The second has its time by now, and loses it.
        Thread.sleep(forTimeInterval: 0.05)
        system.expire(1)
        gate.signal()
        wait(for: [first, second], timeout: 10)
        XCTAssertFalse(system.said.contains("too late"))
    }
}

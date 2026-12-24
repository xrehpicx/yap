import XCTest
@testable import YapCore
@testable import YapMesh

/// Two people with two devices each write, part and meet at random. Once everybody has met, all four have
/// the same chat in the same order.
final class YapMeshConvergenceTests: XCTestCase {
    /// `YAP_MESH_SEEDS=10000` for a long run.
    private var seeds: Range<UInt64> {
        0..<(ProcessInfo.processInfo.environment["YAP_MESH_SEEDS"].flatMap { UInt64($0) } ?? 500)
    }

    private struct World {
        var devices: [YapMeshBench.Device]
        let people: [YapMeshBench.Person]
        func other(of index: Int) -> YapMeshBench.Person { people[index < 2 ? 1 : 0] }
    }

    private func world(_ generator: inout SeededGenerator) throws -> World {
        let people = [try YapMeshBench.Person("Ada"), try YapMeshBench.Person("Ben")]
        let devices = try (0..<4).map { index in
            // Up to two days apart, one way or the other.
            let clock = YapMeshBench.Clock(YapMeshBench.start + Double.random(in: -86_400...86_400, using: &generator))
            return try YapMeshBench.Device(
                nil, people[index / 2], [people[1 - index / 2]], clock: clock, kind: index % 2 == 0 ? .iPhone : .mac)
        }
        return World(devices: devices, people: people)
    }

    private func meetAll(_ world: World, _ generator: inout SeededGenerator) throws {
        let pairs = (0..<4).flatMap { a in ((a + 1)..<4).map { (a, $0) } }
        for _ in 0..<3 {
            for (a, b) in pairs.shuffled(using: &generator) { try YapMeshBench.meet(world.devices[a], world.devices[b]) }
        }
    }

    func testAllDevicesEndWithTheSameChat() throws {
        let seeds = Array(seeds), lock = NSLock()
        var problems: [String] = []
        DispatchQueue.concurrentPerform(iterations: seeds.count) { index in
            autoreleasepool {
                guard lock.withLock({ problems.count < 5 }) else { return }
                do {
                    guard let problem = try problem(seeds[index]) else { return }
                    lock.withLock { problems.append("seed \(seeds[index]): \(problem)") }
                } catch { lock.withLock { problems.append("seed \(seeds[index]): \(error)") } }
            }
        }
        XCTAssertEqual(problems, [])
    }

    /// What is not as it should be in the end.
    private func problem(_ seed: UInt64) throws -> String? {
        var generator = SeededGenerator(seed: seed)
        let world = try world(&generator)
        defer {
            for device in world.devices {
                device.room.store.close()
                try? FileManager.default.removeItem(at: device.folder)
            }
        }
        var sent = 0
        for _ in 0..<Int.random(in: 12...26, using: &generator) {
            let index = Int.random(in: 0..<4, using: &generator), device = world.devices[index]
            world.devices.forEach { $0.clock.advance(Double.random(in: 0...900, using: &generator)) }
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<5:
                try device.say("\(index).\(sent)", to: world.other(of: index))
                sent += 1
            case 9: try device.reopen()
            default:
                let with = (index + Int.random(in: 1..<4, using: &generator)) % 4
                // Out of reach again before all was said, or with some of it lost.
                let limit = Bool.random(using: &generator) ? Int.max : Int.random(in: 1..<30, using: &generator)
                let loss = Bool.random(using: &generator) ? 0 : Double.random(in: 0..<0.3, using: &generator)
                try YapMeshBench.meet(
                    device, world.devices[with], limit: limit, loses: { _ in Double.random(in: 0..<1, using: &generator) < loss })
            }
        }
        try meetAll(world, &generator)
        let order = try world.devices[0].order(world.other(of: 0)), texts = try world.devices[0].texts(world.other(of: 0))
        guard order.count == sent, texts.count == sent else { return "\(order.count) of \(sent)" }
        for (index, device) in world.devices.enumerated() {
            if try device.order(world.other(of: index)) != order { return "device \(index) has another order" }
            if try device.texts(world.other(of: index)) != texts { return "device \(index) shows something else" }
            if try device.count("SELECT COUNT(*) FROM parked") != 0 { return "device \(index) still waits for something" }
            if try device.count("SELECT COUNT(*) FROM messages WHERE mine = 1 AND state <> 1") != 0 { return "device \(index) does not know that it arrived" }
            // Nothing is ever sealed in vain.
            if try device.count("SELECT COUNT(*) FROM refusals") != 0 { return "device \(index) had something refused" }
        }
        return nil
    }

    /// A device that is new gets the chat from another one of the same person, page by page.
    func testANewDeviceOfOnesOwnGetsAllOfIt() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let phone = try YapMeshBench.Device(self, ada, [ben]), other = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(phone, other)
        for number in 0..<230 {
            try phone.say("a\(number)", to: ben)
            if number % 5 == 0 {
                try YapMeshBench.meet(phone, other)
                try other.say("b\(number)", to: ada)
            }
        }
        try YapMeshBench.meet(phone, other)
        let mac = try YapMeshBench.Device(self, ada, [ben], kind: .mac)
        for _ in 0..<3 { try YapMeshBench.meet(phone, mac) }
        XCTAssertEqual(try mac.order(ben).count, 276)
        XCTAssertEqual(try mac.order(ben), try phone.order(ben))
        // And it can go on from there, with somebody who had never heard of it.
        try mac.say("from the Mac", to: ben)
        try YapMeshBench.meet(mac, other)
        XCTAssertEqual(try other.texts(ada).last, "from the Mac")
        XCTAssertEqual(try other.order(ada), try mac.order(ben))
    }

    /// Yap was deleted and installed again. The keys are those from before, and numbers do not begin again at one.
    func testADeviceThatLostItsChatsIsNotTakenForItsOldSelf() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let phone = try YapMeshBench.Device(self, ada, [ben]), mac = try YapMeshBench.Device(self, ada, [ben], kind: .mac)
        let other = try YapMeshBench.Device(self, ben, [ada])
        for (a, b) in [(phone, mac), (phone, other), (mac, other)] { try YapMeshBench.meet(a, b) }
        for number in 0..<5 { try phone.say("\(number)", to: ben) }
        for (a, b) in [(phone, mac), (phone, other)] { try YapMeshBench.meet(a, b) }
        phone.clock.advance(3_600)
        try phone.loseChats()
        XCTAssertEqual(try phone.texts(ben), [])
        try phone.say("new here", to: ben)
        for _ in 0..<2 { for (a, b) in [(phone, other), (phone, mac), (mac, other)] { try YapMeshBench.meet(a, b) } }
        XCTAssertEqual(try other.texts(ada), ["0", "1", "2", "3", "4", "new here"])
        XCTAssertEqual(try phone.order(ben), try other.order(ada))
        XCTAssertEqual(try mac.order(ben), try other.order(ada))
        try other.say("welcome back", to: ada)
        try YapMeshBench.meet(phone, other)
        XCTAssertEqual(try phone.texts(ben).last, "welcome back")
    }
}

import XCTest
@testable import YapCore
@testable import YapMesh

/// What a message that has come is told of, and when nothing is.
final class YapChatNotifierTests: XCTestCase {
    private final class Center: YapMeshNoticePosting {
        struct Shown: Equatable { let id, chat, title, body: String }
        var shown: [Shown] = [], withdrawals: [String?] = []
        var beforePost: () -> Void = {}
        func post(id: String, chat: String, title: String, body: String) {
            shown.append(.init(id: id, chat: chat, title: title, body: body))
            beforePost()
        }
        func withdraw(chat: String?) {
            withdrawals.append(chat)
            shown.removeAll { chat == nil || $0.chat == chat }
        }
    }

    private let chat = Data(repeating: 1, count: 16)

    private func arrival(_ body: YapMeshMessage.Body = .text("Are you coming?"), isMuted: Bool = false, id: UInt8 = 9, chat: Data? = nil) -> YapMeshArrival {
        YapMeshArrival(
            message: YapMeshMessage(
                id: Data(repeating: id, count: 16), conversation: chat ?? self.chat, author: "maya", authorDevice: Data(), isMine: false,
                time: 5, body: body), peer: "maya", title: "Maya", isMuted: isMuted)
    }

    func testTheSenderAndTheFirstLine() {
        let center = Center(), notices = YapMeshNotices(poster: center, isLocked: { false })
        notices.take([arrival()])
        XCTAssertEqual(center.shown, [.init(
            id: "yap.chat." + String(repeating: "09", count: 16), chat: YapMeshNotices.thread(chat), title: "Maya", body: "Are you coming?")])
        var voice = YapMeshAttachment(
            kind: .voice, mime: "", bytes: 0, digest: Data(count: 32), key: Data(count: 32), duration: 12,
            attribution: .init(owner: Data(count: 32), source: .microphone, time: Date(), device: .iPhone))
        voice.transcript = .init("a secret plan")
        notices.take([arrival(.media(.init(attachment: voice, caption: "", standing: .waiting, transcript: voice.transcript, isPlayed: false)))])
        XCTAssertEqual(center.shown.last?.body, "Voice note · 0:12", "what was said is not in it")
    }

    func testNothingIsPostedUnderLockOrForAMutedChatOrTheOpenOne() {
        let center = Center()
        var isLocked = true
        let notices = YapMeshNotices(poster: center, isLocked: { isLocked })
        notices.take([arrival()])
        XCTAssertEqual(center.shown, [])
        isLocked = false
        notices.take([arrival(isMuted: true)])
        XCTAssertEqual(center.shown, [])
        notices.open = "maya"
        notices.take([arrival()])
        XCTAssertEqual(center.shown, [])
        notices.open = nil
        notices.take([arrival()])
        XCTAssertEqual(center.shown.count, 1)
    }

    /// The lock is asked before each one, not once for all.
    func testTheLockComesOnBetweenTwo() {
        let center = Center()
        var isLocked = false
        let notices = YapMeshNotices(poster: center, isLocked: { isLocked })
        center.beforePost = { isLocked = true }
        notices.take([arrival(id: 1), arrival(id: 2)])
        XCTAssertEqual(center.shown, [], "and the first one is taken back")
    }

    func testTheLockWithdrawsAllOfThemAndOpeningAChatItsOwn() {
        let center = Center(), notices = YapMeshNotices(poster: center, isLocked: { false }), other = Data(repeating: 2, count: 16)
        notices.take([arrival(id: 1), arrival(id: 2, chat: other)])
        notices.seen(chat)
        XCTAssertEqual(center.shown.map(\.chat), [YapMeshNotices.thread(other)])
        notices.lock()
        XCTAssertEqual(center.shown, [])
        XCTAssertEqual(center.withdrawals, [YapMeshNotices.thread(chat), nil])
    }

    func testSomebodyWhoCatchesUpIsNotFloodedWithThem() {
        let center = Center(), notices = YapMeshNotices(poster: center, isLocked: { false })
        notices.take((0..<40).map { arrival(id: $0) })
        XCTAssertEqual(center.shown.count, 3)
        XCTAssertEqual(center.shown.last?.id.hasSuffix("27"), true)
    }

    /// The other half, in the app: iOS is handed nothing under lock, and what it has is taken back.
    func testTheAppAsksTheLockLastAndWithdrawsWhatWasDelivered() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let notifier = try source("Yap/Services/YapLocalNotifier.swift")
        let post = try XCTUnwrap(notifier.components(separatedBy: "func postChat(").last?.components(separatedBy: "func withdrawChats(").first)
        let gate = try XCTUnwrap(post.range(of: "guard !isLocked() else")), add = try XCTUnwrap(post.range(of: "center.add("))
        XCTAssertLessThan(gate.upperBound, add.lowerBound)
        XCTAssertFalse(post[gate.upperBound..<add.lowerBound].contains("await"))
        XCTAssertTrue(post.contains("removeDeliveredNotifications(withIdentifiers: [id])"))
        let withdraw = try XCTUnwrap(notifier.components(separatedBy: "func withdrawChats(").last?.components(separatedBy: "fileprivate func opened").first)
        // iOS may take its time to answer. The main thread, and with it the lock, never waits for that.
        for part in [post, withdraw] {
            let lane = try XCTUnwrap(part.range(of: "Self.chatLane.async {")), first = try XCTUnwrap(part.range(of: "UNUserNotificationCenter"))
            XCTAssertLessThan(lane.upperBound, first.lowerBound)
        }
        XCTAssertTrue(withdraw.contains("removePendingNotificationRequests") && withdraw.contains("getDeliveredNotifications"))
        XCTAssertFalse(notifier.contains("UNNotificationAttachment"))
        // There is no other way to iOS.
        for file in try YapMeshExtensionLeakTests.chatFiles(root.deletingLastPathComponent()) {
            XCTAssertFalse(try source(String(file.dropFirst(4))).contains("UNUserNotificationCenter"), file)
        }
    }
}

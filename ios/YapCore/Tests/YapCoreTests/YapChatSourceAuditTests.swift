import XCTest

/// What the screens of Chats may and may not do, read from their sources.
final class YapChatSourceAuditTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func files() throws -> [String] { try YapMeshExtensionLeakTests.chatFiles(root) }
    private func views() throws -> [String] { try files().filter { $0.contains("/Views/") } }

    /// Without its comments.
    private func code(_ path: String) throws -> String {
        try text(path).components(separatedBy: "\n").map { $0.components(separatedBy: "// ").first ?? "" }
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }

    func testViewsReadNoStoreAndNoKeys() throws {
        for file in try views() {
            let source = try code(file)
            for word in ["YapMeshStore", "YapMeshDatabase", "YapMeshMailroom", "meshKeys", "vault.snapshot", "SQLite", "YapperKeychain"] {
                XCTAssertFalse(source.contains(word), "\(file): \(word)")
            }
        }
        // The one thing asked of the vault by a page is the code that two people compare.
        for file in try views() where try code(file).contains(".vault.") { XCTAssertTrue(file.hasSuffix("YapChatCodesView.swift"), file) }
    }

    /// Nobody can save, share or pass on what came in a chat.
    func testThereIsNoWayOutForMediaOfOthers() throws {
        for file in try files() {
            let source = try code(file)
            for word in [
                "ShareLink", "UIActivityViewController", "UIImageWriteToSavedPhotosAlbum", "PHPhotoLibrary", "fileExporter", "Transferable {",
                ".draggable", "onDrag", "UIPasteboard", "UIPrint", "square.and.arrow.up", "square.and.arrow.down"
            ] { XCTAssertFalse(source.contains(word), "\(file): \(word)") }
        }
        // Copy is for words, and asks what it is about.
        let thread = try code("ios/Yap/Services/YapChatThreadModel.swift")
        XCTAssertEqual(thread.components(separatedBy: "copyToClipboard(").count - 1, 1)
        XCTAssertTrue(thread.contains("guard case .text(let text) = message.body"))
        // And nothing of a chat gets into the gallery, whose viewer has Share and Save for one's own photos.
        for file in try files() where !file.hasSuffix("YapChatAttachSheet.swift") {
            XCTAssertFalse(try code(file).contains("visual.capture("), file)
            XCTAssertFalse(try code(file).contains("yapMediaViewer("), file)
        }
        for file in ["YapMediaViewerController.swift", "YapMomentViewer.swift", "YapMediaViewerChrome.swift", "YapMediaPager.swift"] {
            XCTAssertFalse(try text("ios/Yap/Views/\(file)").contains("YapMesh"), file)
        }
    }

    func testEveryGlassIsBehindACheck() throws {
        for file in try views() {
            let lines = try code(file).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("glassEffect(") || line.contains("GlassEffectContainer") {
                XCTAssertTrue(lines[max(0, index - 1)...index].contains { $0.contains("#available(iOS 26.0, *)") }, "\(file):\(index + 1)")
            }
            if !file.hasSuffix("YapChatDesign.swift") { XCTAssertFalse(lines.contains { $0.contains("glassEffect(") }, file) }
        }
    }

    /// Whatever shows a name, a word or a picture has the locked page to go to, or goes with the page it is on.
    func testEveryPageHasItsLockedSide() throws {
        for name in ["YapChatsTabView", "YapChatThreadView", "YapChatInfoView", "YapChatCodesView"] {
            XCTAssertTrue(try code("ios/Yap/Views/\(name).swift").contains("YapChatsLockedView()"), name)
        }
        let model = try code("ios/Yap/Services/YapChatsModel.swift")
        for word in ["voice.cancel()", "player.stop()", "media?.letGo()", "kept = [:]", "sharing = nil", "app.chatsNavigation.path = []"] {
            XCTAssertTrue(model.contains(word), word)
        }
        let locked = try XCTUnwrap(text("ios/Yap/Views/YapChatDesign.swift").components(separatedBy: "struct YapChatsLockedView").last?.components(separatedBy: "\n}\n").first)
        for word in ["name", "count", "date"] { XCTAssertFalse(locked.contains("\\(\(word)"), word) }
    }

    func testTheWordsAreTheOnesThatWereAgreed() throws {
        let thread = try text("ios/Yap/Views/YapChatThreadView.swift")
        XCTAssertTrue(thread.contains("It will be removed from their devices when they’re next in reach. Yap can’t stop a screenshot."))
        let page = try text("ios/Yap/Views/YapYapperIDView.swift")
        XCTAssertFalse(page.contains("doesn’t announce you to anybody yet"))
        XCTAssertTrue(page.contains("Look for Chats below."))
        for file in try files() { XCTAssertFalse(try text(file).contains("Rehearsal"), file) }
    }

    /// Everything can be reached without a swipe, a hold or a double tap.
    func testVoiceOverCanReplyReactAndRecord() throws {
        let thread = try code("ios/Yap/Views/YapChatThreadView.swift")
        let actions = try XCTUnwrap(thread.components(separatedBy: "func spokenActions(").last?.components(separatedBy: "private func question").first)
        for word in ["\"Reply\"", "React with", "\"Copy\"", "\"Info\"", "\"Edit\"", "removal(message)"] { XCTAssertTrue(actions.contains(word), word) }
        let recorder = try code("ios/Yap/Views/YapChatVoiceRecorderView.swift")
        XCTAssertTrue(recorder.contains(".accessibilityAction { start(isHeld: false) }"))
        XCTAssertTrue(try code("ios/Yap/Views/YapChatBubbleViews.swift").contains(".accessibilityAdjustableAction"))
    }

    /// The player is in the app's own target, so what it asks and when is read from its source.
    func testThePlayerAsksTheLockWhereverItCouldGoOn() throws {
        let player = try XCTUnwrap(code("ios/Yap/Services/YapChatVoiceService.swift").components(separatedBy: "final class YapChatPlayer").last)
        func body(_ name: String) throws -> String {
            try XCTUnwrap(XCTUnwrap(player.components(separatedBy: "func \(name)(").dropFirst().first, name).components(separatedBy: "\n    }\n").first)
        }
        XCTAssertTrue(player.contains("private var isLocked: Bool { app.yapperLock.isLocked || YapMeetingPlaybackGate.shared.isLocked }"))
        let toggle = try body("toggle"), begin = try body("begin")
        XCTAssertTrue(toggle.contains("guard !isLocked else { return stop() }"))
        let after = try XCTUnwrap(toggle.components(separatedBy: "try await file()").last)
        XCTAssertTrue(after.contains("guard !self.isLocked else { return self.stop() }"), "nothing stays marked as playing")
        XCTAssertTrue(try XCTUnwrap(begin.components(separatedBy: "player.play()").first).contains("guard !isLocked else { return stop() }"))
        XCTAssertTrue(try XCTUnwrap(begin.components(separatedBy: "Timer.scheduledTimer").last).contains("guard !self.isLocked else { return self.stop() }"))
        let free = try body("sessionIsFree")
        XCTAssertTrue(free.contains("!app.yapperLock.isLocked, YapAudioSessionClaims.shared.isCurrent(claim) else { return stop() }"))
        XCTAssertFalse(player.contains("claim { _ in }"), "whoever waits is told")
        for word in ["routeChangeNotification", "oldDeviceUnavailable", "interruptionNotification", "InterruptionType.began"] {
            XCTAssertTrue(player.contains(word), word)
        }
    }

    func testPagesAskBothLocksAndNothingIsSentUnderOne() throws {
        for name in ["YapChatThreadView", "YapChatsTabView", "YapChatInfoView", "YapChatCodesView"] {
            XCTAssertTrue(try code("ios/Yap/Views/\(name).swift").contains("|| model.settings.privacyLockEnabled }"), name)
        }
        let sheet = try XCTUnwrap(code("ios/Yap/Views/YapChatsTabView.swift").components(separatedBy: "struct YapChatShareSheet").last)
        let before = try XCTUnwrap(sheet.components(separatedBy: "chats.show(id)").first)
        XCTAssertTrue(before.contains("guard !model.yapperLock.isLocked else { return }"))
        XCTAssertFalse(before.contains(".confirm("))
    }

    func testOnlyWhatRunsOutIsDrawnAgainEveryMinute() throws {
        for file in ["ios/Yap/Views/YapChatBubbleViews.swift", "native/Sources/yap-helper/Mesh/ChatBubbleViews.swift"] {
            let parts = try code(file).components(separatedBy: "TimelineView(")
            XCTAssertEqual(parts.count, 2, file)
            XCTAssertTrue(parts[0].hasSuffix("if media.attachment.expires == nil { strip(media, now: Date()) } else {\n            "), file)
        }
    }
}

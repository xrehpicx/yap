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

    /// Nobody can save, share or pass on what came in a chat, but for a copy that its sender allows.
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
        for file in try files() where !file.hasSuffix("YapChatKeeper.swift") {
            XCTAssertFalse(try code(file).contains("YapVisualCaptureService.shared.capture("), file)
        }
        for file in try files() where !file.hasSuffix("YapChatFileViews.swift") {
            XCTAssertFalse(try code(file).contains("UIDocumentPickerViewController(forExporting"), file)
        }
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
        XCTAssertTrue(thread.contains("It will be removed from their devices when they’re next in reach. A copy they were allowed to keep stays."))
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

    /// The field keeps its words to itself for a moment, and the chat is told of the lock a turn after it is saved.
    /// Send asks the lock as it is saved, in the field and in the chat, before anything is handed on or goes.
    func testSendAndTypingAskTheLockAsItIsSaved() throws {
        func body(_ source: String, of function: String) throws -> String {
            let after = try XCTUnwrap(source.components(separatedBy: function).dropFirst().first, function)
            return try XCTUnwrap(after.components(separatedBy: "\n    }\n").first)
        }
        for (file, send) in [
            ("ios/Yap/Views/YapChatComposerView.swift", "private func send() {"),
            ("native/Sources/yap-helper/Mesh/ChatComposerView.swift", "private func sendText() {")
        ] {
            let source = try code(file), sending = try body(source, of: send)
            let lock = try XCTUnwrap(sending.range(of: "guard !thread.isLockedNow else { return (text, told) = (\"\", nil) }"), file)
            for later in ["settle()", "thread.sendText()"] {
                let range = try XCTUnwrap(sending.range(of: later), "\(file): \(later)")
                XCTAssertLessThan(lock.lowerBound, range.lowerBound, "\(file): the lock is asked before \(later)")
            }
            XCTAssertEqual(source.components(separatedBy: "thread.sendText()").count, 2, "\(file): one way out")
            XCTAssertEqual(source.components(separatedBy: "thread.typed()").count, 2, file)
            XCTAssertTrue(try body(source, of: "private func typed() {").contains("if canSend, !thread.isLockedNow { thread.typed() }"), file)
            // What is handed to the chat is handed in one place, and not under the lock.
            XCTAssertEqual(source.components(separatedBy: "thread.draft = ").count, 2, file)
            let settling = try body(source, of: "private func settle() {")
            let asked = try XCTUnwrap(settling.range(of: "guard !thread.isLockedNow else {"), file)
            XCTAssertLessThan(asked.lowerBound, try XCTUnwrap(settling.range(of: "thread.draft = text")).lowerBound, file)
        }
        for file in ["ios/Yap/Services/YapChatThreadModel.swift", "native/Sources/yap-helper/Mesh/ChatsModel.swift"] {
            let sending = try body(try code(file), of: "func sendText() {")
            XCTAssertTrue(sending.hasPrefix("\n        guard !isLockedNow else { return }\n"), file)
            let lock = try XCTUnwrap(sending.range(of: "guard !isLockedNow else { return }"), file)
            let sendRange = try XCTUnwrap(sending.range(of: "send()"), file)
            XCTAssertLessThan(lock.lowerBound, sendRange.lowerBound, file)
            if let makimaRange = sending.range(of: "askInlineMakima(") {
                XCTAssertLessThan(lock.lowerBound, makimaRange.lowerBound, file)
            }
        }
    }

    /// Whatever is being made of what was chosen is called off by leaving the page and by the lock. Neither leaves
    /// the `+` turning: it would take no press again, and nothing that came in would be read.
    func testNothingLeavesThePlusTurning() throws {
        let source = try code("ios/Yap/Views/YapChatAttachSheet.swift")
        let stop = try XCTUnwrap(source.components(separatedBy: "private func stop() {").last?.components(separatedBy: "\n    }\n").first)
        for word in ["work?.cancel()", "work = nil", "if attaching.isWorking { attaching.isWorking = false }"] { XCTAssertTrue(stop.contains(word), word) }
        XCTAssertTrue(source.contains(".onDisappear(perform: stop)"))
        XCTAssertTrue(source.contains(".onChange(of: attaching.isWorking) { _, isWorking in if !isWorking { stop() } }"))
        let make = try XCTUnwrap(source.components(separatedBy: "private func make(").last)
        // Every way out of what is made says that it is over.
        let called = try XCTUnwrap(make.components(separatedBy: "guard !Task.isCancelled, attaching.isWorking, !isLocked() else {").last)
        let off = try XCTUnwrap(called.components(separatedBy: "return").first)
        for word in ["draft?.discard()", "if turn == mine {", "work = nil", "attaching.isWorking = false"] { XCTAssertTrue(off.contains(word), word) }
        XCTAssertEqual(make.components(separatedBy: "attaching.isWorking = false").count, 3, "called off, and done")
        XCTAssertEqual(make.components(separatedBy: "attaching.isWorking = true").count, 2)
        // And the page counts it among what covers a chat.
        XCTAssertTrue(source.contains("var isUp: Bool { isPickingPhoto || isPickingFile || list != nil || cameraOpened != nil || isWorking }"))
    }

    /// What may be kept is asked in one place, and the lock before and after.
    func testACopyIsOnlyKeptWhenTheSenderAllowsItAndNeverUnderTheLock() throws {
        let keeper = try code("ios/Yap/Services/YapChatKeeper.swift")
        XCTAssertTrue(keeper.contains("guard !message.isMine, case .media(let media) = message.body, media.attachment.maySave else { return nil }"))
        for name in ["addToAmbient", "saveMeeting"] {
            let body = try XCTUnwrap(keeper.components(separatedBy: "func \(name)(").dropFirst().first?.components(separatedBy: "\n    }\n").first)
            XCTAssertTrue(body.contains("Self.mayKeep(message)"), name)
            XCTAssertGreaterThanOrEqual(body.components(separatedBy: "!isLocked").count, 3, name)
        }
        let files = try code("ios/Yap/Views/YapChatFileViews.swift")
        XCTAssertTrue(files.contains("if let url, media?.attachment.kind == .file, YapChatKeeper.mayKeep(message) != nil {"))
        let mac = try code("native/Sources/yap-helper/Mesh/MeshKeeper.swift")
        for name in ["addToAmbient", "saveMeeting", "download"] {
            let body = try XCTUnwrap(mac.components(separatedBy: "func \(name)(").dropFirst().first?.components(separatedBy: "\n    }\n").first)
            XCTAssertTrue(body.contains("Self.mayKeep(message)"), name)
            XCTAssertGreaterThanOrEqual(body.components(separatedBy: "!desk.isLockedNow").count, 3, name)
        }
    }

    /// Whatever shows what was said is behind the shield, which is on unless the store says otherwise.
    func testEveryPageOfAChatIsKeptOutOfScreenshots() throws {
        for name in ["YapChatThreadView", "YapChatInfoView", "YapChatBubbleViews", "YapChatFileViews"] {
            XCTAssertTrue(try code("ios/Yap/Views/\(name).swift").contains("YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken)"), name)
        }
        for name in ["ChatThreadView", "ChatInfoView"] {
            let macView = try code("native/Sources/yap-helper/Mesh/\(name).swift")
            XCTAssertTrue(
                macView.contains(".tabAwareChatShield(!thread.allowsScreenshots, visibility: tab)")
                    || macView.contains(".chatShield(!thread.allowsScreenshots)"),
                name)
        }
        let shield = try code("ios/Yap/Views/YapChatShield.swift")
        for word in ["isSecureTextEntry = true", "sceneCaptureState == .active || window.screen.isCaptured", "userDidTakeScreenshotNotification"] {
            XCTAssertTrue(shield.contains(word), word)
        }
        XCTAssertTrue(try code("native/Sources/yap-helper/Mesh/ChatShield.swift").contains("window.sharingType = .none"))
        XCTAssertTrue(try code("ios/YapCore/Sources/YapMesh/YapMeshChats.swift").contains("private(set) var allowsScreenshots = false"))
    }

    /// Whatever lies over a chat has a shield of its own: a sheet is outside of the layer the messages are in.
    func testSheetsOverAChatAreBehindAShieldToo() throws {
        let thread = try code("ios/Yap/Views/YapChatThreadView.swift")
        let sheet = try XCTUnwrap(thread.components(separatedBy: ".sheet(item: $thread.sending)").last?.components(separatedBy: ".fullScreenCover(").first)
        for name in ["YapChatSendPreview(", "YapChatMessageInfo("] {
            XCTAssertTrue(try XCTUnwrap(sheet.components(separatedBy: name).first).contains("protected {"), name)
        }
        XCTAssertEqual(sheet.components(separatedBy: "protected {").count, 3)
        XCTAssertTrue(thread.contains("YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken, content: sheet)"))
        let macThread = try code("native/Sources/yap-helper/Mesh/ChatThreadView.swift")
        let macShieldCount = (macThread.components(separatedBy: ".chatShield(!thread.allowsScreenshots)").count - 1)
            + (macThread.components(separatedBy: ".tabAwareChatShield(!thread.allowsScreenshots, visibility: tab)").count - 1)
        XCTAssertEqual(macShieldCount, 3)
        // Where it is on the screen, and not whether the chat under it is read.
        XCTAssertTrue(try code("ios/Yap/Views/YapChatShield.swift").contains("onScreenshot(place.isShown)"))
    }

    func testWaitingForAFileIsNotHeldToWhetherItMayBeKept() throws {
        let phone = try code("ios/Yap/Views/YapChatFileViews.swift")
        let actions = try XCTUnwrap(phone.components(separatedBy: "var actions: some View {").last?.components(separatedBy: "\n    }\n").first)
        let kept = try XCTUnwrap(actions.components(separatedBy: "\n        }\n").first)
        XCTAssertTrue(kept.contains("YapChatKeeper.mayKeep(message) != nil"))
        XCTAssertFalse(kept.contains("Get it when"))
        XCTAssertTrue(actions.contains("\n        if message.canWaitForSender(isNear: isNear) {"))
        XCTAssertTrue(try code("native/Sources/yap-helper/Mesh/ChatFileViews.swift").contains("if mayKeep || mayWait {"))
    }

    /// What was put on the disk to be sent goes when it is not: by Cancel, a sheet that is drawn down, or the lock.
    func testWhatIsNotSentDoesNotStayOnTheDisk() throws {
        let thread = try code("ios/Yap/Services/YapChatThreadModel.swift")
        XCTAssertTrue(thread.contains("didSet { if let oldValue, oldValue.id != sending?.id, oldValue.id != going { oldValue.discard() } }"))
        XCTAssertTrue(thread.contains("going = draft.id\n        sending = nil"))
        XCTAssertTrue(try code("ios/Yap/Views/YapChatThreadView.swift").contains("guard isAttaching, !isLocked else { return draft.discard() }"))
        XCTAssertTrue(try code("ios/Yap/Views/YapChatsTabView.swift").contains(".onDisappear { if !isSent { draft.discard() } }"))
        let chats = try code("ios/Yap/Services/YapChatsModel.swift")
        XCTAssertTrue(chats.contains("guard !isLockedNow, !addresses.isEmpty else { return draft.discard() }"))
        XCTAssertTrue(chats.contains("let draft else {\n                draft?.discard()"))
        let media = try code("ios/Yap/Services/YapChatMediaService.swift")
        XCTAssertEqual(media.components(separatedBy: "copyItem(").count, 2, "one place copies, and protects what it copied")
        XCTAssertTrue(media.contains("setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: copy.path)"))
        XCTAssertFalse(media.contains("Data(contentsOf:"), "nothing that was picked is read whole")
        XCTAssertTrue(media.contains("size <= maxPicture"))
        XCTAssertTrue(media.contains("data.count <= maxPicture"))
    }

    /// The viewers lie over every page, and go by themselves.
    func testTheViewersAskBothLocks() throws {
        for name in ["YapChatBubbleViews", "YapChatFileViews"] {
            let viewer = try XCTUnwrap(code("ios/Yap/Views/\(name).swift").components(separatedBy: name == "YapChatBubbleViews" ? "struct YapChatPhotoViewer" : "struct YapChatFileViewer").last)
            XCTAssertTrue(viewer.contains("@ObservedObject var chats: YapChatsModel"), name)
            XCTAssertTrue(viewer.contains("private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }"), name)
            XCTAssertTrue(viewer.contains("if isLocked { YapChatsLockedView() } else {"), name)
            XCTAssertTrue(viewer.contains(".onChange(of: isLocked, initial: true)"), name)
        }
    }

    /// The sheet over the camera: nothing is made, shown or sent under the lock.
    func testSendToAsksTheLock() throws {
        let sheet = try code("ios/Yap/Views/YapChatSendTo.swift")
        XCTAssertTrue(sheet.contains("if isLocked { YapChatsLockedView() } else { list }"))
        XCTAssertTrue(sheet.contains(".onChange(of: isLocked) { _, isLocked in if isLocked { dismiss() } }"))
        let send = try XCTUnwrap(sheet.components(separatedBy: "private func send() {").last)
        XCTAssertTrue(send.contains("guard !isLocked, let draft, !isSending else { return }"))
        XCTAssertTrue(try XCTUnwrap(send.components(separatedBy: "chats.send(ready, to: to)").first).contains("guard !isLocked, !isGone else {"))
        let camera = try code("ios/Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("private var canSendTo: Bool { model.chats.hasIdentity && !isPrivacyLocked }"))
        XCTAssertTrue(camera.contains("guard canSendTo, !isLockedNow(), let now = visual.moment(moment.id), !now.isLocked else { return }"))
    }

    func testOnlyWhatRunsOutIsDrawnAgainEveryMinute() throws {
        for file in ["ios/Yap/Views/YapChatBubbleViews.swift", "native/Sources/yap-helper/Mesh/ChatBubbleViews.swift"] {
            let parts = try code(file).components(separatedBy: "TimelineView(")
            XCTAssertEqual(parts.count, 2, file)
            XCTAssertTrue(parts[0].hasSuffix("if media.attachment.expires == nil { strip(media, now: Date()) } else {\n            "), file)
        }
    }
}

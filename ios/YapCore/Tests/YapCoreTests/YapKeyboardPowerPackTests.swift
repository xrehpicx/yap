import CoreGraphics
import XCTest
@testable import YapCore

/// The data behind the keyboard's drawers, trails, haptics and layouts.
final class YapKeyboardPowerPackTests: XCTestCase {
    private var folder: URL!
    private let lock = LockSwitch()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class LockSwitch: @unchecked Sendable {
        private let guardLock = NSLock()
        private var value = false
        var isOn: Bool {
            get { guardLock.withLock { value } }
            set { guardLock.withLock { value = newValue } }
        }
    }

    /// A disk that keeps every file protected, whatever disk the tests run on.
    private static let protecting = YapDrawerProtector { _ in true }
    private static let refusing = YapDrawerProtector { _ in false }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-k2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func clipboard(_ protector: YapDrawerProtector = protecting) -> YapClipboardHistoryStore {
        YapClipboardHistoryStore(containerURL: folder, protector: protector) { [lock] in lock.isOn }
    }

    private func stickers(_ protector: YapDrawerProtector = protecting) -> YapCustomStickerStore {
        YapCustomStickerStore(containerURL: folder, protector: protector) { [lock] in lock.isOn }
    }

    // MARK: - Emoji

    func testTheCatalogHasEveryCategoryAndNoDoubles() {
        let catalog = YapEmojiCatalog.shared
        XCTAssertEqual(catalog.all.count, 1_870)
        XCTAssertEqual(Set(catalog.all.map(\.character)).count, catalog.all.count)
        for category in YapEmojiCategory.catalogCases {
            XCTAssertGreaterThan(catalog.emoji(in: category).count, 80, category.rawValue)
        }
        for emoji in catalog.all {
            XCTAssertEqual(emoji.character.count, 1, emoji.name)
            XCTAssertFalse(emoji.name.isEmpty)
            XCTAssertEqual(catalog.emoji(for: emoji.character), emoji, emoji.name)
        }
    }

    func testSearchFindsPrefixesSubstringsAliasesAndShortnames() {
        let catalog = YapEmojiCatalog.shared
        func found(_ query: String) -> [String] { catalog.search(query).map(\.character) }
        XCTAssertEqual(found("heart").first, "❤️")
        XCTAssertEqual(found("pizza").first, "🍕")
        XCTAssertEqual(found("dog").first, "🐶")
        XCTAssertTrue(found("lol").contains("😂"))
        XCTAssertTrue(found("thumbs").contains("👍"))
        XCTAssertTrue(found("izza").contains("🍕"))
        XCTAssertEqual(found("+1").first, "👍")
        XCTAssertEqual(found("-1").first, "👎")
        XCTAssertEqual(found(":thumbs_up:").first, "👍")
        XCTAssertEqual(found("THUMBS UP").first, "👍")
        XCTAssertEqual(found("cote divoire").first, "🇨🇮")
        XCTAssertEqual(found("👍🏽"), ["👍"])
        XCTAssertTrue(found("heart red").contains("❤️"))
        XCTAssertEqual(found(""), [])
        XCTAssertEqual(found("  "), [])
        XCTAssertEqual(found("qzxv"), [])
        XCTAssertEqual(found(String(repeating: "a", count: 10_000)), [])
        XCTAssertEqual(catalog.search("a", limit: 5).count, 5)
        XCTAssertEqual(catalog.search("a", limit: 0).count, 0)
    }

    func testSearchTakesUnderAMillisecond() {
        let catalog = YapEmojiCatalog.shared
        for query in ["h", "heart", "in", "smiling face", "zzzz"] {
            // The best of many: this Mac may be busy with something else.
            var best = Double.infinity
            for _ in 0..<200 {
                let began = DispatchTime.now().uptimeNanoseconds
                _ = catalog.search(query)
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000)
            }
            print("emoji search \"\(query)\": \(best) ms")
            XCTAssertLessThan(best, 1, query)
        }
    }

    func testSkinTones() throws {
        let catalog = YapEmojiCatalog.shared
        func tone(_ emoji: String, _ tone: YapEmojiSkinTone) throws -> String {
            try XCTUnwrap(catalog.emoji(for: emoji)).applying(tone)
        }
        XCTAssertEqual(try tone("👍", .dark), "👍🏿")
        XCTAssertEqual(try tone("👍", .standard), "👍")
        XCTAssertEqual(try tone("✌️", .medium), "✌🏽")
        XCTAssertEqual(try tone("🤷‍♀️", .light), "🤷🏻‍♀️")
        XCTAssertEqual(try tone("🐶", .dark), "🐶")
        XCTAssertEqual(try tone("👨‍👩‍👦", .dark), "👨‍👩‍👦")
        XCTAssertEqual(try XCTUnwrap(catalog.emoji(for: "👋")).skinToneVariants.count, 6)
        XCTAssertEqual(try XCTUnwrap(catalog.emoji(for: "🍕")).skinToneVariants, ["🍕"])
        let toned = catalog.all.filter(\.supportsSkinTones)
        XCTAssertEqual(toned.count, 304)
        for emoji in toned {
            for variant in emoji.skinToneVariants {
                XCTAssertEqual(variant.count, 1, emoji.name)
                XCTAssertEqual(catalog.emoji(for: variant), emoji, emoji.name)
            }
        }
    }

    func testRecentsAreCappedOrderedAndSaved() throws {
        let store = YapEmojiRecentsStore(containerURL: folder, protector: Self.protecting) { false }
        XCTAssertEqual(store.load().recent, [])
        for (offset, emoji) in YapEmojiCatalog.shared.emoji(in: .food).prefix(50).enumerated() {
            try store.record(emoji.character, now: start.addingTimeInterval(Double(offset)))
        }
        XCTAssertEqual(store.load().entries.count, 48)
        try store.record("👍", now: start)
        try store.record("👍🏿", now: start)
        try store.record("my password", now: start)
        let recents = try store.record("🍕", now: start)
        XCTAssertEqual(Array(recents.recent.prefix(2)), ["🍕", "👍🏿"])
        XCTAssertFalse(recents.recent.contains("👍"))
        XCTAssertFalse(recents.recent.contains("my password"))
        XCTAssertTrue(["👍🏿", "🍕"].contains(try XCTUnwrap(recents.frequent.first)))
        XCTAssertEqual(YapEmojiCatalog.shared.emoji(in: .recents, recents: recents).count, 48)
        try store.setPreferredSkinTone(.medium)
        XCTAssertEqual(try store.clear().entries, [])
        XCTAssertEqual(store.load(), YapEmojiRecents(), "the skin tone goes with them")
    }

    func testKaomojiAndSymbols() {
        let catalog = YapKaomojiCatalog.shared
        XCTAssertEqual(Set(catalog.all.map(\.text)).count, catalog.all.count)
        for symbol in ["→", "←", "—", "⌘", "⌥", "✓", "✗", "·", "°", "±"] {
            XCTAssertTrue(catalog.symbols.contains { $0.text == symbol }, symbol)
        }
        XCTAssertEqual(catalog.search("shrug").first?.text, "¯\\_(ツ)_/¯")
        XCTAssertEqual(catalog.search("cmd").first?.text, "⌘")
        for group in YapTextGlyphGroup.allCases {
            XCTAssertFalse(catalog.glyphs(in: group).isEmpty, group.rawValue)
        }
        XCTAssertEqual(catalog.kaomoji.count + catalog.symbols.count, catalog.all.count)
    }

    // MARK: - Clipboard Safety

    func testConcealedAndSensitiveTextIsSkipped() {
        for type in [
            "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"
        ] {
            XCTAssertTrue(YapClipboardSafety.shouldSkip(text: "hello", pasteboardTypes: ["public.text", type]), type)
            XCTAssertNil(YapClipboardSafety.text(ofTypes: ["public.text", type]) {
                XCTFail("\(type) was read")
                return "hunter2"
            })
        }
        let cases: [(String, YapClipboardSkipReason)] = [
            ("", .empty), (" \n", .empty), (String(repeating: "a", count: 20_001), .tooLong),
            ("1234", .oneTimeCode), (" 123456\n", .oneTimeCode), ("12345678", .oneTimeCode),
            ("123 456", .oneTimeCode), ("123-456", .oneTimeCode), ("G-123456", .oneTimeCode),
            ("１２３４５６", .oneTimeCode), ("Your verification code is 482913.", .oneTimeCode),
            ("4111 1111 1111 1111", .cardNumber), ("4111111111111111", .cardNumber),
            ("3782 822463 10005", .cardNumber), ("5555-5555-5555-4444", .cardNumber),
            ("card 4111 1111 1111 1111 12/27 123", .cardNumber),
            ("sk-abc123def456", .secret), ("key=sk-proj-abcdefghijklmnopqrst", .secret),
            ("ghp_16C7e42F292c6912E7710c838347Ae178B4a", .secret),
            ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc", .secret),
            ("Bearer eyJhbGciOiJIUzI1NiJ9.e30.x", .secret),
            ("-----BEGIN OPENSSH PRIVATE KEY-----\nabc", .secret), ("AKIAIOSFODNN7EXAMPLE", .secret)
        ]
        for (text, reason) in cases {
            XCTAssertEqual(YapClipboardSafety.skipReason(text: text), reason, String(text.prefix(40)))
        }
    }

    func testOrdinaryTextIsKept() {
        for text in [
            "Hello there", "See you at 10:30", "123", "123456789", "May 2026", "+1 (415) 555-0134",
            "4111 1111 1111 1112", "1766000000000", "pip install sk-learn-contrib", "task-12345678 is done",
            "Forgot your password?", "The secret of good bread", "token_count = 5", "meeting 10:30", "spin: 3",
            "Compass: north", "the bearer of bad news", "Shopping:\n\nmilk", "a = b", "https://example.com/reset-password?x=1",
            "👨‍👩‍👧 see you there", "नमस्ते: दुनिया", "https://example.com/a?b=1", "The hotplate is 200 degrees", "$1,500.00"
        ] {
            XCTAssertNil(YapClipboardSafety.skipReason(text: text, pasteboardTypes: ["public.utf8-plain-text"]), text)
        }
    }

    func testLabelledSecretsAreSkipped() {
        for text in [
            "password: abc123", "passcode = hunter", "DB_PASSWORD=\nsecret", "secret:\n\nvalue",
            "Password:\r\n\r\nswordfish", "Password:\u{2028}\u{2029}\u{3000}\u{A0}swordfish", "password\u{2003}:\u{85}x",
            "password:" + String(repeating: " \n", count: 5_000) + "swordfish",
            "Wi-Fi: Home\nPassword: hunter", "{\"password\": \"x\"}", "{\\\"api_key\\\":\\\"x\\\"}", "**Password**: x",
            "api_key=abcdefghijkl", "API key: abc", "x-api-key: abc", "client_secret=a", "clientSecret: a",
            "DB_PASSWORD_PROD=a", "password2=a", "dbPass=a", "pwd=a", "PIN: 12", "2FA: 12", "access_token=a",
            "Recovery code: ab-cd", "verification_code: x", "ＰＡＳＳＷＯＲＤ：abc", "pass\u{200B}word: x", "pass\u{AD}word=x",
            "password\u{FEFF}:\u{200B}x", "\u{202E}password: x", "password\u{000B}=\u{000C}x"
        ] {
            XCTAssertEqual(YapClipboardSafety.skipReason(text: text), .secret, text.debugDescription)
        }
        XCTAssertEqual(YapClipboardSafety.skipReason(text: "passcode = 1234"), .oneTimeCode)
    }

    func testBearerTokensOfAnyLengthAreSkipped() {
        for text in [
            "Bearer abcdefghijklmnop", "Authorization: bearer abc", "bearer abc", "BEARER\nabc", "Bearer\u{A0}x",
            "Bearer\u{200B}abcdefgh", "curl -H 'Bearer of-3f9'", "Bearer\u{000B}abc", "Bearer: abc"
        ] {
            XCTAssertEqual(YapClipboardSafety.skipReason(text: text), .secret, text.debugDescription)
        }
    }

    /// Taken out they join what is around them, and as a space they part it. Both are tried.
    func testWhatCannotBeSeenHidesNothing() {
        for hidden in [
            "\u{000B}", "\u{000C}", "\u{0085}", "\u{0000}", "\u{200B}", "\u{200D}", "\u{2060}", "\u{00AD}", "\u{FEFF}",
            "\u{202E}", "\u{2063}", "\u{E0020}", "\u{FE0F}"
        ] {
            let name = hidden.debugDescription
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "OTP\(hidden)482910"), .oneTimeCode, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "O\(hidden)TP 482910"), .oneTimeCode, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "48\(hidden)29\(hidden)10"), .oneTimeCode, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "4111\(hidden)111111111111"), .cardNumber, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "gh\(hidden)p_16C7e42F292c"), .secret, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "a\(hidden)sk-abc123def456"), .secret, name)
            XCTAssertEqual(YapClipboardSafety.skipReason(text: hidden), .empty, name)
            XCTAssertNil(YapClipboardSafety.skipReason(text: "Hello\(hidden)there"), name)
        }
        for space in ["\u{A0}", "\u{2003}", "\u{202F}", "\u{3000}", "\t", "\n", "\r\n", "\u{2028}"] {
            XCTAssertEqual(YapClipboardSafety.skipReason(text: "OTP\(space)482910"), .oneTimeCode, space.debugDescription)
        }
    }

    func testDigitsOfEveryScriptAreRead() {
        for value in UInt32(0x80)...0x1FFFF {
            guard let scalar = Unicode.Scalar(value), scalar.properties.numericType == .decimal,
                  let digit = scalar.properties.numericValue else { continue }
            XCTAssertEqual(YapClipboardScan.kind(of: scalar), .plain(0x30 + UInt8(digit)), String(value, radix: 16))
        }
    }

    /// Four times the text may take about four times as long, and would take sixteen if
    /// anything looked back over it. Processor time, so that a busy Mac counts for little.
    func testLongTextsTakeNoLongerThanTheirLength() {
        func seconds(_ text: String) -> Double {
            (0..<5).map { _ in
                var before = timespec(), after = timespec()
                clock_gettime(CLOCK_THREAD_CPUTIME_ID, &before)
                _ = YapClipboardSafety.skipReason(text: text)
                clock_gettime(CLOCK_THREAD_CPUTIME_ID, &after)
                return Double(after.tv_sec - before.tv_sec) + Double(after.tv_nsec - before.tv_nsec) / 1e9
            }.min() ?? 0
        }
        let most = YapClipboardSafety.maximumBytes
        for unit in ["a", "a=", "ass=", "A-A-A-A-e=", "-", "=", "\"", "a_", "a________________", "xpassword", "4111 ", "1", "bearer of ", "\u{200B}", " "] {
            // One that cannot be seen, so that both ways are tried.
            func text(_ bytes: Int) -> String {
                String(repeating: unit, count: (bytes - 5) / unit.utf8.count) + "\u{200B}=x"
            }
            XCTAssertLessThan(seconds(text(most)), seconds(text(most / 4)) * 10 + 0.001, unit.debugDescription)
        }
        XCTAssertEqual(YapClipboardSafety.skipReason(text: String(repeating: "=", count: 20_000_000)), .tooLong)
    }

    func testLuhn() {
        XCTAssertTrue(YapClipboardSafety.passesLuhn([7, 9, 9, 2, 7, 3, 9, 8, 7, 1, 3]))
        XCTAssertFalse(YapClipboardSafety.passesLuhn([7, 9, 9, 2, 7, 3, 9, 8, 7, 1, 4]))
        XCTAssertFalse(YapClipboardSafety.passesLuhn([0, 0, 0, 0]))
        XCTAssertFalse(YapClipboardSafety.passesLuhn([]))
    }

    func testLinksLoseTheirTrackingAndNothingElse() {
        let cases: [(String, String?)] = [
            ("https://example.com/a?utm_source=x&id=7&UTM_Medium=y", "https://example.com/a?id=7"),
            ("https://youtu.be/abc?si=XYZ&t=30#top", "https://youtu.be/abc?t=30#top"),
            ("https://www.instagram.com/p/1/?igsh=abc", "https://www.instagram.com/p/1/"),
            ("https://example.com/?q=a%20b%2Bc&fbclid=1&gclid=2", "https://example.com/?q=a%20b%2Bc"),
            ("https://example.com/?site=1&q=utm_source", nil), ("https://example.com/", nil),
            ("look: https://example.com/?fbclid=1", nil), ("ftp://example.com/?fbclid=1", nil), ("fbclid", nil)
        ]
        for (link, cleaned) in cases { XCTAssertEqual(YapPowerPackLinkCleaner.cleaned(link), cleaned, link) }
        let item = YapClipboardItem(text: "https://example.com/a?utm_source=x")
        XCTAssertEqual(item.cleanedURL, URL(string: "https://example.com/a"))
        XCTAssertEqual(item.text, "https://example.com/a?utm_source=x")
    }

    // MARK: - Clipboard Store

    private func capture(_ text: String, _ store: YapClipboardHistoryStore, at seconds: Double = 0) throws -> YapClipboardItem {
        guard case .saved(let item) = try store.capture(text, now: start.addingTimeInterval(seconds)) else {
            throw CocoaError(.featureUnsupported)
        }
        return item
    }

    func testClipboardPinsOrdersCapsAndClears() throws {
        let store = clipboard()
        let pinned = try capture("keep me", store)
        try store.pin(id: pinned.id, now: start)
        for index in 1...40 { _ = try capture("text \(index)", store, at: Double(index)) }
        var items = store.items(now: start)
        XCTAssertEqual(items.count, 30)
        XCTAssertEqual(items.first?.text, "keep me")
        XCTAssertEqual(items[1].text, "text 40")
        _ = try capture("text 20", store, at: 60)
        items = store.items(now: start)
        XCTAssertEqual(items[1].text, "text 20")
        XCTAssertEqual(items.count, 30)
        try store.delete(id: items[1].id, now: start)
        XCTAssertFalse(store.items(now: start).contains { $0.text == "text 20" })
        try store.clearUnpinned()
        XCTAssertEqual(store.items(now: start).map(\.text), ["keep me"])
        try store.unpin(id: pinned.id, now: start)
        XCTAssertEqual(store.items(now: start).first?.isPinned, false)
        try store.clearAll()
        XCTAssertEqual(store.items(now: start), [])
    }

    func testPinsNeverFillTheHistory() throws {
        let store = clipboard()
        for index in 0..<20 { try store.pin(id: capture("pin \(index)", store, at: Double(index)).id, now: start) }
        let extra = try capture("one more", store, at: 30)
        XCTAssertThrowsError(try store.pin(id: extra.id, now: start)) {
            XCTAssertEqual($0 as? YapClipboardHistoryError, .tooManyPinned)
        }
        XCTAssertEqual(store.items(now: start).count, 21)
    }

    func testClipboardItemsExpireButPinsDoNot() throws {
        let store = clipboard()
        XCTAssertNil(store.timeToLive)
        try store.pin(id: capture("pinned", store).id, now: start)
        _ = try capture("old", store)
        try store.setTimeToLive(3_600, now: start)
        _ = try capture("new", store, at: 3_000)
        let later = start.addingTimeInterval(3_600)
        XCTAssertEqual(store.items(now: later).map(\.text), ["pinned", "new"])
        try store.removeExpired(now: later)
        XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("old"))
    }

    func testPrivacyLockHidesTheClipboard() throws {
        let store = clipboard()
        let item = try capture("private words", store)
        lock.isOn = true
        XCTAssertEqual(store.items(now: start), [])
        XCTAssertEqual(try store.capture("more", now: start), .privacyLocked)
        XCTAssertThrowsError(try store.pin(id: item.id, now: start))
        lock.isOn = false
        XCTAssertEqual(store.items(now: start).map(\.text), ["private words"])
        XCTAssertFalse("\(item) \(String(reflecting: item))".contains("private"))
        var dumped = ""
        dump(item, to: &dumped)
        XCTAssertFalse(dumped.contains("private"))
    }

    func testSkippedTextNeverReachesTheDisk() throws {
        let store = clipboard()
        XCTAssertEqual(try store.capture("4111 1111 1111 1111", now: start), .skipped(.cardNumber))
        XCTAssertEqual(
            try store.capture("hunter2", pasteboardTypes: ["org.nspasteboard.ConcealedType"], now: start),
            .skipped(.concealed)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testAnUnreadableHistoryIsNotOverwritten() throws {
        let store = clipboard()
        // A folder where the file belongs: there, and not to be read.
        try FileManager.default.createDirectory(at: store.fileURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.capture("hello", now: start)) {
            XCTAssertEqual($0 as? YapClipboardHistoryError, .storage(.unreadable))
        }
        XCTAssertEqual(store.items(now: start), [])
    }

    func testDrawerFilesAreProtectedOrNotKept() throws {
        XCTAssertThrowsError(try clipboard(Self.refusing).capture("hello", now: start)) {
            XCTAssertEqual($0 as? YapClipboardHistoryError, .storage(.notSaved))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipboard().fileURL.path))
        XCTAssertThrowsError(try stickers(Self.refusing).addImage(Self.png(8, 8)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stickers().directory.path), [])

        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
        let type = try FileManager.default.attributesOfItem(atPath: folder.path)[.protectionKey]
        try XCTSkipIf(type == nil, "this Mac's disk has no protection classes")
        let store = clipboard(.disk)
        _ = try store.capture("hello", now: start)
        let sticker = try stickers(.disk).addImage(Self.png(8, 8))
        for url in [store.fileURL, stickers().directory.appendingPathComponent(try XCTUnwrap(sticker.imageFilename))] {
            XCTAssertEqual(
                try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType,
                .completeUnlessOpen
            )
        }
    }

    // MARK: - Stickers

    private static func png(_ width: Int, _ height: Int, padding: Int = 0) -> Data {
        func big(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(value >> $0 & 0xFF) } }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8)
            + big(width) + big(height) + [8, 6, 0, 0, 0]) + Data(count: padding)
    }

    func testStickerImagesAreCheckedBeforeTheyAreKept() throws {
        XCTAssertEqual(
            YapStickerImageInfo.read(Self.png(320, 200)),
            YapStickerImageInfo(format: .png, pixelWidth: 320, pixelHeight: 200)
        )
        let gif = Data(Array("GIF89a".utf8) + [0x40, 0x01, 0xC8, 0x00])
        XCTAssertEqual(YapStickerImageInfo.read(gif), YapStickerImageInfo(format: .gif, pixelWidth: 320, pixelHeight: 200))
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC0, 0, 17, 8, 0, 200, 1, 64])
        XCTAssertEqual(YapStickerImageInfo.read(jpeg), YapStickerImageInfo(format: .jpeg, pixelWidth: 320, pixelHeight: 200))
        let webp = Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBPVP8X".utf8) + [10, 0, 0, 0, 0, 0, 0, 0]
            + [0x3F, 0x01, 0, 0xC7, 0, 0])
        XCTAssertEqual(YapStickerImageInfo.read(webp), YapStickerImageInfo(format: .webp, pixelWidth: 320, pixelHeight: 200))
        for whole in [Self.png(320, 200), gif, jpeg, webp] {
            for length in 0..<whole.count { _ = YapStickerImageInfo.read(whole.prefix(length)) }
            // A slice does not begin at 0.
            XCTAssertEqual(YapStickerImageInfo.read((Data([1, 2]) + whole).dropFirst(2)), YapStickerImageInfo.read(whole))
        }

        let store = stickers()
        XCTAssertThrowsError(try store.addImage(Data("<svg/>".utf8))) {
            XCTAssertEqual($0 as? YapCustomStickerError, .unsupportedImage)
        }
        XCTAssertThrowsError(try store.addImage(Self.png(20_000, 10))) {
            XCTAssertEqual($0 as? YapCustomStickerError, .imageDimensionsTooLarge(width: 20_000, height: 10))
        }
        let heavy = Self.png(8, 8, padding: YapCustomStickerStore.maximumImageBytes)
        XCTAssertThrowsError(try store.addImage(heavy)) {
            XCTAssertEqual($0 as? YapCustomStickerError, .imageTooLarge(bytes: heavy.count))
        }
        XCTAssertEqual(store.stickers(), [])
    }

    func testStickersAreAddedMovedAndDeleted() throws {
        let store = stickers()
        let picture = try store.addImage(Self.png(8, 8), label: " Cat ")
        let hello = try store.addText("  hello ")
        let bye = try store.addText("bye")
        XCTAssertEqual(store.stickers().map(\.id), [bye.id, hello.id, picture.id])
        XCTAssertEqual(hello.text, "hello")
        XCTAssertEqual(picture.label, "Cat")
        XCTAssertEqual(store.imageData(for: picture), Self.png(8, 8))
        try store.move(id: picture.id, to: 0)
        XCTAssertEqual(store.stickers().map(\.id), [picture.id, bye.id, hello.id])
        try store.reorder([hello.id, UUID(), picture.id])
        XCTAssertEqual(store.stickers().map(\.id), [hello.id, picture.id, bye.id])
        XCTAssertEqual(try store.addText("bye").id, bye.id)
        XCTAssertEqual(store.stickers().count, 3)
        try store.delete(id: picture.id)
        XCTAssertNil(store.imageData(for: picture))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: store.directory.path)), [".lock", "stickers.json"])
        XCTAssertThrowsError(try store.addText(" "))
        XCTAssertThrowsError(try store.addText(String(repeating: "a", count: 281)))
        XCTAssertThrowsError(try store.addText("e" + String(repeating: "\u{301}", count: 2_000)))
        for index in 0..<(YapCustomStickerStore.maximumCount - 2) { try store.addText("s\(index)") }
        XCTAssertThrowsError(try store.addText("too many")) { XCTAssertEqual($0 as? YapCustomStickerError, .full) }
        try store.deleteAll()
        XCTAssertEqual(store.stickers(), [])
    }

    func testPrivacyLockHidesStickers() throws {
        let store = stickers()
        let picture = try store.addImage(Self.png(8, 8))
        lock.isOn = true
        XCTAssertEqual(store.stickers(), [])
        XCTAssertNil(store.imageData(for: picture))
        XCTAssertThrowsError(try store.addText("hi")) { XCTAssertEqual($0 as? YapCustomStickerError, .privacyLocked) }
        XCTAssertThrowsError(try store.delete(id: picture.id))
        lock.isOn = false
        XCTAssertEqual(store.stickers().count, 1)
    }

    // MARK: - Dictation Feed

    private func dictation(_ text: String, source: YapDictationSource = .keyboard, at seconds: Double = 0) -> YapDictationItem {
        YapDictationItem(rawText: text, formattedText: text, createdAt: start.addingTimeInterval(seconds), source: source)
    }

    func testTheFeedListsBothDevicesAndSnippetsWithinItsCap() {
        let spoken = (0..<40).map { dictation("words \($0)", source: $0.isMultiple(of: 2) ? .mac : .keyboard, at: Double($0)) }
        let snippets = (0..<12).map { YapSnippet(label: "S\($0)", trigger: "t", expansion: "e\($0)", isDeleted: $0 == 0) }
        let feed = YapKeyboardDictationFeed.make(
            dictations: spoken, snippets: snippets, macName: "Studio", isPrivacyLocked: false, limit: 1_000
        )
        XCTAssertEqual(feed.items.count, 25)
        XCTAssertEqual(feed.snippets.count, 8)
        XCTAssertEqual(feed.dictations.first?.text, "words 39")
        XCTAssertEqual(feed.dictations[0].origin, .thisPhone)
        XCTAssertEqual(feed.dictations[1].origin, .pairedMac)
        XCTAssertEqual(feed.dictations[1].title, "Studio")
        XCTAssertFalse(feed.snippets.contains { $0.title == "S0" })
        XCTAssertEqual(Set(feed.items.map(\.id)).count, 25)
    }

    func testFeedPreviewsAreCutAndTheTextIsNot() throws {
        let long = String(repeating: "word \n ", count: 500)
        let feed = YapKeyboardDictationFeed.make(dictations: [dictation(long), dictation("  ")], isPrivacyLocked: false)
        XCTAssertEqual(feed.items.count, 1)
        let item = try XCTUnwrap(feed.items.first)
        XCTAssertEqual(item.text, long)
        XCTAssertLessThanOrEqual(item.preview.count, 121)
        XCTAssertTrue(item.preview.hasPrefix("word word"))
        XCTAssertTrue(item.preview.hasSuffix("…"))
        XCTAssertFalse(item.preview.contains("\n"))
        XCTAssertFalse("\(item) \(String(reflecting: item)) \(feed)".contains("word"))
    }

    func testPrivacyLockEmptiesTheFeed() {
        XCTAssertTrue(YapKeyboardDictationFeed.make(dictations: [dictation("secret")], isPrivacyLocked: true).isEmpty)
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: folder.lastPathComponent),
            enableDarwinNotifications: false
        )
        defer { UserDefaults().removePersistentDomain(forName: folder.lastPathComponent) }
        store.saveHistory([dictation("from the phone"), dictation("from the Mac", source: .mac)])
        XCTAssertEqual(YapKeyboardDictationFeed.load(from: store).dictations.count, 2)
        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        XCTAssertEqual(YapKeyboardDictationFeed.load(from: store), .empty)
        XCTAssertEqual(YapClipboardHistoryStore(store: store).items(), [])
        XCTAssertEqual(YapCustomStickerStore(store: store).stickers(), [])
    }

    // MARK: - Glide Trail

    /// A finger going right and down in a curve, at 120 Hz.
    private func feed(_ trail: YapGlideTrailGeometry, count: Int = 20, step: CGFloat = 8) -> TimeInterval {
        for index in 0..<count {
            let x = CGFloat(index) * step
            trail.append(CGPoint(x: 20 + x, y: 60 + 20 * sin(x / 40)), at: Double(index) / 120)
        }
        return Double(count - 1) / 120
    }

    private func assertSound(_ trail: YapGlideTrailGeometry, _ label: String) {
        for node in trail.nodes + trail.marks.map(\.node) {
            XCTAssertTrue(node.center.x.isFinite && node.center.y.isFinite, label)
            XCTAssertTrue(node.halfWidth.isFinite && node.halfWidth >= 0 && node.halfWidth < 12, label)
            XCTAssertTrue((0...1).contains(node.alpha) && (0...1).contains(node.speed), label)
            XCTAssertTrue((0...1).contains(node.progress), label)
        }
        for point in trail.outline + trail.core { XCTAssertTrue(point.x.isFinite && point.y.isFinite, label) }
    }

    func testEveryShapeMakesATrail() throws {
        for shape in YapGlideTrailShape.allCases {
            for width in YapGlideTrailWidth.allCases {
                let trail = YapGlideTrailGeometry()
                let label = "\(shape) \(width)"
                let now = feed(trail)
                trail.update(style: YapGlideTrailStyle(shape: shape, width: width), now: now)
                assertSound(trail, label)
                XCTAssertEqual(trail.outline.isEmpty, !shape.isContinuous, label)
                if !shape.hasMarks { XCTAssertTrue(trail.marks.isEmpty, label) }
                // Beside an outline there may be none on a path as short as this.
                if !shape.isContinuous { XCTAssertFalse(trail.marks.isEmpty, label) }
                XCTAssertEqual(trail.core.isEmpty, shape.coreKind == .none, label)
                XCTAssertTrue(shape.isContinuous || shape.hasMarks, label)
                let head = try XCTUnwrap(trail.nodes.last)
                XCTAssertEqual(head.center.x, 172, accuracy: 0.01, label)
                XCTAssertEqual(head.alpha, 1, label)
                XCTAssertGreaterThan(head.halfWidth, trail.nodes[0].halfWidth, label)
                XCTAssertGreaterThan(head.alpha, trail.nodes[0].alpha, label)
                XCTAssertTrue(trail.bounds.contains(head.center), label)
            }
        }
    }

    func testEmptySinglePointAndBadPoints() {
        for shape in YapGlideTrailShape.allCases {
            let style = YapGlideTrailStyle(shape: shape)
            let trail = YapGlideTrailGeometry()
            trail.update(style: style, now: 0)
            XCTAssertTrue(trail.nodes.isEmpty && trail.outline.isEmpty && trail.marks.isEmpty && trail.bounds.isNull)
            for bad in [CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: 0, y: CGFloat.infinity), CGPoint(x: 1e300, y: 0)] {
                trail.append(bad, at: 0)
            }
            trail.append(.zero, at: .nan)
            XCTAssertTrue(trail.isEmpty)

            trail.append(CGPoint(x: 10, y: 10), at: 1)
            trail.append(CGPoint(x: 10, y: 10), at: 1.01)
            trail.append(CGPoint(x: CGFloat.nan, y: 10), at: 1.02)
            trail.append(CGPoint(x: 50, y: 10), at: 0.5)
            trail.update(style: style, now: .nan)
            XCTAssertEqual(trail.nodes.count, 1)
            XCTAssertTrue(trail.bounds.contains(CGPoint(x: 10, y: 10)))
            assertSound(trail, "\(shape)")

            // Straight back over itself, all at one time.
            for x in [10, 60, 10, 60] { trail.append(CGPoint(x: x, y: 10), at: 2) }
            trail.update(style: style, now: 2)
            assertSound(trail, "\(shape)")
            trail.reset()
            XCTAssertTrue(trail.isEmpty && trail.nodes.isEmpty)
        }
    }

    func testTheTailCatchesUpWithARestingFinger() {
        let trail = YapGlideTrailGeometry()
        let now = feed(trail)
        trail.update(style: .default, now: now)
        let whole = trail.bounds.width
        trail.update(style: .default, now: now + 0.08)
        XCTAssertLessThan(trail.bounds.width, whole)
        trail.update(style: .default, now: now + 1)
        XCTAssertEqual(trail.nodes.count, 1)
        XCTAssertEqual(trail.bounds.width, 9, accuracy: 0.01)
    }

    func testInkIsFinerWhereTheFingerIsFast() throws {
        func head(step: CGFloat) throws -> CGFloat {
            let trail = YapGlideTrailGeometry()
            let now = feed(trail, step: step)
            trail.update(style: YapGlideTrailStyle(shape: .ink), now: now)
            return try XCTUnwrap(trail.nodes.last).halfWidth
        }
        XCTAssertGreaterThan(try head(step: 1), try head(step: 14) * 1.5)
    }

    func testAFrameMakesNoNewStorage() {
        let trail = YapGlideTrailGeometry()
        let before = trail.capacities
        for shape in YapGlideTrailShape.allCases {
            for index in 0..<2_000 {
                let t = Double(index) / 480
                // Long, fast sweeps: more path than any keyboard gets.
                trail.append(CGPoint(x: 400 * sin(t * 40), y: 300 * cos(t * 31)), at: t)
                if index.isMultiple(of: 4) { trail.update(style: YapGlideTrailStyle(shape: shape), now: t) }
            }
            XCTAssertLessThanOrEqual(trail.nodes.count, YapGlideTrailGeometry.maximumNodes + 2)
            XCTAssertLessThanOrEqual(trail.marks.count, YapGlideTrailGeometry.maximumMarks)
            trail.reset()
        }
        XCTAssertEqual(trail.capacities, before)
    }

    func testTrailColorsAreStoredAndSeenOnTheKeys() throws {
        for color in YapGlideTrailColor.presets + [.custom(hex: 0x00FF7F)] {
            let style = YapGlideTrailStyle(shape: .laser, color: color, width: .bold)
            XCTAssertEqual(try JSONDecoder().decode(YapGlideTrailStyle.self, from: JSONEncoder().encode(style)), style)
            for cap in [YapThemeColor.white, YapThemeColor(0x1C1C1E), YapThemeColor(0x8A8A8A)] {
                let palette = YapGlideTrailPalette(color: color, accent: YapThemeColor(0xFF6B2C), cap: cap, isDark: cap != .white)
                for ink in palette.ramp { XCTAssertGreaterThanOrEqual(ink.contrast(against: cap), 3, color.title) }
                XCTAssertEqual(palette.ramp.count, color.variation == .none ? 1 : 32)
            }
        }
        let odd = Data(#"{"shape":"tinsel","color":"plasma","width":"bold"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(YapGlideTrailStyle.self, from: odd), YapGlideTrailStyle(width: .bold))

        let trail = YapGlideTrailGeometry()
        let now = feed(trail)
        trail.update(style: .default, now: now)
        let ember = YapGlideTrailPalette(color: .ember, accent: .black, cap: .white, isDark: false)
        XCTAssertEqual(ember.index(for: trail.nodes[0]), 0)
        XCTAssertEqual(ember.index(for: try XCTUnwrap(trail.nodes.last)), 31)
    }

    // MARK: - Haptics

    func testHapticProfiles() {
        XCTAssertEqual(YapPowerPackHapticProfile.defaultProfile, .crisp)
        let roles: [YapKeyRole] = [.character, .shift, .delete, .layerToggle(target: .numbers), .globe, .mic, .space, .return]
        for event in YapKeyboardHapticEvent.allCases {
            for role in roles + [.blank] {
                XCTAssertNil(YapPowerPackHapticProfile.off.haptic(for: role, event: event))
                for profile in YapPowerPackHapticProfile.allCases {
                    let haptic = profile.haptic(for: role, event: event)
                    XCTAssertEqual(haptic, profile.haptic(for: role, event: event))
                    if role == .blank { XCTAssertNil(haptic) }
                    if let haptic { XCTAssertTrue(haptic.intensity > 0 && haptic.intensity <= 1) }
                }
            }
        }
        for profile in [YapPowerPackHapticProfile.whisper, .crisp, .mechanical] {
            for role in roles { XCTAssertNotNil(profile.haptic(for: role, event: .keyDown)) }
            XCTAssertNotEqual(
                profile.haptic(for: .space, event: .trackpadWordBoundary), profile.haptic(for: .space, event: .trackpadCharacter)
            )
            XCTAssertNil(profile.haptic(for: .character, event: .trackpadWordBoundary))
        }
    }

    func testTrackpadDetentsFallAtTheEndsOfWords() {
        func event(_ passed: String, _ beyond: Character?, forward: Bool = true) -> YapKeyboardHapticEvent? {
            YapTrackpadDetents.event(passed: passed, beyond: beyond, movesForward: forward)
        }
        XCTAssertNil(event("", "a"))
        XCTAssertEqual(event("h", "e"), .trackpadCharacter)
        XCTAssertEqual(event("o", " "), .trackpadWordBoundary)
        XCTAssertEqual(event("o", nil), .trackpadWordBoundary)
        XCTAssertEqual(event(" ", "w"), .trackpadCharacter)
        XCTAssertEqual(event("lo wo", "r"), .trackpadWordBoundary)
        XCTAssertEqual(event("w", " ", forward: false), .trackpadWordBoundary)
        XCTAssertEqual(event("don't", "s"), .trackpadCharacter)
    }

    // MARK: - Ergonomics

    func testOneHandedGeometry() throws {
        let size = CGSize(width: 402, height: 260)
        for mode in [YapOneHandedMode.left, .right] {
            let layout = YapOneHandedLayout.resolve(mode: mode, size: size)
            let strip = try XCTUnwrap(layout.stripFrame)
            XCTAssertEqual(layout.keyboardFrame.width, 402 * 0.82, accuracy: 0.34)
            XCTAssertEqual(layout.keyboardFrame.width + strip.width, 402, accuracy: 0.001)
            XCTAssertEqual(layout.keyboardFrame.minX, mode == .left ? 0 : strip.width, accuracy: 0.001)
            XCTAssertEqual(strip.minX, mode == .left ? layout.keyboardFrame.maxX : 0, accuracy: 0.001)
            let handle = try XCTUnwrap(layout.swapHandleFrame)
            let expand = try XCTUnwrap(layout.expandFrame)
            XCTAssertTrue(strip.contains(handle) && strip.insetBy(dx: -0.01, dy: -0.01).contains(expand))
            XCTAssertFalse(handle.intersects(expand))
            XCTAssertGreaterThanOrEqual(min(handle.width, handle.height, expand.height), 44)
            XCTAssertEqual(layout.keyboardPoint(layout.keyboardFrame.origin), .zero)
        }
        XCTAssertEqual(YapOneHandedLayout.resolve(mode: .off, size: size).keyboardFrame, CGRect(origin: .zero, size: size))
        XCTAssertEqual(YapOneHandedLayout.resolve(mode: .left, size: size, isCompactLandscape: true).mode, .off)
        XCTAssertEqual(YapOneHandedLayout.resolve(mode: .left, size: CGSize(width: CGFloat.nan, height: 9)).mode, .off)
        XCTAssertEqual(YapOneHandedMode.left.swapped, .right)
    }

    func testHeightPresetsAndTheNumberRow() {
        let metrics = YapKeyboardMetrics.resolve(availableWidth: 402, isCompactLandscape: false)
        XCTAssertEqual(YapKeyboardHeightPreset.standard.applied(to: metrics), metrics)
        XCTAssertLessThan(YapKeyboardHeightPreset.compact.applied(to: metrics).naturalHeight, metrics.naturalHeight)
        XCTAssertGreaterThan(YapKeyboardHeightPreset.tall.applied(to: metrics).naturalHeight, metrics.naturalHeight)
        let landscape = YapKeyboardMetrics.resolve(availableWidth: 800, isCompactLandscape: true)
        XCTAssertEqual(YapKeyboardHeightPreset.tall.applied(to: landscape), landscape)

        let frames = YapKeyboardNumberRow.keyFrames(metrics: metrics, width: 402, top: 31)
        let letters = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 402)).keys(inRow: 0)
        XCTAssertEqual(frames.count, 10)
        for (frame, letter) in zip(frames, letters) {
            XCTAssertEqual(frame.minX, letter.visualFrame.minX, accuracy: 0.01)
            XCTAssertEqual(frame.width, letter.visualFrame.width, accuracy: 0.01)
        }
        XCTAssertEqual(YapKeyboardNumberRow.heightDelta(metrics), frames[0].height + metrics.rowGap)
        func shown(_ type: YapKeyboardType, _ layer: YapKeyboardLayer = .letters, landscape: Bool = false) -> Bool {
            YapKeyboardNumberRow.isShown(isEnabled: true, keyboardType: type, layer: layer, isCompactLandscape: landscape)
        }
        XCTAssertTrue(shown(.default))
        XCTAssertFalse(shown(.numberPad) || shown(.default, .numbers) || shown(.default, landscape: true))
    }

    func testDockBlend() throws {
        XCTAssertTrue(YapKeyboardDockBlend().blendWithBottomDock)
        XCTAssertTrue(try JSONDecoder().decode(YapKeyboardDockBlend.self, from: Data("{}".utf8)).blendWithBottomDock)
        for height in [CGFloat(40), 260, 400] {
            let stops = YapKeyboardDockBlend().stops(keyboardHeight: height)
            XCTAssertEqual(stops.first, .init(location: 0, opacity: 1))
            XCTAssertEqual(stops.last, .init(location: 1, opacity: 0))
            for (a, b) in zip(stops, stops.dropFirst()) {
                XCTAssertLessThan(a.location, b.location)
                XCTAssertGreaterThanOrEqual(a.opacity, b.opacity)
            }
        }
        for stops in [
            YapKeyboardDockBlend(blendWithBottomDock: false).stops(keyboardHeight: 260),
            YapKeyboardDockBlend().stops(keyboardHeight: .nan), YapKeyboardDockBlend().stops(keyboardHeight: 0)
        ] { XCTAssertEqual(stops.map(\.opacity), [1, 1]) }
    }

    func testErgonomicsDecodeWithoutLosingWhatCanBeRead() throws {
        let odd = Data(#"{"oneHandedMode":"left","heightPreset":"huge","showsNumberRow":true}"#.utf8)
        let decoded = try JSONDecoder().decode(YapKeyboardErgonomics.self, from: odd)
        XCTAssertEqual(decoded, YapKeyboardErgonomics(oneHandedMode: .left, showsNumberRow: true))
    }

    func testPowerPackPreferencesAreSaved() throws {
        let odd = Data(#"{"ergonomics":"buzz","hapticProfile":"whisper","savedEmail":"me@example.com"}"#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(YapKeyboardPowerPackPreferences.self, from: odd),
            YapKeyboardPowerPackPreferences(savedEmail: "me@example.com")
        )
        try? YapFileProtector.disk.protect(folder)
        try XCTSkipIf(!YapFileProtector.disk.isProtected(folder), "this Mac's disk has no protection classes")
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: folder.lastPathComponent),
            enableDarwinNotifications: false
        )
        XCTAssertEqual(store.loadKeyboardPowerPackPreferences(), .default)
        let saved = try store.updateKeyboardPowerPackPreferences {
            $0.glideTrail.color = .custom(hex: 0x123456)
            $0.ergonomics.oneHandedMode = .right
        }
        XCTAssertEqual(store.loadKeyboardPowerPackPreferences(), saved)
    }

    // MARK: - Flick

    func testFlickSymbols() {
        for (letters, symbols) in [("qwertyuiop", "1234567890"), ("asdfghjkl", "@#$&*()'\""), ("zxcvbnm", "!?/:;-+")] {
            for (letter, symbol) in zip(letters, symbols) {
                XCTAssertEqual(YapKeyFlickMap.symbol(for: String(letter)), String(symbol))
                XCTAssertEqual(YapKeyFlickMap.symbol(for: letter.uppercased()), String(symbol))
            }
        }
        XCTAssertNil(YapKeyFlickMap.symbol(for: "1"))
        XCTAssertNil(YapKeyFlickMap.symbol(for: " "))
    }

    func testAFlickIsDownAndNotSideways() {
        XCTAssertTrue(YapKeyFlickRecognizer.isFlickDown(dx: 0, dy: 18))
        XCTAssertFalse(YapKeyFlickRecognizer.isFlickDown(dx: 0, dy: 17.9))
        XCTAssertFalse(YapKeyFlickRecognizer.isFlickDown(dx: 0, dy: -30))
        XCTAssertFalse(YapKeyFlickRecognizer.isFlickDown(dx: 60, dy: 5))
        XCTAssertFalse(YapKeyFlickRecognizer.isFlickDown(dx: .nan, dy: 30))
        for degrees in stride(from: CGFloat(-90), through: 90, by: 1) where abs(abs(degrees) - 35) > 0.5 {
            let angle = degrees * .pi / 180
            XCTAssertEqual(
                YapKeyFlickRecognizer.isFlickDown(dx: 40 * sin(angle), dy: 40 * cos(angle)),
                abs(degrees) < 35 && 40 * cos(angle) >= 18, "\(degrees)"
            )
        }
    }

    func testAGlideIsNeverAFlick() {
        var glide = YapKeyFlickRecognizer(origin: .zero)
        glide.move(to: CGPoint(x: 12, y: 2))
        XCTAssertEqual(glide.move(to: CGPoint(x: 0, y: 40)), .failed)

        var flick = YapKeyFlickRecognizer(origin: .zero, maximumTravel: 54)
        XCTAssertEqual(flick.move(to: CGPoint(x: 4, y: 1)), .tracking(progress: 0))
        XCTAssertEqual(flick.move(to: CGPoint(x: 1, y: 9)), .tracking(progress: 0.5))
        XCTAssertEqual(flick.move(to: CGPoint(x: 2, y: 30)), .recognized)
        // Taken back, or on into the next row.
        XCTAssertEqual(flick.move(to: CGPoint(x: 0, y: 3)), .tracking(progress: 0))
        XCTAssertEqual(flick.move(to: CGPoint(x: 0, y: 60)), .failed)
    }

    // MARK: - Fields

    func testFieldSpecs() throws {
        let email = YapFieldContextSpec.resolve(keyboardType: .emailAddress, savedEmail: " me@example.com ")
        XCTAssertEqual(email.kind, .email)
        XCTAssertEqual(email.bottomRowKeys, ["@", ".", ".com"])
        XCTAssertEqual(email.chips, [.init(role: .savedEmail, text: "me@example.com")])
        XCTAssertEqual(YapFieldContextSpec.resolve(keyboardType: .default, contentKind: .emailAddress).kind, .email)
        for bad in ["me", "me@", "@example.com", "me@example", "a b@c.de"] {
            XCTAssertEqual(YapFieldContextSpec.resolve(keyboardType: .emailAddress, savedEmail: bad).chips, [], bad)
        }
        let locked = YapFieldContextSpec.resolve(
            keyboardType: .emailAddress, savedEmail: "me@example.com", isPrivacyLocked: true
        )
        XCTAssertEqual(locked.chips, [])
        XCTAssertFalse(locked.allowsPersonalDrawers)
        for type in [YapKeyboardType.URL, .webSearch] {
            XCTAssertEqual(YapFieldContextSpec.resolve(keyboardType: type).bottomRowKeys, ["/", ".", ".com"])
        }
        XCTAssertEqual(YapFieldContextSpec.resolve(keyboardType: .default).bottomRowKeys, [])
        XCTAssertTrue(YapFieldContextSpec.resolve(keyboardType: .default).allowsPersonalDrawers)

        let corners: [(YapKeyboardType, YapNumpadGrid.Key)] = [
            (.numberPad, .blank), (.decimalPad, .decimalSeparator(",")), (.phonePad, .phoneSymbols)
        ]
        for (type, corner) in corners {
            let grid = try XCTUnwrap(YapFieldContextSpec.resolve(keyboardType: type, decimalSeparator: ",").numpad)
            XCTAssertEqual(grid.rows.map(\.count), [3, 3, 3, 3])
            XCTAssertEqual(grid.rows[3], [corner, .digit("0"), .delete])
            let area = CGRect(x: 4, y: 30, width: 390, height: 220)
            let frames = grid.frames(in: area, spacing: 6).flatMap { $0 }
            XCTAssertEqual(frames.count, 12)
            XCTAssertEqual(try XCTUnwrap(frames.last).maxX, area.maxX, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(frames.last).maxY, area.maxY, accuracy: 0.01)
            XCTAssertEqual(grid.frames(in: .zero, spacing: 6), [])
        }
        for (raw, kind) in [("one-time-code", YapTextContentKind.oneTimeCode), ("password", .password), ("cc-number", .creditCardNumber)] {
            XCTAssertEqual(YapTextContentKind(uiTextContentTypeRawValue: raw), kind)
            XCTAssertFalse(YapFieldContextSpec.resolve(keyboardType: .default, contentKind: kind).allowsPersonalDrawers)
        }
        XCTAssertNil(YapTextContentKind(uiTextContentTypeRawValue: nil))
    }

    // MARK: - Sources

    func testThePowerPackImportsNothingElseAndLogsNothing() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/YapCore/Keyboard/PowerPack").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        XCTAssertGreaterThan(files.count, 10)
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                if line.hasPrefix("import ") || (line.hasPrefix("@") && line.contains(" import ")) {
                    XCTAssertTrue(["import Foundation", "import CoreGraphics"].contains(line), "\(file.lastPathComponent): \(line)")
                }
                for call in ["print(", "NSLog(", "os_log(", "Logger(", "YapDiagnosticLog"] {
                    XCTAssertFalse(line.contains(call), "\(file.lastPathComponent): \(line)")
                }
            }
        }
    }
}

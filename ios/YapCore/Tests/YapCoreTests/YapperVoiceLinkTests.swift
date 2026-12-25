import CryptoKit
import Foundation
import XCTest
@testable import YapCore
import YapMesh

/// Who in People & Voices is which contact: kept in the contact book, which goes sealed to the user's own
/// devices, and in nothing that is kept or sent of a voice. And who may be which contact, by their names.
/// With them: the one setting for who can find a device, and the say-so it never gives by itself.
final class YapperVoiceLinkTests: XCTestCase {
    private final class MemoryFile: YapperFileStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Data?
        var data: Data? { lock.withLock { kept } }
        func read() throws -> Data? { lock.withLock { kept } }
        func write(_ data: Data) throws { lock.withLock { kept = data } }
        func remove() throws { lock.withLock { kept = nil } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1_800_000_000
        var now: Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }
        func pass(_ more: TimeInterval) { lock.withLock { seconds += more } }
    }

    private func person(_ name: String) throws -> (root: YapperRoot, card: YapperCard, share: YapperShare) {
        let root = YapperRoot(), card = try YapperCard(root: root, name: name, tagline: "", color: 1, monogram: "", revision: 1)
        return (root, card, YapperShare(card: card))
    }

    private func contact(_ name: String, in book: inout YapperBook) throws -> YapperContact {
        try book.take(person(name).share, trust: .scannedInPerson, you: nil, now: Date(timeIntervalSince1970: 1_800_000_000)).contact
    }

    private let voice = "4E2B9E0C-2B8E-4B8F-9D0A-5B1E7B1C2D3E"
    private let other = "9A1C7D55-0E1F-4C63-8E0B-6C2F8C2D3E4F"

    // MARK: - The id

    func testTheIDOfAVoiceIsTheOneItsProfileHas() {
        for raw in ["Maya Rao", "maya rao", "MAYA", "id-00000000000000ab", voice, voice.lowercased(), "id-xyz", "Ünïcödé 牛", "a"] {
            XCTAssertEqual(YapperVoiceLink.id(raw), YapVoiceprintProfile.opaqueID(raw), raw)
        }
        // A name never goes into the book as it is.
        XCTAssertFalse(YapperVoiceLink(ids: ["Maya Rao"], revision: 1).ids.contains { $0.localizedCaseInsensitiveContains("maya") })
        XCTAssertEqual(YapperVoiceLink.id("Maya Rao"), YapperVoiceLink.id("maya rao"))
    }

    func testALinkHasAtMostEightIDsEachOnce() throws {
        let many = (0..<20).map { "voice \($0)" }
        let link = YapperVoiceLink(ids: [voice, voice, ""] + many, revision: 3)
        XCTAssertEqual(link.ids.count, YapperVoiceLink.idLimit)
        XCTAssertEqual(link.ids.first, voice, "the voice's own first")
        XCTAssertEqual(Set(link.ids).count, link.ids.count)
        // What another device sends is held to the same.
        let sent = try JSONSerialization.data(withJSONObject: ["ids": [voice, voice] + many, "revision": 3])
        XCTAssertEqual(try JSONDecoder().decode(YapperVoiceLink.self, from: sent), link)
        XCTAssertFalse(YapperVoiceLink(ids: [], revision: 1).isLinked)
    }

    // MARK: - The book

    func testAContactWithoutALinkIsWrittenAsBefore() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plain = try encoder.encode(maya)
        XCTAssertNil(String(decoding: plain, as: UTF8.self).range(of: "voice"), "nothing is said of a link there is none of")
        XCTAssertEqual(
            Set((try JSONSerialization.jsonObject(with: plain) as? [String: Any] ?? [:]).keys), ["addedAt", "card", "changedAt", "formerKeys", "trust"])
        // One from a Yap that knows no links is read, and written again as it was.
        let back = try JSONDecoder().decode(YapperContact.self, from: plain)
        XCTAssertNil(back.voice)
        XCTAssertEqual(try encoder.encode(back), plain)
        // And the digest two devices compare is the one from before.
        let before = try book.canonical()
        try book.setVoice([voice], maya.id)
        XCTAssertNotEqual(try book.canonical(), before)
        XCTAssertTrue(String(decoding: try encoder.encode(try XCTUnwrap(book.contact(maya.id))), as: UTF8.self).contains("\"voice\""))
    }

    func testALinkMadeOnOneDeviceArrivesOnTheOther() throws {
        var phone = YapperBook()
        let maya = try contact("Maya Rao", in: &phone)
        var mac = phone
        try phone.setVoice([voice, "legacy maya"], maya.id, now: Date(timeIntervalSince1970: 1_800_000_100))
        mac.merge(phone, you: nil)
        XCTAssertEqual(mac.contact(maya.id)?.voice?.ids, [voice, YapperVoiceLink.id("legacy maya")])
        XCTAssertEqual(mac.contact(maya.id)?.voice, phone.contact(maya.id)?.voice)
        // Whichever is asked first.
        var again = phone
        again.merge(mac, you: nil)
        XCTAssertEqual(try again.canonical(), try mac.canonical())
        // The voice that goes by one of those ids on the Mac is theirs there.
        let plan = mac.voiceLinks(for: [
            YapperLinkedVoice(key: "legacy maya", ids: ["legacy maya"], linked: nil), YapperLinkedVoice(key: other, ids: [other], linked: nil),
        ])
        XCTAssertEqual(plan.link, ["legacy maya": maya.id])
        XCTAssertTrue(plan.unlink.isEmpty)
        XCTAssertTrue(plan.publish.isEmpty)
    }

    func testAnUnlinkWinsOverAnOlderLinkAndALaterLinkOverAnUnlink() throws {
        var phone = YapperBook()
        let maya = try contact("Maya Rao", in: &phone)
        try phone.setVoice([voice], maya.id, now: Date(timeIntervalSince1970: 1_800_000_100))
        var mac = phone
        try mac.setVoice([], maya.id, now: Date(timeIntervalSince1970: 1_800_000_200))
        XCTAssertEqual(mac.contact(maya.id)?.voice?.ids, [])
        // The phone still says linked, and hears otherwise.
        phone.merge(mac, you: nil)
        XCTAssertEqual(phone.contact(maya.id)?.voice?.isLinked, false)
        // The other way round, the same.
        var stale = YapperBook()
        stale.merge(mac, you: nil)
        var older = mac
        try older.setVoice([voice], maya.id, now: Date(timeIntervalSince1970: 1_800_000_050))
        XCTAssertGreaterThan(try XCTUnwrap(older.contact(maya.id)?.voice?.revision), try XCTUnwrap(mac.contact(maya.id)?.voice?.revision), "a clock that is behind still counts up")
        // And who was linked to them on a device is not any more.
        let plan = phone.voiceLinks(for: [YapperLinkedVoice(key: voice, ids: [voice], linked: maya.id)])
        XCTAssertEqual(plan.unlink, [voice])
        XCTAssertTrue(plan.link.isEmpty)
        XCTAssertTrue(plan.publish.isEmpty, "an unlink is not told again as a link")
        // Linked again later: that is what holds.
        try phone.setVoice([other], maya.id, now: Date(timeIntervalSince1970: 1_800_000_300))
        mac.merge(phone, you: nil)
        XCTAssertEqual(mac.contact(maya.id)?.voice?.ids, [other])
    }

    func testOneVoiceIsOneContactAndOneContactIsOneVoice() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book), dev = try contact("Dev Patel", in: &book)
        try book.setVoice([voice], maya.id, now: Date(timeIntervalSince1970: 1_800_000_100))
        // The same voice is said to be Dev: Maya has none from then on.
        try book.setVoice([voice], dev.id, now: Date(timeIntervalSince1970: 1_800_000_200))
        XCTAssertEqual(book.contact(dev.id)?.voice?.ids, [voice])
        XCTAssertEqual(book.contact(maya.id)?.voice?.isLinked, false)
        // Saying the same again is nothing to tell anybody.
        let before = book
        try book.setVoice([voice], dev.id, now: Date(timeIntervalSince1970: 1_800_000_900))
        XCTAssertEqual(book, before)
        XCTAssertThrowsError(try book.setVoice([voice], "nobody")) { XCTAssertEqual($0 as? YapperBook.Failure, .unknown) }
        // Two devices each gave the voice to another contact while they were apart: the later one has it.
        var one = YapperBook(), two = YapperBook()
        one.merge(before, you: nil)
        two.merge(before, you: nil)
        try one.setVoice([other], maya.id, now: Date(timeIntervalSince1970: 1_800_001_000))
        try two.setVoice([other], dev.id, now: Date(timeIntervalSince1970: 1_800_002_000))
        one.merge(two, you: nil)
        let plan = one.voiceLinks(for: [YapperLinkedVoice(key: other, ids: [other], linked: maya.id)])
        XCTAssertEqual(plan.link, [other: dev.id])
    }

    func testALinkToAContactThatIsGoneIsCleared() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book)
        try book.setVoice([voice], maya.id)
        book.remove(maya.id)
        let plan = book.voiceLinks(for: [YapperLinkedVoice(key: voice, ids: [voice], linked: maya.id)])
        XCTAssertEqual(plan.unlink, [voice])
        XCTAssertTrue(plan.publish.isEmpty)
        // Added again from a card, they are not who they were linked to: the other devices hear that too.
        var again = book
        _ = try again.take(YapperShare(card: maya.card), trust: .addedViaLink, you: nil)
        XCTAssertEqual(again.contact(maya.id)?.voice?.isLinked, false)
    }

    func testALinkFromBeforeLinksWereSyncedIsToldOnce() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book), dev = try contact("Dev Patel", in: &book)
        let voices = [
            YapperLinkedVoice(key: voice, ids: [voice, "legacy maya"], linked: maya.id), YapperLinkedVoice(key: other, ids: [other], linked: nil),
        ]
        let plan = book.voiceLinks(for: voices)
        XCTAssertEqual(plan.publish, [maya.id: [voice, "legacy maya"]])
        XCTAssertTrue(plan.link.isEmpty)
        XCTAssertTrue(plan.unlink.isEmpty)
        try book.setVoice(plan.publish[maya.id]!, maya.id)
        XCTAssertTrue(book.voiceLinks(for: voices).isEmpty, "and not a second time")
        XCTAssertNil(book.contact(dev.id)?.voice, "nothing is made up for somebody nobody linked")
        // A voice that is linked to an ID they had before is theirs under the one they have now.
        var moved = YapperBook()
        let old = try person("Sana"), new = try person("Sana")
        _ = try moved.take(old.share, trust: .scannedInPerson, you: nil)
        let share = YapperShare(card: new.card, moves: [try YapperMovedToCert(from: old.root, to: new.root, now: Date(timeIntervalSince1970: 1_800_000_000))])
        _ = try moved.take(share, trust: .scannedInPerson, you: nil)
        let follows = moved.voiceLinks(for: [YapperLinkedVoice(key: voice, ids: [voice], linked: old.card.yapperID)])
        XCTAssertEqual(follows.link, [voice: new.card.yapperID])
        XCTAssertEqual(follows.publish, [new.card.yapperID: [voice]])
    }

    // MARK: - Where it never is

    func testNeitherTheCardNorItsLinkCodeOrFileSaysWhoseVoiceItIs() throws {
        let clock = Clock()
        let vault = YapperVault(secrets: YapperMemorySecrets(), file: MemoryFile(), kind: .iPhone, isLocked: { false }, now: { clock.now })
        try vault.create(name: "Raj")
        let maya = try person("Maya Rao")
        _ = try vault.take(maya.share, trust: .scannedInPerson)
        let before = try XCTUnwrap(vault.snapshot().share)
        try vault.changeBook { try $0.setVoice([voice, "Maya Rao"], maya.card.yapperID) }
        let after = try XCTUnwrap(vault.snapshot().share)
        // Linking somebody changes nothing of what is handed to anybody.
        XCTAssertEqual(after.data, before.data)
        XCTAssertEqual(after.link, before.link)
        XCTAssertEqual(after.webLink, before.webLink)
        XCTAssertEqual(after.file, before.file)
        let folded = YapperVoiceLink.id("Maya Rao")
        for bytes in [after.data, after.file, Data(after.link.absoluteString.utf8), Data(after.webLink.absoluteString.utf8), try XCTUnwrap(vault.snapshot().card).data] {
            for word in [voice, voice.lowercased(), folded, "voice", "revision"] { XCTAssertNil(bytes.range(of: Data(word.utf8)), word) }
        }
        // It is in the book, which another device of the same person gets.
        XCTAssertEqual(try vault.bundle().book.contact(maya.card.yapperID)?.voice?.ids, [voice, folded])
    }

    func testWhatIsKeptAndSentOfAVoiceSaysNothingOfIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-links-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = YapVoiceprintStore(directory: folder)
        try store.optIn()
        let maya = try store.confirm(name: "Maya", embedding: (0..<256).map { $0 == 0 ? 1 : 0 }).profile
        try store.link(id: maya.id, toYapperID: "0123456789abcdef0123456789abcdef")
        // What goes to a Mac.
        let records = try store.outgoing(to: "mac", includingNew: true, includingYou: true)
        XCTAssertEqual(records.count, 1)
        let sent = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for word in ["linked", "0123456789abcdef", "yapper", "contact"] { XCTAssertFalse(sent.localizedCaseInsensitiveContains(word), word) }
        XCTAssertEqual(
            Set((try JSONSerialization.jsonObject(with: JSONEncoder().encode(records[0])) as? [String: Any] ?? [:]).keys),
            ["displayName", "embedding", "id", "isDeleted", "sampleCount", "syncVersion", "updatedAt"])
        // And a voice that comes from one never says who is who here.
        var theirs = try XCTUnwrap(YapVoiceprintProfile(displayName: "Cleo", centroid: (0..<256).map { $0 == 2 ? 1 : 0 }))
        theirs.linkedYapperID = "ffff"
        try store.merge(remote: [theirs])
        XCTAssertNil(store.profiles(privacyLockEnabled: false).first { $0.displayName == "Cleo" }?.linkedYapperID)
    }

    func testTheSourcesKeepLinksOutOfVoiceRecords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        for path in [
            "ios/YapCore/Sources/YapCore/MacParityExtra/YapVoiceprintSync.swift", "ios/YapCore/Sources/YapCore/People/YapPeopleVoiceSync.swift",
            "native/Sources/yap-helper/PhoneSyncParityExtra/PhoneSyncParityVoiceprints.swift", "native/Sources/yap-helper/Meeting/Collab/VoiceprintSync.swift",
        ] {
            let source = try text(path)
            for word in ["linkedYapperID", "YapperVoiceLink", "YapperContact"] { XCTAssertFalse(source.contains(word), "\(path): \(word)") }
        }
        // What a merge takes in still has its link taken off.
        XCTAssertTrue(try text("ios/YapCore/Sources/YapCore/OnDeviceModels/YapVoiceprintStore.swift").contains("if !restoringDeleted { profile.linkedYapperID = nil }"))
        // The book is the same file on both sides.
        XCTAssertEqual(
            try Data(contentsOf: root.appendingPathComponent("ios/YapCore/Sources/YapCore/YapperID/YapperBook.swift")),
            try Data(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/YapperID/YapperBook.swift")))
    }

    // MARK: - The library

    func testTheLibraryLinksUnlinksAndFollowsTheBook() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-library-\(UUID().uuidString)", isDirectory: true)
        let suite = "yap.links.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let shared = YapSharedStore(customContainerURL: folder.appendingPathComponent("shared", isDirectory: true), customDefaults: defaults, enableDarwinNotifications: false)
        var isLocked = false
        let library = YapPeopleLibrary(
            store: shared, voiceprints: YapVoiceprintStore(directory: folder.appendingPathComponent("voices")),
            memory: YapPeopleStore(directory: folder.appendingPathComponent("people")), isLocked: { isLocked })
        try library.setRemembersVoices(true)
        let maya = try library.voiceprints.confirm(name: "Maya", embedding: (0..<256).map { $0 == 0 ? 1 : 0 }).profile
        _ = try library.voiceprints.confirm(name: "You", embedding: (0..<256).map { $0 == 5 ? 1 : 0 })
        var book = YapperBook()
        let contact = try contact("Maya Rao", in: &book)
        // Nobody is linked, and the user's own voice is nobody's contact.
        XCTAssertEqual(library.linkedVoices().map(\.key), [maya.id])
        XCTAssertTrue(book.voiceLinks(for: library.linkedVoices()).isEmpty)
        // Another device said who Maya is.
        try book.setVoice([maya.id], contact.id)
        let plan = book.voiceLinks(for: library.linkedVoices())
        XCTAssertEqual(plan.link, [maya.id: contact.id])
        XCTAssertTrue(try library.apply(plan))
        XCTAssertEqual(library.contents().people.first { $0.name == "Maya" }?.linkedYapperID, contact.id)
        XCTAssertTrue(book.voiceLinks(for: library.linkedVoices()).isEmpty)
        XCTAssertEqual(library.linkIDs(of: try XCTUnwrap(library.contents().people.first { $0.name == "Maya" })).first, maya.id)
        // Then that she is not.
        try book.setVoice([], contact.id)
        XCTAssertTrue(try library.apply(book.voiceLinks(for: library.linkedVoices())))
        XCTAssertNil(library.contents().people.first { $0.name == "Maya" }?.linkedYapperID)
        // Under Privacy Lock nothing is read and nothing is changed.
        isLocked = true
        XCTAssertTrue(library.linkedVoices().isEmpty)
        XCTAssertThrowsError(try library.apply(plan)) { XCTAssertEqual($0 as? YapPeopleError, .locked) }
    }

    // MARK: - Who may be who

    private func people(_ names: [String]) -> [YapPeopleContactMatch.Person] { names.map { .init(id: "p-\($0)", name: $0) } }

    func testTheSameNameAndAFirstNameAreSuggested() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book), sana = try contact("Sana", in: &book), dev = try contact("Dév  Patel", in: &book)
        let found = YapPeopleContactMatch.suggestions(people: people(["maya rao", "SANA", "dev", "Priya"]), contacts: book.contacts)
        XCTAssertEqual(Set(found), [
            .init(personID: "p-maya rao", contactID: maya.id), .init(personID: "p-SANA", contactID: sana.id), .init(personID: "p-dev", contactID: dev.id),
        ])
        // Not a part of a name, and not the last one.
        XCTAssertTrue(YapPeopleContactMatch.suggestions(people: people(["May", "Rao", "Patel"]), contacts: book.contacts).isEmpty)
        XCTAssertTrue(YapPeopleContactMatch.suggestions(people: people([""]), contacts: book.contacts).isEmpty)
    }

    func testTwoWithOneNameAreNeverGuessedAt() throws {
        var book = YapperBook()
        _ = try contact("Bishal Rai", in: &book)
        _ = try contact("Bishal Thapa", in: &book)
        // Two contacts, one first name.
        XCTAssertTrue(YapPeopleContactMatch.suggestions(people: people(["Bishal"]), contacts: book.contacts).isEmpty)
        // Two contacts of the very same name.
        var twins = YapperBook()
        _ = try contact("Maya", in: &twins)
        _ = try contact("maya", in: &twins)
        XCTAssertTrue(YapPeopleContactMatch.suggestions(people: people(["Maya"]), contacts: twins.contacts).isEmpty)
        // Two people of one name, one contact.
        var one = YapperBook()
        let dev = try contact("Dev Patel", in: &one)
        let two: [YapPeopleContactMatch.Person] = [.init(id: "a", name: "Dev"), .init(id: "b", name: "dev")]
        XCTAssertTrue(YapPeopleContactMatch.suggestions(people: two, contacts: one.contacts).isEmpty)
        // Somebody with the whole name has the contact, and the one with the first name is not offered it too.
        let both: [YapPeopleContactMatch.Person] = [.init(id: "a", name: "Dev"), .init(id: "b", name: "Dev Patel")]
        XCTAssertEqual(YapPeopleContactMatch.suggestions(people: both, contacts: one.contacts), [.init(personID: "b", contactID: dev.id)])
        // A whole name is not given up for a first name: "Maya" the contact is Maya, whoever "Maya Rao" is.
        var mixed = YapperBook()
        let short = try contact("Maya", in: &mixed)
        _ = try contact("Maya Rao", in: &mixed)
        XCTAssertEqual(YapPeopleContactMatch.suggestions(people: people(["Maya"]), contacts: mixed.contacts), [.init(personID: "p-Maya", contactID: short.id)])
    }

    func testYouLinkedPairsAndNamesWithoutAVoiceAreLeftOut() throws {
        var book = YapperBook()
        let maya = try contact("Maya Rao", in: &book), sana = try contact("Sana", in: &book)
        func found(_ people: [YapPeopleContactMatch.Person], linked: Set<String> = [], dismissed: Set<String> = []) -> [YapPeopleContactMatch.Suggestion] {
            YapPeopleContactMatch.suggestions(people: people, contacts: book.contacts, linked: linked, dismissed: dismissed)
        }
        XCTAssertTrue(found([.init(id: "you", name: "Maya Rao", isYou: true)]).isEmpty)
        XCTAssertTrue(found([.init(id: "name", name: "Maya Rao", hasVoice: false)]).isEmpty)
        XCTAssertTrue(found([.init(id: "done", name: "Maya Rao", isLinked: true)]).isEmpty)
        // The contact is somebody already, as this device has it, or as the book has it from another.
        XCTAssertTrue(found(people(["Maya Rao"]), linked: [maya.id]).isEmpty)
        try book.setVoice([voice], sana.id)
        XCTAssertTrue(found(people(["Sana"])).isEmpty)
        try book.setVoice([], sana.id)
        XCTAssertEqual(found(people(["Sana"])).map(\.contactID), [sana.id], "unlinked, they can be offered again")
        // "Not Them" is kept, for that pair and no other.
        let pair = try XCTUnwrap(found(people(["Maya Rao"])).first)
        XCTAssertTrue(found(people(["Maya Rao"]), dismissed: [pair.dismissalKey]).isEmpty)
        XCTAssertEqual(found(people(["Maya Rao", "Sana"]), dismissed: [pair.dismissalKey]).map(\.contactID), [sana.id])
    }

    func testWhatIsKeptOfANoNamesNobody() throws {
        let key = YapPeopleContactMatch.dismissalKey(person: "p-Maya Rao", contact: "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(key.count, 16)
        XCTAssertTrue(key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        let digest = SHA256.hash(data: Data("yap/people-contact\np-Maya Rao\n0123456789abcdef0123456789abcdef".utf8))
        XCTAssertEqual(key, digest.prefix(8).map { String(format: "%02x", $0) }.joined())
        XCTAssertFalse(key.localizedCaseInsensitiveContains("maya"))
        // Another pair, another key. The same pair, the same key.
        XCTAssertNotEqual(key, YapPeopleContactMatch.dismissalKey(person: "p-Maya Rao", contact: "ffff"))
        XCTAssertNotEqual(key, YapPeopleContactMatch.dismissalKey(person: "0123456789abcdef0123456789abcdef", contact: "p-Maya Rao"))
        XCTAssertEqual(key, YapPeopleContactMatch.Suggestion(personID: "p-Maya Rao", contactID: "0123456789abcdef0123456789abcdef").dismissalKey)
        // The app keeps nothing else of it: the keys, in its own defaults.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(contentsOf: root.appendingPathComponent("ios/Yap/Services/YapPeopleModel.swift"), encoding: .utf8)
        let dismiss = try XCTUnwrap(model.components(separatedBy: "func dismiss(_ suggestion: YapPeopleContactMatch.Suggestion)").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(dismiss.contains("kept.append(suggestion.dismissalKey)"))
        for word in [".name", "personID", "contactID"] { XCTAssertFalse(dismiss.contains(word), word) }
    }

    // MARK: - Who can find this device

    private func presence(_ visibility: YapperVisibility, consent: Bool?, ghostMode: Bool? = false, locked: Bool? = false) -> YapMeshPresence {
        YapMeshPresence.presence(
            isPrivacyLocked: locked, visibility: visibility, isGhostModeOn: ghostMode, isNearbyOn: consent, hasIdentity: true, now: Date())
    }

    func testOnlyTheTwoThatCanBeFoundGiveTheSaySo() {
        XCTAssertEqual(YapperReach.allCases.map(\.label), ["Everyone", "Contacts Only", "Nobody (Ghost)"])
        XCTAssertEqual(YapperReach.allCases.map(\.givesConsent), [true, true, false])
        XCTAssertEqual(YapperReach.allCases.map(\.mode), [.everyone, .contactsOnly, .ghost])
        // Without the say-so nobody can find this device, whatever was picked: that is what is shown.
        for mode in YapperVisibility.Mode.allCases {
            XCTAssertEqual(YapperReach.shown(YapperVisibility(mode), hasConsent: false), .nobody)
            XCTAssertEqual(presence(YapperVisibility(mode), consent: false), .silent)
            XCTAssertEqual(presence(YapperVisibility(mode), consent: nil), .silent, "never said counts as no")
        }
        XCTAssertEqual(YapperReach.shown(YapperVisibility(), hasConsent: true), .everyone)
        XCTAssertEqual(YapperReach.shown(YapperVisibility(.contactsOnly), hasConsent: true), .contactsOnly)
        XCTAssertEqual(YapperReach.shown(YapperVisibility(.everyone), hasConsent: true), .everyone)
        XCTAssertEqual(YapperReach.shown(YapperVisibility(.ghost), hasConsent: true), .nobody)
        // Everyone stays on until the user narrows it or goes Ghost.
        let opened = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(YapperReach.shown(YapperVisibility(.everyone, at: opened), hasConsent: true, now: opened.addingTimeInterval(601)), .everyone)
    }

    func testGoingGhostIsSilentAndPrivacyLockAndGhostModeOverrideEverything() {
        // Go Ghost: the visibility becomes Ghost, and the say-so stays as it was.
        XCTAssertEqual(presence(YapperVisibility(YapperReach.nobody.mode), consent: true), .silent)
        XCTAssertEqual(presence(YapperVisibility(YapperReach.contactsOnly.mode), consent: true), .contacts)
        XCTAssertEqual(presence(YapperVisibility(YapperReach.everyone.mode), consent: true), .everyone)
        for reach in YapperReach.allCases {
            XCTAssertEqual(presence(YapperVisibility(reach.mode), consent: true, locked: true), .silent, reach.label)
            XCTAssertEqual(presence(YapperVisibility(reach.mode), consent: true, locked: nil), .silent, reach.label)
            XCTAssertEqual(presence(YapperVisibility(reach.mode), consent: true, ghostMode: true), .silent, reach.label)
            XCTAssertEqual(presence(YapperVisibility(reach.mode), consent: true, ghostMode: nil), .silent, reach.label)
        }
    }

    func testEverybodyNearIsNamed() {
        XCTAssertEqual(YapperReach.nearbyLine([]), "")
        XCTAssertEqual(YapperReach.nearbyLine(["Maya"]), "Maya is nearby")
        XCTAssertEqual(YapperReach.nearbyLine(["Maya", "Dev"]), "Maya and Dev are nearby")
        XCTAssertEqual(YapperReach.nearbyLine(["Maya", "Dev", "Sana", "Noor"]), "Maya, Dev, Sana and Noor are nearby")
    }

    /// An ID that comes from the Mac is taken in without a second tap only when it is the very one that was
    /// picked, by its key. Any other is somebody the user has not seen, and waits for a yes.
    func testOnlyTheIDThatWasPickedIsTakenInWithoutAsking() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sheets = try String(contentsOf: root.appendingPathComponent("ios/Yap/Views/YapYapperSheets.swift"), encoding: .utf8)
        XCTAssertTrue(sheets.contains("static func isPicked(_ card: YapperCard, _ picked: Data?) -> Bool { picked != nil && card.identityKey == picked }"))
        XCTAssertTrue(sheets.contains("if Self.isPicked(received.card, picked) { accept(received, mac) } else { step = .received(received, from: mac) }"))
        // What was picked is the card that was looked at, set by the tap that asks for it, and forgotten with every new start.
        let fetch = try XCTUnwrap(sheets.components(separatedBy: "    private func fetch(_ theirs: YapperCard) {").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(fetch.contains("picked = theirs.identityKey"))
        let restart = try XCTUnwrap(sheets.components(separatedBy: "    private func restart() {").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(restart.contains("picked = nil"))
        XCTAssertEqual(sheets.components(separatedBy: "client.accept(received)").count - 1, 1, "one place takes an ID in")
        XCTAssertTrue(sheets.contains(#"Button("Use \(received.card.name) on This iPhone") { accept(received, mac) }"#), "the yes to any other")
        // The page under it says what was agreed.
        for words in [
            "One ID on Both Devices", "Checking \\(macName)…", "already share your Yapper ID.", "Sync Contacts & Photos Now",
            "You have two Yapper IDs. Pick the one to keep on both.", "Your contacts stay. People who have the other card follow you when they next get your card.",
            "has no Yapper ID yet.", "Put Mine on \\(macName)", "Neither has a Yapper ID yet.", "Create My Yapper ID",
            "click Allow if it shows this number. Yap must be open there.", "and this iPhone now share one Yapper ID.",
            #"Text("1 Passphrase")"#, #"Text("2 Save the kit")"#, "This replaces the ID on this iPhone. Your contacts stay.",
        ] { XCTAssertTrue(sheets.contains(words), words) }
        for words in ["Be \\(received.card.name) on This iPhone", "The other signs that it moved", "Bring Contacts and Photos in Step"] {
            XCTAssertFalse(sheets.contains(words), words)
        }
        // And the face at the top of a page is hidden unless the vault was read with the lock off.
        let avatar = try String(contentsOf: root.appendingPathComponent("ios/Yap/Views/YapMeAvatar.swift"), encoding: .utf8)
        XCTAssertTrue(avatar.contains("guard !isLocked, isRead else { return .hidden }"))
        let model = try String(contentsOf: root.appendingPathComponent("ios/Yap/Services/YapYapperID.swift"), encoding: .utf8)
        XCTAssertTrue(model.contains("guard !yapper.hasLoaded, !settings.privacyLockEnabled else { return }"))
        XCTAssertTrue(model.contains("if !yapper.isLocked { yapper.reload() }"))
    }

    func testTheModelSaysWhetherTheVaultWasRead() throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isOn: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let locked = Flag()
        let model = YapperModel(vault: YapperVault(secrets: YapperMemorySecrets(), file: MemoryFile(), kind: .iPhone, isLocked: { locked.isOn }))
        XCTAssertFalse(model.isRead, "nothing was read yet")
        model.setLocked(false)
        model.reload()
        XCTAssertTrue(model.isRead)
        XCTAssertNil(model.snapshot.card, "read, and nobody")
        // The lock lets go of it in the same turn.
        locked.isOn = true
        model.setLocked(true)
        XCTAssertFalse(model.isRead)
        // Told that it is open while what is saved says locked: nothing is read, and nothing says "nobody".
        model.setLocked(false)
        model.reload()
        XCTAssertFalse(model.isRead)
        locked.isOn = false
        model.setLocked(false)
        model.reload()
        XCTAssertTrue(model.isRead)
    }

    /// A vault that was read and cannot be read any more: nothing of what it said before is kept, so that
    /// nobody is shown, linked or told by it.
    func testAVaultThatCannotBeReadAnyMoreLeavesNothingBehind() throws {
        let secrets = YapperMemorySecrets()
        let vault = YapperVault(secrets: secrets, file: MemoryFile(), kind: .iPhone, isLocked: { false })
        try vault.create(name: "Raj")
        let maya = try person("Maya Rao")
        _ = try vault.take(maya.share, trust: .scannedInPerson)
        try vault.changeBook { try $0.setVoice([voice], maya.card.yapperID) }
        let model = YapperModel(vault: vault)
        var edits = 0
        model.onEdited = { edits += 1 }
        model.setLocked(false)
        model.reload()
        XCTAssertTrue(model.isRead)
        XCTAssertEqual(model.snapshot.card?.name, "Raj")
        XCTAssertEqual(model.snapshot.book.contact(maya.card.yapperID)?.voice?.ids, [voice])
        model.draftNoPhoto()
        XCTAssertNotNil(model.draft)
        let round = model.pictureRound

        // The Keychain does not answer, as before the first unlock, and nothing is in memory.
        vault.releaseMemory()
        secrets.fail(with: YapperKeychain.Failure(status: -25308))
        model.reload()
        XCTAssertFalse(model.isLocked, "it is not the lock")
        XCTAssertFalse(model.isRead)
        XCTAssertEqual(model.snapshot, YapperSnapshot(), "what was read before is not what the vault says now")
        XCTAssertNil(model.snapshot.card)
        XCTAssertTrue(model.snapshot.book.contacts.isEmpty)
        XCTAssertNil(model.draft)
        XCTAssertGreaterThan(model.pictureRound, round, "a photo that is being read is for nobody")
        XCTAssertNotNil(model.problem)
        // A change that cannot be made tells nobody that something changed.
        XCTAssertNil(model.attempt { try $0.changeBook { try $0.setVoice([], maya.card.yapperID) } })
        XCTAssertEqual(edits, 0)
        XCTAssertFalse(model.isRead)

        secrets.fail(with: nil)
        model.reload()
        XCTAssertTrue(model.isRead)
        XCTAssertEqual(model.snapshot.card?.name, "Raj")
        XCTAssertEqual(model.snapshot.book.contact(maya.card.yapperID)?.voice?.ids, [voice], "and nothing was lost of it")
    }

    /// The app is in no test target. A link is made by a tap and by nothing that is only suggested, it is
    /// brought in step only with a vault that was read, and it does not outlive a voice that is forgotten.
    func testALinkIsOnlyWhatTheUserSaidAndGoesWithTheVoice() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let people = try text("ios/Yap/Services/YapPeopleModel.swift")
        XCTAssertTrue(people.contains("guard !isLocked, !yapper.isLocked, yapper.isRead, yapper.snapshot.card != nil else { return }"))
        let mac = try text("native/Sources/yap-helper/YapperID/YapperMac.swift")
        XCTAssertTrue(mac.contains("guard !model.isLocked, model.isRead, model.snapshot.card != nil,"))
        // "Nobody" shows until somebody is linked: a suggestion that showed as chosen could not be chosen.
        let sheets = try text("ios/Yap/Views/YapYapperSheets.swift"), macSheets = try text("native/Sources/yap-helper/YapperID/YapperSheets.swift")
        XCTAssertTrue(sheets.contains("Binding(get: { linked?.id }, set: { id in link(contact, to: id) })"))
        XCTAssertTrue(macSheets.contains("Binding(get: { linked?.id }, set: link)"))
        for source in [sheets, macSheets] { XCTAssertFalse(source.contains("linked?.id ?? suggested?.id")) }
        XCTAssertTrue(macSheets.contains("ForEach(people.filter { $0.entry.hasVoiceprint || $0.id == linked?.id })"))
        // Forgetting a voice takes the link out of the book first, on both.
        let hub = try text("native/Sources/yap-helper/People/PeopleHubView.swift")
        let forget = try XCTUnwrap(hub.components(separatedBy: "Button(\"Forget \\(person.name)\", role: .destructive) {").last?.components(separatedBy: "onBack()").first)
        let unlink = try XCTUnwrap(forget.range(of: "try? YapperVoiceLinks.unlink(contact, from: person.id, in: yapper)"))
        let delete = try XCTUnwrap(forget.range(of: "store.onDeleteSpeakerProfile?(person.name)"))
        XCTAssertLessThan(unlink.lowerBound, delete.lowerBound)
        let page = try text("ios/Yap/Views/YapPeopleView.swift")
        let forgetVoice = try XCTUnwrap(page.components(separatedBy: "Button(\"Forget Voice\", role: .destructive) {").last?.components(separatedBy: "dismiss()").first)
        XCTAssertLessThan(try XCTUnwrap(forgetVoice.range(of: "people.unlink(contact, in: model.yapper)")).lowerBound,
                          try XCTUnwrap(forgetVoice.range(of: "people.forget(person)")).lowerBound)
    }

    /// The app is in no test target. Where the say-so is given is looked up: three taps, and nothing else.
    func testTheAppGivesTheSaySoOnlyByATap() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        func files(_ folder: String) throws -> [String] {
            try (FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent(folder).path)).filter { $0.hasSuffix(".swift") }.map { "\(folder)/\($0)" }
        }
        func body(_ name: String, in source: String) throws -> String {
            try XCTUnwrap(source.components(separatedBy: "    func \(name)").dropFirst().first?.components(separatedBy: "\n    }\n").first, name)
        }
        // iPhone: the key is written in one place, and that is reached from the three and nowhere else.
        let model = try text("ios/Yap/Services/YapChatsModel.swift")
        XCTAssertEqual(model.components(separatedBy: "forKey: Self.nearbyKey").count - 1, 1, "written in `setNearby` only")
        XCTAssertTrue(try body("setNearby(_ isOn: Bool)", in: model).contains("UserDefaults.standard.set(isOn, forKey: Self.nearbyKey)"))
        XCTAssertEqual(model.components(separatedBy: "setNearby(true)").count - 1, 2, "choosing one that can be found, and Start Chatting")
        XCTAssertTrue(try body("choose(_ reach: YapperReach)", in: model).contains("guard reach.givesConsent else {\n            answerNearby()\n            return refresh()\n        }\n        setNearby(true)"))
        XCTAssertTrue(try body("startChatting()", in: model).contains("setNearby(true)"))
        XCTAssertFalse(try body("beVisible()", in: model).contains("setNearby"), "it picks Everyone, as the default setting does")
        XCTAssertTrue(try body("beVisible()", in: model).contains("choose(.everyone)"))
        XCTAssertFalse(model.contains("setNearby(false)"), "nothing takes it back but the person")
        // Reading who is there, or waking up, gives nothing.
        XCTAssertTrue(model.contains("isNearbyOn = defaults.bool(forKey: key)"))
        XCTAssertTrue(model.contains("if hasIdentity, isNearbyOn { wake() }"))
        var asking: [String] = []
        for file in try files("ios/Yap") where !file.hasSuffix("YapChatsModel.swift") && !file.contains("Sample") {
            let source = try text(file)
            XCTAssertFalse(source.contains("setNearby("), file)
            XCTAssertFalse(source.contains("yap.mesh.nearby"), file)
            if source.contains(".startChatting()") { asking.append(file) }
        }
        // "Start Chatting" in Chats, and the same asked before a meeting with contacts, which nobody can begin unseen.
        XCTAssertEqual(asking.sorted(), ["ios/Yap/Views/YapChatListView.swift", "ios/Yap/Views/YapMeetingsTogetherView.swift"])
        XCTAssertTrue(try text("ios/Yap/Views/YapMeetingsTogetherView.swift").contains(#"Button("Be Visible") { chats.startChatting() }"#))
        // The pages ask by one of the three.
        let setup = try text("ios/Yap/Views/YapYapperSetupView.swift")
        XCTAssertTrue(setup.contains("if chosenReach.givesConsent { model.chats.choose(chosenReach) } else { model.chats.answerNearby() }"))
        XCTAssertEqual(setup.components(separatedBy: ".choose(").count - 1, 1)
        let list = try text("ios/Yap/Views/YapChatListView.swift")
        XCTAssertTrue(list.contains(#"Button("Start Chatting") { chats.startChatting() }"#))
        XCTAssertTrue(list.contains(#"Button("Stay Hidden") { chats.answerNearby() }"#))
        XCTAssertTrue(list.contains(#"Button("Go Ghost", systemImage: "eye.slash") { chats.choose(.nobody) }"#))
        XCTAssertFalse(list.contains("Turn Off Nearby"))
        XCTAssertFalse(list.contains("Find your contacts nearby?"))
        // Makima stays at the top: the card that asks is a row under her and the Spaces row.
        let makima = try XCTUnwrap(list.range(of: "YapChatMakimaRow(")), spaces = try XCTUnwrap(list.range(of: "YapSpacesCard(")), nearby = try XCTUnwrap(list.range(of: "if chats.hasIdentity { nearby }"))
        XCTAssertLessThan(makima.lowerBound, spaces.lowerBound)
        XCTAssertLessThan(spaces.lowerBound, nearby.lowerBound)
        XCTAssertTrue(list.contains(#"Text("Chat with people near you")"#))
        // The Mac, the same.
        let desk = try text("native/Sources/yap-helper/Mesh/MeshDesk.swift")
        XCTAssertEqual(desk.components(separatedBy: "forKey: Self.nearbyKey").count - 1, 2, "read once, and written in `setNearby`")
        XCTAssertEqual(desk.components(separatedBy: "setNearby(true)").count - 1, 2)
        XCTAssertFalse(desk.contains("setNearby(false)"))
        for file in try files("native/Sources/yap-helper") where !file.hasSuffix("MeshDesk.swift") {
            XCTAssertFalse(try text(file).contains("setNearby("), file)
        }
        let sidebar = try text("native/Sources/yap-helper/Mesh/ChatListView.swift")
        XCTAssertFalse(sidebar.contains(#"Button("Turn Off")"#))
        XCTAssertTrue(sidebar.contains(#"Button("My Yapper ID…") { desk.onOpenIdentity() }"#))
    }
}

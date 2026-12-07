import XCTest

@testable import yap_helper

final class LearnedStoreTests: XCTestCase {
    private func correction(
        _ wrong: String, _ right: String, _ kind: LearnedKind, before: [String] = [], after: [String] = []
    ) -> LearnedCorrection {
        LearnedCorrection(wrong: wrong, right: right, kind: kind, before: before, after: after)
    }

    // MARK: - Promotion

    func testClassAPromotesOnFirstSighting() {
        var store = LearnedStore()
        let ania = store.record(correction("Ania", "Anya", .term))
        XCTAssertEqual(ania?.promoted, true)
        XCTAssertEqual(ania?.entry.status, .active)
        XCTAssertEqual(ania?.entry.id, "ania→Anya")

        let supabase = store.record(correction("super base", "Supabase", .spelling))
        XCTAssertEqual(supabase?.promoted, true)
    }

    func testTermFromWordPromotesOnFirstSightingInContextOnly() {
        var store = LearnedStore()
        let first = store.record(correction("yes", "Yash", .termFromWord, before: ["call", "need"]))
        XCTAssertEqual(first?.entry.status, .active)
        XCTAssertEqual(first?.promoted, true)

        // Immediately applies in the learned neighbour context, never on everyday "yes".
        let rules = LearnedRules(entries: store.entries)
        XCTAssertEqual(rules.apply(to: "Need to call Yes.").text, "Need to call Yash.")
        XCTAssertEqual(rules.apply(to: "Yes, sounds good.").text, "Yes, sounds good.")

        // A single revert immediately demotes it back to pending.
        XCTAssertTrue(store.recordRevert(id: "yes→Yash"))
        XCTAssertEqual(store.entry(id: "yes→Yash")?.status, .pending)
    }

    func testConfusionNeedsSharedContextOrThreeSightings() {
        var shared = LearnedStore()
        shared.record(correction("broad", "prod", .confusion, before: ["deploy"], after: ["tonight"]))
        let matched = shared.record(correction("broad", "prod", .confusion, before: ["deploy"]))
        XCTAssertEqual(matched?.promoted, true)

        var disjoint = LearnedStore()
        disjoint.record(correction("broad", "prod", .confusion, before: ["deploy"]))
        let second = disjoint.record(correction("broad", "prod", .confusion, before: ["ship"]))
        XCTAssertEqual(second?.entry.status, .pending)
        let third = disjoint.record(correction("broad", "prod", .confusion, before: ["push"]))
        XCTAssertEqual(third?.promoted, true)
    }

    func testContextsAreARingBufferOfEight() {
        var store = LearnedStore()
        for index in 0..<12 {
            store.record(correction("Ania", "Anya", .term, before: ["w\(index)"]))
        }
        let entry = store.entry(id: "ania→Anya")!
        XCTAssertEqual(entry.count, 12)
        XCTAssertEqual(entry.contexts.count, 8)
        XCTAssertEqual(entry.contexts.last?.left, ["w11"])
    }

    // MARK: - Forgetting & demotion

    func testForgottenEntriesAreTombstonesThatNeverComeBack() {
        var store = LearnedStore()
        store.record(correction("Ania", "Anya", .term))
        store.forget(id: "ania→Anya")
        XCTAssertNil(store.record(correction("Ania", "Anya", .term)))
        XCTAssertEqual(store.entry(id: "ania→Anya")?.status, .muted)
        XCTAssertTrue(store.visibleEntries.isEmpty)
        XCTAssertTrue(LearnedRules(entries: store.entries).isEmpty)

        store.record(correction("broad", "prod", .confusion))
        store.forgetAll()
        XCTAssertTrue(store.entries.allSatisfy { $0.status == .muted })
    }

    func testOneRevertDemotesASingleSightingRule() {
        var store = LearnedStore()
        store.record(correction("Ania", "Anya", .term))
        XCTAssertTrue(store.recordRevert(id: "ania→Anya"))
        XCTAssertEqual(store.entry(id: "ania→Anya")?.status, .pending)
    }

    func testClassBDemotesWhenRevertsPileUp() {
        var store = LearnedStore()
        for word in ["deploy", "ship", "push", "merge", "release", "tag"] {
            store.record(correction("broad", "prod", .confusion, before: [word]))
        }
        XCTAssertEqual(store.entry(id: "broad→prod")?.status, .active)
        XCTAssertFalse(store.recordRevert(id: "broad→prod"))
        XCTAssertTrue(store.recordRevert(id: "broad→prod"))
        XCTAssertEqual(store.entry(id: "broad→prod")?.status, .pending)

        // "Always" overrides the wait, and clears the reverts that held it back.
        store.promote(id: "broad→prod")
        XCTAssertEqual(store.entry(id: "broad→prod")?.status, .active)
    }

    func testKeptWordsProtectEverydayUsage() {
        var store = LearnedStore()
        let codingContexts: [([String], [String])] = [
            (["ask"], ["review"]), (["tell"], ["refactor"]), (["ask"], ["fix"]), (["have"], ["write"]),
            (["ask"], ["explain"]),
        ]
        for (before, after) in codingContexts {
            store.record(correction("cloud", "Claude", .termFromWord, before: before, after: after))
        }
        XCTAssertEqual(store.entry(id: "cloud→Claude")?.count, 5)
        var rules = LearnedRules(entries: store.entries)
        XCTAssertEqual(rules.apply(to: "Upload it to the cloud tonight.").text, "Upload it to the cloud tonight.")
        XCTAssertEqual(rules.apply(to: "Ask cloud to review this.").text, "Ask Claude to review this.")

        // The heard word kept many times in everyday use suppresses weak / out-of-context swaps
        // (same-app or screen-only hints), while an exact learned neighbour context still applies.
        for _ in 0..<6 { store.recordKeep(id: "cloud→Claude") }
        rules = LearnedRules(entries: store.entries)
        let weakAppOnly = rules.apply(to: "Upload it to the cloud tonight.", bundleID: "com.t3tools.t3code")
        XCTAssertEqual(weakAppOnly.text, "Upload it to the cloud tonight.")
        XCTAssertTrue(weakAppOnly.hints.isEmpty)
        XCTAssertEqual(rules.apply(to: "Ask cloud to review this.").text, "Ask Claude to review this.")
    }

    // MARK: - Persistence

    func testMigratesV1Sightings() throws {
        let json = #"{"sightings": {"ania→Anya": 1, "broad→prod": 1, "cloud→Claude": 2, "five→six": 3}}"#
        let store = try JSONDecoder.learned.decode(LearnedStore.self, from: Data(json.utf8))
        XCTAssertEqual(store.version, 2)
        XCTAssertEqual(store.entry(id: "ania→Anya")?.status, .active)
        XCTAssertEqual(store.entry(id: "ania→Anya")?.kind, .term)
        XCTAssertEqual(store.entry(id: "broad→prod")?.kind, .confusion)
        XCTAssertEqual(store.entry(id: "broad→prod")?.status, .pending)
        XCTAssertEqual(store.entry(id: "cloud→Claude")?.kind, .termFromWord)
        XCTAssertEqual(store.entry(id: "cloud→Claude")?.status, .active)
        XCTAssertNil(store.entry(id: "five→six"))
    }

    func testSavesAtomicallyWithOwnerOnlyPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("learned.json")
        var store = LearnedStore()
        store.record(
            correction("Ania", "Anya", .term, before: ["tell"]), bundleID: "com.tinyspeck.slackmacgap",
            now: Date(timeIntervalSince1970: 1_800_000_000))

        let persistence = LearnedPersistence(url: url, delay: 0.01)
        persistence.schedule(store)
        persistence.flush()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let loaded = LearnedStore.load(from: url)
        XCTAssertEqual(loaded, store)
        XCTAssertEqual(loaded.entries.first?.contexts.first?.bundleID, "com.tinyspeck.slackmacgap")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testPrunesStalePendingAndCapsEntries() {
        let old = Date(timeIntervalSinceNow: -61 * 24 * 60 * 60)
        var store = LearnedStore()
        store.record(correction("broad", "prod", .confusion), now: old)
        store.record(correction("Ania", "Anya", .term), now: old)
        store.prune()
        XCTAssertNil(store.entry(id: "broad→prod"))
        XCTAssertNotNil(store.entry(id: "ania→Anya"))

        var big = LearnedStore()
        for index in 0..<(LearnedStore.maxEntries + 20) {
            big.record(correction("heard\(index)", "Term\(index)", .term))
        }
        XCTAssertEqual(big.entries.count, LearnedStore.maxEntries)
    }

    // MARK: - Rules

    func testClassARulesKeepCasePossessivesAndSkipURLs() {
        var store = LearnedStore()
        store.record(correction("Ania", "Anya", .term))
        store.record(correction("super base", "Supabase", .spelling))
        store.record(correction("clawd", "claude", .term))
        let rules = LearnedRules(entries: store.entries)

        XCTAssertEqual(rules.apply(to: "Tell Ania's team.").text, "Tell Anya's team.")
        XCTAssertEqual(rules.apply(to: "ania said hi").text, "Anya said hi")
        XCTAssertEqual(rules.apply(to: "Push the super base migration.").text, "Push the Supabase migration.")
        XCTAssertEqual(rules.apply(to: "Clawd wrote it.").text, "Claude wrote it.")
        XCTAssertEqual(rules.apply(to: "See https://ania.dev/docs now").text, "See https://ania.dev/docs now")
        XCTAssertEqual(rules.apply(to: "Mail ania@example.com today").text, "Mail ania@example.com today")
        XCTAssertEqual(rules.apply(to: "Ask Ania-bot").text, "Ask Ania-bot")

        let outcome = rules.apply(to: "Ania and Ania")
        XCTAssertEqual(outcome.text, "Anya and Anya")
        XCTAssertEqual(outcome.appliedRuleIDs, ["ania→Anya", "ania→Anya"])
    }

    func testClassBRulesNeedContext() {
        var store = LearnedStore()
        store.record(correction("broad", "prod", .confusion, before: ["deploy"], after: ["tonight"]))
        store.record(correction("broad", "prod", .confusion, before: ["deploy"]), bundleID: "com.t3tools.t3code")
        let rules = LearnedRules(entries: store.entries)

        let fixed = rules.apply(to: "Deploy it to broad now.")
        XCTAssertEqual(fixed.text, "Deploy it to prod now.")
        XCTAssertEqual(fixed.appliedRuleIDs, ["broad→prod"])

        let untouched = rules.apply(to: "We have a broad range of options.")
        XCTAssertEqual(untouched.text, "We have a broad range of options.")
        XCTAssertEqual(untouched.observed.map(\.id), ["broad→prod"])
        XCTAssertTrue(untouched.hints.isEmpty)

        // Weak evidence alone (same app) is a hint for the polish model, never an edit.
        let hinted = rules.apply(to: "We have a broad range of options.", bundleID: "com.t3tools.t3code")
        XCTAssertEqual(hinted.text, "We have a broad range of options.")
        XCTAssertEqual(hinted.hints, [LearnedHint(heard: "broad", intended: "prod")])

        // Actually on screen plus acoustic support is enough; static `always` vocabulary alone is not "on screen".
        let acoustic = [LearnedRules.acousticKey(heard: "broad", intended: "prod"): Float(1.5)]
        let staticOnly = ScreenVocabulary(texts: [], always: ["prod"])
        XCTAssertEqual(
            rules.apply(to: "Ship the broad build.", screen: staticOnly, acoustic: acoustic).text,
            "Ship the broad build.")
        let onScreen = ScreenVocabulary(texts: ["Deploying prod build now"], always: [])
        XCTAssertEqual(
            rules.apply(to: "Ship the broad build.", screen: onScreen, acoustic: acoustic).text,
            "Ship the prod build.")
    }

    func testStopWordRulesNeedBothNeighbours() {
        var store = LearnedStore()
        let fix = EditDiff.extractCorrections(original: "Open round or picker.", edited: "Open round org picker.")
        XCTAssertEqual(fix.count, 1)
        store.record(fix[0], userVocabulary: ["org"])
        let rules = LearnedRules(entries: store.entries)
        XCTAssertEqual(rules.apply(to: "Fix the round or picker.").text, "Fix the round org picker.")
        XCTAssertEqual(rules.apply(to: "Tea or coffee, round two.").text, "Tea or coffee, round two.")
    }

    func testPendingClassBIsWatchedButNeverApplied() {
        var store = LearnedStore()
        store.record(correction("broad", "prod", .confusion, before: ["deploy"]))
        let confusionRules = LearnedRules(entries: store.entries)
        let confusionOutcome = confusionRules.apply(to: "Deploy to broad tonight.")
        XCTAssertEqual(confusionOutcome.text, "Deploy to broad tonight.")
        XCTAssertEqual(confusionOutcome.observed.map(\.id), ["broad→prod"])
        XCTAssertTrue(confusionRules.classBTriggers.isEmpty)

        // Demoted (pending) `.termFromWord` is watched without applying, while keeping the canonical
        // unusual term (with NO alias) so non-everyday mishearings like "Yersh" → "yash" still snap.
        var reverted = LearnedStore()
        reverted.record(correction("cloud", "Claude", .termFromWord, before: ["ask"]))
        reverted.recordRevert(id: "cloud→Claude")
        let rules = LearnedRules(entries: reverted.entries)
        let outcome = rules.apply(to: "Ask cloud about it.")
        XCTAssertEqual(outcome.text, "Ask cloud about it.")
        XCTAssertEqual(outcome.observed.map(\.id), ["cloud→Claude"])
        XCTAssertEqual(rules.alwaysTerms, ["Claude"])
        XCTAssertEqual(rules.vocabSpecs, [VocabTermSpec(text: "Claude", aliases: [], minSimilarity: 0.5)])
        XCTAssertTrue(rules.classBTriggers.isEmpty)
        XCTAssertTrue(Vocabulary.looksLikeMishearing("Yersh", of: "yash"))
        XCTAssertEqual(Vocabulary.nearMisses(in: "Have to call Yersh.", terms: ["yash"]), ["yash"])
    }

    func testPromoteAlwaysClearsKeptCount() {
        var store = LearnedStore()
        store.record(correction("yes", "yash", .termFromWord, before: ["call"]))
        for _ in 0..<5 { store.recordKeep(id: "yes→yash") }
        XCTAssertEqual(store.entry(id: "yes→yash")?.kept, 5)
        store.promote(id: "yes→yash")
        XCTAssertEqual(store.entry(id: "yes→yash")?.status, .active)
        XCTAssertEqual(store.entry(id: "yes→yash")?.kept, 0)
    }

    func testCommonWordKeepsDoNotBlockExactNeighbourContext() {
        var store = LearnedStore()
        store.record(correction("yes", "yash", .termFromWord, before: ["call", "anya"]))
        store.record(correction("yes", "yash", .termFromWord, before: ["call"]))
        // User legitimately uses "yes" many times in unrelated sentences.
        for _ in 0..<15 { store.recordKeep(id: "yes→yash") }
        let rules = LearnedRules(entries: store.entries)

        // Everyday "yes" out of context stays untouched.
        XCTAssertEqual(rules.apply(to: "Yes, that sounds great.").text, "Yes, that sounds great.")
        // Exact learned neighbour context ("call", "anya") still applies.
        XCTAssertEqual(rules.apply(to: "Make Anya call yes.").text, "Make Anya call yash.")
    }

    func testDictationTextAppliesLearnedRules() {
        var store = LearnedStore()
        store.record(correction("Ania", "Anya", .term))
        let rules = LearnedRules(entries: store.entries)
        XCTAssertEqual(
            Dictation.text(from: "Ask Ania about the deploy.", format: false, screen: nil, learned: rules),
            "Ask Anya about the deploy.")
        let processed = Dictation.process(from: "Ask Ania about it.", format: false, screen: nil, learned: rules)
        XCTAssertEqual(processed.learned.appliedRuleIDs, ["ania→Anya"])
    }

    func testFiveHundredRulesApplyInUnderATenthOfAMillisecond() {
        var entries: [LearnedEntry] = []
        let now = Date()
        for index in 0..<400 {
            entries.append(
                LearnedEntry(heard: "heardterm\(index)", intended: "Term\(index)", kind: .term, status: .active, count: 1))
        }
        for index in 0..<100 {
            entries.append(
                LearnedEntry(
                    heard: "word\(index)", intended: "prod\(index)", kind: .confusion, status: .active, count: 3,
                    contexts: [.init(left: ["deploy"], right: ["tonight"], bundleID: nil, date: now)]))
        }
        entries.append(LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 1))
        let rules = LearnedRules(entries: entries)
        let text = "Hey Ania, can you deploy word7 tonight and then check that the migration we wrote last week "
            + "still works with the new schema, because heardterm12 said the staging build was flaky again?"
        XCTAssertTrue(rules.apply(to: text).text.contains("Anya"))

        for _ in 0..<50 { _ = rules.apply(to: text) }
        let iterations = 1_000
        let started = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations { _ = rules.apply(to: text) }
        let perCallMs = (CFAbsoluteTimeGetCurrent() - started) * 1000 / Double(iterations)
        XCTAssertLessThan(perCallMs, 0.1, String(format: "%.4f ms per call", perCallMs))
    }
}

import Foundation
import XCTest

@testable import yap_helper

final class ModelStorageTierTests: XCTestCase {
    private let gb: Int64 = ModelTierRecommender.bytesPerDecimalGB
    private let ramGiB: UInt64 = 1024 * 1024 * 1024

    // MARK: - 1. Storage & RAM Recommendation Thresholds

    func testRecommendFullStudioWhenDiskAndRAMComfortablyFit() {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: Int64(48.2 * Double(gb)),
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(rec.tier, .studio)
        XCTAssertEqual(rec.ramGB, 36)
        XCTAssertEqual(rec.freeDiskLabel, "48.2 GB")
        XCTAssertEqual(rec.headerChipText, "48.2 GB free · 36 GB RAM · Recommended: Full Studio (Tier 3)")
        XCTAssertTrue(rec.reason.contains("Full Studio"))
    }

    func testRecommendSmartWhenDiskBetween12And30GB() {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: 22 * gb,
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(rec.tier, .smart)
        XCTAssertTrue(rec.reason.contains("22.0 GB free on disk"))
        XCTAssertTrue(rec.reason.contains("Tier 2"))
    }

    func testRecommendCoreWhenDiskBelow12GB() {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: Int64(8.4 * Double(gb)),
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(rec.tier, .core)
        XCTAssertTrue(rec.reason.contains("8.4 GB free on disk"))
        XCTAssertTrue(rec.reason.contains("Core Essentials"))
    }

    func testRecommendSmartWhen8GBRAMEvenWithLargeFreeDisk() {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: 100 * gb,
            ramBytes: 8 * ramGiB
        )
        XCTAssertEqual(rec.tier, .smart)
        XCTAssertEqual(rec.ramGB, 8)
        XCTAssertTrue(rec.reason.contains("8 GB RAM"))
    }

    func testRecommendCoreWhen8GBRAMAndLowDisk() {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: 10 * gb,
            ramBytes: 8 * ramGiB
        )
        XCTAssertEqual(rec.tier, .core)
    }

    func testRecommendExactBoundaryCases() {
        // Just below 12 GB -> Tier 1
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 12 * gb - 1, ramBytes: 64 * ramGiB).tier,
            .core
        )
        // Exactly 12 GB -> Tier 2
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 12 * gb, ramBytes: 64 * ramGiB).tier,
            .smart
        )
        // Just below 30 GB -> Tier 2
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 30 * gb - 1, ramBytes: 64 * ramGiB).tier,
            .smart
        )
        // Exactly 30 GB with RAM just below 16 GiB -> Tier 2
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 30 * gb, ramBytes: 16 * ramGiB - 1).tier,
            .smart
        )
        // Exactly 30 GB with exactly 16 GiB RAM -> Tier 3
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 30 * gb, ramBytes: 16 * ramGiB).tier,
            .studio
        )
        // Zero and negative free disk bytes clamp safely -> Tier 1
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: 0, ramBytes: 32 * ramGiB).tier,
            .core
        )
        XCTAssertEqual(
            ModelTierRecommender.recommend(freeDiskBytes: -5_000, ramBytes: 32 * ramGiB).tier,
            .core
        )
    }

    // MARK: - 2. Tier Membership Completeness & Cumulative Ordering

    func testTierOrderingAndStrictlyCumulativeMembership() {
        XCTAssertLessThan(ModelStorageTier.core, .smart)
        XCTAssertLessThan(ModelStorageTier.smart, .studio)
        XCTAssertEqual(ModelStorageTier.allCases, [.core, .smart, .studio])

        let t1 = Set(ModelStorageTier.core.components)
        let t2 = Set(ModelStorageTier.smart.components)
        let t3 = Set(ModelStorageTier.studio.components)
        let all = Set(ModelStorageComponent.allCases)

        // Strictly cumulative: Tier 1 ⊂ Tier 2 ⊂ Tier 3 == all components
        XCTAssertFalse(t1.isEmpty)
        XCTAssertTrue(t1.isStrictSubset(of: t2))
        XCTAssertTrue(t2.isStrictSubset(of: t3))
        XCTAssertEqual(t3, all)

        // Introduced sets are pairwise disjoint and partition all components
        let intro1 = Set(ModelStorageTier.core.componentsIntroduced)
        let intro2 = Set(ModelStorageTier.smart.componentsIntroduced)
        let intro3 = Set(ModelStorageTier.studio.componentsIntroduced)
        XCTAssertTrue(intro1.isDisjoint(with: intro2))
        XCTAssertTrue(intro2.isDisjoint(with: intro3))
        XCTAssertTrue(intro1.isDisjoint(with: intro3))
        XCTAssertEqual(intro1.union(intro2).union(intro3), all)

        // Tier 1 core essentials
        XCTAssertTrue(intro1.contains(.fluidSpeechPro))
        XCTAssertTrue(intro1.contains(.yapRepair))
        XCTAssertTrue(intro1.contains(.nemotronDiarizer))
        XCTAssertTrue(intro1.contains(.weSpeaker))
        XCTAssertTrue(intro1.contains(.phononTTS))

        // Tier 2 smart & expressive
        XCTAssertTrue(intro2.contains(.localLLM))
        XCTAssertTrue(intro2.contains(.senseVoice))
        XCTAssertTrue(intro2.contains(.localVQE))
        XCTAssertTrue(intro2.contains(.campPlus))
        XCTAssertTrue(intro2.contains(.cedTiny))
        XCTAssertTrue(intro2.contains(.extraTTSVoices))

        // Stable Audio 3 and FLUX.2-Klein-4B live strictly in Tier 3
        XCTAssertEqual(intro3, [.stableAudioMusic, .flux2KleinAlbumArt])
        XCTAssertFalse(t1.contains(.stableAudioMusic))
        XCTAssertFalse(t1.contains(.flux2KleinAlbumArt))
        XCTAssertFalse(t2.contains(.stableAudioMusic))
        XCTAssertFalse(t2.contains(.flux2KleinAlbumArt))
        XCTAssertTrue(t3.contains(.stableAudioMusic))
        XCTAssertTrue(t3.contains(.flux2KleinAlbumArt))
    }

    // MARK: - 3. Accurate Byte Accounting & Safe Trim Deletion

    func testByteAccountingAndSafeTrimNeverDeletesLowerTiersOrUserData() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-model-tier-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let roots = ModelStorageRoots.custom(baseDirectory: tempBase)
        let fm = FileManager.default

        func writeFile(_ url: URL, byteCount: Int) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data(repeating: 0xAB, count: byteCount)
            try data.write(to: url)
        }

        // Populate every Tier 1 component
        let t1Expected: Int64 = 10_000 + 2_000 + 4_000 + 3_000 + 5_000
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("fluid-speech-pro-coreml/Encoder.mlmodelc/weight.bin"), byteCount: 10_000)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("yap-repair-22m-coreml/YapRepair.mlmodelc/coremldata.bin"), byteCount: 2_000)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("nemotron-3-diarization/model.mlmodelc/coremldata.bin"), byteCount: 4_000)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("speaker-diarization/wespeaker.mlmodelc/coremldata.bin"), byteCount: 3_000)
        try writeFile(roots.ttsModelsRoot.appendingPathComponent("pocket-tts/phonon31m/pocket_state.mlmodelc/coremldata.bin"), byteCount: 5_000)

        // Populate every Tier 2 component
        let t2Expected: Int64 = 20_000 + 6_000 + 1_500 + 2_500 + 1_200 + 8_000 + 7_000
        try writeFile(roots.yapModelsRoot.appendingPathComponent("mlx/mlx-community/gemma-4-e2b-it-4bit/model.safetensors"), byteCount: 20_000)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("sensevoice-small/model.mlmodelc/coremldata.bin"), byteCount: 6_000)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("localvqe/model.mlmodelc/coremldata.bin"), byteCount: 1_500)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("campplus/model.mlmodelc/coremldata.bin"), byteCount: 2_500)
        try writeFile(roots.fluidAudioModelsRoot.appendingPathComponent("yap-sound-tagger-coreml/CEDTiny.mlmodelc/coremldata.bin"), byteCount: 1_200)
        try writeFile(roots.ttsModelsRoot.appendingPathComponent("kokoro-82m-coreml/ANE/model.mlmodelc/coremldata.bin"), byteCount: 8_000)
        try writeFile(roots.ttsModelsRoot.appendingPathComponent("supertonic-3/model.mlmodelc/coremldata.bin"), byteCount: 7_000)

        // Populate every Tier 3 component
        let t3Expected: Int64 = 15_000 + 35_000
        try writeFile(roots.yapModelsRoot.appendingPathComponent("sa3-small-music/dit_sm_music/model.safetensors"), byteCount: 15_000)
        try writeFile(roots.yapModelsRoot.appendingPathComponent("flux2-klein-4b-4bit/transformer/0.safetensors"), byteCount: 35_000)

        // Populate precious user data alongside model caches (MUST NEVER be touched!)
        let userFiles: [URL] = [
            roots.yapSupportRoot.appendingPathComponent("Meetings/session-1/transcript.json"),
            roots.yapSupportRoot.appendingPathComponent("ambient/2026-12-10/episode.json"),
            roots.yapSupportRoot.appendingPathComponent("ambient/covers/day-2026-12-10.png"),
            roots.yapSupportRoot.appendingPathComponent("history.jsonl"),
            roots.yapSupportRoot.appendingPathComponent("learned.json"),
            roots.yapSupportRoot.appendingPathComponent("vibe-persona.json"),
        ]
        for userFile in userFiles {
            try writeFile(userFile, byteCount: 512)
        }

        // Verify accurate byte accounting before trimming
        let rawUsage = ModelStorageInspector.actualDiskUsageByTier(roots: roots)
        XCTAssertEqual(rawUsage[.core], t1Expected)
        XCTAssertEqual(rawUsage[.smart], t2Expected)
        XCTAssertEqual(rawUsage[.studio], t3Expected)

        let snapBefore = ModelStorageInspector.inspect(
            roots: roots,
            freeDiskBytes: 50 * gb,
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(snapBefore.totalModelBytes, t1Expected + t2Expected + t3Expected)
        XCTAssertEqual(snapBefore.cumulativeBytesByTier[.core], t1Expected)
        XCTAssertEqual(snapBefore.cumulativeBytesByTier[.smart], t1Expected + t2Expected)
        XCTAssertEqual(snapBefore.cumulativeBytesByTier[.studio], t1Expected + t2Expected + t3Expected)
        XCTAssertEqual(snapBefore.reclaimableBytes(trimmingTo: .studio), 0)
        XCTAssertEqual(snapBefore.reclaimableBytes(trimmingTo: .smart), t3Expected)
        XCTAssertEqual(snapBefore.reclaimableBytes(trimmingTo: .core), t2Expected + t3Expected)
        XCTAssertEqual(snapBefore.installStatusByTier[.core], .installed)
        XCTAssertEqual(snapBefore.installStatusByTier[.smart], .installed)
        XCTAssertEqual(snapBefore.installStatusByTier[.studio], .installed)

        // Trim Tier 3 -> Tier 2: ONLY Tier 3 model directories deleted
        let trimToSmart = ModelStorageInspector.trim(to: .smart, roots: roots)
        XCTAssertTrue(trimToSmart.errors.isEmpty)
        XCTAssertEqual(trimToSmart.reclaimedBytes, t3Expected)
        XCTAssertEqual(trimToSmart.deletedPaths.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: roots.yapModelsRoot.appendingPathComponent("sa3-small-music").path))
        XCTAssertFalse(fm.fileExists(atPath: roots.yapModelsRoot.appendingPathComponent("flux2-klein-4b-4bit").path))

        // Tier 1 & Tier 2 remain completely intact
        let snapAfterSmart = ModelStorageInspector.inspect(
            roots: roots,
            freeDiskBytes: 50 * gb,
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(snapAfterSmart.bytesByTier[.core], t1Expected)
        XCTAssertEqual(snapAfterSmart.bytesByTier[.smart], t2Expected)
        XCTAssertEqual(snapAfterSmart.bytesByTier[.studio], 0)
        XCTAssertEqual(snapAfterSmart.installStatusByTier[.core], .installed)
        XCTAssertEqual(snapAfterSmart.installStatusByTier[.smart], .installed)
        XCTAssertEqual(snapAfterSmart.installStatusByTier[.studio], .notInstalled)

        // User data is 100% untouched
        for userFile in userFiles {
            XCTAssertTrue(fm.fileExists(atPath: userFile.path), "User data must never be deleted: \(userFile.path)")
        }

        // Trim Tier 2 -> Tier 1: ONLY Tier 2 model directories deleted
        let trimToCore = ModelStorageInspector.trim(to: .core, roots: roots)
        XCTAssertTrue(trimToCore.errors.isEmpty)
        XCTAssertEqual(trimToCore.reclaimedBytes, t2Expected)

        let snapAfterCore = ModelStorageInspector.inspect(
            roots: roots,
            freeDiskBytes: 50 * gb,
            ramBytes: 36 * ramGiB
        )
        XCTAssertEqual(snapAfterCore.bytesByTier[.core], t1Expected)
        XCTAssertEqual(snapAfterCore.bytesByTier[.smart], 0)
        XCTAssertEqual(snapAfterCore.bytesByTier[.studio], 0)
        XCTAssertEqual(snapAfterCore.installStatusByTier[.core], .installed)
        XCTAssertEqual(snapAfterCore.installStatusByTier[.smart], .notInstalled)
        XCTAssertEqual(snapAfterCore.installStatusByTier[.studio], .notInstalled)

        // Tier 1 models & all user data are STILL intact!
        XCTAssertTrue(fm.fileExists(atPath: roots.fluidAudioModelsRoot.appendingPathComponent("fluid-speech-pro-coreml/Encoder.mlmodelc/weight.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: roots.fluidAudioModelsRoot.appendingPathComponent("speaker-diarization/wespeaker.mlmodelc/coremldata.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: roots.ttsModelsRoot.appendingPathComponent("pocket-tts/phonon31m/pocket_state.mlmodelc/coremldata.bin").path))
        for userFile in userFiles {
            XCTAssertTrue(fm.fileExists(atPath: userFile.path), "User data must never be deleted: \(userFile.path)")
        }
    }

    // MARK: - 4. Config Round-Trip Persistence

    func testConfigSelectedModelTierRoundTripAndResilientDecoding() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-tier-config-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Default is nil (legacy configs without selectedModelTier stay nil)
        let emptyConfig = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertNil(emptyConfig.selectedModelTier)

        // Round-trip every tier cleanly through save/load
        for tier in ModelStorageTier.allCases {
            let file = tempDir.appendingPathComponent("config-\(tier.rawValue).json")
            var original = Config()
            original.selectedModelTier = tier
            original.save(to: file)

            let loaded = Config.load(from: file)
            XCTAssertEqual(loaded.selectedModelTier, tier)
            XCTAssertEqual(loaded, original)
        }

        // Resilient decoding: invalid selectedModelTier falls back to nil without wiping unrelated settings
        let malformed = Data(#"{"selectedModelTier": "invalid-tier", "hotkey": "f18", "history": false}"#.utf8)
        let decoded = try JSONDecoder().decode(Config.self, from: malformed)
        XCTAssertNil(decoded.selectedModelTier)
        XCTAssertEqual(decoded.hotkey, "f18")
        XCTAssertFalse(decoded.history)
    }
}

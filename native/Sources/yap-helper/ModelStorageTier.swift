import FluidAudio
import Foundation

// MARK: - 3-Tier Storage Model Definitions

/// Storage-aware local AI capability tiers for Yap.
/// Strictly cumulative: `core` (Tier 1) ⊂ `smart` (Tier 2) ⊂ `studio` (Tier 3).
enum ModelStorageTier: String, Codable, CaseIterable, Identifiable, Comparable, Sendable {
    /// Tier 1 — Fast local dictation, speaker-diarized meetings, voiceprints, and default Read Aloud voice.
    case core
    /// Tier 2 — Tier 1 + Local MLX LLM, SenseVoice mood, LocalVQE denoise, CAM++, CED-Tiny sound events, and extra TTS voices.
    case smart
    /// Tier 3 — Tier 2 + Stable Audio 3 Small-Music narration underscore and FLUX.2-Klein-4B 512×512 album art.
    case studio

    var id: String { rawValue }

    var tierNumber: Int {
        switch self {
        case .core: return 1
        case .smart: return 2
        case .studio: return 3
        }
    }

    static func < (lhs: ModelStorageTier, rhs: ModelStorageTier) -> Bool {
        lhs.tierNumber < rhs.tierNumber
    }

    var tierLabel: String { "Tier \(tierNumber)" }

    var shortName: String {
        switch self {
        case .core: return "Core"
        case .smart: return "Smart"
        case .studio: return "Full Studio"
        }
    }

    var title: String {
        switch self {
        case .core: return "Core Essentials"
        case .smart: return "Smart & Expressive"
        case .studio: return "Full Studio"
        }
    }

    var tagline: String {
        switch self {
        case .core:
            return "Everything needed for fast local dictation, meetings, and Read Aloud."
        case .smart:
            return "Adds local AI polish, meeting summaries, mood & sound tagging, and extra voices."
        case .studio:
            return "Adds adaptive background music for Read Aloud and local 512×512 album art for Ambient, Meetings, and Vibes."
        }
    }

    /// Short feature summary for compact cards (e.g. Onboarding).
    var compactHighlights: String {
        switch self {
        case .core:
            return "Fast dictation · Meetings & voiceprints · Read Aloud"
        case .smart:
            return "Local AI polish · Summaries · Mood & sounds · Extra voices"
        case .studio:
            return "Background music (SA3) · 512×512 Album Art & ⌥⇧I"
        }
    }

    /// Approximate total on-disk footprint for this tier (cumulative, in decimal GB).
    var approxTotalGB: Double {
        switch self {
        case .core: return 1.2
        case .smart: return 4.5
        case .studio: return 10.2
        }
    }

    /// Approximate incremental download over the previous tier (in decimal GB).
    var approxDeltaGB: Double {
        switch self {
        case .core: return 1.2
        case .smart: return 3.3
        case .studio: return 5.7
        }
    }

    var approxTotalLabel: String {
        String(format: "~%.1f GB", approxTotalGB)
    }

    var approxDeltaLabel: String {
        switch self {
        case .core: return "~1.2 GB"
        case .smart: return "+3.3 GB"
        case .studio: return "+5.7 GB"
        }
    }

    /// Components strictly introduced in this tier (disjoint across tiers).
    var componentsIntroduced: [ModelStorageComponent] {
        ModelStorageComponent.allCases.filter { $0.tier == self }
    }

    /// All components included in this tier (strictly cumulative: Tier 1 ⊂ Tier 2 ⊂ Tier 3).
    var components: [ModelStorageComponent] {
        ModelStorageComponent.allCases.filter { $0.tier <= self }
    }

    /// Components strictly above this tier that would be removed when trimming down to `self`.
    var componentsAbove: [ModelStorageComponent] {
        ModelStorageComponent.allCases.filter { $0.tier > self }
    }
}

// MARK: - Model Components & Exact Cache Paths

/// Every locally cached model pack managed by Yap, assigned to its exact capability tier.
enum ModelStorageComponent: String, CaseIterable, Identifiable, Sendable {
    // Tier 1 — Core Essentials (~1.2 GB)
    case fluidSpeechPro
    case yapRepair
    case nemotronDiarizer
    case weSpeaker
    case phononTTS

    // Tier 2 — Smart & Expressive (+3.3 GB over Tier 1)
    case localLLM
    case senseVoice
    case localVQE
    case campPlus
    case cedTiny
    case extraTTSVoices

    // Tier 3 — Full Studio (+5.7 GB over Tier 2)
    case stableAudioMusic
    case flux2KleinAlbumArt

    var id: String { rawValue }

    var tier: ModelStorageTier {
        switch self {
        case .fluidSpeechPro, .yapRepair, .nemotronDiarizer, .weSpeaker, .phononTTS:
            return .core
        case .localLLM, .senseVoice, .localVQE, .campPlus, .cedTiny, .extraTTSVoices:
            return .smart
        case .stableAudioMusic, .flux2KleinAlbumArt:
            return .studio
        }
    }

    var displayName: String {
        switch self {
        case .fluidSpeechPro: return "Fluid Speech Pro (ASR)"
        case .yapRepair: return "YapRepair-22M"
        case .nemotronDiarizer: return "Nemotron 3 Diarizer"
        case .weSpeaker: return "WeSpeaker Voiceprints"
        case .phononTTS: return "Phonon 31M (Everly)"
        case .localLLM: return "Local MLX Language Model"
        case .senseVoice: return "SenseVoice (Mood & Emotion)"
        case .localVQE: return "LocalVQE (Noise Cleanup)"
        case .campPlus: return "CAM++ (Speaker Stitching)"
        case .cedTiny: return "CED-Tiny (Sound Events)"
        case .extraTTSVoices: return "Extra Read Aloud Voices (Kokoro-ANE / Supertonic-3)"
        case .stableAudioMusic: return "Stable Audio 3 Small-Music (INT4)"
        case .flux2KleinAlbumArt: return "FLUX.2-Klein-4B-4bit (512×512 Album Art)"
        }
    }

    /// Nominal size in decimal bytes used for delta estimates before weights are on disk.
    var approxBytes: Int64 {
        switch self {
        case .fluidSpeechPro: return 652_000_000
        case .yapRepair: return 45_000_000
        case .nemotronDiarizer: return 190_000_000
        case .weSpeaker: return 120_000_000
        case .phononTTS: return 193_000_000
        case .localLLM: return 2_350_000_000
        case .senseVoice: return 250_000_000
        case .localVQE: return 25_000_000
        case .campPlus: return 30_000_000
        case .cedTiny: return 12_000_000
        case .extraTTSVoices: return 633_000_000
        case .stableAudioMusic: return 1_050_000_000
        case .flux2KleinAlbumArt: return 4_650_000_000
        }
    }

    /// Managed cache directories on disk for this component under `roots`.
    /// Never includes user data directories (Meetings, Ambient, History, Voiceprints, Config).
    func cacheDirectories(in roots: ModelStorageRoots) -> [URL] {
        switch self {
        case .fluidSpeechPro:
            return [roots.fluidAudioModelsRoot.appendingPathComponent("fluid-speech-pro-coreml", isDirectory: true)]
        case .yapRepair:
            return [roots.fluidAudioModelsRoot.appendingPathComponent("yap-repair-22m-coreml", isDirectory: true)]
        case .nemotronDiarizer:
            return [roots.fluidAudioModelsRoot.appendingPathComponent("nemotron-3-diarization", isDirectory: true)]
        case .weSpeaker:
            return [roots.fluidAudioModelsRoot.appendingPathComponent("speaker-diarization", isDirectory: true)]
        case .phononTTS:
            return [roots.ttsModelsRoot.appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true)]
        case .localLLM:
            return [
                roots.yapModelsRoot.appendingPathComponent("mlx", isDirectory: true),
                roots.fluidAudioModelsRoot.appendingPathComponent("lfm2.5-1.2b-instruct", isDirectory: true),
            ]
        case .senseVoice:
            return [roots.fluidAudioModelsRoot.appendingPathComponent(Repo.senseVoiceSmall.folderName, isDirectory: true)]
        case .localVQE:
            return [roots.fluidAudioModelsRoot.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true)]
        case .campPlus:
            return [roots.fluidAudioModelsRoot.appendingPathComponent(Repo.campPlus.folderName, isDirectory: true)]
        case .cedTiny:
            return [roots.fluidAudioModelsRoot.appendingPathComponent("yap-sound-tagger-coreml", isDirectory: true)]
        case .extraTTSVoices:
            return [
                roots.ttsModelsRoot.appendingPathComponent("kokoro-82m-coreml", isDirectory: true),
                roots.ttsModelsRoot.appendingPathComponent(Repo.kokoro.folderName, isDirectory: true),
                roots.ttsModelsRoot.appendingPathComponent(Repo.supertonic3.folderName, isDirectory: true),
                roots.ttsModelsRoot.appendingPathComponent(Repo.neuTts.folderName, isDirectory: true),
                roots.ttsModelsRoot.appendingPathComponent(Repo.chatterboxNano.folderName, isDirectory: true),
                roots.ttsModelsRoot.appendingPathComponent(Repo.chatterbox.folderName, isDirectory: true),
            ]
        case .stableAudioMusic:
            return [roots.yapModelsRoot.appendingPathComponent("sa3-small-music", isDirectory: true)]
        case .flux2KleinAlbumArt:
            return [roots.yapModelsRoot.appendingPathComponent("flux2-klein-4b-4bit", isDirectory: true)]
        }
    }
}

/// Filesystem roots inspected and managed by `ModelStorageInspector`.
/// Injectable so unit tests operate hermetically on temporary directories without touching user files.
struct ModelStorageRoots: Sendable, Equatable {
    /// Core ML ASR, diarizer, enhancement, and sound-tagger models (`~/Library/Application Support/FluidAudio/Models`).
    var fluidAudioModelsRoot: URL
    /// FluidAudio TTS models (`~/.cache/fluidaudio/Models`).
    var ttsModelsRoot: URL
    /// Yap-managed MLX LLM, SA3 music, and FLUX.2-Klein weights (`~/Library/Application Support/yap/models`).
    var yapModelsRoot: URL
    /// Yap Application Support root (used only to query free disk space; NEVER deleted).
    var yapSupportRoot: URL
    /// Whether `live` bundle resources (e.g. bundled YapRepair / CED-Tiny inside Yap.app) and HF cache fallback are checked.
    var isLiveEnvironment: Bool

    static var live: ModelStorageRoots {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ModelStorageRoots(
            fluidAudioModelsRoot: home.appendingPathComponent("Library/Application Support/FluidAudio/Models", isDirectory: true),
            ttsModelsRoot: home.appendingPathComponent(".cache/fluidaudio/Models", isDirectory: true),
            yapModelsRoot: Paths.support.appendingPathComponent("models", isDirectory: true),
            yapSupportRoot: Paths.support,
            isLiveEnvironment: true
        )
    }

    /// Creates an isolated root layout under `baseDirectory` for deterministic testing.
    static func custom(baseDirectory: URL) -> ModelStorageRoots {
        ModelStorageRoots(
            fluidAudioModelsRoot: baseDirectory.appendingPathComponent("FluidAudio/Models", isDirectory: true),
            ttsModelsRoot: baseDirectory.appendingPathComponent("fluidaudio-tts/Models", isDirectory: true),
            yapModelsRoot: baseDirectory.appendingPathComponent("yap/models", isDirectory: true),
            yapSupportRoot: baseDirectory.appendingPathComponent("yap", isDirectory: true),
            isLiveEnvironment: false
        )
    }

    var allowedManagedModelRoots: [URL] {
        [
            fluidAudioModelsRoot.standardizedFileURL,
            ttsModelsRoot.standardizedFileURL,
            yapModelsRoot.standardizedFileURL,
        ]
    }
}

// MARK: - Smart Storage & RAM Recommendation Engine

struct ModelTierRecommendation: Equatable, Sendable {
    let tier: ModelStorageTier
    let freeDiskBytes: Int64
    let ramBytes: UInt64
    let reason: String

    var ramGB: Int {
        LocalLLMModelChoice.gigabytes(ramBytes)
    }

    var freeDiskLabel: String {
        ModelTierRecommender.formatGB(freeDiskBytes)
    }

    /// Compact header chip string, e.g.:
    /// `"48.2 GB free · 36 GB RAM · Recommended: Full Studio (Tier 3)"`.
    var headerChipText: String {
        "\(freeDiskLabel) free · \(ramGB) GB RAM · Recommended: \(tier.shortName) (\(tier.tierLabel))"
    }
}

enum ModelTierRecommender {
    /// Decimal gigabyte (10^9 bytes), matching macOS Finder & System Settings storage reporting.
    static let bytesPerDecimalGB: Int64 = 1_000_000_000
    /// Minimum free disk space for Tier 3 (Full Studio): 30 GB.
    static let studioMinFreeDiskBytes: Int64 = 30 * bytesPerDecimalGB
    /// Minimum free disk space for Tier 2 (Smart & Expressive): 12 GB.
    static let smartMinFreeDiskBytes: Int64 = 12 * bytesPerDecimalGB
    /// Minimum unified memory for Tier 3 (Full Studio): 16 GiB (matches `LocalLLMModelChoice`).
    static let studioMinRAMBytes: UInt64 = 16 * 1024 * 1024 * 1024

    /// Queries real free disk space on the volume hosting Yap's Application Support folder.
    static func queryFreeDiskBytes(at url: URL = URL(fileURLWithPath: Paths.support.path)) -> Int64 {
        let target: URL
        if FileManager.default.fileExists(atPath: url.path) {
            target = url
        } else {
            target = FileManager.default.homeDirectoryForCurrentUser
        }
        let values = try? target.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values?.volumeAvailableCapacity, standard > 0 {
            return Int64(standard)
        }
        return 0
    }

    /// Pure deterministic storage & RAM recommendation rule.
    /// - `freeDisk >= 30 GB` AND `RAM >= 16 GB` → Tier 3 (Full Studio)
    /// - `freeDisk >= 12 GB` (either `12..<30 GB` free OR `RAM < 16 GB`) → Tier 2 (Smart & Expressive)
    /// - `freeDisk < 12 GB` → Tier 1 (Core Essentials)
    static func recommend(freeDiskBytes: Int64, ramBytes: UInt64) -> ModelTierRecommendation {
        let safeFree = max(0, freeDiskBytes)
        let freeLabel = formatGB(safeFree)
        let ramGB = LocalLLMModelChoice.gigabytes(ramBytes)

        if safeFree < smartMinFreeDiskBytes {
            return ModelTierRecommendation(
                tier: .core,
                freeDiskBytes: safeFree,
                ramBytes: ramBytes,
                reason: "\(freeLabel) free on disk — starting with Core Essentials keeps your Mac snappy."
            )
        }

        if safeFree >= studioMinFreeDiskBytes && ramBytes >= studioMinRAMBytes {
            return ModelTierRecommendation(
                tier: .studio,
                freeDiskBytes: safeFree,
                ramBytes: ramBytes,
                reason: "\(freeLabel) free on disk & \(ramGB) GB RAM — plenty of room for Full Studio."
            )
        }

        let reason: String
        if ramBytes < studioMinRAMBytes && safeFree >= studioMinFreeDiskBytes {
            reason = "\(ramGB) GB RAM — Tier 2 keeps local AI fast and responsive; you can add Studio later."
        } else {
            reason = "\(freeLabel) free on disk — Tier 2 keeps plenty of breathing room; you can add Studio later."
        }
        return ModelTierRecommendation(
            tier: .smart,
            freeDiskBytes: safeFree,
            ramBytes: ramBytes,
            reason: reason
        )
    }

    /// Evaluates the live Mac's real free disk space and unified RAM.
    static func recommendCurrent(diskURL: URL = URL(fileURLWithPath: Paths.support.path)) -> ModelTierRecommendation {
        recommend(
            freeDiskBytes: queryFreeDiskBytes(at: diskURL),
            ramBytes: ProcessInfo.processInfo.physicalMemory
        )
    }

    /// Formats a byte count cleanly in GB (1 decimal) or MB when under 1 GB.
    static func formatGB(_ bytes: Int64) -> String {
        let safe = max(0, bytes)
        if safe == 0 { return "0 GB" }
        let gb = Double(safe) / Double(bytesPerDecimalGB)
        if gb >= 0.95 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(safe) / 1_000_000.0
        if mb >= 1 {
            return String(format: "%.0f MB", mb)
        }
        return "<1 MB"
    }
}

// MARK: - Storage Inspection & Safe Trim

enum ModelTierInstallStatus: Equatable, Sendable {
    case installed
    case partiallyInstalled(installedCount: Int, totalCount: Int)
    case notInstalled

    var label: String {
        switch self {
        case .installed: return "Installed"
        case .partiallyInstalled: return "Partially installed"
        case .notInstalled: return "Not installed"
        }
    }

    var isFullyInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

struct ModelTierDiskUsageSnapshot: Equatable, Sendable {
    /// Non-overlapping on-disk bytes strictly inside each tier's own managed cache directories.
    let bytesByTier: [ModelStorageTier: Int64]
    /// Cumulative on-disk bytes for `tier` (sum of `t <= tier`).
    let cumulativeBytesByTier: [ModelStorageTier: Int64]
    /// Per-component managed bytes on disk.
    let componentBytes: [ModelStorageComponent: Int64]
    /// Per-component readiness/installed status.
    let componentInstalled: [ModelStorageComponent: Bool]
    /// Tier install status across each tier's cumulative components.
    let installStatusByTier: [ModelStorageTier: ModelTierInstallStatus]
    /// Real free disk space on the target volume.
    let freeDiskBytes: Int64
    /// Real unified RAM.
    let ramBytes: UInt64
    /// Deterministic hardware recommendation derived from `freeDiskBytes` and `ramBytes`.
    let recommendation: ModelTierRecommendation

    var totalModelBytes: Int64 {
        ModelStorageTier.allCases.reduce(0) { $0 + (bytesByTier[$1] ?? 0) }
    }

    /// Exact managed bytes that trimming down to `targetTier` will reclaim from disk.
    func reclaimableBytes(trimmingTo targetTier: ModelStorageTier) -> Int64 {
        ModelStorageTier.allCases
            .filter { $0 > targetTier }
            .reduce(0) { $0 + (bytesByTier[$1] ?? 0) }
    }

    /// Estimated bytes remaining to download to complete `targetTier`.
    func estimatedDownloadBytes(for targetTier: ModelStorageTier) -> Int64 {
        targetTier.components
            .filter { !(componentInstalled[$0] ?? false) }
            .reduce(0) { $0 + $1.approxBytes }
    }

    static var placeholder: ModelTierDiskUsageSnapshot {
        let rec = ModelTierRecommender.recommend(
            freeDiskBytes: 0,
            ramBytes: ProcessInfo.processInfo.physicalMemory
        )
        return ModelTierDiskUsageSnapshot(
            bytesByTier: [.core: 0, .smart: 0, .studio: 0],
            cumulativeBytesByTier: [.core: 0, .smart: 0, .studio: 0],
            componentBytes: [:],
            componentInstalled: [:],
            installStatusByTier: [.core: .notInstalled, .smart: .notInstalled, .studio: .notInstalled],
            freeDiskBytes: 0,
            ramBytes: rec.ramBytes,
            recommendation: rec
        )
    }
}

struct ModelTierTrimResult: Equatable, Sendable {
    let targetTier: ModelStorageTier
    let deletedPaths: [URL]
    let reclaimedBytes: Int64
    let errors: [String]
}

enum ModelStorageInspector {
    /// Synchronously measures actual bytes on disk per tier (non-overlapping).
    /// Call from a background queue or via `inspectAsync` so the main thread is never blocked.
    static func actualDiskUsageByTier(
        roots: ModelStorageRoots = .live,
        fileManager: FileManager = .default
    ) -> [ModelStorageTier: Int64] {
        var totals: [ModelStorageTier: Int64] = [.core: 0, .smart: 0, .studio: 0]
        for component in ModelStorageComponent.allCases {
            let bytes = managedBytesOnDisk(for: component, roots: roots, fileManager: fileManager)
            totals[component.tier, default: 0] += bytes
        }
        return totals
    }

    /// Full storage & installation snapshot across all 3 tiers.
    static func inspect(
        roots: ModelStorageRoots = .live,
        llmChoice: LocalLLMModelChoice = .auto,
        freeDiskBytes: Int64? = nil,
        ramBytes: UInt64? = nil,
        fileManager: FileManager = .default
    ) -> ModelTierDiskUsageSnapshot {
        var compBytes: [ModelStorageComponent: Int64] = [:]
        var compInstalled: [ModelStorageComponent: Bool] = [:]
        var bytesByTier: [ModelStorageTier: Int64] = [.core: 0, .smart: 0, .studio: 0]

        for component in ModelStorageComponent.allCases {
            let bytes = managedBytesOnDisk(for: component, roots: roots, fileManager: fileManager)
            compBytes[component] = bytes
            bytesByTier[component.tier, default: 0] += bytes
            compInstalled[component] = isComponentInstalled(
                component,
                roots: roots,
                llmChoice: llmChoice,
                managedBytes: bytes,
                fileManager: fileManager
            )
        }

        var cumulativeBytes: [ModelStorageTier: Int64] = [:]
        var running: Int64 = 0
        for tier in ModelStorageTier.allCases {
            running += bytesByTier[tier] ?? 0
            cumulativeBytes[tier] = running
        }

        var statuses: [ModelStorageTier: ModelTierInstallStatus] = [:]
        for tier in ModelStorageTier.allCases {
            let introduced = tier.componentsIntroduced
            let cumulative = tier.components
            let installedTotal = cumulative.filter { compInstalled[$0] ?? false }.count
            let installedOwn = introduced.filter { compInstalled[$0] ?? false }.count

            if installedTotal == cumulative.count {
                statuses[tier] = .installed
            } else if installedOwn == 0 && (tier == .core ? installedTotal == 0 : true) {
                // If none of this tier's own models are installed, treat higher tier as "Not installed"
                // rather than confusingly calling Tier 3 "Partially installed" just because Tier 1 exists.
                statuses[tier] = tier == .core
                    ? (installedTotal > 0 ? .partiallyInstalled(installedCount: installedTotal, totalCount: cumulative.count) : .notInstalled)
                    : .notInstalled
            } else {
                statuses[tier] = .partiallyInstalled(installedCount: installedTotal, totalCount: cumulative.count)
            }
        }

        let resolvedFreeDisk = freeDiskBytes ?? ModelTierRecommender.queryFreeDiskBytes(at: roots.yapSupportRoot)
        let resolvedRAM = ramBytes ?? ProcessInfo.processInfo.physicalMemory
        let recommendation = ModelTierRecommender.recommend(freeDiskBytes: resolvedFreeDisk, ramBytes: resolvedRAM)

        return ModelTierDiskUsageSnapshot(
            bytesByTier: bytesByTier,
            cumulativeBytesByTier: cumulativeBytes,
            componentBytes: compBytes,
            componentInstalled: compInstalled,
            installStatusByTier: statuses,
            freeDiskBytes: resolvedFreeDisk,
            ramBytes: resolvedRAM,
            recommendation: recommendation
        )
    }

    /// Asynchronously computes the storage snapshot off the main thread.
    static func inspectAsync(
        roots: ModelStorageRoots = .live,
        llmChoice: LocalLLMModelChoice = .auto
    ) async -> ModelTierDiskUsageSnapshot {
        await Task.detached(priority: .utility) {
            inspect(roots: roots, llmChoice: llmChoice)
        }.value
    }

    /// Safely deletes ONLY cached model weight directories belonging to tiers strictly above `targetTier`.
    /// Never touches Tier 1 core models, lower-tier models, or any user data (meetings, dictations, voiceprints).
    static func trim(
        to targetTier: ModelStorageTier,
        roots: ModelStorageRoots = .live,
        fileManager: FileManager = .default
    ) -> ModelTierTrimResult {
        let allowedRoots = roots.allowedManagedModelRoots
        var deleted: [URL] = []
        var reclaimed: Int64 = 0
        var errors: [String] = []

        for component in targetTier.componentsAbove {
            for dir in component.cacheDirectories(in: roots) {
                let canonical = dir.standardizedFileURL
                // Hard safety invariant: only delete strict descendants of the three managed model roots.
                guard isStrictDescendant(canonical, ofAny: allowedRoots) else {
                    errors.append("Skipped unsafe path outside managed model roots: \(canonical.path)")
                    continue
                }
                guard fileManager.fileExists(atPath: canonical.path) else { continue }
                let sizeBefore = directorySize(canonical, fileManager: fileManager)
                do {
                    try fileManager.removeItem(at: canonical)
                    deleted.append(canonical)
                    reclaimed += sizeBefore
                } catch {
                    errors.append("Could not remove \(canonical.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }

        return ModelTierTrimResult(
            targetTier: targetTier,
            deletedPaths: deleted,
            reclaimedBytes: reclaimed,
            errors: errors
        )
    }

    // MARK: - Internal Path & Size Helpers

    static func managedBytesOnDisk(
        for component: ModelStorageComponent,
        roots: ModelStorageRoots,
        fileManager: FileManager = .default
    ) -> Int64 {
        component.cacheDirectories(in: roots).reduce(0) { total, dir in
            total + directorySize(dir, fileManager: fileManager)
        }
    }

    static func isComponentInstalled(
        _ component: ModelStorageComponent,
        roots: ModelStorageRoots,
        llmChoice: LocalLLMModelChoice,
        managedBytes: Int64? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        if roots.isLiveEnvironment {
            switch component {
            case .fluidSpeechPro:
                return ModelID.fluidPro.isCached
            case .yapRepair:
                return SentenceRepairer.shared.isAvailable
            case .nemotronDiarizer:
                return MeetingModelsSetup.isNemotronDiarizerCached
            case .weSpeaker:
                return MeetingModelsSetup.isWeSpeakerCached
            case .phononTTS:
                return directoryHasRegularFile(
                    roots.ttsModelsRoot.appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true),
                    fileManager: fileManager
                )
            case .localLLM:
                return LocalLLMPaths.isCached(llmChoice)
            case .senseVoice:
                return MeetingEnhancementModel.senseVoice.isCached
            case .localVQE:
                return MeetingEnhancementModel.localVqe.isCached
            case .campPlus:
                return MeetingEnhancementModel.campPlus.isCached
            case .cedTiny:
                return MeetingSoundEventDetector.shared.isAvailable
            case .extraTTSVoices:
                return component.cacheDirectories(in: roots).contains {
                    directoryHasRegularFile($0, fileManager: fileManager)
                }
            case .stableAudioMusic:
                return NarrationMusicClient.isModelCached()
            case .flux2KleinAlbumArt:
                return LocalImageGenerator.isCached
            }
        }

        // Hermetic custom-roots mode (unit tests): installed when any cache dir has non-empty file content.
        if let managedBytes, managedBytes > 0 { return true }
        return component.cacheDirectories(in: roots).contains {
            directoryHasRegularFile($0, fileManager: fileManager)
        }
    }

    static func directorySize(_ url: URL, fileManager: FileManager = .default) -> Int64 {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize
                else { continue }
                total += Int64(size)
            }
        }
        return total
    }

    private static func directoryHasRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        if !isDir.boolValue {
            let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size > 0
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return false }
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               (values.fileSize ?? 0) > 0
            {
                return true
            }
        }
        return false
    }

    private static func isStrictDescendant(_ candidate: URL, ofAny roots: [URL]) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        for root in roots {
            let rootPath = root.standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if candidatePath.hasPrefix(prefix) && candidatePath.count > prefix.count {
                return true
            }
        }
        return false
    }
}

// MARK: - Live Coordinator (Background Downloads & Safe Trimming)

/// Main-actor observable coordinator shared across Onboarding and Settings → Models.
/// Handles non-blocking disk scans, cumulative tier downloads with live progress/cancel, and safe trim.
@MainActor
final class ModelStorageManager: ObservableObject {
    static let shared = ModelStorageManager()

    /// Posted whenever a tier install or trim changes cached model weights on disk.
    static let storageDidChangeNotification = Notification.Name("YapModelStorageDidChange")

    @Published private(set) var snapshot: ModelTierDiskUsageSnapshot = .placeholder
    @Published private(set) var hasLoadedSnapshot = false
    @Published private(set) var activeDownloadTier: ModelStorageTier?
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var downloadStepLabel: String?
    @Published private(set) var isTrimming = false
    @Published var statusError: String?

    private var downloadTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    var isDownloading: Bool { activeDownloadTier != nil }

    func refresh(llmChoice: LocalLLMModelChoice = .auto) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            let snap = await ModelStorageInspector.inspectAsync(roots: .live, llmChoice: llmChoice)
            guard !Task.isCancelled, let self else { return }
            self.snapshot = snap
            self.hasLoadedSnapshot = true
        }
    }

    /// Saves `config.selectedModelTier` and kicks off non-blocking background downloads for any
    /// missing models up through `tier`.
    func installTier(_ tier: ModelStorageTier, store: AppStore) {
        statusError = nil
        store.updateConfig { $0.selectedModelTier = tier }

        downloadTask?.cancel()
        activeDownloadTier = tier
        downloadProgress = 0.02
        downloadStepLabel = "Preparing \(tier.shortName) models…"

        let llmChoice = store.config.localLLMModel.resolved()
        let sink = EnhancementModelStateSink(store: store)

        // Kick off Tier 1 meeting models via existing MeetingController helper if missing.
        if !MeetingModelsSetup.isReady {
            store.onSetupMeetingModels?()
        }

        downloadTask = Task { [weak self] in
            guard let self else { return }
            var steps: [(label: String, run: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void)] = []

            // Tier 1: Default Read Aloud voice (Phonon 31M on macOS 15+)
            if #available(macOS 15.0, *), !(self.snapshot.componentInstalled[.phononTTS] ?? false) {
                steps.append(("Phonon 31M voice", { progress in
                    _ = try await PocketTtsSmallDownloader.ensurePack(.phonon31m) { p in
                        progress(min(1, max(0, p.fractionCompleted)))
                    }
                }))
            }

            // Tier 2: Smart & Expressive
            if tier >= .smart {
                if !MeetingEnhancementModel.senseVoice.isCached {
                    steps.append(("SenseVoice mood", { progress in
                        sink.post(.senseVoice, .downloading(0))
                        do {
                            try await MeetingEnhancementModel.senseVoice.download { frac in
                                sink.post(.senseVoice, .downloading(frac), onlyWhileDownloading: true)
                                progress(frac)
                            }
                            sink.post(.senseVoice, .ready)
                        } catch {
                            sink.post(.senseVoice, .failed(error.localizedDescription))
                            throw error
                        }
                    }))
                }
                if !MeetingEnhancementModel.localVqe.isCached {
                    steps.append(("LocalVQE noise cleanup", { progress in
                        sink.post(.localVqe, .downloading(0))
                        do {
                            try await MeetingEnhancementModel.localVqe.download { frac in
                                sink.post(.localVqe, .downloading(frac), onlyWhileDownloading: true)
                                progress(frac)
                            }
                            sink.post(.localVqe, .ready)
                        } catch {
                            sink.post(.localVqe, .failed(error.localizedDescription))
                            throw error
                        }
                    }))
                }
                if !MeetingEnhancementModel.campPlus.isCached {
                    steps.append(("CAM++ speaker stitching", { progress in
                        sink.post(.campPlus, .downloading(0))
                        do {
                            try await MeetingEnhancementModel.campPlus.download { frac in
                                sink.post(.campPlus, .downloading(frac), onlyWhileDownloading: true)
                                progress(frac)
                            }
                            sink.post(.campPlus, .ready)
                        } catch {
                            sink.post(.campPlus, .failed(error.localizedDescription))
                            throw error
                        }
                    }))
                }
                if llmChoice.engine == .mlx, SpeechRewriter.isMLXHelperAvailable, !LocalLLMPaths.isCached(llmChoice) {
                    steps.append((llmChoice.shortName, { progress in
                        let ok = await MLXModelDownloads.shared.download(llmChoice) { frac in
                            progress(frac)
                        }
                        if !ok {
                            throw NSError(
                                domain: "ModelStorageManager",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "\(llmChoice.shortName) download didn't finish."]
                            )
                        }
                    }))
                }
                if !(self.snapshot.componentInstalled[.extraTTSVoices] ?? false) {
                    steps.append(("Kokoro-ANE voices", { progress in
                        _ = try await KokoroAneResourceDownloader.ensureModels(variant: .english) { p in
                            progress(min(1, max(0, p.fractionCompleted)))
                        }
                    }))
                }
            }

            // Tier 3: Full Studio
            if tier >= .studio {
                if !NarrationMusicClient.isModelCached(), NarrationMusicClient.isBinaryAvailable() {
                    steps.append(("Stable Audio 3 Music", { progress in
                        let ok = await NarrationMusicClient.shared.downloadModel { frac in
                            progress(frac)
                        }
                        if !ok {
                            throw NSError(
                                domain: "ModelStorageManager",
                                code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Stable Audio 3 download didn't finish."]
                            )
                        }
                    }))
                }
                if !LocalImageGenerator.isCached, LocalLLMPaths.mlxBinary() != nil {
                    steps.append(("FLUX.2-Klein-4B Album Art", { progress in
                        try await LocalImageGenerator.shared.downloadModel { frac in
                            progress(frac)
                        }
                    }))
                }
            }

            let totalSteps = max(1, steps.count)
            var failures: [String] = []

            for (index, step) in steps.enumerated() {
                if Task.isCancelled { break }
                self.downloadStepLabel = "Downloading \(step.label)…"
                let base = Double(index) / Double(totalSteps)
                let span = 1.0 / Double(totalSteps)
                self.downloadProgress = max(0.02, base)

                do {
                    try await step.run { frac in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeDownloadTier == tier else { return }
                            let combined = base + span * min(1, max(0, frac))
                            self.downloadProgress = max(self.downloadProgress, min(0.99, combined))
                        }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if !Task.isCancelled {
                        failures.append("\(step.label): \(error.localizedDescription)")
                        Log.info("model storage: \(step.label) download failed: \(error.localizedDescription)")
                    }
                }
            }

            let cancelled = Task.isCancelled
            self.activeDownloadTier = nil
            self.downloadProgress = 0
            self.downloadStepLabel = nil
            if !cancelled && !failures.isEmpty {
                self.statusError = failures.first
            }

            let updated = await ModelStorageInspector.inspectAsync(roots: .live, llmChoice: llmChoice)
            self.snapshot = updated
            self.hasLoadedSnapshot = true
            NotificationCenter.default.post(name: Self.storageDidChangeNotification, object: nil)
        }
    }

    func cancelDownload(llmChoice: LocalLLMModelChoice = .auto) {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloadTier = nil
        downloadProgress = 0
        downloadStepLabel = nil
        Task {
            await MLXModelDownloads.shared.cancel(llmChoice)
            await NarrationMusicClient.shared.cancelDownload()
            await LocalImageGenerator.shared.cancelDownload()
            await MainActor.run {
                self.refresh(llmChoice: llmChoice)
            }
        }
    }

    /// Safely deletes cached weights above `targetTier` and updates `config.selectedModelTier`.
    /// Never touches Tier 1 core weights or any user data (meetings, dictations, voiceprints).
    func trimToTier(_ targetTier: ModelStorageTier, store: AppStore) {
        statusError = nil
        let llmChoice = store.config.localLLMModel.resolved()
        cancelDownload(llmChoice: llmChoice)
        isTrimming = true

        Task { [weak self] in
            // Stop local engines cleanly before removing their cached weights.
            if targetTier < .smart {
                await SpeechRewriter.shared.shutdown()
            }
            if targetTier < .studio {
                await NarrationMusicClient.shared.cancelDownload()
                await LocalImageGenerator.shared.cancelDownload()
            }

            let result = await Task.detached(priority: .userInitiated) {
                ModelStorageInspector.trim(to: targetTier, roots: .live)
            }.value

            guard let self else { return }
            store.updateConfig { $0.selectedModelTier = targetTier }
            if targetTier < .smart {
                for model in MeetingEnhancementModel.allCases {
                    store.enhancementModels[model] = model.isCached ? .ready : .notDownloaded
                }
            }

            self.isTrimming = false
            if let firstError = result.errors.first {
                self.statusError = firstError
            }
            let updated = await ModelStorageInspector.inspectAsync(roots: .live, llmChoice: llmChoice)
            self.snapshot = updated
            self.hasLoadedSnapshot = true
            NotificationCenter.default.post(name: LocalImageGenerator.modelStatusDidChangeNotification, object: nil)
            NotificationCenter.default.post(name: Self.storageDidChangeNotification, object: nil)
            Log.info(
                "model storage: trimmed to \(targetTier.rawValue) — freed \(ModelTierRecommender.formatGB(result.reclaimedBytes)) (\(result.deletedPaths.count) directories)"
            )
        }
    }
}

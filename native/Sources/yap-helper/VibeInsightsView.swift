import AppKit
import SwiftUI

// MARK: - Vibes & Mood Insights View (7 Distinct Minimal Layouts)

struct VibeInsightsView: View {
    @ObservedObject var store: AppStore
    var isActiveTab: Bool = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var report: VibeAnalytics.Report?
    @State private var loading = false
    @State private var activity = TabActivityState()
    @State private var hasLoadedCachedPersonas = false
    @State private var copiedCard = false
    @State private var showInfo = false
    @State private var showLayoutPicker = false
    @State private var customPersona: VibePersona?
    @State private var regenerating = false
    @State private var showVoiceCards = false
    @State private var comparisonPeer: String?
    @State private var selectedSpeakerID: String?
    @State private var speakerPersonas: [String: VibePersona] = [:]
    @State private var regeneratingSpeaker = false
    @State private var copiedSpeakerCard = false
    @State private var shareTask: Task<Void, Never>?
    @State private var reloadTask: Task<Void, Never>?
    /// Adaptive 3-stop palette & `768×384` (`2:1`) landscape artwork state for the full-bleed Vibes crown backdrop.
    @State private var vibeCoverPalette: CoverColorPalette? = nil
    @State private var vibeCoverImage: NSImage? = nil
    @State private var vibeCoverPath: String? = nil
    @State private var vibeCoverCaption: String = ""
    @State private var vibeCoverRevision = 0
    @State private var fallbackBrief: CoverArtBrief?
    @State private var isGeneratingVibeCover = false
    @State private var showVibeCoverPopover = false

    init(store: AppStore, isActiveTab: Bool = true) {
        _store = ObservedObject(wrappedValue: store)
        self.isActiveTab = isActiveTab
        _report = State(initialValue: store.previewVibesReport ?? store.lastVibeReport)
        _showVoiceCards = State(initialValue: store.previewVibesReport != nil)
        let state = TabActivityState()
        state.isActive = isActiveTab
        state.isDirty = store.previewVibesReport == nil
        _activity = State(initialValue: state)
    }

    struct VibeCoverManifest: Codable, Sendable {
        var archetypeTitle: String
        var chillScore: Int
        var fileName: String
        var line: String

        func matches(_ report: VibeAnalytics.Report) -> Bool {
            !report.isPersonProfile && archetypeTitle == report.displayArchetype.title &&
                (0...100).contains(chillScore) && abs(chillScore - report.yourChillScore) < 8
        }
    }

    /// `v3` (`768×384` landscape) primary manifest; `v2` remains readable as instant fallback.
    nonisolated private static func manifestURL(in directory: URL, version: String) -> URL {
        directory.appendingPathComponent("vibe-self-\(version)-manifest.json")
    }

    nonisolated private static func loadVibeCoverManifest(
        in directory: URL = LocalImageGenerator.vibeCoversDirectory
    ) -> (manifest: VibeCoverManifest, isLegacyV2: Bool)? {
        for version in [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion] {
            let url = manifestURL(in: directory, version: version)
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(VibeCoverManifest.self, from: data),
                  decoded.fileName == (decoded.fileName as NSString).lastPathComponent,
                  decoded.fileName.hasPrefix("vibe-self-"), decoded.fileName.hasSuffix(".png")
            else { continue }
            return (decoded, version == LocalImageGenerator.coverCacheVersion)
        }
        return nil
    }

    private var actions: VibeActions {
        VibeActions(
            isScanning: store.vibeScanInProgress,
            scanStatus: store.vibeScanStatus,
            copiedCard: copiedCard,
            canScanModel: store.enhancementModelState(.senseVoice).isReady,
            isActiveTab: isActiveTab,
            selectedLayout: store.vibeLayoutStyle,
            showInfo: $showInfo,
            showLayoutPicker: $showLayoutPicker,
            onSelectLayout: { style in
                showLayoutPicker = false
                withAnimation(.snappy(duration: 0.18)) {
                    store.setVibeLayoutStyle(style)
                }
            },
            onScanUntagged: { store.scanUntaggedMeetingsForMood(forceRescan: false) },
            onRescanAll: { store.scanUntaggedMeetingsForMood(forceRescan: true) },
            onShare: {
                if let report { share(report: report.applying(persona: customPersona), speakerID: nil) }
            },
            isRegenerating: regenerating,
            onRegenerate: { regeneratePersona() },
            onSelectSpeaker: { sp in
                guard !sp.isYou else { return }
                openSpeakerProfile(id: sp.id)
            }
        )
    }

    var body: some View {
        Group {
            if let report {
                if let spID = selectedSpeakerID, let profile = report.speakerProfile(for: spID) {
                    SpeakerVibeDetailView(
                        profile: profile,
                        trends: report.trends,
                        persona: speakerPersonas[spID],
                        isRegenerating: regeneratingSpeaker,
                        copiedCard: copiedSpeakerCard,
                        preparingCard: shareTask != nil,
                        onBack: { selectedSpeakerID = nil },
                        onCompare: {
                            comparisonPeer = spID
                            selectedSpeakerID = nil
                            showVoiceCards = false
                        },
                        onShare: {
                            share(report: profile.asReport(persona: speakerPersonas[spID]), speakerID: spID)
                        },
                        onRegenerate: { regenerateSpeakerPersona(for: profile) },
                        onOpenMeeting: { meetingID in
                            store.selectMeeting(id: meetingID)
                            store.selectedTab = .home
                        }
                    )
                    .transition(.opacity)
                } else if !showVoiceCards && !report.trends.days.isEmpty {
                    VibeBriefView(trends: report.trends, initialPeer: comparisonPeer, showCards: {
                        comparisonPeer = nil
                        showVoiceCards = true
                    }, open: { row in
                        if row.ambient { store.openAmbientMoment(id: row.id) }
                        else { store.openMeetingDetail(id: row.id) }
                    })
                } else {
                    VStack(spacing: 0) {
                        if !report.trends.days.isEmpty {
                            Button { showVoiceCards = false } label: {
                                Label("Back to Brief", systemImage: "chevron.left").font(.callout)
                            }.buttonStyle(.plain).padding(.horizontal, 20).padding(.top, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if report.totalYourSamples == 0 && report.speakers.isEmpty {
                            emptyState(report: report)
                        } else {
                            let applied = report.applying(persona: customPersona)
                            let coverCtx = makeVibeHeroCoverContext(report: applied)
                            layoutBody(report: applied, heroCover: coverCtx)
                                .id(store.vibeLayoutStyle)
                                .transition(.opacity)
                                .task(id: "\(applied.displayArchetype.title)|\(applied.yourChillScore)|\(store.config.vibeAlbumArtEnabled)") {
                                    await syncOrGenerateVibeCover(report: applied, force: false)
                                }
                        }
                    }
                }
            } else if loading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading your voice vibes…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VibePalette.paper(scheme))
        .background {
            TabActivityObserver { active in
                activity.isActive = active
                if active {
                    pushVibesBackdrop()
                    if store.previewVibesReport == nil && (report == nil || activity.isDirty) {
                        activity.isDirty = false
                        reloadReport(debounced: false)
                    }
                } else {
                    cancelShare()
                    if showInfo { showInfo = false }
                    if showLayoutPicker { showLayoutPicker = false }
                    if showVibeCoverPopover { showVibeCoverPopover = false }
                }
            }
        }
        .onAppear {
            if !hasLoadedCachedPersonas && store.previewVibesReport == nil {
                hasLoadedCachedPersonas = true
                Task.detached(priority: .userInitiated) {
                    let cached = VibePersonaGenerator.loadCached()
                    let speakers = VibePersonaGenerator.loadCachedSpeakers()
                    await MainActor.run {
                        if self.customPersona == nil { self.customPersona = cached }
                        if self.speakerPersonas.isEmpty { self.speakerPersonas = speakers }
                    }
                }
            }
            pushVibesBackdrop()
            if store.previewVibesReport == nil && (report == nil || activity.isDirty) {
                activity.isDirty = false
                reloadReport(debounced: false)
            }
        }
        .onDisappear {
            cancelShare()
            reloadTask?.cancel()
            reloadTask = nil
            store.vibesCoverBackdrop = nil
        }
        .onChange(of: store.config.vibeAlbumArtEnabled) { _, _ in pushVibesBackdrop() }
        .onChange(of: showVoiceCards) { _, _ in cancelShare(); pushVibesBackdrop() }
        .onChange(of: selectedSpeakerID) { _, _ in
            cancelShare()
            copiedSpeakerCard = false
            pushVibesBackdrop()
        }
        .onChange(of: store.historyRevision) { _, _ in
            guard store.previewVibesReport == nil else { return }
            if activity.isActive { reloadReport(debounced: true) } else { activity.isDirty = true }
        }
        .onChange(of: store.meetingsRevision) { _, _ in
            guard store.previewVibesReport == nil else { return }
            if activity.isActive { reloadReport(debounced: true) } else { activity.isDirty = true }
        }
        .onChange(of: store.vibeScanInProgress) { _, scanning in
            guard !scanning && store.previewVibesReport == nil else { return }
            if activity.isActive { reloadReport(debounced: false) } else { activity.isDirty = true }
        }
    }

    nonisolated private static func vibeArtInput(for report: VibeAnalytics.Report) -> CoverArtInput {
        let arch = report.displayArchetype
        let moodLabel = report.yourOverall.dominantMood.label.lowercased()
        let chill = report.yourChillScore
        let moodKey = chill <= 38 ? "intense" : (chill >= 72 ? "calm" : moodLabel)
        let peakTime = report.voiceDNA.peakHour.map { String(format: "%02d:30", $0) } ?? "21:30"
        return CoverArtInput(
            kind: .persona,
            id: "vibe-persona-\(arch.title)",
            title: arch.title,
            localTime: peakTime,
            durationSeconds: 600,
            speakers: 1,
            words: report.totalYourSamples * 14,
            mood: [moodKey: 1.0],
            topics: [arch.title, arch.tagline, moodLabel],
            recent: RecentCoverHistory.shared.recent()
        )
    }

    private func makeVibeHeroCoverContext(report: VibeAnalytics.Report) -> VibeHeroCoverContext? {
        guard store.config.vibeAlbumArtEnabled && report.totalYourSamples > 0 else { return nil }
        let hasCoverOrModel = vibeCoverImage != nil || store.imageModelAvailable || store.previewVibesCoverURL != nil
        guard hasCoverOrModel else { return nil }
        let fallbackColors = fallbackBrief.map { CoverFallbackGradient.colors(forBrief: $0) }
            ?? CoverFallbackGradient.colors(forMeetingTitle: report.displayArchetype.title, id: "vibes")
        return VibeHeroCoverContext(
            image: vibeCoverImage,
            palette: vibeCoverPalette,
            fallbackColors: fallbackColors,
            captionLine: vibeCoverCaption.isEmpty ? (fallbackBrief?.line ?? report.displayArchetype.tagline) : vibeCoverCaption,
            isGenerating: isGeneratingVibeCover,
            revision: vibeCoverRevision,
            canRegenerate: store.imageModelAvailable && store.previewVibesCoverURL == nil,
            showPopover: $showVibeCoverPopover,
            onRegenerate: {
                Task { await syncOrGenerateVibeCover(report: report, force: true) }
            }
        )
    }

    static func showsCover(enabled: Bool, samples: Int, speakerID: String?) -> Bool {
        enabled && samples > 0 && speakerID == nil
    }

    @MainActor
    private func pushVibesBackdrop() {
        let show = Self.showsCover(enabled: store.config.vibeAlbumArtEnabled,
                                   samples: report?.totalYourSamples ?? 0, speakerID: selectedSpeakerID)
            && (showVoiceCards || report?.trends.days.isEmpty == true)
            && (vibeCoverPath != nil || vibeCoverPalette != nil)
        let next: WindowCoverBackdrop? = show
            ? WindowCoverBackdrop(
                imagePath: vibeCoverPath,
                palette: vibeCoverPalette,
                height: 288,
                opacity: 0.56,
                revision: vibeCoverRevision,
                maskOpaqueStop: 0.36,
                scrimStyle: .standard,
                blurStyle: .progressiveCrown
            )
            : nil
        if store.vibesCoverBackdrop != next {
            store.vibesCoverBackdrop = next
        }
    }

    @MainActor
    private func applyVibeCover(url: URL, caption: String) async {
        let dur = reduceMotion ? 0.2 : 0.6
        let asset = await PageLoading.run { CoverAsset.load(url) }
        guard !Task.isCancelled else { return }
        let img = asset?.image
        let pal = asset?.palette
        withAnimation(.easeInOut(duration: dur)) {
            vibeCoverImage = img
            vibeCoverPath = img != nil ? url.standardizedFileURL.path : nil
            vibeCoverPalette = pal
            vibeCoverCaption = caption
            vibeCoverRevision &+= 1
        }
        pushVibesBackdrop()
    }

    @MainActor
    private func syncOrGenerateVibeCover(report: VibeAnalytics.Report, force: Bool) async {
        let input = await PageLoading.run { Self.vibeArtInput(for: report) }
        guard !Task.isCancelled else { return }
        fallbackBrief = await PageLoading.run { CoverArtDirector.fallbackBrief(for: input) }
        guard !Task.isCancelled else { return }
        if let previewURL = store.previewVibesCoverURL {
            let caption = await PageLoading.run { CoverImageMetadata.load(forImageAt: previewURL)?.line }
            await applyVibeCover(
                url: previewURL,
                caption: caption
                    ?? fallbackBrief?.line ?? report.displayArchetype.tagline
            )
            return
        }

        guard store.config.vibeAlbumArtEnabled && report.totalYourSamples > 0 else {
            vibeCoverImage = nil
            vibeCoverPath = nil
            vibeCoverPalette = nil
            pushVibesBackdrop()
            return
        }

        let arch = report.displayArchetype
        let chill = report.yourChillScore
        let loaded = await PageLoading.run { Self.loadVibeCoverManifest() }
        guard !Task.isCancelled else { return }

        if let loaded {
            let manifest = loaded.manifest
            let existingURL = LocalImageGenerator.vibeCoversDirectory.appendingPathComponent(manifest.fileName)
            let exists = await PageLoading.run { FileManager.default.fileExists(atPath: existingURL.path) }
            guard !Task.isCancelled else { return }
            if exists && vibeCoverPath != existingURL.standardizedFileURL.path {
                await applyVibeCover(url: existingURL, caption: manifest.line)
            } else if !exists && vibeCoverPath != nil {
                vibeCoverImage = nil
                vibeCoverPath = nil
                vibeCoverPalette = nil
                pushVibesBackdrop()
            }
            // Refresh rule: repaint on archetype title change, chill score move >= 8 points, legacy v2 -> v3 upgrade, or manual force.
            let shouldRepaint = force
                || !exists
                || loaded.isLegacyV2
                || !manifest.matches(report)
            if !shouldRepaint {
                return
            }
        }

        // Never trigger real GPU generation during off-screen preview renders without a preview URL.
        guard store.previewVibesReport == nil else { return }

        guard !Task.isCancelled, await PageLoading.run({ LocalImageGenerator.isCached }), !Task.isCancelled, !isGeneratingVibeCover else { return }
        isGeneratingVibeCover = true
        defer { isGeneratingVibeCover = false }

        let brief = await CoverArtDirector.direct(input: input)
        if Task.isCancelled { return }

        let hash = Flux2PromptSanitizer.contentHash(parts: [LocalImageGenerator.landscapeCoverCacheVersion, arch.title, "\(chill / 8)"])
        let destURL = LocalImageGenerator.vibeCoverURL(identifier: "self", contentHash: hash)
        let seed = force
            ? UInt64.random(in: 1...UInt64(UInt32.max))
            : Flux2PromptSanitizer.stableSeed(from: ["vibe-persona", LocalImageGenerator.landscapeCoverCacheVersion, arch.title, hash])

        do {
            _ = try await LocalImageGenerator.shared.generateCoverWithQA(
                brief: brief,
                destinationURL: destURL,
                seed: seed,
                width: LocalImageGenerator.landscapeCoverWidth,
                height: LocalImageGenerator.landscapeCoverHeight,
                forceRegenerate: force,
                backgroundCover: !force,
                recordHistory: true
            )
            if Task.isCancelled { return }
            let nextManifest = VibeCoverManifest(
                archetypeTitle: arch.title,
                chillScore: chill,
                fileName: destURL.lastPathComponent,
                line: brief.line
            )
            await PageLoading.run {
                guard let encoded = try? JSONEncoder().encode(nextManifest) else { return }
                try? FileManager.default.createDirectory(
                    at: LocalImageGenerator.vibeCoversDirectory,
                    withIntermediateDirectories: true
                )
                let url = Self.manifestURL(in: LocalImageGenerator.vibeCoversDirectory,
                                           version: LocalImageGenerator.landscapeCoverCacheVersion)
                try? encoded.write(to: url, options: .atomic)
            }
            await applyVibeCover(url: destURL, caption: brief.line)
        } catch {
            // Keep existing cover calmly on busy/deferral; retries on next appearance.
        }
    }

    @ViewBuilder
    private func layoutBody(report: VibeAnalytics.Report, heroCover: VibeHeroCoverContext?) -> some View {
        switch store.vibeLayoutStyle {
        case .almanac:
            AlmanacVibeLayout(report: report, actions: actions, heroCover: heroCover)
        case .portrait:
            PortraitFieldVibeLayout(report: report, actions: actions)
        case .instrument:
            InstrumentVibeLayout(report: report, actions: actions)
        case .journal:
            JournalVibeLayout(report: report, actions: actions)
        case .poster:
            PosterVibeLayout(report: report, actions: actions)
        case .orbit:
            OrbitVibeLayout(report: report, actions: actions)
        case .spotlight:
            SpotlightVibeLayout(report: report, actions: actions)
        }
    }

    private func emptyState(report: VibeAnalytics.Report) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 4) {
                Spacer()
                VibeTrendsButton(trends: report.trends)
                VibeLayoutSwitcherButton(actions: actions)
                VibeInfoTrigger(report: report, actions: actions)
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)

            Spacer()

            VStack(spacing: 12) {
                HStack(spacing: 3) {
                    Text("—")
                        .font(.system(size: 56, weight: .ultraLight))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.35))
                    BlinkingCaret(height: 36)
                }
                Text("Start building your Voice Vibe")
                    .font(.system(size: 20, design: .serif))
                    .italic()
                    .foregroundStyle(VibePalette.ink(scheme))
                Text(
                    store.enhancementModelState(.senseVoice).isReady
                        ? "Every dictation (on any model) and meeting turn is tagged locally on your Mac with SenseVoice. Scan your past meetings to populate your circle right away."
                        : "SenseVoice is downloading locally in the background. Once ready, every dictation and meeting turn will populate your chill index and named circle."
                )
                .font(.system(size: 12.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

                if report.untaggedMeetingCount > 0 && store.enhancementModelState(.senseVoice).isReady && !store.vibeScanInProgress {
                    Button {
                        store.scanUntaggedMeetingsForMood(forceRescan: false)
                    } label: {
                        Label("Scan \(report.untaggedMeetingCount) past meeting\(report.untaggedMeetingCount == 1 ? "" : "s")", systemImage: "waveform.badge.magnifyingglass")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.accent)
                    .padding(.top, 4)
                } else if store.vibeScanInProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(store.vibeScanStatus ?? "Scanning…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reloadReport(debounced: Bool = false) {
        reloadTask?.cancel()
        if report == nil { loading = true }
        let cache = store.vibeTranscripts
        reloadTask = Task.detached(priority: .userInitiated) {
            if debounced {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
            }
            let entries = History.entries(limit: 1001)
            let summaries = MeetingStore.listSessions()
            var docs: [MeetingTranscriptDocument] = []
            for summary in summaries {
                if Task.isCancelled { return }
                let dir = MeetingStore.sessionDirectory(id: summary.id)
                if let doc = cache.document(in: dir, encrypted: summary.isEncrypted) { docs.append(doc) }
            }
            let selfAliases = Set(
                SpeakerVoiceprintStore.load()
                    .filter { $0.isSelf == true }
                    .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
            var report = VibeAnalytics.buildReport(history: Array(entries.prefix(1000)), meetings: docs, youAliases: selfAliases)
            report.sendLatency = DictationSendLatencyStore().summary()
            if entries.count > 1000 { report.trends.truncatedThrough = entries.last?.date }
            let built = report
            if Task.isCancelled { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                if let selectedSpeakerID, built.speakerProfile(for: selectedSpeakerID) == nil {
                    self.selectedSpeakerID = nil
                }
                self.store.lastVibeReport = built
                self.report = built
                self.pushVibesBackdrop()
                self.loading = false
                self.refreshPersonaIfStale(for: built)
            }
        }
    }

    /// Keeps showing the last cached persona, and quietly asks the (already warm) local LLM for a
    /// fresh one when your Voice DNA fingerprint has moved on. Never cold-starts the model here.
    @MainActor
    private func refreshPersonaIfStale(for built: VibeAnalytics.Report) {
        let print = VibePersonaGenerator.fingerprint(for: built)
        guard customPersona?.fingerprint != print, built.totalYourSamples > 0 else { return }
        Task {
            if let fresh = await VibePersonaGenerator.generate(from: built) {
                customPersona = fresh
            }
        }
    }

    @MainActor
    private func regeneratePersona() {
        guard let report, !regenerating else { return }
        regenerating = true
        Task {
            let fresh = await VibePersonaGenerator.generate(from: report, force: true)
            if let fresh { customPersona = fresh }
            regenerating = false
        }
    }

    @MainActor
    private func openSpeakerProfile(id: String) {
        selectedSpeakerID = id
        copiedSpeakerCard = false
        guard let profile = report?.speakerProfile(for: id) else { return }
        let spReport = profile.asReport()
        let print = VibePersonaGenerator.fingerprint(for: spReport)
        guard speakerPersonas[id]?.fingerprint != print else { return }
        Task {
            if let fresh = await VibePersonaGenerator.generateForSpeaker(speakerID: id, from: spReport) {
                speakerPersonas[id] = fresh
            }
        }
    }

    @MainActor
    private func regenerateSpeakerPersona(for profile: VibeAnalytics.SpeakerProfile) {
        guard !regeneratingSpeaker else { return }
        regeneratingSpeaker = true
        let spReport = profile.asReport()
        Task {
            if let fresh = await VibePersonaGenerator.generateForSpeaker(speakerID: profile.id, from: spReport, force: true) {
                speakerPersonas[profile.id] = fresh
            }
            regeneratingSpeaker = false
        }
    }

    @MainActor
    private func cancelShare() {
        shareTask?.cancel()
        shareTask = nil
    }

    @MainActor
    private func share(report: VibeAnalytics.Report, speakerID: String?) {
        guard shareTask == nil else { return }
        guard store.config.vibeAlbumArtEnabled, report.totalYourSamples > 0 else {
            copyShareCard(report: report, artwork: nil)
            return
        }
        if store.previewVibesReport != nil {
            copyShareCard(report: report, artwork: speakerID == nil ? vibeCoverImage : nil)
            return
        }
        // Snapshot the report at click time. A slow render must never overwrite a later copy
        // or complete after the user has left this profile.
        let changeCount = NSPasteboard.general.changeCount
        shareTask = Task { @MainActor in
            let artwork = await Self.shareArtwork(report: report, speakerID: speakerID)
            guard !Task.isCancelled else { return }
            shareTask = nil
            guard speakerID == selectedSpeakerID, NSPasteboard.general.changeCount == changeCount else { return }
            copyShareCard(report: report, artwork: store.config.vibeAlbumArtEnabled ? artwork : nil)
        }
    }

    nonisolated static func speakerCoverURL(for report: VibeAnalytics.Report, speakerID: String) -> URL {
        let version = LocalImageGenerator.landscapeCoverCacheVersion
        let speaker = Flux2PromptSanitizer.contentHash(parts: ["speaker", speakerID])
        let hash = Flux2PromptSanitizer.contentHash(parts: [
            version, report.displayArchetype.title, report.displayArchetype.tagline, "\(report.yourChillScore / 8)"
        ])
        return LocalImageGenerator.vibeCoverURL(identifier: "speaker-\(speaker)", contentHash: hash)
    }

    nonisolated static func cachedShareArtwork(
        report: VibeAnalytics.Report, speakerID: String?, in directory: URL = LocalImageGenerator.vibeCoversDirectory
    ) -> NSImage? {
        let fileName: String
        if let speakerID {
            guard report.isPersonProfile, !speakerID.isEmpty else { return nil }
            fileName = speakerCoverURL(for: report, speakerID: speakerID).lastPathComponent
        } else {
            guard let (manifest, _) = loadVibeCoverManifest(in: directory), manifest.matches(report) else { return nil }
            fileName = manifest.fileName
        }
        return LocalImageGenerator.loadCachedImage(at: directory.appendingPathComponent(fileName))
    }

    /// The main profile already produces a cover, including manual regenerations. For another
    /// speaker, only spend GPU time on an explicit share and cache the result for that vibe.
    nonisolated private static func shareArtwork(report: VibeAnalytics.Report, speakerID: String?) async -> NSImage? {
        if let image = await PageLoading.run({ cachedShareArtwork(report: report, speakerID: speakerID) }) {
            return image
        }
        guard let speakerID, report.isPersonProfile, !speakerID.isEmpty,
              !Task.isCancelled, await PageLoading.run({ LocalImageGenerator.isCached }) else { return nil }
        let url = speakerCoverURL(for: report, speakerID: speakerID)
        let input = await PageLoading.run { vibeArtInput(for: report) }
        guard !Task.isCancelled else { return nil }
        let brief = await CoverArtDirector.direct(input: input)
        guard !Task.isCancelled else { return nil }
        let result = try? await LocalImageGenerator.shared.generateCoverWithQA(
            brief: brief, destinationURL: url,
            seed: Flux2PromptSanitizer.stableSeed(from: ["vibe-speaker", url.lastPathComponent]),
            width: LocalImageGenerator.landscapeCoverWidth, height: LocalImageGenerator.landscapeCoverHeight,
            backgroundCover: true, recordHistory: false)
        return result?.nsImage
    }

    @MainActor
    private func copyShareCard(report: VibeAnalytics.Report, artwork: NSImage?) {
        guard let rep = VibeExportSnapshot.renderBitmap(report: report, artwork: artwork),
              let png = rep.representation(using: .png, properties: [:]),
              let tiff = rep.tiffRepresentation
        else { return }

        // Put ONLY image representations (PNG + TIFF) on the pasteboard — omitting plain text
        // ensures pasting (⌘V) into X, Slack, Messages, Discord, and Notes always drops the image.
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.png, .tiff], owner: nil)
        pb.setData(png, forType: .png)
        pb.setData(tiff, forType: .tiff)

        if report.isPersonProfile {
            copiedSpeakerCard = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                copiedSpeakerCard = false
            }
        } else {
            copiedCard = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                copiedCard = false
            }
        }
    }
}

// MARK: - Shared Actions & Micro-Primitives

private struct VibeActions {
    let isScanning: Bool
    let scanStatus: String?
    let copiedCard: Bool
    let canScanModel: Bool
    var isExportSnapshot: Bool = false
    var isActiveTab: Bool = true
    var selectedLayout: VibeLayoutStyle = .almanac
    let showInfo: Binding<Bool>
    var showLayoutPicker: Binding<Bool> = .constant(false)
    var onSelectLayout: (VibeLayoutStyle) -> Void = { _ in }
    let onScanUntagged: () -> Void
    let onRescanAll: () -> Void
    let onShare: () -> Void
    var isRegenerating: Bool = false
    var onRegenerate: () -> Void = {}
    var onSelectSpeaker: (VibeAnalytics.SpeakerVibe) -> Void = { _ in }

    static let exportDummy = VibeActions(
        isScanning: false,
        scanStatus: nil,
        copiedCard: false,
        canScanModel: false,
        isExportSnapshot: true,
        isActiveTab: false,
        selectedLayout: .almanac,
        showInfo: .constant(false),
        showLayoutPicker: .constant(false),
        onSelectLayout: { _ in },
        onScanUntagged: {},
        onRescanAll: {},
        onShare: {}
    )
}

private struct VibeLayoutSwitcherButton: View {
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if !actions.isExportSnapshot {
            Button {
                actions.showLayoutPicker.wrappedValue.toggle()
            } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: (hovering || actions.showLayoutPicker.wrappedValue) ? 0.92 : 0.52))
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill((hovering || actions.showLayoutPicker.wrappedValue) ? VibePalette.ink(scheme, opacity: 0.08) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Switch Vibes layout · \(actions.selectedLayout.title)")
            .accessibilityLabel("Switch Vibes layout")
            .popover(isPresented: actions.showLayoutPicker, arrowEdge: .bottom) {
                VibeLayoutSwitcherPopover(
                    selection: actions.selectedLayout,
                    onSelect: actions.onSelectLayout
                )
            }
        }
    }
}

private struct VibeCoverInspectButton: View {
    let heroCover: VibeHeroCoverContext
    let accentColor: Color
    let archetypeTitle: String
    let isExportSnapshot: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if !isExportSnapshot {
            Button {
                heroCover.showPopover.wrappedValue.toggle()
            } label: {
                Image(systemName: "photo")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: (hovering || heroCover.showPopover.wrappedValue) ? 0.92 : 0.52))
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill((hovering || heroCover.showPopover.wrappedValue) ? VibePalette.ink(scheme, opacity: 0.08) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Inspect Voice DNA landscape artwork")
            .accessibilityLabel("Voice DNA artwork for \(archetypeTitle)")
            .popover(isPresented: heroCover.showPopover, arrowEdge: .bottom) {
                CoverArtPopover(
                    image: heroCover.image,
                    fallbackColors: heroCover.fallbackColors,
                    captionLine: heroCover.captionLine,
                    accentColor: accentColor,
                    suggestedSaveName: "yap-vibe-\(archetypeTitle.lowercased().replacingOccurrences(of: " ", with: "-")).png",
                    eyebrowLabel: "Voice DNA artwork",
                    isRegenerating: heroCover.isGenerating,
                    canRegenerate: heroCover.canRegenerate,
                    isLandscape: true,
                    onRegenerate: heroCover.onRegenerate
                )
            }
        }
    }
}

private struct VibeInfoTrigger: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if !actions.isExportSnapshot {
            Button {
                actions.showInfo.wrappedValue.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: (hovering || actions.showInfo.wrappedValue) ? 0.92 : 0.52))
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill((hovering || actions.showInfo.wrappedValue) ? VibePalette.ink(scheme, opacity: 0.08) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("How Voice Vibes works (100% local)")
            .popover(isPresented: actions.showInfo, arrowEdge: .bottom) {
                VibeHowItWorksPopover(
                    report: report,
                    isScanning: actions.isScanning,
                    scanStatus: actions.scanStatus,
                    onScanUntagged: {
                        actions.showInfo.wrappedValue = false
                        actions.onScanUntagged()
                    },
                    onRescanAll: {
                        actions.showInfo.wrappedValue = false
                        actions.onRescanAll()
                    }
                )
            }
        }
    }
}

/// Pure icon-only top-right action bar (`photo`, `square.grid.2x2`, `square.and.arrow.up`, `arrow.clockwise`, `info.circle`).
/// Zero bulky text pills and zero `"Mood 3/3..."` clipping — active scans show a crisp progress ring + tooltip.
private struct VibeActionLinkStrip: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    var heroCover: VibeHeroCoverContext? = nil
    var coverAccent: Color = Palette.accent
    var compact: Bool = false

    @Environment(\.colorScheme) private var scheme
    @State private var hoveringShare = false
    @State private var hoveringRefresh = false

    var body: some View {
        if !actions.isExportSnapshot {
            HStack(spacing: compact ? 2 : 4) {
                if let heroCover {
                    VibeCoverInspectButton(
                        heroCover: heroCover,
                        accentColor: coverAccent,
                        archetypeTitle: report.displayArchetype.title,
                        isExportSnapshot: actions.isExportSnapshot
                    )
                }

                VibeTrendsButton(trends: report.trends, labeled: true)
                VibeLayoutSwitcherButton(actions: actions)

                if report.totalYourSamples > 0 {
                    Button(action: actions.onShare) {
                        Image(systemName: actions.copiedCard ? "checkmark" : "square.and.arrow.up")
                            .font(.system(size: 12, weight: actions.copiedCard ? .semibold : .regular))
                            .foregroundStyle(
                                actions.copiedCard
                                    ? VibePalette.mood(.happy, scheme)
                                    : VibePalette.ink(scheme, opacity: hoveringShare ? 0.92 : 0.52)
                            )
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(hoveringShare ? VibePalette.ink(scheme, opacity: 0.08) : .clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringShare = $0 }
                    .help(actions.copiedCard ? "Copied Vibes card image" : "Copy Vibes image to clipboard")
                    .accessibilityLabel("Share Voice Vibes")

                    refreshOrScanButton
                }

                VibeInfoTrigger(report: report, actions: actions)
            }
            .fixedSize()
        }
    }

    private var refreshOrScanButton: some View {
        let isBusy = actions.isScanning || actions.isRegenerating
        let hasUntagged = report.untaggedMeetingCount > 0 && actions.canScanModel
        let tooltip: String = {
            if actions.isScanning {
                return actions.scanStatus ?? "Scanning meeting moods locally…"
            }
            if actions.isRegenerating {
                return "Regenerating persona with the on-device model…"
            }
            if hasUntagged {
                return "Refresh vibe · \(report.untaggedMeetingCount) unscanned meeting\(report.untaggedMeetingCount == 1 ? "" : "s") (right-click to scan)"
            }
            return "Refresh vibe with on-device model (right-click to rescan moods)"
        }()

        return Button {
            if hasUntagged && !actions.isScanning {
                actions.onScanUntagged()
            } else {
                actions.onRegenerate()
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.74)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: hoveringRefresh ? 0.92 : 0.52))
                    }
                }
                .frame(width: 24, height: 24)

                if !isBusy && hasUntagged {
                    Circle()
                        .fill(Palette.accent)
                        .frame(width: 5, height: 5)
                        .offset(x: -3, y: 3)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hoveringRefresh ? VibePalette.ink(scheme, opacity: 0.08) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .onHover { hoveringRefresh = $0 }
        .help(tooltip)
        .accessibilityLabel(isBusy ? (actions.scanStatus ?? "Scanning") : "Refresh vibe")
        .contextMenu {
            Button("Regenerate persona copy") {
                actions.onRegenerate()
            }
            if actions.canScanModel {
                if report.untaggedMeetingCount > 0 {
                    Button("Scan \(report.untaggedMeetingCount) unread meeting\(report.untaggedMeetingCount == 1 ? "" : "s")") {
                        actions.onScanUntagged()
                    }
                }
                Button("Rescan all meetings for mood") {
                    actions.onRescanAll()
                }
            }
        }
    }
}

private struct VibeHeroCoverContext {
    let image: NSImage?
    let palette: CoverColorPalette?
    let fallbackColors: (Color, Color)
    let captionLine: String
    let isGenerating: Bool
    let revision: Int
    let canRegenerate: Bool
    let showPopover: Binding<Bool>
    let onRegenerate: () -> Void
}

private struct BlinkingCaret: View {
    let height: CGFloat
    var width: CGFloat = 2
    var color: Color = Palette.accent
    var animate: Bool = true
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        if !animate {
            RoundedRectangle(cornerRadius: 0.5)
                .fill(color)
                .frame(width: width, height: height)
        } else {
            TabVisibilityReader { isActiveTab, windowOnScreen in
                let shouldBlink = WindowAnimationGate.shouldAnimate(
                    isActiveTab: isActiveTab,
                    isWindowOnScreen: windowOnScreen,
                    isWindowKey: activeState == .key,
                    reduceMotion: reduceMotion
                )
                RoundedRectangle(cornerRadius: 0.5)
                    .fill(color)
                    .frame(width: width, height: height)
                    .opacity(shouldBlink ? (dim ? 0.14 : 1.0) : 1.0)
                    .onAppear { syncAnimation(active: shouldBlink) }
                    .onChange(of: shouldBlink) { _, active in syncAnimation(active: active) }
                    .onDisappear { syncAnimation(active: false) }
            }
        }
    }

    private func syncAnimation(active: Bool) {
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { dim = false }
        if active {
            withAnimation(.easeInOut(duration: 0.53).repeatForever(autoreverses: true)) {
                dim = true
            }
        }
    }
}

/// Subtle "Regenerate vibe" icon: asks the on-device LLM for a fresh persona.
private struct VibeRegenerateButton: View {
    let actions: VibeActions
    var size: CGFloat = 11.5
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if !actions.isExportSnapshot {
            Button(action: actions.onRegenerate) {
                Group {
                    if actions.isRegenerating {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: size, weight: .regular))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: hovering ? 0.9 : 0.5))
                    }
                }
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(actions.isRegenerating)
            .onHover { hovering = $0 }
            .help("Regenerate vibe with the on-device model")
            .accessibilityLabel("Regenerate vibe")
        }
    }
}

/// Minimal sentence-case Voice DNA line: `158 wpm · 14 words/turn · 38% talk share · Peak 7:30 AM · “actually”`.
private struct VoiceDNAStrip: View {
    let dna: VibeAnalytics.VoiceDNA
    var compact: Bool = false
    var alignment: TextAlignment = .leading
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let time = VibeAnalytics.speakingTime(dna.speakingSeconds)
        let items = (time.map { ["\($0) spoken"] } ?? []) + dna.stripItems(compact: compact)
        if !items.isEmpty {
            Text(items.joined(separator: " · "))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.56))
                .multilineTextAlignment(alignment)
                .fixedSize(horizontal: false, vertical: true)
                .help(helpText)
        }
    }

    private var helpText: String {
        var bits: [String] = []
        if let style = dna.turnStyleLabel { bits.append(style) }
        if let share = dna.talkShareLabel { bits.append(share) }
        if let window = dna.peakWindowLabel { bits.append(window) }
        if dna.signaturePhrases.count > 1 {
            bits.append("You often say " + dna.signaturePhrases.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", "))
        }
        return (["Voice DNA, computed locally from your dictations and meeting turns"] + bits).joined(separator: " · ")
    }
}

private struct MoodStrand: View {
    let distribution: VibeAnalytics.MoodDistribution
    var height: CGFloat = 2.5
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1.5) {
                ForEach(VibePalette.moodOrder, id: \.self) { mood in
                    let f = distribution.fraction(for: mood)
                    if f > 0.005 {
                        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                            .fill(VibePalette.mood(mood, scheme))
                            .frame(width: max(3, geo.size.width * CGFloat(f) - 1.5))
                    }
                }
            }
        }
        .frame(height: height)
    }
}

private struct DottedLeader: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            Path { path in
                let y = geo.size.height - 3
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(VibePalette.ink(scheme, opacity: 0.18), style: StrokeStyle(lineWidth: 1, dash: [1, 3.5]))
        }
        .frame(height: 12)
    }
}

private extension VibeAnalytics.SpeakerVibe {
    var circleLabel: String { eligibleForRanking ? "\(chillScore)%" : "Early" }

    var spokenTime: String? { VibeAnalytics.speakingTime(speakingSeconds) }

    var evidenceHelp: String {
        var lines = ["\(totalSamples) tagged moments."]
        if let spokenTime { lines.append("\(spokenTime) spoken in saved conversations.") }
        if meetingCount > 0 { lines.append("\(meetingCount) call\(meetingCount == 1 ? "" : "s") with mood tags.") }
        if let share = talkSharePercent, let equal = equalSharePercent {
            lines.append("\(share)% of speaking time. An equal split across the speakers heard would be \(equal)%.")
        }
        if !eligibleForRanking { lines.append(VibeAnalytics.rankingRule) }
        return lines.joined(separator: " ")
    }
}

private func speakerMetaString(_ sp: VibeAnalytics.SpeakerVibe, short: Bool = false) -> String {
    let base = speakerCountString(sp, short: short)
    return [sp.spokenTime.map { "\($0) spoken" }, sp.talkSharePercent.map { "\($0)% airtime" }, sp.wordsPerMinute.map { "\($0) wpm" }, base]
        .compactMap { $0 }.joined(separator: " · ")
}

private func speakerCountString(_ sp: VibeAnalytics.SpeakerVibe, short: Bool) -> String {
    if sp.isYou {
        if short && sp.dictationCount > 0 { return "\(sp.totalSamples) moments" }
        if sp.dictationCount > 0 && sp.turnCount > 0 {
            return "\(sp.dictationCount) takes · \(sp.turnCount) turns"
        }
        if sp.dictationCount > 0 { return "\(sp.dictationCount) takes" }
        return "\(sp.turnCount) turns"
    }
    if short { return "\(sp.turnCount) turns" }
    return "\(sp.turnCount) turns · \(sp.meetingCount) call\(sp.meetingCount == 1 ? "" : "s")"
}

private func dayNumeral(_ shortLabel: String) -> String {
    shortLabel.split(separator: " ").last.map(String.init) ?? shortLabel
}

private func primaryAward(for speaker: VibeAnalytics.SpeakerVibe, in awards: [VibeAnalytics.Award]) -> VibeAnalytics.Award? {
    awards.first { award in
        if speaker.isYou { return award.isYou }
        return !award.isYou && award.winnerName.caseInsensitiveCompare(speaker.displayName) == .orderedSame
    }
}

/// Makes any circle speaker row clickable to open that person's unadjusted meeting-audio profile,
/// leaving the "You" row non-interactive and keeping zero visual clutter at rest.
private struct ClickableSpeakerRow<Content: View>: View {
    let speaker: VibeAnalytics.SpeakerVibe
    let actions: VibeActions
    var showsChevronOnHover: Bool = true
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if actions.isExportSnapshot {
            content()
        } else if speaker.isYou {
            // Reserve the exact same trailing chevron slot as clickable rows so right-aligned
            // metrics (e.g. `89%`) stay pixel-flush with every other speaker in Your circle.
            HStack(spacing: 4) {
                content()
                if showsChevronOnHover {
                    Color.clear
                        .frame(width: 8, height: 1)
                }
            }
        } else {
            Button {
                actions.onSelectSpeaker(speaker)
            } label: {
                HStack(spacing: 4) {
                    content()
                    if showsChevronOnHover {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: hovering ? 0.55 : 0.0))
                            .frame(width: 8)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering ? VibePalette.ink(scheme, opacity: scheme == .dark ? 0.055 : 0.045) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -6)
            .padding(.vertical, -3)
            .onHover { hovering = $0 }
            .help("View \(VibeExportSnapshot.displayName(speaker.displayName))’s Voice Vibe from meeting audio (unadjusted)")
        }
    }
}

// MARK: - 01 Almanac (Default)

private struct AlmanacVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    var heroCover: VibeHeroCoverContext? = nil
    @Environment(\.colorScheme) private var scheme

    private let gutterWidth: CGFloat = 76

    var body: some View {
        let coverAccent = heroCover?.palette?.accentColor(for: scheme) ?? Palette.accent
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Option 2: Full-bleed dimmed progressive-blur crown behind V2 "One left edge" editorial stack
                // with `89 | % chill` anchored cleanly on the far right and icon-only top-right chrome.
                heroContentStack(ruleColor: coverAccent)
                    .padding(.top, 18)
                    .padding(.bottom, 22)

                almanacSection("Last 14 days") {
                    let maxDay = max(1, report.timeline.map(\.total).max() ?? 1)
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(Array(report.timeline.enumerated()), id: \.element.id) { idx, day in
                            let isToday = idx == report.timeline.count - 1
                            VStack(spacing: 6) {
                                ZStack(alignment: .bottom) {
                                    Color.clear.frame(height: 54)
                                    if day.total > 0 {
                                        let h = max(12, CGFloat(day.total) / CGFloat(maxDay) * 52)
                                        VStack(spacing: 1) {
                                            ForEach(VibePalette.moodOrder.reversed(), id: \.self) { mood in
                                                let c = day.distribution.count(for: mood)
                                                if c > 0 {
                                                    Rectangle()
                                                        .fill(VibePalette.mood(mood, scheme))
                                                        .frame(width: 2, height: max(2, h * CGFloat(c) / CGFloat(day.total)))
                                                }
                                            }
                                        }
                                        .clipShape(Capsule())
                                        .help("\(day.shortLabel): \(day.chillScore)% chill · \(day.total) moments")
                                    } else {
                                        Circle()
                                            .fill(VibePalette.ink(scheme, opacity: 0.18))
                                            .frame(width: 2.5, height: 2.5)
                                            .padding(.bottom, 1)
                                    }
                                }
                                Text(dayNumeral(day.shortLabel))
                                    .font(.system(size: 9, weight: isToday ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isToday ? Palette.accent : VibePalette.ink(scheme, opacity: day.total > 0 ? 0.55 : 0.32))
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }

                if !report.awards.isEmpty {
                    almanacSection("Highlights") {
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible(), spacing: 24)],
                            spacing: 7
                        ) {
                            ForEach(report.awards) { award in
                                HStack(alignment: .lastTextBaseline, spacing: 6) {
                                    Text(award.title)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                                    DottedLeader()
                                    Text(award.winnerName)
                                        .font(.system(size: 13, design: .serif))
                                        .foregroundStyle(VibePalette.ink(scheme))
                                    Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? award.metricLabel)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                }
                            }
                        }
                    }
                }

                if !report.speakers.isEmpty {
                    almanacSection("Your circle") {
                        VStack(spacing: 7) {
                            ForEach(report.speakers) { sp in
                                ClickableSpeakerRow(speaker: sp, actions: actions) {
                                    HStack(spacing: 12) {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(sp.isYou ? Palette.accent : Color.clear)
                                                .frame(width: 4.5, height: 4.5)
                                                .frame(width: 6, alignment: .center)
                                            Text(sp.displayName)
                                                .font(.system(size: 12.5, weight: sp.isYou ? .semibold : .regular))
                                                .foregroundStyle(VibePalette.ink(scheme))
                                                .lineLimit(1)
                                        }
                                        .frame(width: 126, alignment: .leading)

                                        MoodStrand(distribution: sp.distribution, height: 2)
                                            .frame(width: 78)

                                        Text(speakerMetaString(sp))
                                            .font(.system(size: 11))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                            .lineLimit(1)

                                        Spacer(minLength: 8)

                                        Text(sp.circleLabel)
                                            .font(.system(size: 12, weight: sp.isYou ? .semibold : .regular).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme))
                                            .frame(width: 44, alignment: .trailing)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 27)
            .padding(.top, 0)
            .padding(.bottom, 20)
        }
    }

    private func heroContentStack(ruleColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 24) {
                // Left column: ONE unified left edge, zero clipping.
                VStack(alignment: .leading, spacing: 0) {
                    Text(report.displayArchetype.title)
                        .font(.system(size: 24, design: .serif))
                        .italic()
                        .foregroundStyle(VibePalette.ink(scheme))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(report.displayArchetype.tagline)
                        .font(.system(size: 13))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.84))
                        .lineSpacing(2)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 5)

                    VoiceDNAStrip(dna: report.voiceDNA)
                        .padding(.top, 7)

                    if let comp = report.chillComparison {
                        Rectangle()
                            .fill(VibePalette.hairline(scheme))
                            .frame(height: 0.5)
                            .padding(.top, 12)
                            .padding(.bottom, 10)

                        (
                            Text(comp.headline)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(VibePalette.ink(scheme))
                            + Text(" — \(comp.detail)")
                                .font(.system(size: 12.5))
                                .foregroundColor(VibePalette.ink(scheme, opacity: 0.68))
                        )
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Far right: icon-only action bar cleanly above `89 | % chill`.
                VStack(alignment: .trailing, spacing: 12) {
                    VibeActionLinkStrip(
                        report: report,
                        actions: actions,
                        heroCover: heroCover,
                        coverAccent: ruleColor
                    )

                    HStack(alignment: .center, spacing: 4) {
                        Text("\(report.yourChillScore)")
                            .font(.system(size: 70, weight: .ultraLight).monospacedDigit())
                            .foregroundStyle(VibePalette.ink(scheme))
                            .tracking(-2.5)
                        BlinkingCaret(
                            height: 48,
                            width: 1.25,
                            color: ruleColor.opacity(0.88),
                            animate: actions.isActiveTab && !actions.isExportSnapshot
                        )
                        .padding(.leading, 2)
                        Text("% chill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
                            .padding(.top, 26)
                            .padding(.leading, 3)
                    }
                    .fixedSize()
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            // Bottom full-width dotted ledger
            HStack(spacing: 24) {
                ledgerSplitRow(
                    label: "Dictations",
                    detail: report.yourDictations.total > 0
                        ? "\(report.yourDictations.total) takes · \(report.yourDictations.chillScore)%"
                        : "Waiting for takes"
                )
                ledgerSplitRow(
                    label: "Meetings",
                    detail: report.yourMeetings.total > 0
                        ? "\(report.yourMeetings.total) turns · \(report.yourMeetings.chillScore)%"
                        : "No tagged turns yet"
                )
            }
        }
    }

    private func almanacSection<Content: View>(
        _ label: String?,
        showTopRule: Bool = true,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            if showTopRule {
                Rectangle()
                    .fill(VibePalette.hairline(scheme))
                    .frame(height: 0.5)
            }
            HStack(alignment: .top, spacing: 14) {
                Text(label ?? "")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.5))
                    .frame(width: gutterWidth, alignment: .leading)
                    .padding(.top, 2)

                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 14)
        }
    }

    private func ledgerSplitRow(label: String, detail: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
            DottedLeader()
            Text(detail)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(VibePalette.ink(scheme))
        }
    }
}

// MARK: - 02 Portrait / Field

private struct PortraitFieldVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let leftW = min(268, max(224, geo.size.width * 0.35))
            HStack(spacing: 0) {
                // Fixed warm portrait pane
                VStack(alignment: .leading, spacing: 0) {
                    Text("Your vibe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))

                    Text(report.displayArchetype.title)
                        .font(.system(size: 25, design: .serif))
                        .foregroundStyle(VibePalette.ink(scheme))
                        .padding(.top, 8)

                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text("\(report.yourChillScore)")
                            .font(.system(size: 56, weight: .ultraLight).monospacedDigit())
                            .tracking(-2)
                            .foregroundStyle(VibePalette.ink(scheme))
                        Text("%")
                            .font(.system(size: 16, weight: .light))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                    }
                    .padding(.top, 6)

                    Text(report.displayArchetype.tagline)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                        .lineSpacing(2)
                        .padding(.top, 6)

                    VoiceDNAStrip(dna: report.voiceDNA, compact: true)
                        .padding(.top, 6)

                    // Proportional dictation vs meetings split rule
                    VStack(alignment: .leading, spacing: 8) {
                        let dCount = max(1, report.yourDictations.total)
                        let mCount = max(1, report.yourMeetings.total)
                        let sum = CGFloat(dCount + mCount)
                        GeometryReader { barGeo in
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(VibePalette.mood(.neutral, scheme))
                                    .frame(width: max(10, (barGeo.size.width - 4) * CGFloat(dCount) / sum))
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(VibePalette.mood(.happy, scheme).opacity(0.85))
                            }
                        }
                        .frame(height: 3)

                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Dictations")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                Text(report.yourDictations.total > 0 ? "\(report.yourDictations.chillScore)% · \(report.yourDictations.total)" : "Waiting")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                            }
                            Spacer()
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Meetings")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                Text(report.yourMeetings.total > 0 ? "\(report.yourMeetings.chillScore)% · \(report.yourMeetings.total)" : "None yet")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                            }
                        }
                    }
                    .padding(.top, 20)

                    Spacer(minLength: 14)

                    VStack(alignment: .leading, spacing: 12) {
                        Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                        if let comp = report.chillComparison {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(comp.headline)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme))
                                Text(comp.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
                            }
                        }
                        HStack(spacing: 8) {
                            Button(action: actions.onShare) {
                                Text(actions.copiedCard ? "Copied" : "Share card")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(MatteButtonStyle())
                            VibeRegenerateButton(actions: actions)

                            Spacer()

                            if actions.isScanning {
                                ProgressView().controlSize(.mini)
                            } else if report.untaggedMeetingCount > 0 && actions.canScanModel {
                                Button(action: actions.onScanUntagged) {
                                    Text("Scan \(report.untaggedMeetingCount) →")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Palette.accent)
                                }
                                .buttonStyle(.plain)
                            } else if actions.canScanModel {
                                Button(action: actions.onRescanAll) {
                                    Text("Rescan")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                                }
                                .buttonStyle(.plain)
                            }
                            VibeTrendsButton(trends: report.trends)
                            VibeLayoutSwitcherButton(actions: actions)
                            VibeInfoTrigger(report: report, actions: actions)
                        }
                    }
                }
                .padding(20)
                .frame(width: leftW, alignment: .leading)
                .frame(maxHeight: .infinity)
                .background(VibePalette.warmPane(scheme))
                .overlay(alignment: .top) {
                    Rectangle().fill(VibePalette.specular(scheme)).frame(height: 1)
                }
                .overlay(alignment: .trailing) {
                    LinearGradient(
                        colors: [.clear, VibePalette.hairline(scheme), VibePalette.hairline(scheme), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(width: 0.8)
                    .padding(.vertical, 16)
                }

                // Scrolling right field
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Smooth Bézier Calm Curve
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Last 14 days")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                Spacer()
                                Text("Dashed line = quiet days")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.34))
                            }
                            CalmBezierCurveChart(timeline: report.timeline)
                                .frame(height: 146)
                        }

                        if !report.awards.isEmpty {
                            VStack(spacing: 0) {
                                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                                LazyVGrid(
                                    columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible(), spacing: 18)],
                                    spacing: 12
                                ) {
                                    ForEach(report.awards) { award in
                                        HStack(alignment: .top, spacing: 8) {
                                            Circle()
                                                .fill(VibePalette.mood(award.mood, scheme))
                                                .frame(width: 6, height: 6)
                                                .padding(.top, 4)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack {
                                                    Text(award.title)
                                                        .font(.system(size: 10.5))
                                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
                                                    Spacer()
                                                    Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? award.metricLabel)
                                                        .font(.system(size: 10, design: .monospaced))
                                                        .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                                }
                                                Text(award.winnerName)
                                                    .font(.system(size: 14, design: .serif))
                                                    .foregroundStyle(VibePalette.ink(scheme))
                                            }
                                        }
                                    }
                                }
                                .padding(.vertical, 12)
                                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                            }
                        }

                        if !report.speakers.isEmpty {
                            VStack(alignment: .leading, spacing: 9) {
                                HStack {
                                    Text("Your circle")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                    Spacer()
                                    Text("Chill score")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.34))
                                        .padding(.trailing, actions.isExportSnapshot ? 0 : 12)
                                }
                                ForEach(report.speakers) { sp in
                                    ClickableSpeakerRow(speaker: sp, actions: actions) {
                                        HStack(spacing: 12) {
                                            HStack(spacing: 6) {
                                                Text(sp.displayName)
                                                    .font(.system(size: 12, weight: sp.isYou ? .semibold : .regular))
                                                    .foregroundStyle(VibePalette.ink(scheme))
                                                if sp.isYou {
                                                    Text("YOU")
                                                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                                        .foregroundStyle(Palette.accent)
                                                }
                                                Text(speakerMetaString(sp, short: true))
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.38))
                                            }
                                            Spacer()
                                            MoodStrand(distribution: sp.distribution, height: 3)
                                                .frame(width: 84)
                                            Text(sp.circleLabel)
                                                .font(.system(size: 12, weight: sp.isYou ? .semibold : .regular).monospacedDigit())
                                                .frame(width: 44, alignment: .trailing)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(22)
                }
            }
        }
    }
}

private struct CalmBezierCurveChart: View {
    let timeline: [VibeAnalytics.DailyPoint]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, size in
            let leftPad: CGFloat = 10
            let rightPad: CGFloat = 28
            let topPad: CGFloat = 12
            let bottomPad: CGFloat = 22
            let plotW = max(20, size.width - leftPad - rightPad)
            let plotH = max(20, size.height - topPad - bottomPad)

            func point(index: Int, chill: Int) -> CGPoint {
                let x = leftPad + (timeline.count > 1 ? CGFloat(index) / CGFloat(timeline.count - 1) * plotW : plotW / 2)
                let clamped = max(50, min(100, chill))
                let norm = CGFloat(clamped - 50) / 50.0
                let y = topPad + (1.0 - norm) * plotH
                return CGPoint(x: x, y: y)
            }

            // Ghost gridlines (100, 80, 60)
            for v in [100, 80, 60] {
                let y = point(index: 0, chill: v).y
                var grid = Path()
                grid.move(to: CGPoint(x: leftPad, y: y))
                grid.addLine(to: CGPoint(x: leftPad + plotW, y: y))
                ctx.stroke(grid, with: .color(VibePalette.hairline(scheme)), lineWidth: 0.6)
                let txt = Text("\(v)")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.36))
                ctx.draw(txt, at: CGPoint(x: size.width - 10, y: y), anchor: .trailing)
            }

            let active: [(Int, VibeAnalytics.DailyPoint)] = timeline.enumerated().compactMap { idx, day in
                day.total > 0 ? (idx, day) : nil
            }
            guard !active.isEmpty else { return }

            let coords = active.map { point(index: $0.0, chill: $0.1.chillScore) }
            let calmColor = VibePalette.mood(.neutral, scheme)

            // Soft area fill under active points
            if coords.count >= 2 {
                var area = Path()
                area.move(to: CGPoint(x: coords[0].x, y: topPad + plotH))
                area.addLine(to: coords[0])
                for i in 1..<coords.count {
                    let prev = coords[i - 1]
                    let curr = coords[i]
                    let midX = (prev.x + curr.x) / 2
                    area.addCurve(to: curr, control1: CGPoint(x: midX, y: prev.y), control2: CGPoint(x: midX, y: curr.y))
                }
                area.addLine(to: CGPoint(x: coords.last!.x, y: topPad + plotH))
                area.closeSubpath()
                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [calmColor.opacity(0.18), calmColor.opacity(0.0)]),
                        startPoint: CGPoint(x: 0, y: topPad),
                        endPoint: CGPoint(x: 0, y: topPad + plotH)
                    )
                )

                // Connect segments: solid if consecutive days, dashed if quiet gap
                for i in 0..<(active.count - 1) {
                    let gap = active[i + 1].0 - active[i].0
                    let p1 = coords[i]
                    let p2 = coords[i + 1]
                    let midX = (p1.x + p2.x) / 2
                    var seg = Path()
                    seg.move(to: p1)
                    seg.addCurve(to: p2, control1: CGPoint(x: midX, y: p1.y), control2: CGPoint(x: midX, y: p2.y))
                    if gap > 1 {
                        ctx.stroke(
                            seg,
                            with: .color(VibePalette.ink(scheme, opacity: 0.34)),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                        )
                    } else {
                        ctx.stroke(seg, with: .color(calmColor), lineWidth: 1.8)
                    }
                }
            }

            // Points & date labels
            for (idx, day) in active {
                let pt = point(index: idx, chill: day.chillScore)
                let isToday = idx == timeline.count - 1
                let col = isToday ? Palette.accent : VibePalette.mood(day.distribution.dominantMood, scheme)
                let r: CGFloat = isToday ? 4.0 : 3.2
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)), with: .color(col))
                let lbl = Text(dayNumeral(day.shortLabel))
                    .font(.system(size: 8.5, weight: isToday ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(isToday ? Palette.accent : VibePalette.ink(scheme, opacity: 0.42))
                ctx.draw(lbl, at: CGPoint(x: pt.x, y: size.height - 7), anchor: .center)
            }
        }
    }
}

// MARK: - 04 Instrument (Teenage Engineering Front Panel)

private struct InstrumentVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 0) {
                // LEFT COLUMN: Analog needle meter + A/B LED meters
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Chill meter")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                        Spacer()
                        Text("Calm band")
                            .font(.system(size: 10.5))
                            .foregroundStyle(VibePalette.mood(.neutral, scheme))
                    }

                    AnalogNeedleMeter(score: report.yourChillScore)
                        .frame(height: 118)

                    VStack(spacing: 3) {
                        Text(report.displayArchetype.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VibePalette.ink(scheme))
                        Text(report.chillComparison?.headline ?? report.displayArchetype.tagline)
                            .font(.system(size: 11.5, design: .serif))
                            .italic()
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.6))
                            .multilineTextAlignment(.center)
                        VoiceDNAStrip(dna: report.voiceDNA, compact: true, alignment: .center)
                            .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity)

                    Spacer(minLength: 20)
                    EtchedRule()

                    VStack(spacing: 12) {
                        ledMeterRow(
                            code: "Dictations",
                            score: report.yourDictations.chillScore,
                            count: report.yourDictations.total,
                            color: VibePalette.mood(.neutral, scheme)
                        )
                        ledMeterRow(
                            code: "Meetings",
                            score: report.yourMeetings.chillScore,
                            count: report.yourMeetings.total,
                            color: VibePalette.mood(.happy, scheme)
                        )
                    }
                }
                .padding(.trailing, 16)
                .frame(width: 214)

                EtchedVerticalRule()

                // CENTER COLUMN: 14-Channel LED Equalizer + Hardware Keys
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Last 14 days")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                        Spacer()
                        Text("\(report.totalYourSamples) moments")
                            .font(.system(size: 10.5))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.36))
                    }

                    let maxDay = max(1, report.timeline.map(\.total).max() ?? 1)
                    HStack(alignment: .bottom, spacing: 5) {
                        ForEach(Array(report.timeline.enumerated()), id: \.element.id) { idx, day in
                            let isToday = idx == report.timeline.count - 1
                            let lit = day.total > 0 ? max(2, min(10, Int((Double(day.total) / Double(maxDay) * 10.0).rounded()))) : 0
                            VStack(spacing: 3) {
                                ForEach((0..<10).reversed(), id: \.self) { segIdx in
                                    let isOn = segIdx < lit
                                    let isStandby = day.total == 0 && segIdx == 0
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(
                                            isOn
                                                ? ledMoodColor(day: day, segIndex: segIdx, totalLit: lit)
                                                : (isStandby ? VibePalette.ink(scheme, opacity: 0.14) : VibePalette.ink(scheme, opacity: 0.045))
                                        )
                                        .frame(height: 11)
                                }
                                if isToday {
                                    Circle()
                                        .fill(Palette.accent)
                                        .frame(width: 4.5, height: 4.5)
                                        .padding(.top, 2)
                                } else {
                                    Text(dayNumeral(day.shortLabel))
                                        .font(.system(size: 7.5, design: .monospaced))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.36))
                                        .padding(.top, 1)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .help(day.total > 0 ? "\(day.shortLabel): \(day.chillScore)% chill · \(day.total) moments" : "\(day.shortLabel): standby")
                        }
                    }
                    .padding(.vertical, 6)

                    Spacer(minLength: 18)
                    EtchedRule()

                    // Non-zero mood share strip
                    HStack(spacing: 12) {
                        ForEach(VibePalette.moodOrder, id: \.self) { mood in
                            let pct = Int((report.yourOverall.fraction(for: mood) * 100).rounded())
                            if pct > 0 {
                                Text("\(mood.label) \(pct)%")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(VibePalette.mood(mood, scheme))
                            }
                        }
                        Spacer()
                    }

                    // Hardware status LED + tactile keys
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(actions.isScanning || report.untaggedMeetingCount > 0 ? Palette.accent : VibePalette.mood(.happy, scheme))
                                .frame(width: 6, height: 6)
                            Text(
                                actions.isScanning
                                    ? (actions.scanStatus ?? "Scanning…")
                                    : (report.untaggedMeetingCount > 0 ? "\(report.untaggedMeetingCount) unscanned" : "Synced")
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.48))
                        }

                        Spacer()

                        if !actions.isScanning && actions.canScanModel {
                            if report.untaggedMeetingCount > 0 {
                                hardwareKey("Scan \(report.untaggedMeetingCount)", action: actions.onScanUntagged)
                            } else {
                                hardwareKey("Rescan", action: actions.onRescanAll)
                            }
                        }
                        hardwareKey(actions.copiedCard ? "Copied" : "Share", action: actions.onShare)
                        VibeRegenerateButton(actions: actions)
                        VibeTrendsButton(trends: report.trends)
                        VibeLayoutSwitcherButton(actions: actions)
                        VibeInfoTrigger(report: report, actions: actions)
                    }
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)

                EtchedVerticalRule()

                // RIGHT COLUMN: Fader Mixer + Mono Readouts
                VStack(alignment: .leading, spacing: 14) {
                    Text("Your circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))

                    VStack(spacing: 11) {
                        ForEach(report.speakers.prefix(6)) { sp in
                            ClickableSpeakerRow(speaker: sp, actions: actions, showsChevronOnHover: false) {
                                VStack(spacing: 4) {
                                    HStack {
                                        Text(sp.displayName)
                                            .font(.system(size: 11.5, weight: sp.isYou ? .semibold : .regular))
                                            .foregroundStyle(VibePalette.ink(scheme))
                                            .lineLimit(1)
                                        Spacer()
                                        if let time = sp.spokenTime {
                                            Text(time).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                        Text(sp.circleLabel)
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(sp.isYou ? Palette.accent : VibePalette.ink(scheme, opacity: 0.6))
                                    }
                                    GeometryReader { fGeo in
                                        let pos = CGFloat(max(8, min(96, sp.chillScore))) / 100.0
                                        ZStack(alignment: .leading) {
                                            Rectangle()
                                                .fill(VibePalette.ink(scheme, opacity: 0.18))
                                                .frame(height: 1)
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(sp.isYou ? Palette.accent : VibePalette.ink(scheme))
                                                .frame(width: 9, height: 11)
                                                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
                                                .offset(x: max(0, fGeo.size.width * pos - 4.5))
                                        }
                                    }
                                    .frame(height: 12)
                                    .opacity(sp.eligibleForRanking ? 1 : 0)
                                }
                            }
                        }
                    }

                    Spacer(minLength: 14)
                    if !report.awards.isEmpty {
                        EtchedRule()
                        Text("Highlights")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                        VStack(spacing: 5) {
                            ForEach(report.awards) { award in
                                HStack {
                                    Text(VibePalette.awardCode(award.id))
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.38))
                                        .frame(width: 30, alignment: .leading)
                                    Text(award.winnerName)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(VibePalette.ink(scheme))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? award.metricLabel)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                }
                            }
                        }
                    }
                }
                .padding(.leading, 16)
                .frame(width: 210)
            }
            .padding(22)
            .frame(maxWidth: .infinity, minHeight: 460, alignment: .top)
        }
        .background(VibePalette.panel(scheme))
    }

    private func ledMoodColor(day: VibeAnalytics.DailyPoint, segIndex: Int, totalLit: Int) -> Color {
        var stack: [MeetingEmotion] = []
        for mood in VibePalette.moodOrder {
            let frac = day.distribution.fraction(for: mood)
            if frac > 0 {
                let n = max(1, Int((frac * Double(totalLit)).rounded()))
                stack.append(contentsOf: repeatElement(mood, count: n))
            }
        }
        let chosen = segIndex < stack.count ? stack[segIndex] : day.distribution.dominantMood
        return VibePalette.mood(chosen, scheme).opacity(0.92)
    }

    private func ledMeterRow(code: String, score: Int, count: Int, color: Color) -> some View {
        let lit = count > 0 ? max(1, min(10, Int((Double(score) / 10.0).rounded()))) : 0
        return VStack(spacing: 4) {
            HStack {
                Text(code)
                    .font(.system(size: 10.5))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                Spacer()
                Text(count > 0 ? "\(score) · \(count)" : "—")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(VibePalette.ink(scheme))
            }
            HStack(spacing: 2.5) {
                ForEach(0..<10, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < lit ? color : VibePalette.ink(scheme, opacity: 0.12))
                        .frame(height: 6)
                }
            }
        }
    }

    private func hardwareKey(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(VibePalette.ink(scheme))
                .padding(.horizontal, 10)
                .frame(height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: scheme == .dark
                                    ? [Color.white.opacity(0.08), Color.white.opacity(0.025)]
                                    : [Color.white, Color(red: 0.92, green: 0.90, blue: 0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(VibePalette.ink(scheme, opacity: 0.16), lineWidth: 0.6)
                        )
                        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.08), radius: 1.5, y: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct AnalogNeedleMeter: View {
    let score: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, size in
            drawMeter(in: &ctx, size: size)
        }
    }

    private func drawMeter(in ctx: inout GraphicsContext, size: CGSize) {
        let cx = size.width / 2
        let cy = size.height * 0.72
        let r = min(size.width * 0.42, size.height * 0.62)

        for i in stride(from: 0, through: 100, by: 5) {
            let deg = -160.0 + (Double(i) / 100.0) * 140.0
            let rad = deg * .pi / 180.0
            let cosR = CGFloat(cos(rad))
            let sinR = CGFloat(sin(rad))
            let rIn: CGFloat = i % 20 == 0 ? (r - 11) : (i % 10 == 0 ? (r - 7) : (r - 4))
            var p = Path()
            p.move(to: CGPoint(x: cx + rIn * cosR, y: cy + rIn * sinR))
            p.addLine(to: CGPoint(x: cx + r * cosR, y: cy + r * sinR))
            let op: Double = i % 20 == 0 ? 0.62 : 0.18
            let lw: CGFloat = i % 20 == 0 ? 1.1 : 0.6
            ctx.stroke(p, with: .color(VibePalette.ink(scheme, opacity: op)), lineWidth: lw)

            if i == 0 || i == 50 || i == 100 {
                let lr = r - 21
                let t = Text("\(i)")
                    .font(.system(size: 7.5, design: .monospaced))
                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.38))
                ctx.draw(t, at: CGPoint(x: cx + lr * cosR, y: cy + lr * sinR), anchor: .center)
            }
        }

        var band = Path()
        band.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r + 3.5,
            startAngle: .degrees(-160 + 0.8 * 140),
            endAngle: .degrees(-20),
            clockwise: false
        )
        ctx.stroke(
            band,
            with: .color(VibePalette.mood(.neutral, scheme)),
            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
        )

        let clamped = max(0, min(100, score))
        let nRad = (-160.0 + (Double(clamped) / 100.0) * 140.0) * .pi / 180.0
        let nLen = r - 7
        var needle = Path()
        needle.move(to: CGPoint(x: cx, y: cy))
        needle.addLine(to: CGPoint(x: cx + nLen * CGFloat(cos(nRad)), y: cy + nLen * CGFloat(sin(nRad))))
        ctx.stroke(needle, with: .color(Palette.accent), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

        ctx.fill(Path(ellipseIn: CGRect(x: cx - 3, y: cy - 3, width: 6, height: 6)), with: .color(VibePalette.ink(scheme)))

        let valText = Text("\(score)%")
            .font(.system(size: 18, weight: .semibold).monospacedDigit())
            .foregroundStyle(VibePalette.ink(scheme))
        ctx.draw(valText, at: CGPoint(x: cx, y: size.height - 10), anchor: .center)
    }
}

private struct EtchedRule: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(scheme == .dark ? Color.black.opacity(0.55) : Color.black.opacity(0.12)).frame(height: 1)
            Rectangle().fill(scheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.75)).frame(height: 1)
        }
    }
}

private struct EtchedVerticalRule: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(scheme == .dark ? Color.black.opacity(0.55) : Color.black.opacity(0.12)).frame(width: 1)
            Rectangle().fill(scheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.75)).frame(width: 1)
        }
    }
}

// MARK: - 06 Journal (Editorial Voice Diary)

private struct JournalVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme

    private enum JournalItem: Identifiable {
        case day(VibeAnalytics.DailyPoint, isToday: Bool)
        case quiet(count: Int, id: String)

        var id: String {
            switch self {
            case .day(let d, _): return d.id
            case .quiet(_, let id): return id
            }
        }
    }

    private var collapsedEntries: [JournalItem] {
        // Most recent first, collapsing consecutive empty days into a single quiet line.
        let reversed = Array(report.timeline.enumerated().reversed())
        var out: [JournalItem] = []
        var quietStreak = 0
        var quietAnchor = ""
        for (idx, day) in reversed {
            let isToday = idx == report.timeline.count - 1
            if day.total > 0 {
                if quietStreak > 0 {
                    out.append(.quiet(count: quietStreak, id: "q-\(quietAnchor)"))
                    quietStreak = 0
                }
                out.append(.day(day, isToday: isToday))
            } else {
                if quietStreak == 0 { quietAnchor = day.id }
                quietStreak += 1
            }
        }
        if quietStreak > 0 && !out.isEmpty {
            out.append(.quiet(count: quietStreak, id: "q-\(quietAnchor)"))
        }
        return out
    }

    private func proseForDay(_ day: VibeAnalytics.DailyPoint) -> String {
        let dom = day.distribution.dominantMood.label.lowercased()
        let second = VibePalette.moodOrder
            .filter { $0 != day.distribution.dominantMood && day.distribution.count(for: $0) > 0 }
            .max { day.distribution.count(for: $0) < day.distribution.count(for: $1) }
        if let second {
            return "\(day.total) moment\(day.total == 1 ? "" : "s") · mostly \(dom), a touch \(second.label.lowercased())"
        }
        return "\(day.total) moment\(day.total == 1 ? "" : "s") · \(dom) throughout"
    }

    var body: some View {
        GeometryReader { geo in
            let marginW = min(232, max(195, geo.size.width * 0.31))
            HStack(spacing: 0) {
                // Main diary column
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            (
                                Text("Lately you’ve been a ")
                                    .font(.system(size: 20, design: .serif))
                                + Text(report.displayArchetype.title)
                                    .font(.system(size: 20, design: .serif))
                                    .italic()
                                + Text(" — ")
                                    .font(.system(size: 20, design: .serif))
                                + Text("\(report.yourChillScore)%")
                                    .font(.system(size: 19, weight: .medium).monospacedDigit())
                                + Text(" chill across ")
                                    .font(.system(size: 20, design: .serif))
                                + Text("\(report.totalYourSamples)")
                                    .font(.system(size: 19, weight: .medium).monospacedDigit())
                                + Text(" moments.")
                                    .font(.system(size: 20, design: .serif))
                            )
                            .foregroundStyle(VibePalette.ink(scheme))
                            .lineSpacing(3)

                            Text(journalSubtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                                .lineSpacing(2)
                            VoiceDNAStrip(dna: report.voiceDNA)
                        }

                        // Vertical timeline rail with collapsed quiet stretches
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(VibePalette.hairline(scheme))
                                .frame(width: 1)
                                .padding(.leading, 64)
                                .padding(.vertical, 6)

                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(collapsedEntries) { item in
                                    switch item {
                                    case .quiet(let count, _):
                                        HStack(spacing: 8) {
                                            Color.clear.frame(width: 52, height: 10)
                                            Circle()
                                                .fill(VibePalette.ink(scheme, opacity: 0.2))
                                                .frame(width: 3, height: 3)
                                                .frame(width: 16)
                                            Text("· · ·  \(count) quiet day\(count == 1 ? "" : "s")")
                                                .font(.system(size: 11))
                                                .italic()
                                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.36))
                                        }
                                    case .day(let day, let isToday):
                                        HStack(alignment: .center, spacing: 8) {
                                            Text(isToday ? "Today" : day.shortLabel)
                                                .font(.system(size: 10, weight: isToday ? .semibold : .regular, design: .monospaced))
                                                .foregroundStyle(isToday ? Palette.accent : VibePalette.ink(scheme, opacity: 0.42))
                                                .frame(width: 52, alignment: .trailing)

                                            ZStack {
                                                if isToday {
                                                    RoundedRectangle(cornerRadius: 1)
                                                        .fill(Palette.accent)
                                                        .frame(width: 2.5, height: 14)
                                                } else {
                                                    Circle()
                                                        .fill(VibePalette.mood(day.distribution.dominantMood, scheme))
                                                        .frame(width: 7, height: 7)
                                                }
                                            }
                                            .frame(width: 16)

                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(proseForDay(day))
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(VibePalette.ink(scheme, opacity: isToday ? 0.94 : 0.68))
                                                MoodStrand(distribution: day.distribution, height: isToday ? 3 : 2.5)
                                                    .frame(width: 136)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.top, 4)

                        // Inline scan / rescan prompt at foot of journal
                        VStack(alignment: .leading, spacing: 8) {
                            Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                            HStack(spacing: 6) {
                                if actions.isScanning {
                                    ProgressView().controlSize(.mini)
                                    Text(actions.scanStatus ?? "Reading meetings…")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                                } else if report.untaggedMeetingCount > 0 && actions.canScanModel {
                                    Text("\(report.untaggedMeetingCount) meeting\(report.untaggedMeetingCount == 1 ? " hasn’t" : "s haven’t") been read yet —")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.48))
                                    Button(action: actions.onScanUntagged) {
                                        Text("Scan now")
                                            .font(.system(size: 12, design: .serif))
                                            .italic()
                                            .foregroundStyle(Palette.accent)
                                    }
                                    .buttonStyle(.plain)
                                } else if actions.canScanModel {
                                    Text("All \(report.taggedMeetingCount) meeting\(report.taggedMeetingCount == 1 ? "" : "s") read locally —")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
                                    Button(action: actions.onRescanAll) {
                                        Text("Rescan all")
                                            .font(.system(size: 12, design: .serif))
                                            .italic()
                                            .foregroundStyle(Palette.accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .padding(24)
                }

                // Margin column
                VStack(alignment: .leading, spacing: 18) {
                    if !report.awards.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Highlights")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            ForEach(report.awards) { award in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(award.title)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
                                    Spacer()
                                    Text(award.winnerName)
                                        .font(.system(size: 13, design: .serif))
                                        .foregroundStyle(VibePalette.ink(scheme))
                                    Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? "")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                }
                            }
                        }
                    }

                    if !report.speakers.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                                .padding(.bottom, 6)
                            Text("Your circle")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            ForEach(report.speakers) { sp in
                                ClickableSpeakerRow(speaker: sp, actions: actions) {
                                    (
                                        Text(sp.displayName)
                                            .font(.system(size: 11.5, weight: sp.isYou ? .semibold : .medium))
                                            .foregroundStyle(sp.isYou ? Palette.accent : VibePalette.ink(scheme))
                                        + Text(" — ")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.35))
                                        + Text(sp.circleLabel)
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme))
                                        + Text(sp.spokenTime.map { ", \($0) spoken" } ?? "")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.68))
                                        + Text(sp.talkSharePercent.map { ", \($0)% airtime" } ?? "")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
                                    )
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }

                    Spacer()

                    VStack(spacing: 10) {
                        Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                        HStack {
                            VibeTrendsButton(trends: report.trends)
                            VibeLayoutSwitcherButton(actions: actions)
                            VibeInfoTrigger(report: report, actions: actions)
                            Text("100% local")
                                .font(.system(size: 10))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            Spacer()
                            Button(action: actions.onShare) {
                                Text(actions.copiedCard ? "Copied" : "Share card")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(MatteButtonStyle())
                            VibeRegenerateButton(actions: actions)
                        }
                    }
                }
                .padding(18)
                .frame(width: marginW, alignment: .leading)
                .frame(maxHeight: .infinity)
                .background(VibePalette.ink(scheme, opacity: 0.018))
                .overlay(alignment: .leading) {
                    Rectangle().fill(VibePalette.hairline(scheme)).frame(width: 0.5)
                }
            }
        }
    }

    private var journalSubtitle: String {
        var parts: [String] = []
        if let comp = report.chillComparison { parts.append(comp.headline + ".") }
        if report.yourDictations.total > 0 && report.yourMeetings.total > 0 {
            parts.append("Dictations sit at \(report.yourDictations.chillScore)% chill and meetings at \(report.yourMeetings.chillScore)%.")
        } else if report.yourMeetings.total > 0 {
            parts.append("\(report.yourMeetings.total) tagged meeting turns across \(report.taggedMeetingCount) call\(report.taggedMeetingCount == 1 ? "" : "s").")
        }
        return parts.isEmpty ? report.displayArchetype.tagline : parts.joined(separator: " ")
    }
}

// MARK: - 07 Poster (Swiss Typographic Poster)

private struct PosterVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                // Top 6-column split (4 cols cropped numeral | 2pt orange rule | 2 cols editorial stack)
                HStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        Text("\(report.yourChillScore)")
                            .font(.system(size: min(210, max(150, geo.size.height * 0.42)), weight: .ultraLight).monospacedDigit())
                            .tracking(-10)
                            .foregroundStyle(VibePalette.ink(scheme))
                            .offset(x: -12, y: -26)
                            .allowsHitTesting(false)

                        VStack {
                            Spacer()
                            HStack {
                                Text("Chill index · \(report.totalYourSamples) moments · on-device")
                                    .font(.system(size: 11))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                Spacer()
                            }
                            .padding(.horizontal, 22)
                            .padding(.bottom, 12)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                    Rectangle()
                        .fill(Palette.accent)
                        .frame(width: 2)

                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(report.displayArchetype.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(VibePalette.ink(scheme))
                            Spacer()
                            VibeTrendsButton(trends: report.trends)
                            VibeLayoutSwitcherButton(actions: actions)
                            VibeInfoTrigger(report: report, actions: actions)
                        }

                        Text(report.chillComparison.map { "\($0.headline) — \($0.detail)" } ?? report.displayArchetype.tagline)
                            .font(.system(size: 14, design: .serif))
                            .italic()
                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.65))
                            .lineSpacing(2)
                            .padding(.top, 8)

                        VoiceDNAStrip(dna: report.voiceDNA)
                            .padding(.top, 6)

                        Spacer(minLength: 10)

                        Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                            .padding(.bottom, 12)

                        HStack(alignment: .top, spacing: 18) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(report.yourDictations.total)")
                                    .font(.system(size: 26, weight: .light).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                                Text(report.yourDictations.total > 0 ? "takes · \(report.yourDictations.chillScore)%" : "takes")
                                    .font(.system(size: 10))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(report.yourMeetings.total)")
                                    .font(.system(size: 26, weight: .light).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                                Text(report.yourMeetings.total > 0 ? "turns · \(report.yourMeetings.chillScore)%" : "turns")
                                    .font(.system(size: 10))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            }
                        }

                        Spacer(minLength: 10)

                        if actions.isScanning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(actions.scanStatus ?? "Scanning…")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                            }
                        } else if report.untaggedMeetingCount > 0 && actions.canScanModel {
                            Button(action: actions.onScanUntagged) {
                                Text("Scan \(report.untaggedMeetingCount) unread meeting\(report.untaggedMeetingCount == 1 ? "" : "s") →")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Palette.accent)
                            }
                            .buttonStyle(.plain)
                        } else if actions.canScanModel {
                            Button(action: actions.onRescanAll) {
                                Text("Rescan all meetings →")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.55))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(20)
                    .frame(width: min(260, geo.size.width * 0.35), alignment: .leading)
                }

                // Full-width tactile 14-day ruler band
                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                TactileRulerChart(timeline: report.timeline)
                    .frame(height: 66)
                    .padding(.horizontal, 22)
                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)

                // Bottom 4-col Honors + Circle band
                HStack(spacing: 0) {
                    ForEach(Array(report.awards.prefix(4).enumerated()), id: \.element.id) { idx, award in
                        VStack(alignment: .leading) {
                            Text(award.title)
                                .font(.system(size: 10.5))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                .lineLimit(1)
                            Spacer()
                            Text(award.winnerName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(VibePalette.ink(scheme))
                                .lineLimit(1)
                            Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? award.metricLabel)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                .padding(.top, 1)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .trailing) {
                            Rectangle().fill(VibePalette.hairline(scheme)).frame(width: 0.5)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(report.speakers.prefix(4)) { sp in
                            ClickableSpeakerRow(speaker: sp, actions: actions, showsChevronOnHover: false) {
                                HStack {
                                    Text(sp.displayName)
                                        .font(.system(size: 11, weight: sp.isYou ? .semibold : .regular))
                                        .foregroundStyle(sp.isYou ? Palette.accent : VibePalette.ink(scheme))
                                        .lineLimit(1)
                                    Spacer()
                                    if let time = sp.spokenTime {
                                        Text(time).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    Text(sp.circleLabel)
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(VibePalette.ink(scheme))
                                }
                            }
                        }
                        Spacer()
                        HStack {
                            Spacer()
                            VibeRegenerateButton(actions: actions)
                            Button(action: actions.onShare) {
                                Text(actions.copiedCard ? "Copied" : "Share")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .overlay(Rectangle().stroke(VibePalette.ink(scheme, opacity: 0.4), lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(14)
                    .frame(width: 176)
                }
                .frame(height: 142)
            }
        }
    }
}

private struct TactileRulerChart: View {
    let timeline: [VibeAnalytics.DailyPoint]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, size in
            let baselineY = size.height - 22
            let maxDay = max(1, timeline.map(\.total).max() ?? 1)
            let count = max(2, timeline.count)
            let step = (size.width - 8) / CGFloat(count - 1)

            var rule = Path()
            rule.move(to: CGPoint(x: 4, y: baselineY))
            rule.addLine(to: CGPoint(x: size.width - 4, y: baselineY))
            ctx.stroke(rule, with: .color(VibePalette.ink(scheme, opacity: 0.35)), lineWidth: 0.7)

            for (i, day) in timeline.enumerated() {
                let x = 4 + CGFloat(i) * step
                let isToday = i == timeline.count - 1

                var maj = Path()
                maj.move(to: CGPoint(x: x, y: baselineY))
                maj.addLine(to: CGPoint(x: x, y: baselineY + 8))
                ctx.stroke(maj, with: .color(VibePalette.ink(scheme, opacity: 0.36)), lineWidth: 0.8)

                if i < timeline.count - 1 {
                    let mx = x + step / 2
                    var minor = Path()
                    minor.move(to: CGPoint(x: mx, y: baselineY))
                    minor.addLine(to: CGPoint(x: mx, y: baselineY + 4))
                    ctx.stroke(minor, with: .color(VibePalette.ink(scheme, opacity: 0.16)), lineWidth: 0.6)
                }

                if day.total > 0 {
                    let h = max(7, CGFloat(day.total) / CGFloat(maxDay) * (baselineY - 8))
                    let col = isToday ? Palette.accent : VibePalette.mood(day.distribution.dominantMood, scheme)
                    ctx.fill(Path(CGRect(x: x - 1.5, y: baselineY - h - 1, width: 3, height: h)), with: .color(col))
                }

                if i == 0 || i == timeline.count / 2 || isToday {
                    let label = isToday ? "Today" : day.shortLabel
                    let anc: UnitPoint = isToday ? .trailing : (i == 0 ? .leading : .center)
                    let t = Text(label)
                        .font(.system(size: 8, weight: isToday ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(isToday ? Palette.accent : VibePalette.ink(scheme, opacity: 0.42))
                    ctx.draw(t, at: CGPoint(x: x, y: size.height - 6), anchor: anc)
                }
            }
        }
    }
}

// MARK: - 09 Orbit (Celestial Circle Map)

private struct OrbitVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @State private var hoveredSpeakerID: String?

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                // Left orbital field
                ZStack {
                    RadialGradient(
                        colors: [Palette.accent.opacity(0.055), .clear],
                        center: .center,
                        startRadius: 2,
                        endRadius: 220
                    )

                    TabVisibilityReader { isActiveTab, windowOnScreen in
                        let orbitActive = WindowAnimationGate.shouldAnimate(
                            isActiveTab: isActiveTab && actions.isActiveTab,
                            isWindowOnScreen: windowOnScreen,
                            isWindowKey: activeState == .key,
                            reduceMotion: reduceMotion
                        )
                        if !orbitActive {
                            orbitCanvas(phaseDegrees: 0)
                        } else {
                            TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !orbitActive)) { tl in
                                let secs = tl.date.timeIntervalSinceReferenceDate
                                let deg = (secs / 120.0).truncatingRemainder(dividingBy: 1.0) * 360.0
                                orbitCanvas(phaseDegrees: deg)
                            }
                        }
                    }

                    VStack {
                        Spacer()
                        HStack {
                            Text("Radius = chill delta · rim = last 14 days")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.36))
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 12)
                    }
                }
                .frame(width: geo.size.width * 0.56)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(VibePalette.hairline(scheme)).frame(width: 0.5)
                }

                // Right editorial column
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("Your vibe")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                Spacer()
                                VibeTrendsButton(trends: report.trends)
                                VibeLayoutSwitcherButton(actions: actions)
                                VibeInfoTrigger(report: report, actions: actions)
                            }
                            Text(report.displayArchetype.title)
                                .font(.system(size: 24, design: .serif))
                                .foregroundStyle(VibePalette.ink(scheme))
                                .padding(.top, 2)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(report.yourChillScore)%")
                                    .font(.system(size: 40, weight: .ultraLight).monospacedDigit())
                                    .tracking(-1.5)
                                    .foregroundStyle(VibePalette.ink(scheme))
                                Text("chill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                            }
                            Text(report.chillComparison.map { "\($0.headline). Closer orbits share your composure." } ?? report.displayArchetype.tagline)
                                .font(.system(size: 11.5))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.6))
                                .lineSpacing(2)
                                .padding(.top, 2)
                            VoiceDNAStrip(dna: report.voiceDNA, compact: true)
                                .padding(.top, 2)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                Circle().fill(VibePalette.mood(.neutral, scheme)).frame(width: 6, height: 6)
                                Text(report.yourDictations.total > 0 ? "Dictations · \(report.yourDictations.chillScore)% (\(report.yourDictations.total) takes)" : "Dictations · waiting for takes")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.85))
                            }
                            HStack(spacing: 7) {
                                Circle().fill(VibePalette.mood(.happy, scheme)).frame(width: 6, height: 6)
                                Text(report.yourMeetings.total > 0 ? "Meetings · \(report.yourMeetings.chillScore)% (\(report.yourMeetings.total) turns)" : "Meetings · no tagged turns")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.85))
                            }
                        }

                        if !report.awards.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                Text("Highlights")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                    .padding(.bottom, 6)
                                ForEach(report.awards) { award in
                                    let matchedSpeaker = report.speakers.first {
                                        !$0.isYou && $0.displayName.caseInsensitiveCompare(award.winnerName) == .orderedSame
                                    }
                                    Button {
                                        if let sp = matchedSpeaker { actions.onSelectSpeaker(sp) }
                                    } label: {
                                        HStack {
                                            Text(award.title)
                                                .font(.system(size: 11))
                                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.48))
                                            Spacer()
                                            Text(award.winnerName)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(VibePalette.mood(award.mood, scheme))
                                            Text(award.metricLabel.split(separator: " ").first.map(String.init) ?? "")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                                        }
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(matchedSpeaker == nil)
                                    .overlay(alignment: .bottom) {
                                        Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                                    }
                                }
                            }
                        }

                        HStack {
                            Button(action: actions.onShare) {
                                Text(actions.copiedCard ? "Copied" : "Share card")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(MatteButtonStyle())
                            VibeRegenerateButton(actions: actions)

                            Spacer()

                            if actions.isScanning {
                                HStack(spacing: 5) {
                                    ProgressView().controlSize(.mini)
                                    Text(actions.scanStatus ?? "Scanning…")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                            } else if report.untaggedMeetingCount > 0 && actions.canScanModel {
                                Button(action: actions.onScanUntagged) {
                                    Text("Scan \(report.untaggedMeetingCount) →")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Palette.accent)
                                }
                                .buttonStyle(.plain)
                            } else if actions.canScanModel {
                                Button(action: actions.onRescanAll) {
                                    Text("Rescan →")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.58))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .padding(22)
                }
            }
        }
    }

    private func sectorBaseAngle(_ mood: MeetingEmotion) -> Double {
        switch mood {
        case .neutral:   return -90
        case .happy:     return -18
        case .surprised: return 54
        case .angry:     return 126
        case .sad:       return 198
        }
    }

    private func orbitCanvas(phaseDegrees: Double) -> some View {
        Canvas { ctx, size in
            drawOrbit(in: &ctx, size: size, phaseDegrees: phaseDegrees)
        }
    }

    private func drawOrbit(in ctx: inout GraphicsContext, size: CGSize, phaseDegrees: Double) {
        let cx = size.width / 2
        let cy = size.height / 2 - 4
        let maxR = min(size.width, size.height) * 0.37

        let sectors: [(String, Double)] = [
            ("Calm", -90), ("Upbeat", -18), ("Excited", 54), ("Heated", 126), ("Reflective", 198),
        ]
        for (lbl, deg) in sectors {
            let rad = deg * .pi / 180.0
            let cosR = CGFloat(cos(rad))
            let sinR = CGFloat(sin(rad))
            var spoke = Path()
            spoke.move(to: CGPoint(x: cx, y: cy))
            spoke.addLine(to: CGPoint(x: cx + (maxR + 4) * cosR, y: cy + (maxR + 4) * sinR))
            ctx.stroke(spoke, with: .color(VibePalette.hairline(scheme)), lineWidth: 0.6)

            let lr = maxR + 22
            let txt = Text(lbl)
                .font(.system(size: 9.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.38))
            ctx.draw(txt, at: CGPoint(x: cx + lr * cosR, y: cy + lr * sinR), anchor: .center)
        }

        let ringFracs: [(CGFloat, Double)] = [(0.30, 0.45), (0.54, 0.34), (0.78, 0.25), (1.0, 0.24)]
        for (f, op) in ringFracs {
            let r = maxR * f
            var ring = Path()
            ring.addArc(
                center: CGPoint(x: cx, y: cy),
                radius: r,
                startAngle: .degrees(phaseDegrees),
                endAngle: .degrees(phaseDegrees + 360),
                clockwise: false
            )
            ctx.stroke(
                ring,
                with: .color(VibePalette.ink(scheme, opacity: op)),
                style: StrokeStyle(lineWidth: 0.7, dash: [2.5, 4.5])
            )
        }

        let count = max(1, report.timeline.count)
        for (i, day) in report.timeline.enumerated() {
            let isToday = i == count - 1
            let deg = -90.0 - Double(count - 1 - i) * (360.0 / Double(count))
            let rad = deg * .pi / 180.0
            let cosR = CGFloat(cos(rad))
            let sinR = CGFloat(sin(rad))
            if isToday {
                var tick = Path()
                tick.move(to: CGPoint(x: cx + (maxR - 5) * cosR, y: cy + (maxR - 5) * sinR))
                tick.addLine(to: CGPoint(x: cx + (maxR + 6) * cosR, y: cy + (maxR + 6) * sinR))
                ctx.stroke(tick, with: .color(Palette.accent), lineWidth: 1.8)
            } else if day.total > 0 {
                let bx = cx + maxR * cosR
                let by = cy + maxR * sinR
                ctx.fill(
                    Path(ellipseIn: CGRect(x: bx - 3.2, y: by - 3.2, width: 6.4, height: 6.4)),
                    with: .color(VibePalette.mood(day.distribution.dominantMood, scheme))
                )
            } else {
                var tick = Path()
                tick.move(to: CGPoint(x: cx + (maxR - 2) * cosR, y: cy + (maxR - 2) * sinR))
                tick.addLine(to: CGPoint(x: cx + (maxR + 2) * cosR, y: cy + (maxR + 2) * sinR))
                ctx.stroke(tick, with: .color(VibePalette.ink(scheme, opacity: 0.18)), lineWidth: 0.8)
            }
        }

        let others = Array(report.comparisonPeers.prefix(8))
        let maxTurns = max(1, others.map(\.totalSamples).max() ?? 1)
        var moodBuckets: [MeetingEmotion: Int] = [:]
        for (idx, sp) in others.enumerated() {
            let b = moodBuckets[sp.dominantMood, default: 0]
            moodBuckets[sp.dominantMood] = b + 1
            let baseDeg = sectorBaseAngle(sp.dominantMood)
            let spread: Double = b == 0 ? 14.0 : Double((b % 2 == 1 ? -1 : 1) * (14 + b * 12))
            let rad = (baseDeg + spread) * .pi / 180.0
            let cosR = CGFloat(cos(rad))
            let sinR = CGFloat(sin(rad))
            let delta = abs(report.circleChillScore - sp.chillScore)
            let scaled = maxR * 0.22 + CGFloat(delta) / 30.0 * maxR * 0.62
            let dist = min(maxR * 0.84, max(maxR * 0.24, scaled))
            let px = cx + dist * cosR
            let py = cy + dist * sinR
            let dotR = 4.5 + CGFloat(sp.totalSamples) / CGFloat(maxTurns) * 3.5
            let col = VibePalette.mood(sp.dominantMood, scheme)

            if idx == 0 {
                var link = Path()
                link.move(to: CGPoint(x: cx, y: cy))
                link.addLine(to: CGPoint(x: px, y: py))
                ctx.stroke(link, with: .color(VibePalette.ink(scheme, opacity: 0.25)), style: StrokeStyle(lineWidth: 0.7, dash: [2, 2]))
            }

            let haloR = dotR + 4
            ctx.fill(Path(ellipseIn: CGRect(x: px - haloR, y: py - haloR, width: haloR * 2, height: haloR * 2)), with: .color(col.opacity(0.15)))
            ctx.fill(Path(ellipseIn: CGRect(x: px - dotR, y: py - dotR, width: dotR * 2, height: dotR * 2)), with: .color(col))

            let nameText = Text("\(sp.displayName) ")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(VibePalette.ink(scheme))
            let scoreText = Text(sp.circleLabel)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
            ctx.draw(nameText + scoreText, at: CGPoint(x: px + dotR + 6, y: py), anchor: .leading)
        }

        ctx.fill(Path(ellipseIn: CGRect(x: cx - 12, y: cy - 12, width: 24, height: 24)), with: .color(Palette.accent.opacity(0.18)))
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 5.5, y: cy - 5.5, width: 11, height: 11)), with: .color(Palette.accent))
        let youLbl = Text("YOU · \(report.circleChillScore)")
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(Palette.accent)
        ctx.draw(youLbl, at: CGPoint(x: cx, y: cy + 19), anchor: .center)
    }
}

// MARK: - 10 Spotlight (Social-First Ranked Circle + Inline Honor Ribbons)

private struct SpotlightVibeLayout: View {
    let report: VibeAnalytics.Report
    let actions: VibeActions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            // Editorial headline header
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(report.chillComparison?.headline ?? report.displayArchetype.title)
                        .font(.system(size: 27, design: .serif))
                        .foregroundStyle(VibePalette.ink(scheme))
                    Text(spotlightSummaryLine)
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                    VoiceDNAStrip(dna: report.voiceDNA)
                }
                Spacer(minLength: 10)
                HStack(spacing: 8) {
                    Button(action: actions.onShare) {
                        Text(actions.copiedCard ? "Copied" : "Share card")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(MatteButtonStyle())
                    VibeRegenerateButton(actions: actions)

                    if actions.isScanning {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(actions.scanStatus ?? "Scanning…")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else if report.untaggedMeetingCount > 0 && actions.canScanModel {
                        Button(action: actions.onScanUntagged) {
                            Text("Scan \(report.untaggedMeetingCount)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(Palette.accent.opacity(0.45), lineWidth: 0.7)
                                )
                        }
                        .buttonStyle(.plain)
                    } else if actions.canScanModel {
                        Button(action: actions.onRescanAll) {
                            Text("Rescan")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(MatteButtonStyle())
                    }

                    VibeTrendsButton(trends: report.trends)
                    VibeLayoutSwitcherButton(actions: actions)
                    VibeInfoTrigger(report: report, actions: actions)
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 26)
            .padding(.top, 20)
            .padding(.bottom, 14)
            .overlay(alignment: .bottom) {
                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
            }

            // Ranked circle list with inline honor ribbons
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(report.speakers.enumerated()), id: \.element.id) { idx, sp in
                        let award = primaryAward(for: sp, in: report.awards)
                        ClickableSpeakerRow(speaker: sp, actions: actions) {
                            HStack(spacing: 12) {
                                Text(sp.rank.map { String(format: "%02d", $0) } ?? "–")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(sp.isYou ? Palette.accent : VibePalette.ink(scheme, opacity: 0.38))
                                    .frame(width: 26, alignment: .leading)

                                HStack(spacing: 7) {
                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(sp.isYou ? Palette.accent : Color.clear)
                                        .frame(width: 2, height: 14)
                                    Text(sp.displayName)
                                        .font(.system(size: 14, weight: sp.isYou ? .semibold : .regular))
                                        .foregroundStyle(VibePalette.ink(scheme))
                                        .lineLimit(1)

                                    if let award {
                                        let col = VibePalette.mood(award.mood, scheme)
                                        Text(VibePalette.ribbonLabel(award.id))
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(col)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .overlay(Capsule().stroke(col.opacity(0.65), lineWidth: 0.6))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                MoodStrand(distribution: sp.distribution, height: 2.5)
                                    .frame(minWidth: 42, idealWidth: 110, maxWidth: 148)

                                VStack(alignment: .trailing, spacing: 2) {
                                    if let time = sp.spokenTime {
                                        Text(time + (sp.talkSharePercent.map { " · \($0)% airtime" } ?? " spoken"))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.72))
                                    }
                                    Text([sp.wordsPerMinute.map { "\($0) wpm" }, speakerCountString(sp, short: true)]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.5))
                                }
                                .font(.system(size: 10.5).monospacedDigit())
                                .lineLimit(1)
                                .frame(width: 134, alignment: .trailing)

                                Text(sp.circleLabel)
                                    .font(.system(size: 15.5, weight: sp.isYou ? .semibold : .regular).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                                    .frame(width: 46, alignment: .trailing)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(sp.isYou ? Palette.accent.opacity(scheme == .dark ? 0.065 : 0.055) : Color.clear)
                            )
                        }
                        .help(sp.evidenceHelp)
                        .overlay(alignment: .bottom) {
                            if !sp.isYou && idx < report.speakers.count - 1 {
                                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
                                    .padding(.horizontal, 8)
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }

            // 14-day ambient wash calendar strip footer
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Last 14 days")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.4))
                    Spacer()
                    Text("Shade = volume & mood")
                        .font(.system(size: 10.5))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.34))
                }
                let maxDay = max(1, report.timeline.map(\.total).max() ?? 1)
                HStack(spacing: 4) {
                    ForEach(Array(report.timeline.enumerated()), id: \.element.id) { idx, day in
                        let isToday = idx == report.timeline.count - 1
                        let col = VibePalette.mood(day.distribution.dominantMood, scheme)
                        let washAlpha = day.total > 0 ? (0.08 + Double(day.total) / Double(maxDay) * 0.14) : 0.0
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(day.total > 0 ? col.opacity(washAlpha) : Color.clear)
                            Text(dayNumeral(day.shortLabel))
                                .font(.system(size: 11, weight: isToday ? .semibold : (day.total > 0 ? .medium : .regular)).monospacedDigit())
                                .foregroundStyle(
                                    isToday
                                        ? Palette.accent
                                        : (day.total > 0 ? VibePalette.ink(scheme) : VibePalette.ink(scheme, opacity: 0.24))
                                )
                                .frame(maxHeight: .infinity)
                            if day.total > 0 {
                                Rectangle()
                                    .fill(col)
                                    .frame(height: 2)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .help(day.total > 0 ? "\(day.shortLabel): \(day.chillScore)% chill · \(day.total) moments" : "\(day.shortLabel): quiet")
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
            .overlay(alignment: .top) {
                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
            }
        }
    }

    private var spotlightSummaryLine: String {
        var bits = ["\(report.yourChillScore)%", report.displayArchetype.title, "\(report.totalYourSamples) moments"]
        if report.yourDictations.total > 0 && report.yourMeetings.total > 0 {
            bits.append("(\(report.yourDictations.total) takes · \(report.yourDictations.chillScore)%, \(report.yourMeetings.total) turns · \(report.yourMeetings.chillScore)%)")
        }
        return bits.joined(separator: " · ")
    }
}

// MARK: - Circle Person Detail View (Unadjusted Meeting Audio)

/// Focused drill-down view when clicking any named person in Your circle.
/// Computed exclusively from their meeting turns (no dictation-bias adjustment).
private struct SpeakerVibeDetailView: View {
    let profile: VibeAnalytics.SpeakerProfile
    let trends: VibeAnalytics.Trends
    let persona: VibePersona?
    let isRegenerating: Bool
    let copiedCard: Bool
    let preparingCard: Bool
    let onBack: () -> Void
    let onCompare: () -> Void
    let onShare: () -> Void
    let onRegenerate: () -> Void
    let onOpenMeeting: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hoveredMeetingID: String?
    private let gutterWidth: CGFloat = 92

    private var displayName: String { VibeExportSnapshot.displayName(profile.displayName) }
    private var archetype: (title: String, tagline: String) {
        if let persona { return (persona.title, persona.tagline) }
        return profile.archetype
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Top navigation bar
                HStack(spacing: 10) {
                    Button(action: onBack) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Vibes")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.72))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Back to Voice Vibes (⌘[)")

                    Text("·")
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.28))

                    Text("\(displayName) · From meeting audio (unadjusted)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.5))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if trends.names["__you__"] != nil, trends.names[profile.id] != nil {
                        Button("Shared calls", action: onCompare).buttonStyle(.plain).font(.callout)
                    }
                    VibeTrendsButton(trends: trends, person: profile.id, labeled: true)
                    Button(action: onShare) {
                        Text(preparingCard ? "Preparing…" : (copiedCard ? "Copied image" : "Share"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(copiedCard ? VibePalette.mood(.happy, scheme) : VibePalette.ink(scheme, opacity: 0.68))
                    }
                    .buttonStyle(.plain)
                    .disabled(preparingCard)
                    .help("Copy \(displayName)’s Voice Vibe card to clipboard")

                    Button(action: onRegenerate) {
                        Group {
                            if isRegenerating {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.52))
                            }
                        }
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRegenerating)
                    .help("Regenerate \(displayName)’s persona with the on-device model")
                }
                .padding(.bottom, 16)

                // Hero: score + name + persona + Voice DNA
                sectionRow(nil, showTopRule: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 12) {
                            HStack(alignment: .center, spacing: 4) {
                                Text("\(profile.chillScore)")
                                    .font(.system(size: 68, weight: .ultraLight).monospacedDigit())
                                    .foregroundStyle(VibePalette.ink(scheme))
                                    .tracking(-2.5)
                                BlinkingCaret(height: 44)
                                    .padding(.leading, 1)
                                Text("% chill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                    .padding(.top, 24)
                                    .padding(.leading, 3)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Palette.accent)
                                    Text("\(profile.turnCount) turn\(profile.turnCount == 1 ? "" : "s") · \(profile.meetingCount) call\(profile.meetingCount == 1 ? "" : "s")")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.48))
                                }
                                Text(archetype.title)
                                    .font(.system(size: 21, design: .serif))
                                    .italic()
                                    .foregroundStyle(VibePalette.ink(scheme))
                                Text(archetype.tagline)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VibePalette.ink(scheme, opacity: 0.62))
                                    .fixedSize(horizontal: false, vertical: true)
                                VoiceDNAStrip(dna: profile.voiceDNA)
                                    .padding(.top, 2)
                            }
                            .padding(.top, 4)
                            .padding(.leading, 6)

                            Spacer(minLength: 4)
                        }

                        if !profile.eligibleForRanking {
                            Text("Early sample. " + VibeAnalytics.rankingRule)
                                .font(.system(size: 11.5))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.65))
                        } else if let comp = profile.comparisonToYou {
                            Text(comp.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.68))
                        }
                    }
                }

                // Unadjusted meeting-audio mood breakdown
                sectionRow("Meeting tone") {
                    VStack(alignment: .leading, spacing: 10) {
                        MoodStrand(distribution: profile.distribution, height: 5)
                        HStack(spacing: 16) {
                            ForEach(VibePalette.moodOrder, id: \.self) { mood in
                                let count = profile.distribution.count(for: mood)
                                let pct = Int((profile.distribution.fraction(for: mood) * 100).rounded())
                                if count > 0 {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(VibePalette.mood(mood, scheme))
                                            .frame(width: 6, height: 6)
                                        Text(mood.label)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.72))
                                        Text("\(pct)%")
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme))
                                        Text("(\(count))")
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                                    }
                                }
                            }
                        }
                        if profile.moodTurnCount < profile.turnCount {
                            Text("Based on \(profile.moodTurnCount) of \(profile.turnCount) turns tagged for mood — use Scan or Rescan in Vibes to analyze the rest.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                        }
                    }
                }

                // Voice DNA detail ledger
                if !profile.voiceDNA.isEmpty {
                    sectionRow("Voice DNA") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let time = VibeAnalytics.speakingTime(profile.voiceDNA.speakingSeconds) {
                                ledgerLine("Total speaking time", value: time)
                                    .help("Estimated from all timed turns in saved conversations, including short and solo calls. Overlapping turns by the same person count once.")
                            }
                            if let wpm = profile.voiceDNA.wordsPerMinute {
                                ledgerLine("Speaking pace", value: "\(wpm) words / min")
                            }
                            if let words = profile.voiceDNA.avgWordsPerTurn {
                                let style = profile.voiceDNA.turnStyleLabel.map { " · \($0)" } ?? ""
                                ledgerLine("Turn length", value: "\(words) words / turn\(style)")
                            }
                            if let share = profile.voiceDNA.meetingTalkSharePercent {
                                let calls = profile.voiceDNA.airtimeCallCount
                                ledgerLine("Airtime", value: "\(share)% of speech across \(calls) call\(calls == 1 ? "" : "s")")
                                if let equal = profile.voiceDNA.equalSharePercent {
                                    ledgerLine("Equal split", value: "\(equal)% for the group sizes heard")
                                }
                            }
                            if let q = profile.voiceDNA.questionRatePercent, q > 0 {
                                ledgerLine("Questions", value: "\(q)% of turns")
                            }
                            if let time = profile.voiceDNA.peakTimeLabel {
                                let win = profile.voiceDNA.peakWindowLabel.map { " · \($0)" } ?? ""
                                ledgerLine("Most heard around", value: "\(time)\(win)")
                            }
                            if !profile.voiceDNA.signaturePhrases.isEmpty {
                                let phrases = profile.voiceDNA.signaturePhrases.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")
                                ledgerLine("Signature phrases", value: phrases)
                            }
                        }
                    }
                }

                // 14-day meeting timeline
                let activeDays = profile.timeline.filter { $0.total > 0 }
                if !activeDays.isEmpty {
                    sectionRow("Last 14 days") {
                        let maxDay = max(1, profile.timeline.map(\.total).max() ?? 1)
                        HStack(alignment: .bottom, spacing: 4) {
                            ForEach(Array(profile.timeline.enumerated()), id: \.element.id) { idx, day in
                                let isToday = idx == profile.timeline.count - 1
                                VStack(spacing: 6) {
                                    ZStack(alignment: .bottom) {
                                        Color.clear.frame(height: 46)
                                        if day.total > 0 {
                                            let h = max(10, CGFloat(day.total) / CGFloat(maxDay) * 44)
                                            VStack(spacing: 1) {
                                                ForEach(VibePalette.moodOrder.reversed(), id: \.self) { mood in
                                                    let c = day.distribution.count(for: mood)
                                                    if c > 0 {
                                                        Rectangle()
                                                            .fill(VibePalette.mood(mood, scheme))
                                                            .frame(width: 2.5, height: max(2, h * CGFloat(c) / CGFloat(day.total)))
                                                    }
                                                }
                                            }
                                            .clipShape(Capsule())
                                            .help("\(day.shortLabel): \(day.chillScore)% chill · \(day.total) turns")
                                        } else {
                                            Circle()
                                                .fill(VibePalette.ink(scheme, opacity: 0.18))
                                                .frame(width: 2.5, height: 2.5)
                                                .padding(.bottom, 1)
                                        }
                                    }
                                    Text(dayNumeral(day.shortLabel))
                                        .font(.system(size: 9, weight: isToday ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(isToday ? Palette.accent : VibePalette.ink(scheme, opacity: day.total > 0 ? 0.55 : 0.32))
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }

                // Calls together
                if !profile.meetings.isEmpty {
                    sectionRow("Calls together") {
                        VStack(spacing: 5) {
                            ForEach(profile.meetings.prefix(12)) { call in
                                let hovered = hoveredMeetingID == call.id
                                Button {
                                    onOpenMeeting(call.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(call.title)
                                            .font(.system(size: 12))
                                            .foregroundStyle(VibePalette.ink(scheme))
                                            .lineLimit(1)

                                        Spacer(minLength: 8)

                                        if let date = call.date {
                                            Text(Self.shortDate(date))
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.4))
                                        }

                                        MoodStrand(distribution: call.distribution, height: 2)
                                            .frame(width: 56)

                                        Text("\(call.turnCount) turn\(call.turnCount == 1 ? "" : "s")")
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: 0.45))
                                            .frame(width: 56, alignment: .trailing)

                                        Text("\(call.chillScore)%")
                                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                            .foregroundStyle(VibePalette.ink(scheme))
                                            .frame(width: 36, alignment: .trailing)

                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(VibePalette.ink(scheme, opacity: hovered ? 0.55 : 0.15))
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(hovered ? VibePalette.ink(scheme, opacity: scheme == .dark ? 0.055 : 0.045) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, -6)
                                .onHover { hoveredMeetingID = $0 ? call.id : (hoveredMeetingID == call.id ? nil : hoveredMeetingID) }
                                .help("Open “\(call.title)”")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
        }
    }

    private func sectionRow<Content: View>(
        _ label: String?,
        showTopRule: Bool = true,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            if showTopRule {
                Rectangle().fill(VibePalette.hairline(scheme)).frame(height: 0.5)
            }
            HStack(alignment: .top, spacing: 18) {
                if let label {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VibePalette.ink(scheme, opacity: 0.42))
                        .frame(width: gutterWidth, alignment: .leading)
                        .padding(.top, 2)
                }
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 16)
        }
    }

    private func ledgerLine(_ label: String, value: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(VibePalette.ink(scheme, opacity: 0.52))
            DottedLeader()
            Text(value)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(VibePalette.ink(scheme))
        }
    }

    private static func shortDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "MMM d"
        return fmt.string(from: date)
    }
}

// MARK: - Editorial Print Share Card (warm ivory paper on studio matte)

/// The image copied by "Share": a fixed-design editorial print card (warm ivory paper on a dark
/// studio matte) that reads well on both dark and light social feeds. Independent of the
/// on-screen layout style and appearance so every export looks the same.
struct VibeExportSnapshot: View {
    let report: VibeAnalytics.Report
    var date: Date = Date()
    /// On-device LLM persona; falls back to the deterministic Voice DNA archetype.
    var persona: VibePersona? = nil
    var artwork: NSImage? = nil

    static let cardWidth: CGFloat = 760
    static let renderScale = 2

    // Print palette (fixed; never follows system appearance)
    static let matte = Color(red: 0.090, green: 0.086, blue: 0.082)      // #171615
    static let paper = Color(red: 0.957, green: 0.945, blue: 0.918)      // #F4F1EA
    static let ink = Color(red: 0.086, green: 0.082, blue: 0.075)        // #161513
    static let inkSoft = Color(red: 0.341, green: 0.325, blue: 0.306)    // #57534E
    static let inkMuted = Color(red: 0.471, green: 0.443, blue: 0.424)   // #78716C
    static let vermilion = Color(red: 0.910, green: 0.298, blue: 0.118)  // #E84C1E

    private static let mattePadding: CGFloat = 16
    private static let paperHPadding: CGFloat = 28
    private static let columnSpacing: CGFloat = 24
    private static var contentWidth: CGFloat { cardWidth - mattePadding * 2 - paperHPadding * 2 }
    private static var leftColumnWidth: CGFloat { ((contentWidth - columnSpacing) * 0.54).rounded() }
    private static var rightColumnWidth: CGFloat { contentWidth - columnSpacing - leftColumnWidth }

    struct Row: Equatable {
        let name: String
        let detail: String
        let isYou: Bool
    }

    var body: some View {
        let sheet = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            masthead
            HStack(alignment: .top, spacing: Self.columnSpacing) {
                leftColumn.frame(width: Self.leftColumnWidth, alignment: .leading)
                rightColumn.frame(width: Self.rightColumnWidth, alignment: .leading)
            }
            .padding(.vertical, 18)
            footer
        }
        .padding(.horizontal, Self.paperHPadding)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .background(sheet.fill(Self.paper).shadow(color: Color.black.opacity(0.45), radius: 18, y: 8))
        .padding(Self.mattePadding)
        .frame(width: Self.cardWidth)
        .background(Self.matte)
        .environment(\.colorScheme, .light)
    }

    // MARK: Masthead

    private var masthead: some View {
        let brandTitle: String = {
            if let subject = report.subjectName, !subject.isEmpty {
                return "Yap · \(Self.displayName(subject))"
            }
            return "Yap · Voice Vibes"
        }()
        return HStack(alignment: .center) {
            HStack(spacing: 7) {
                Circle().fill(Self.vermilion).frame(width: 7, height: 7)
                Text(brandTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.ink)
            }
            Spacer(minLength: 12)
            Text("\(Self.issueLabel(for: date)) · 100% local")
                .font(.system(size: 11.5))
                .foregroundStyle(Self.inkSoft)
        }
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Self.ink).frame(height: 1.5)
        }
    }

    // MARK: Left column — score, archetype, description

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: Self.leftColumnWidth, height: Self.leftColumnWidth / 2)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .padding(.bottom, 10)
            } else {
                score
            }

            Text(Self.title(for: report, persona: persona))
                .font(Font.system(size: 26, weight: .regular, design: .serif).italic())
                .foregroundStyle(Self.ink)
                .padding(.top, 2)

            Text(Self.descriptionLine(for: report, persona: persona))
                .font(.system(size: 12.5))
                .foregroundStyle(Self.inkSoft)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)

            if let dna = Self.dnaLine(for: report) {
                Text(dna)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Self.inkSoft)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Self.ink.opacity(0.14)).frame(height: 0.75)
                    }
                    .padding(.top, 12)
            }
        }
    }

    private var score: some View {
        HStack(alignment: .top, spacing: 2) {
            Text("\(report.yourChillScore)")
                .font(.system(size: 82, weight: .light).monospacedDigit())
                .tracking(-3.5)
                .foregroundStyle(Self.ink)
            Text("%")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Self.vermilion)
                .padding(.top, 14)
        }
        .fixedSize()
    }

    // MARK: Right column — circle (or solo breakdown)

    private var rightColumn: some View {
        let rows = Self.circleRows(for: report)
        let heading: String = {
            if report.isPersonProfile { return "Meeting voice" }
            let solo = !report.speakers.contains { !$0.isYou && $0.totalSamples > 0 }
            return solo ? "Your voice" : "Your circle"
        }()
        return VStack(alignment: .leading, spacing: 0) {
            if artwork != nil {
                score.padding(.bottom, 10)
            }
            Text(heading)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Self.inkMuted)
                .padding(.bottom, 8)
            ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                if idx > 0 { DottedHairline().frame(height: 1) }
                HStack(spacing: 8) {
                    if row.isYou {
                        Circle().fill(Self.vermilion).frame(width: 6, height: 6)
                    }
                    Text(row.name)
                        .font(.system(size: 12.5, weight: row.isYou ? .bold : .regular))
                        .foregroundStyle(row.isYou ? Self.vermilion : Self.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(row.detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Self.inkSoft)
                        .lineLimit(1)
                }
                .padding(.vertical, 6)
            }
        }
        .padding(.leading, 20)
        .overlay(alignment: .leading) {
            Rectangle().fill(Self.ink.opacity(0.14)).frame(width: 0.75)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(Self.footerLine(for: report))
                .font(.system(size: 11))
                .foregroundStyle(Self.inkMuted)
            Spacer(minLength: 12)
            Text("yap.raj.how")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Self.inkMuted)
        }
        .padding(.top, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(Self.ink.opacity(0.14)).frame(height: 0.75)
        }
    }

    private struct DottedHairline: View {
        var body: some View {
            GeometryReader { geo in
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 0.5))
                    p.addLine(to: CGPoint(x: geo.size.width, y: 0.5))
                }
                .stroke(VibeExportSnapshot.ink.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [1.5, 2.5]))
            }
        }
    }

    // MARK: Content helpers (pure; unit-tested)

    static func issueLabel(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "MMM yyyy"
        return fmt.string(from: date)
    }

    /// Capitalizes all-lowercase names ("hitesh" → "Hitesh"); leaves any name that already has
    /// uppercase letters untouched ("Mayank", "MKBHD", "deVos").
    static func displayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == trimmed.lowercased() else { return trimmed }
        return trimmed.split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    static func circleDelta(for report: VibeAnalytics.Report) -> Int? {
        report.circleAverage.map { report.circleChillScore - $0 }
    }

    static func title(for report: VibeAnalytics.Report, persona: VibePersona? = nil) -> String {
        persona?.title ?? report.displayArchetype.title
    }

    /// Compact Voice DNA hairline strip, e.g. `158 wpm · 14 w/turn · Peak 7:30a · “actually”` (nil when empty).
    /// At most four items so it fits the left column; items never break internally.
    static func dnaLine(for report: VibeAnalytics.Report) -> String? {
        var items = report.voiceDNA.stripItems(compact: true).filter { !$0.hasSuffix("% Qs") }
        if items.count > 4 { items.removeAll { $0.hasSuffix("% talk") } }
        items = Array(items.prefix(4)).map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    static func descriptionLine(for report: VibeAnalytics.Report, persona: VibePersona? = nil) -> String {
        let tagline = (persona?.tagline ?? report.displayArchetype.tagline).trimmingCharacters(in: .whitespacesAndNewlines)
        if report.isPersonProfile {
            guard let delta = report.subjectVsYouDelta, delta != 0 else { return tagline }
            var base = tagline
            while let last = base.last, ".!".contains(last) { base.removeLast() }
            let amount = delta > 0 ? "+\(delta)" : "\(abs(delta))"
            let word = delta > 0 ? "calmer" : "livelier"
            let joiner = base.contains("—") ? ". " : " — "
            return "\(base)\(joiner)\(amount) pts \(word) than you in meetings."
        }
        guard let delta = circleDelta(for: report), delta != 0 else { return tagline }
        var base = tagline
        while let last = base.last, ".!".contains(last) { base.removeLast() }
        let amount = delta > 0 ? "+\(delta)" : "\(abs(delta))"
        let word = delta > 0 ? "calmer" : "livelier"
        // Taglines that already use an em dash get the delta as its own sentence (never two dashes).
        let joiner = base.contains("—") ? ". " : " — "
        return "\(base)\(joiner)\(amount) pts \(word) than your circle average."
    }

    static func circleRows(for report: VibeAnalytics.Report, limit: Int = 5) -> [Row] {
        if report.isPersonProfile {
            return personMeetingRows(for: report)
        }
        let others = report.speakers.filter { !$0.isYou && $0.totalSamples > 0 }
        if others.isEmpty {
            return soloRows(for: report)
        }
        // Prioritize established comparisons. Early samples show participation instead of a rank.
        let topOthers = others
            .sorted { a, b in
                if a.eligibleForRanking != b.eligibleForRanking { return a.eligibleForRanking }
                if a.meetingCount != b.meetingCount { return a.meetingCount > b.meetingCount }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }
            .prefix(limit - 1)
        let keepIDs = Set(topOthers.map(\.id))
        let you = report.speakers.first { $0.isYou }
        let ranked = report.speakers.filter { keepIDs.contains($0.id) || $0.id == you?.id }
        return ranked.map { sp in
            var bits: [String] = []
            if sp.eligibleForRanking { bits.append("\(sp.chillScore)% chill") }
            if let share = sp.talkSharePercent { bits.append("\(share)% airtime") }
            if let wpm = sp.wordsPerMinute, bits.count < 2 { bits.append("\(wpm) wpm") }
            if bits.count < 2 { bits.append(speakerCountString(sp, short: true)) }
            return Row(name: sp.isYou ? "You" : displayName(sp.displayName),
                       detail: bits.joined(separator: " · "), isYou: sp.isYou)
        }
    }

    private static func soloRows(for report: VibeAnalytics.Report) -> [Row] {
        let overall = report.yourOverall
        var rows: [Row] = []
        if report.yourDictations.total > 0 {
            let n = report.yourDictations.total
            rows.append(Row(name: "Dictations", detail: "\(report.yourDictations.chillScore)% · \(n) take\(n == 1 ? "" : "s")", isYou: false))
        }
        if report.yourMeetings.total > 0 {
            let n = report.yourMeetings.total
            rows.append(Row(name: "Meetings", detail: "\(report.yourMeetings.chillScore)% · \(n) turn\(n == 1 ? "" : "s")", isYou: false))
        }
        if overall.total > 0 {
            let calm = Int((overall.fraction(for: .neutral) * 100).rounded())
            rows.append(Row(name: "Calm", detail: "\(calm)% of moments", isYou: false))
            rows.append(Row(name: "Upbeat", detail: "\(overall.upbeatEnergyScore)% of moments", isYou: false))
        }
        return rows
    }

    private static func personMeetingRows(for report: VibeAnalytics.Report) -> [Row] {
        let dist = report.yourMeetings
        var rows: [Row] = []
        if let share = report.voiceDNA.meetingTalkSharePercent {
            let context = report.voiceDNA.equalSharePercent.map { " · \($0)% equal split" } ?? ""
            rows.append(Row(name: "Airtime", detail: "\(share)%\(context)", isYou: false))
        }
        for mood in VibePalette.moodOrder {
            let count = dist.count(for: mood)
            guard count > 0 else { continue }
            let pct = Int((dist.fraction(for: mood) * 100).rounded())
            rows.append(Row(
                name: mood.label,
                detail: "\(pct)% · \(count) turn\(count == 1 ? "" : "s")",
                isYou: false
            ))
        }
        return rows
    }

    static func footerLine(for report: VibeAnalytics.Report) -> String {
        func part(_ n: Int, _ singular: String, _ plural: String) -> String? {
            n > 0 ? "\(n) \(n == 1 ? singular : plural)" : nil
        }
        if report.isPersonProfile {
            return [
                part(report.yourMeetings.total, "turn", "turns"),
                part(report.taggedMeetingCount, "meeting", "meetings"),
                report.subjectIsEarlySample ? "early sample from meeting audio" : "from meeting audio",
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
        }
        return [
            part(report.totalYourSamples, "moment", "moments"),
            part(report.taggedMeetingCount, "meeting", "meetings"),
            part(report.yourDictations.total, "dictation", "dictations"),
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    // MARK: Rendering

    /// Renders the card to an @2x bitmap via an offscreen `NSHostingView` (not `ImageRenderer`,
    /// which drops some effects). Shared by the Share button and tests.
    @MainActor
    static func renderBitmap(report: VibeAnalytics.Report, persona: VibePersona? = nil,
                             artwork: NSImage? = nil, date: Date = Date()) -> NSBitmapImageRep? {
        let hosting = NSHostingView(rootView: VibeExportSnapshot(
            report: report, date: date, persona: persona, artwork: artwork))
        hosting.appearance = NSAppearance(named: .aqua)
        let fitting = hosting.fittingSize
        let size = NSSize(width: cardWidth, height: max(200, ceil(fitting.height)))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.wantsLayer = true

        let offscreen = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        offscreen.isReleasedWhenClosed = false
        offscreen.isOpaque = true
        offscreen.backgroundColor = .black
        offscreen.appearance = hosting.appearance
        offscreen.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        defer { offscreen.orderOut(nil) }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * renderScale,
            pixelsHigh: Int(size.height) * renderScale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )?.retagging(with: .sRGB) else { return nil }
        // Render into a tagged bitmap so both clipboard formats preserve the cover colors across displays.
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }
}

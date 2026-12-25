import SwiftUI
import XCTest

@testable import yap_helper

/// Renders every screen of the Yap window in light and dark appearance, from made-up state so
/// nothing personal ends up in a picture. Doubles as a way to eyeball the window: the PNGs land
/// in $TMPDIR/yap-window-previews. (The glass behind the window only exists on screen, so the
/// previews show it as a flat tint.)
final class WindowPreviewTests: XCTestCase {
    @MainActor
    func testEveryScreenRenders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let screens: [(String, CGSize, (AppStore) -> Void)] = [
            ("walkthrough-1", Self.compact, { $0.showOnboarding = true; $0.pinnedDemoPhase = .landed }),
            ("walkthrough-1-listening", Self.compact, { $0.showOnboarding = true; $0.pinnedDemoPhase = .listening }),
            ("walkthrough-2", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 1
                $0.state.accessibility = false
                $0.state.microphone = "not requested"
            }),
            ("walkthrough-3-models", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 2
            }),
            ("walkthrough-4-nearby", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 3
            }),
            ("walkthrough-5-yapper", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 4
            }),
            ("walkthrough-6-shortcuts", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 5
            }),
            ("walkthrough-7", Self.compact, {
                $0.showOnboarding = true
                $0.onboardingStep = 6
                $0.pinnedDemoPhase = .waiting
            }),
            ("home", Self.compact, { _ in }),
            // Open loops as compact pills straight on Home: no card, no header, context tags.
            ("home-open-loops", Self.compact, { store in
                let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
                store.openLoops = Self.sampleOpenLoops(on: yesterday)
            }),
            // More than six loops: the rest fold into a quiet "+N more".
            ("home-open-loops-overflow", Self.compact, { store in
                let base = Self.sampleOpenLoops()
                store.openLoops = base + (base + base).enumerated().map { i, loop in
                    var copy = AmbientOpenLoop(
                        id: "more-\(i)", text: ["Book the eval box for Thursday", "Reply to the pricing thread", "Order two USB-C hubs", "Review the retention PR"][i % 4],
                        withSpeaker: loop.withSpeaker, sessionId: "more-\(i)", sessionTitle: "", timestampSeconds: 12,
                        createdAt: loop.createdAt, completed: false)
                    copy.contextLines = loop.contextLines
                    return copy
                }
            }),
            // Every look and sound in one place, the Vibes layouts among them.
            ("settings-appearance", CGSize(width: 680, height: 1240), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .appearance
            }),
            ("settings-meetings-mood-ready", CGSize(width: 680, height: 1240), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .meetings
                $0.enhancementModels = [.senseVoice: .ready, .localVqe: .notDownloaded, .campPlus: .ready]
            }),
            // A normal day: meeting marker, mood dot, sound glyphs, an unnamed speaker, saved + quotes.
            ("ambient-timeline", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(store, phase: .capturingEpisode(sessionId: "amb-live"), pending: 0)
                store.selectedTab = .ambient
            }),
            // Approved v0.1.51 Ambient Timeline: 44×44 center sleeve + dimmed symmetric progressive-blur 768×384 crown + tinted scrubber.
            ("ambient-timeline-cover", CGSize(width: 840, height: 560), { store in
                Self.seedAmbient(store, phase: .capturingEpisode(sessionId: "amb-live"), pending: 0)
                if let url = Self.syntheticCoverURL(name: "ambient-day-landscape", palette: ["magenta", "cobalt", "gold"], landscape: true) {
                    store.ambientPreview?.coverImageURL = url
                    store.ambientPreview?.coverCaptionLine = "Cosplay pricing, regional accents and a plan for Indiranagar. Loud, warm, social."
                    store.ambientCoverBackdrop = WindowCoverBackdrop(
                        imagePath: url.standardizedFileURL.path,
                        palette: CoverColorPalette.loadOrExtract(forImageAt: url),
                        height: 196,
                        opacity: 0.56,
                        revision: 1,
                        maskOpaqueStop: 0.42,
                        scrimStyle: .standard,
                        blurStyle: .progressiveCrown
                    )
                }
                store.selectedTab = .ambient
            }),
            // Approved Fable 5.2 Meeting Detail: 300pt full-bleed backdrop, 92pt hero sleeve, 22pt title, tinted deck.
            ("home-meeting-review-cover", CGSize(width: 840, height: 560), { store in
                let doc = Self.moodReviewDoc()
                store.previewAudioState = Self.previewAudio(duration: 600, currentTime: 212)
                if let url = Self.syntheticCoverURL(name: "meeting-detail", palette: ["sapphire", "cyan", "amber"]) {
                    store.previewMeetingCoverURL = url
                }
                store.setPreviewMeeting(doc: doc, notes: "")
            }),
            // Meeting Detail with cover art AND side-by-side Notes companion rail open (seamless full-width wash).
            ("home-meeting-review-cover-notes", CGSize(width: 980, height: 600), { store in
                let doc = Self.moodReviewDoc()
                store.previewAudioState = Self.previewAudio(duration: 600, currentTime: 212)
                if let url = Self.syntheticCoverURL(name: "meeting-detail", palette: ["sapphire", "cyan", "amber"]) {
                    store.previewMeetingCoverURL = url
                }
                store.setPreviewMeeting(
                    doc: doc,
                    notes: "- Confirm launch checklist before Friday\n- [03:32] Ship full-bleed cover wash across Notes rail\n- Follow up on Q3 deck numbers",
                    moments: [
                        MeetingMoment(
                            id: "m-1",
                            timestampSeconds: 74,
                            windowStart: 70,
                            windowEnd: 82,
                            userNote: "Agreed to unify the cover backdrop across the companion rail",
                            sourceQuote: "Let's make the top wash flow edge-to-edge behind Notes too.",
                            speakerNames: ["Alex", "You"]
                        ),
                        MeetingMoment(
                            id: "m-2",
                            timestampSeconds: 212,
                            windowStart: 208,
                            windowEnd: 220,
                            userNote: "Verified dark and light mode readability",
                            sourceQuote: "Keep the 0.5 pt divider crisp so Notes stays distinct.",
                            speakerNames: ["Priya"]
                        ),
                    ]
                )
                store.meetingNotesPaneOverride = true
            }),
            // Approved Fable 5.2 Meetings List: borderless 58pt rows, 46pt crisp covers, text-edge inset hairlines.
            ("home-meetings-list-cover", CGSize(width: 820, height: 560), { store in
                let specs: [(String, Double, [String], [String])] = [
                    ("Feature Visibility for Anya Users", 18, ["Mayank", "You"], ["sapphire", "cyan", "amber"]),
                    ("Internal Demo Scripting Discussion", 420, ["Alex", "You"], ["ember", "crimson", "brass"]),
                    ("Model Behavior and User Experience Improvements", 3324, ["Mayank", "You", "Priya"], ["emerald", "gold", "jade"]),
                    ("Desktop App Update & Meeting Notes", 722, ["Raj", "Syed", "Priya"], ["coral", "teal", "saffron"]),
                ]
                let sessions: [MeetingSessionRecord] = specs.enumerated().map { idx, item in
                    let dir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("yap-preview-mtg-\(idx)", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let coverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: dir)
                    if let png = CoverImageQA.renderFallbackGradientPNG(paletteNames: item.3, width: 128, height: 128) {
                        try? png.write(to: coverURL, options: .atomic)
                        _ = CoverColorPalette.extractAndCache(forImageAt: coverURL, pngData: png)
                    }
                    let offset: TimeInterval = idx < 2 ? -Double(idx + 1) * 3600 : -Double(idx + 12) * 3600
                    var rec = MeetingStore.summaryRecord(
                        for: MeetingTranscriptDocument(
                            id: "preview-list-\(idx)", title: item.0,
                            createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset)),
                            captureMode: .dualChannel,
                            speakers: item.2.map { MeetingSpeaker(id: $0, displayName: $0, isYou: $0 == "You") },
                            metrics: MeetingQualityMetadata(durationSeconds: item.1, wordCount: 41 + idx * 1400, speakerCount: item.2.count)),
                        directoryPath: dir.path)
                    if idx == 1 {
                        rec.isCollaborative = true
                        rec.collabParticipantCount = 2
                    }
                    return rec
                }
                store.setPreviewMeeting(
                    doc: MeetingTranscriptDocument(id: "preview-list-0", title: "", createdAt: ""),
                    notes: "",
                    sessions: sessions
                )
                store.selectMeeting(id: nil)
                store.selectedTab = .home
            }),
            // Approved v0.1.51 Voice Vibes Option 2: dimmed progressive-blur 768×384 crown, V2 one left edge,
            // `89 | % chill` anchored far right, pure icon-only top-right controls, full-width bottom ledger.
            ("vibes-almanac-cover", CGSize(width: 840, height: 640), { store in
                let report = Self.sampleVibesReport()
                store.previewVibesReport = report
                if let url = Self.syntheticCoverURL(name: "vibes-persona-landscape", palette: ["crimson", "amber", "indigo"], landscape: true) {
                    store.previewVibesCoverURL = url
                    store.vibesCoverBackdrop = WindowCoverBackdrop(
                        imagePath: url.standardizedFileURL.path,
                        palette: CoverColorPalette.loadOrExtract(forImageAt: url),
                        height: 288,
                        opacity: 0.56,
                        revision: 1,
                        maskOpaqueStop: 0.36,
                        scrimStyle: .standard,
                        blurStyle: .progressiveCrown
                    )
                }
                store.selectedTab = .vibes
            }),
            // Home Option B: dedicated Meetings column + compact Record/Ambient/Dictations right rail +
            // dimmed B1 Raised Right-Horizon progressive-blur 768×384 cover + no bottom footer bar.
            ("home-horizon-cover", CGSize(width: 840, height: 674), { store in
                Self.configureHomeHorizonCover(store)
            }),
            // Home Option B WITH ambient follow-up cues / open loops inside the left column so the right rail
            // starts immediately at the top with zero dead vertical space and zero bottom footer bar.
            ("home-horizon-cover-open-loops", CGSize(width: 840, height: 674), { store in
                Self.configureHomeHorizonCover(store)
                store.openLoops = Self.sampleOpenLoops()
            }),
            // Narrow Home (< 640 pt single-column fallback) with open loops flowing above Record/Meetings.
            ("home-narrow-open-loops", CGSize(width: 560, height: 620), { store in
                Self.configureHomeHorizonCover(store)
                store.openLoops = Self.sampleOpenLoops()
            }),
            // Nearby Ambient Option C Status Rail on Home B. Horizon (listening state, plain matte Mute myself so Record stays the only orange button).
            ("home-nearby-ambient-rail", CGSize(width: 840, height: 560), { store in
                let cal = Calendar.current
                let since = cal.date(bySettingHour: 14, minute: 41, second: 0, of: Date()) ?? Date()
                if let url = Self.syntheticCoverURL(name: "home-thermal-glass", palette: ["cobalt", "amber", "magenta"]) {
                    let todayKey = HomeDayCoverEvolution.dayKey(for: Date())
                    store.previewHomeCoverURL = url
                    store.previewHomeCoverManifest = HomeDayCoverManifest(
                        dayKey: todayKey,
                        aesthetic: .thermalGlass,
                        versions: [
                            HomeDayCoverVersion(
                                version: 1, fileName: url.lastPathComponent, aesthetic: .thermalGlass,
                                wordsThen: 1_416, daypart: .afternoon, reason: "Passed 1,000 words",
                                captionLine: "1,416 words today, peaking around 11 AM. Finding a clean rhythm.", updatedAt: Date()
                            ),
                        ],
                        activeVersion: 1
                    )
                    store.refreshCachedHomeCover()
                }
                store.nearbyAmbientListeners = [
                    NearbyAmbientListener(
                        peerId: "yap-raj01",
                        listenerDeviceId: "dev-raj",
                        displayName: "Raj",
                        sessionToken: "sess-1",
                        firstSeenAt: since,
                        lastSeenAt: Date(),
                        isMutedByMe: false,
                        isTrusted: true
                    ),
                ]
                store.selectedTab = .home
            }),
            // Nearby Ambient Option C Status Rail on Home B. Horizon (confirmed muted state with 1-click Erase last 5m + Unmute).
            ("home-nearby-ambient-rail-muted", CGSize(width: 840, height: 560), { store in
                let cal = Calendar.current
                let since = cal.date(bySettingHour: 14, minute: 41, second: 0, of: Date()) ?? Date()
                store.nearbyAmbientListeners = [
                    NearbyAmbientListener(
                        peerId: "yap-raj01",
                        listenerDeviceId: "dev-raj",
                        displayName: "Raj",
                        sessionToken: "sess-1",
                        firstSeenAt: since,
                        lastSeenAt: Date(),
                        isMutedByMe: true,
                        muteScope: .session,
                        isTrusted: true
                    ),
                ]
                store.selectedTab = .home
            }),
            // Nearby Ambient Status Rail folded into compact Title-Bar Chip after clicking Hide.
            ("home-nearby-ambient-rail-hidden", CGSize(width: 840, height: 560), { store in
                let cal = Calendar.current
                let since = cal.date(bySettingHour: 14, minute: 41, second: 0, of: Date()) ?? Date()
                store.nearbyAmbientRailHidden = true
                store.nearbyAmbientListeners = [
                    NearbyAmbientListener(
                        peerId: "yap-raj01",
                        listenerDeviceId: "dev-raj",
                        displayName: "Raj",
                        sessionToken: "sess-1",
                        firstSeenAt: since,
                        lastSeenAt: Date(),
                        isMutedByMe: false,
                        isTrusted: true
                    ),
                ]
                store.selectedTab = .home
            }),
            // Listener's Ambient Timeline: right-slot row-2 "Hitesh muted themselves" chip + expanded moment showing "Hitesh spoke · muted themselves · 14s" margin-note row + dotted seek gap.
            ("ambient-listener-muted-peer", CGSize(width: 840, height: 640), { store in
                Self.seedAmbient(store, phase: .capturingEpisode(sessionId: "amb-live"), pending: 0, expandedId: "amb-3")
                let cal = Calendar.current
                let mutedSince = cal.date(bySettingHour: 14, minute: 46, second: 0, of: Date()) ?? Date()
                store.activeAmbientMutedPeers = ["Hitesh"]
                store.activeAmbientMutedPeerSummaries = [
                    AmbientMutedPeerSummary(
                        id: "peer-hitesh",
                        displayName: "Hitesh",
                        since: mutedSince,
                        scope: .session,
                        didEraseRecent: true
                    ),
                ]
                if var doc = store.ambientPreview?.docs["amb-3"] {
                    let mutedSeg = MeetingSegment.peerMutedPlaceholder(peerName: "Hitesh", start: 53.0, end: 67.0)
                    doc.segments.insert(mutedSeg, at: 3)
                    store.ambientPreview?.docs["amb-3"] = doc
                }
                store.selectedTab = .ambient
            }),
            // Subtle History day chapter sleeves: quiet 22x22 cached day covers inline next to day headers, zero GPU generation.
            ("history-day-cover", CGSize(width: 780, height: 560), { store in
                let cal = Calendar.current
                let now = Date()
                let todayKey = HomeDayCoverEvolution.dayKey(for: now, calendar: cal)
                let yesterdayKey = HomeDayCoverEvolution.dayKey(for: cal.date(byAdding: .day, value: -1, to: now) ?? now, calendar: cal)
                if let todayURL = Self.syntheticCoverURL(name: "history-today", palette: ["cobalt", "amber", "magenta"]),
                   let yestURL = Self.syntheticCoverURL(name: "history-yesterday", palette: ["emerald", "teal", "gold"])
                {
                    store.previewHistoryDayCovers = [
                        todayKey: todayURL,
                        yesterdayKey: yestURL,
                    ]
                }
                store.selectedTab = .history
            }),
            // Expanded drawer: action row, unified mood + sound + seek strip, turn bookmarks, margin notes.
            ("ambient-timeline-expanded", CGSize(width: 780, height: 640), { store in
                Self.seedAmbient(
                    store, phase: .idleListening, pending: 0, expandedId: "amb-3",
                    playback: .init(sessionId: "amb-3", duration: 252, currentTime: 71))
                store.selectedTab = .ambient
            }),
            // A repaired legacy moment: the start of its audio was not kept.
            ("ambient-timeline-legacy-audio", CGSize(width: 780, height: 860), { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0, expandedId: "amb-1")
                store.selectedTab = .ambient
            }),
            // Finalizing after being switched off: the header hairline is the progress indicator.
            ("ambient-timeline-finalizing", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(store, phase: .finalizing(remainingSlices: 2), pending: 2, enabled: false)
                store.selectedTab = .ambient
            }),
            ("ambient-timeline-paused-meeting", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(store, phase: .pausedForManualMeeting, pending: 0)
                store.isRecordingMeeting = true
                store.meetingActiveTitle = "Voice Signature Rollout"
                store.selectedTab = .ambient
            }),
            ("ambient-timeline-muted", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(
                    store, phase: .privacyMuted(until: Calendar.current.startOfDay(for: Date()).addingTimeInterval(15 * 3600 + 40 * 60)),
                    pending: 0, muted: true)
                store.selectedTab = .ambient
            }),
            // The cross-day Saved shelf.
            ("ambient-timeline-saved", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0, showsSaved: true)
                store.selectedTab = .ambient
            }),
            // Search open: the field replaces the header actions and results span every day.
            ("ambient-timeline-search", CGSize(width: 780, height: 560), { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0, searchQuery: "budget")
                store.selectedTab = .ambient
            }),
            // The narrowest window: header actions fall back to glyphs.
            ("ambient-timeline-narrow", CGSize(width: 580, height: 480), { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0)
                store.selectedTab = .ambient
            }),
            // An Open Loop jump into a 43-minute episode: the reader opens scoped to the one 3-minute
            // conversation the loop was said in, with that turn marked. No multitrack, no Resume.
            ("ambient-conversation-focused", CGSize(width: 780, height: 640), { store in
                Self.seedAmbient(
                    store, phase: .idleListening, pending: 0, longEpisode: true,
                    playback: .init(sessionId: "amb-long", duration: 2580, currentTime: 1962))
                store.openOpenLoopSession(id: "amb-long", at: 1988)
            }),
            // The same episode read whole: quiet breaks mark where each later conversation starts.
            ("ambient-conversation-all", CGSize(width: 780, height: 640), { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0, longEpisode: true)
                store.openAmbientMoment(id: "amb-long", focused: true)
            }),
            ("home-ambient-strip", Self.compact, { store in
                Self.seedAmbient(store, phase: .idleListening, pending: 0)
            }),
            ("home-meeting-live", CGSize(width: 780, height: 500), { store in
                store.isRecordingMeeting = true
                store.viewingLiveMeeting = true
                store.meetingActiveTitle = "Voice Signature Rollout"
                store.meetingActiveCaptureMode = .dualChannel
                store.meetingElapsedSeconds = 138
                store.activeMeetingNotes = "• Cap voice samples at 3–4 per speaker\n• Combine Multitrack + Scratchpad natively"
                store.meetingMicLevelProvider = { 0.62 }
                store.meetingSystemLevelProvider = { 0.38 }
                store.meetingLiveSegments = [
                    MeetingSegment(speakerId: "REMOTE", speakerLabel: "Remote (live)", start: 42, end: 49, text: "A second sample only kicks in when the first match drops below 0.8."),
                    MeetingSegment(speakerId: "YOU", speakerLabel: "You (live)", start: 54, end: 61, text: "Let's wire real audio waveforms straight into the multitrack lanes."),
                ]
            }),
            ("home-meeting-review", CGSize(width: 820, height: 540), { store in
                let words2 = [
                    MeetingWord(text: "Agar", start: 38, end: 42, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "room", start: 42, end: 45, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "mic", start: 45, end: 48, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "hai", start: 48, end: 52, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "toh", start: 52, end: 56, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "noise", start: 56, end: 61, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "floor", start: 61, end: 66, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "alag", start: 66, end: 71, speakerId: "SPEAKER_02"),
                    MeetingWord(text: "hoga.", start: 71, end: 76, speakerId: "SPEAKER_02"),
                ]
                let doc = MeetingTranscriptDocument(
                    id: "preview-meeting",
                    title: "Voice Signature Rollout",
                    createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-1800)),
                    status: .completed,
                    captureMode: .dualChannel,
                    languageMode: .auto,
                    speakers: [
                        MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true, totalSpeakingSeconds: 65, turnCount: 2, wordCount: 42),
                        MeetingSpeaker(id: "SPEAKER_01", displayName: "Pooja", totalSpeakingSeconds: 58, turnCount: 2, wordCount: 38),
                        MeetingSpeaker(id: "SPEAKER_02", displayName: "Hitesh", totalSpeakingSeconds: 52, turnCount: 2, wordCount: 34),
                    ],
                    segments: [
                        MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Pooja", start: 4, end: 34, text: "Second voice sample helps when the first match drops below 0.8."),
                        MeetingSegment(speakerId: "SPEAKER_02", speakerLabel: "Hitesh", start: 38, end: 76, text: "Agar room mic hai toh noise floor alag hoga.", words: words2),
                        MeetingSegment(speakerId: "YOU", speakerLabel: "Raj", start: 80, end: 122, text: "Let's combine Multitrack lanes with Scratchpad notes right in SwiftUI."),
                        MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Pooja", start: 128, end: 164, text: "And keep real audio waveforms inside every speaker clip."),
                    ],
                    metrics: MeetingQualityMetadata(durationSeconds: 180, wordCount: 114, speakerCount: 3)
                )
                // Synthesize realistic speech-like RMS amplitude envelopes for preview verification.
                let micBins: [Float] = (0..<240).map { i in
                    let p = abs(sin(Double(i) * 0.42)) * 0.65 + abs(cos(Double(i) * 1.15)) * 0.35
                    return Float(min(1.0, max(0.12, p)))
                }
                let sysBins: [Float] = (0..<240).map { i in
                    let p = abs(cos(Double(i) * 0.37)) * 0.6 + abs(sin(Double(i) * 0.93)) * 0.4
                    return Float(min(1.0, max(0.14, p)))
                }
                store.previewAudioState = (duration: 180, currentTime: 49.5, micBins: micBins, sysBins: sysBins)
                // Timestamped moments: a pure bookmark upgraded on finalize, a user note, and a typed stamp.
                let moments = [
                    MeetingMoment(
                        id: "m1", timestampSeconds: 22, finalSummary: "Add a second voice sample when matches drop below 0.8",
                        sourceQuote: "Pooja: Second voice sample helps when the first match drops below 0.8.",
                        speakerNames: ["Pooja"], segmentId: doc.segments[0].id, createdAt: "2026-12-07T10:00:00Z"),
                    MeetingMoment(
                        id: "m2", timestampSeconds: 95, userNote: "Check billing impact before Monday",
                        sourceQuote: "Raj: Let's combine Multitrack lanes with Scratchpad notes right in SwiftUI.",
                        speakerNames: ["Raj"], segmentId: doc.segments[2].id, createdAt: "2026-12-07T10:01:00Z"),
                ]
                let notes = MeetingStore.syncMomentsToNotesMarkdown(
                    moments: moments,
                    existingNotes: "• Cap voice samples at 3–4 per speaker\n• Real audio RMS waveforms in Multitrack\n- [02:21] Keep waveforms inside every clip\n")
                store.setPreviewMeeting(doc: doc, notes: notes, moments: moments)
            }),
            ("home-meeting-review-no-notes", CGSize(width: 820, height: 540), { store in
                let doc = MeetingTranscriptDocument(
                    id: "preview-meeting-no-notes",
                    title: "UI Improvements & Pipeline Updates",
                    createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-1800)),
                    status: .completed,
                    captureMode: .singleMic,
                    languageMode: .auto,
                    speakers: [
                        MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true, totalSpeakingSeconds: 420, turnCount: 14, wordCount: 980),
                        MeetingSpeaker(id: "SPEAKER_01", displayName: "Mayank", totalSpeakingSeconds: 540, turnCount: 18, wordCount: 1441),
                    ],
                    segments: [
                        MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Mayank", start: 0, end: 14, text: "This used to happen with Claude and OpenAI a lot more, but somehow they fixed that flickering issue."),
                        MeetingSegment(speakerId: "YOU", speakerLabel: "Raj", start: 16, end: 19, text: "When usually do you think it's happening?"),
                        MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Mayank", start: 19, end: 39, text: "Even while it is actually working on it, sometimes it shows a file, hides it after five seconds, and reappears in the final output."),
                    ],
                    metrics: MeetingQualityMetadata(durationSeconds: 961, wordCount: 2421, speakerCount: 2)
                )
                let micBins: [Float] = (0..<240).map { i in
                    let p = abs(sin(Double(i) * 0.42)) * 0.65 + abs(cos(Double(i) * 1.15)) * 0.35
                    return Float(min(1.0, max(0.12, p)))
                }
                store.previewAudioState = (duration: 961, currentTime: 0, micBins: micBins, sysBins: [])
                store.setPreviewMeeting(doc: doc, notes: "", moments: [])
            }),
            // No notes, no agent panels: full-width transcript and zero extra chrome.
            ("home-meeting-review-empty-clean", CGSize(width: 820, height: 540), { store in
                store.previewAudioState = Self.previewAudio(duration: 600)
                store.setPreviewMeeting(doc: Self.sampleReviewDoc(id: "preview-empty"), notes: "")
            }),
            // A saved meeting where one voice is an unsure guess: `Priya ?` in the transcript.
            ("home-meeting-review-unsure-speaker", CGSize(width: 820, height: 540), { store in
                store.previewAudioState = Self.previewAudio(duration: 600)
                var doc = Self.sampleReviewDoc(id: "preview-unsure")
                doc.speakerRenames["SPEAKER_01"] = "Priya"
                doc.speakerSuggestions = ["SPEAKER_01": SpeakerMatchSuggestion(
                    assumedName: "Priya", confidencePercent: 81, runnerUpName: "Pooja", runnerUpPercent: 74,
                    originalLabel: "Speaker 1")]
                store.setPreviewMeeting(doc: doc, notes: "")
            }),
            // Agent panels and no notes: the 288pt rail opens on the Agent tab.
            ("home-meeting-review-agent-panels", CGSize(width: 820, height: 540), { store in
                store.previewAudioState = Self.previewAudio(duration: 600)
                let surface = Self.sampleAgentSurface()
                var state = MeetingAgentPanelState()
                if case .checklist(let list)? = surface.panels.first(where: { $0.id == "action-items" })?.blocks.first {
                    state.setChecked(true, panelId: "action-items", itemId: list.items[1].id, contentChecked: false)
                }
                store.setPreviewMeeting(
                    doc: Self.sampleReviewDoc(id: "preview-agent"), notes: "", agentSurface: surface, panelState: state)
            }),
            // Notes and panels: opens on Notes; a live panel update shows the caret-orange dot.
            ("home-meeting-review-agent-and-notes", CGSize(width: 820, height: 540), { store in
                store.previewAudioState = Self.previewAudio(duration: 600)
                let doc = Self.sampleReviewDoc(id: "preview-agent-notes")
                let moments = [
                    MeetingMoment(
                        id: "n1", timestampSeconds: 72, userNote: "Pricing tiers need a second look",
                        segmentId: doc.segments[1].id, createdAt: "2026-12-07T10:00:00Z"),
                ]
                let notes = MeetingStore.syncMomentsToNotesMarkdown(
                    moments: moments, existingNotes: "• Ship the rail Friday\n• Ask legal about the EU rollout\n")
                store.setPreviewMeeting(doc: doc, notes: notes, moments: moments, agentSurface: Self.sampleAgentSurface())
                var updated = Self.sampleAgentSurface()
                updated.updatedAt = "2026-12-08T10:05:00Z"
                updated.panels[0].title = "Summary"
                updated.panels.removeLast()
                store.applyAgentPanels(meetingId: doc.id, surface: updated, state: MeetingAgentPanelState())
            }),
            // 81-minute, 21-speaker meeting with 227 sound events: zoomed 6× around the music
            // section, hovering Pooja's lane, searching "pricing", Music chip selected.
            ("home-meeting-review-long", CGSize(width: 1040, height: 720), { store in
                let doc = Self.longMeetingDoc()
                // Hover 60% into Pooja's first turn after 36:40 so the card shows a real snippet.
                let hovered = doc.segments.first { $0.speakerId == "SPEAKER_01" && $0.start > 2_200 }
                let hoverTime = hovered.map { $0.start + ($0.end - $0.start) * 0.6 } ?? 2_240
                store.previewAudioState = Self.previewAudio(duration: 4_849, currentTime: 1_903, bins: 320)
                store.previewTimeline = MeetingTimelinePreviewState(
                    zoom: 6, center: 2_150, hoverTime: hoverTime, hoverSpeakerId: "SPEAKER_01", soundCategory: "music")
                store.previewTranscriptSearch = "pricing"
                store.setPreviewMeeting(doc: doc, notes: "", moments: Self.longMeetingMoments(doc))
            }),
            // SenseVoice mood tags: the Mood ribbon under the ruler, hovering a heated turn.
            ("home-meeting-review-mood", CGSize(width: 820, height: 540), { store in
                let doc = Self.moodReviewDoc()
                store.previewAudioState = Self.previewAudio(duration: 600, currentTime: 212)
                store.previewTimeline = MeetingTimelinePreviewState(hoverTime: 262, hoverSpeakerId: "SPEAKER_01")
                store.setPreviewMeeting(doc: doc, notes: "")
            }),
            // Same meeting at Fit: folded minor speakers, overview strip, calm sound runs.
            ("home-meeting-review-long-fit", CGSize(width: 820, height: 600), { store in
                let doc = Self.longMeetingDoc()
                store.previewAudioState = Self.previewAudio(duration: 4_849, currentTime: 0, bins: 320)
                store.setPreviewMeeting(doc: doc, notes: "", moments: Self.longMeetingMoments(doc))
            }),
            // Re-transcribe running on the open meeting: inline progress banner under the title.
            ("home-meeting-review-retranscribing", CGSize(width: 820, height: 540), { store in
                store.previewAudioState = Self.previewAudio(duration: 600)
                let doc = Self.sampleReviewDoc(id: "preview-retranscribe")
                store.setPreviewMeeting(doc: doc, notes: "")
                store.isFinalizingMeeting = true
                store.finalizingMeetingIds = [doc.id]
                store.meetingStatusMessage = "Processing slice 3/9…"
            }),
            ("home-meetings-nearby-room", CGSize(width: 780, height: 500), { store in
                // Made-up library only (never this Mac's real meetings).
                let sessions = [("Weekly Planning", 2_710.0, ["Alex", "Priya"]), ("Design Review", 1_840.0, ["Sam", "Alex"])]
                    .enumerated().map { i, item in
                        var rec = MeetingStore.summaryRecord(
                            for: MeetingTranscriptDocument(
                                id: "preview-\(i)", title: item.0,
                                createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(i + 1) * 5_400)),
                                captureMode: .singleMic,
                                speakers: item.2.map { MeetingSpeaker(id: $0, displayName: $0) },
                                metrics: MeetingQualityMetadata(durationSeconds: item.1, wordCount: 900, speakerCount: 2)),
                            directoryPath: "/nonexistent/preview-\(i)")
                        if i == 0 {
                            rec.isCollaborative = true
                            rec.collabParticipantCount = 3
                        }
                        return rec
                    }
                store.setPreviewMeeting(
                    doc: MeetingTranscriptDocument(id: "preview-0", title: "", createdAt: ""), notes: "", sessions: sessions)
                store.selectMeeting(id: nil)
                store.nearbyRooms = [
                    NearbyRoomAnnouncement(id: "yap-0a1b2c3d4e", hostName: "Raj", isTrusted: true, isHostingRoom: true),
                ]
            }),
            ("home-meeting-live-room", CGSize(width: 820, height: 520), { store in
                let you = "6f1d2c3b-0000-4000-8000-000000000001"
                let sam = "6f1d2c3b-0000-4000-8000-000000000002"
                let priya = "6f1d2c3b-0000-4000-8000-000000000003"
                store.isRecordingMeeting = true
                store.viewingLiveMeeting = true
                store.meetingActiveTitle = "Design Review"
                store.meetingActiveCaptureMode = .singleMic
                store.meetingElapsedSeconds = 1_284
                store.activeMeetingNotes = "• Ship room captions behind the beta flag\n• Priya owns the noise badge copy"
                var room = CollabRoomSnapshot()
                room.phase = .hosting
                room.roomId = "room"
                room.hostEpoch = 3
                room.hostDeviceId = you
                room.localDeviceId = you
                room.isRecording = true
                room.activeMicDeviceId = priya
                room.participants = [
                    CollabRoomParticipant(deviceId: you, displayName: "Alex", role: .host, isLocal: true, hasVoiceID: true),
                    CollabRoomParticipant(deviceId: sam, displayName: "Sam", role: .standbyHost, isLocal: false, hasVoiceID: true),
                    CollabRoomParticipant(deviceId: priya, displayName: "Priya", role: .peer, isLocal: false, hasVoiceID: false),
                ]
                store.collabRoom = room
                func level(_ id: String, _ rms: Float, noisy: Bool = false) -> AudioLevelTelemetry {
                    AudioLevelTelemetry(
                        deviceId: id, rmsDB: rms, snrDB: 20, noiseFloorDB: noisy ? -38 : -62, isMuted: false,
                        isNoisy: noisy, isVoiceActive: rms > -30, monotonicNanos: 0)
                }
                let levels = [you: level(you, -44), sam: level(sam, -36, noisy: true), priya: level(priya, -18)]
                store.collabLevelsProvider = { levels }
                store.meetingLiveSegments = [
                    MeetingSegment(speakerId: "ROOM_\(priya)", speakerLabel: "Priya (live)", start: 1_262, end: 1_270, text: "Captions follow whichever mic hears the speaker most clearly."),
                ]
            }),
            ("home-meeting-review-room-voiceids", CGSize(width: 820, height: 540), { store in
                let doc = MeetingTranscriptDocument(
                    id: "preview-room", title: "Design Review", createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)),
                    status: .completed, captureMode: .singleMic,
                    speakers: [
                        MeetingSpeaker(id: "ROOM_a", displayName: "Alex", isYou: true, totalSpeakingSeconds: 40, turnCount: 2, wordCount: 30, deviceId: "a"),
                        MeetingSpeaker(id: "ROOM_p", displayName: "Priya", totalSpeakingSeconds: 52, turnCount: 2, wordCount: 41, deviceId: "p"),
                    ],
                    segments: [
                        MeetingSegment(speakerId: "ROOM_p", speakerLabel: "Priya", start: 3, end: 12, text: "Captions follow whichever mic hears the speaker most clearly."),
                        MeetingSegment(speakerId: "ROOM_a", speakerLabel: "Alex", start: 14, end: 22, text: "And everyone gets the same transcript when the room ends."),
                    ],
                    metrics: MeetingQualityMetadata(durationSeconds: 1_840, wordCount: 71, speakerCount: 2),
                    collab: MeetingCollabInfo(
                        roomId: "room", hostDeviceId: "a", hostEpoch: 2,
                        participants: [
                            CollabParticipantInfo(deviceId: "a", displayName: "Alex", role: .host),
                            CollabParticipantInfo(deviceId: "p", displayName: "Priya", role: .peer),
                        ],
                        localDeviceId: "a", role: .host))
                store.setPreviewMeeting(doc: doc, notes: "• Ship room captions behind the beta flag")
                store.selectedMeetingRoomVoiceIDs = [
                    VoiceprintSyncCard(id: "p", name: "Priya", role: "Design", colorHex: nil, centroid: [1, 0], modelVersion: "wespeaker-v1", updatedAt: ""),
                    VoiceprintSyncCard(id: "s", name: "Sam", role: nil, colorHex: nil, centroid: [0, 1], modelVersion: "wespeaker-v1", updatedAt: ""),
                ]
            }),
            ("home-listening", Self.compact, { $0.isRecordingDictation = true; $0.phaseLabel = "Listening…" }),
            ("home-first-run", Self.compact, { $0.setHistory([]); $0.pinnedDemoPhase = .waiting }),
            ("home-needs-access", Self.compact, {
                $0.state.accessibility = false
                $0.phaseLabel = "Needs Accessibility access"
                $0.statusColor = .orange
            }),
            ("home-off", Self.compact, {
                $0.config.paused = true
                $0.phaseLabel = "Off"
                $0.statusColor = .gray
            }),
            ("history", Self.compact, { $0.selectedTab = .history }),
            ("history-empty", Self.compact, { $0.selectedTab = .history; $0.setHistory([]) }),
            ("settings", CGSize(width: 680, height: 480), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .shortcuts
            }),
            ("settings-models", CGSize(width: 680, height: 520), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .models
            }),
            ("settings-dictation", CGSize(width: 680, height: 560), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .dictation
            }),
            ("settings-devices-nearby", CGSize(width: 680, height: 820), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .devices
                store.nearbySnapshot = NearbySnapshot(
                    peers: [NearbyPeer(id: "yap-0a1b2c", status: .idle, protocolVersion: 1, displayName: "Sam", isTrusted: true)],
                    permissionDenied: true, isBrowsing: true, isAdvertising: true)
                store.trustedPeers = [TrustedPeer(
                    deviceId: "6f1d2c3b-0000-4000-8000-000000000001", displayName: "Studio Mac",
                    staticPublicKey: Data(repeating: 7, count: 32), signingPublicKey: Data(repeating: 8, count: 32),
                    lastSeenAt: "2026-12-07T10:00:00Z", trustedAt: "2026-12-01T10:00:00Z")]
            }),
            // Mood + LocalVQE switched on: one model downloading, one ready; CAM++ waiting.
            ("settings-meetings-enhancements", CGSize(width: 680, height: 1560), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .meetings
                store.config.meetingEmotionHeatmap = true
                store.config.meetingDenoiseBeforeTranscribe = true
                store.config.meetingSpeakerEmbedder = "campplus"
                store.focusSettingsAnchor = "meetingAdvanced"
                store.enhancementModels = [.senseVoice: .downloading(0.42), .localVqe: .ready, .campPlus: .notDownloaded]
            }),
            ("settings-ambient", CGSize(width: 680, height: 1180), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .ambient
                $0.config.ambientEnabled = true
                $0.config.ambientAgentContext = true
            }),
            ("settings-ambient-trace", CGSize(width: 680, height: 1180), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .ambient
                $0.config.traceEnabled = true
                $0.config.tracePlaces = true
                $0.config.traceExcludedApps = ["com.apple.Notes"]
                $0.focusSettingsAnchor = "trace"
                $0.trace.showPreview(
                    .init(places: [
                        .init(label: "Office", symbol: "building.2", rev: 1), .init(label: "Home", symbol: "house", policy: .pause, rev: 1),
                    ]), currentApp: "Xcode", identity: .init(id: "mac", name: "MacBook Pro", deviceClass: .macPortable))
            }),
            ("settings-voice-ambient-off", CGSize(width: 680, height: 820), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .voice
                $0.config.ambientEnabled = false
            }),
            ("settings-vocabulary-badge", CGSize(width: 680, height: 560), {
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .vocabulary
                $0.config.vocabulary = (1...19).map { "Word \($0)" }
                $0.config.replacements = [:]
                $0.config.snippets = [:]
            }),
            ("settings-ai", CGSize(width: 680, height: 480), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .agents
                let sampleStatuses = Self.sampleAgentSkillStatuses()
                store.setPreviewAgentSkills(sampleStatuses, canonicalState: .notInstalled, expandAdvanced: false)
            }),
            ("settings-ai-advanced", CGSize(width: 680, height: 860), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .agents
                let sampleStatuses = Self.sampleAgentSkillStatuses(installed: true)
                store.setPreviewAgentSkills(sampleStatuses, canonicalState: .installed, expandAdvanced: true)
            }),
            ("settings-ai-with-hooks", CGSize(width: 680, height: 520), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .agents
                store.setPreviewAgentSkills(
                    Self.sampleAgentSkillStatuses(installed: true), canonicalState: .installed, expandAdvanced: false)
                store.setPreviewHooks(Self.sampleHooksSnapshot())
            }),
            ("settings-resources", CGSize(width: 680, height: 1100), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .models
                let cal = Calendar.current
                let todayStart = cal.startOfDay(for: Date())
                let refNow = todayStart.addingTimeInterval(18 * 3600 + 30 * 60)
                var previewSamples: [ResourceSample] = []
                // Continuous 5-minute samples from 8:00 AM to 6:30 PM with realistic AI compute spikes.
                var t = todayStart.addingTimeInterval(8 * 3600)
                while t <= refNow {
                    let mins = Int(t.timeIntervalSince(todayStart) / 60)
                    let sample: ResourceSample
                    switch mins {
                    case 555...565: // 09:15–09:25 Dictation burst
                        sample = ResourceSample(timestamp: t, memoryMB: 640, cpuPercent: 54, activity: .dictation)
                    case 585...595: // 09:45–09:55 MLX Polish burst
                        sample = ResourceSample(timestamp: t, memoryMB: 1280, cpuPercent: 92, activity: .mlxLLM)
                    case 675...695: // 11:15–11:35 Meeting Finalize
                        sample = ResourceSample(timestamp: t, memoryMB: 2240, cpuPercent: 168, activity: .meeting)
                    case 860...865: // 14:20–14:25 FLUX Cover peak
                        sample = ResourceSample(timestamp: t, memoryMB: 4680, cpuPercent: 218, activity: .imageGen)
                    case 990...1010: // 16:30–16:50 Ambient slice processing
                        sample = ResourceSample(timestamp: t, memoryMB: 780, cpuPercent: 58, activity: .ambient)
                    default:
                        let ripple = Double((mins % 25) - 12) * 1.4
                        sample = ResourceSample(timestamp: t, memoryMB: 295 + ripple, cpuPercent: 1.8 + abs(ripple) * 0.08, activity: .idle)
                    }
                    previewSamples.append(sample)
                    t = t.addingTimeInterval(300)
                }
                store.resourcePreviewNow = refNow
                store.resourcePreviewMonitor = ResourceUsageMonitor.preview(samples: previewSamples, now: refNow)
            }),
            ("settings-resources-iphone", CGSize(width: 680, height: 1160), { store in
                store.selectedTab = .settings
                store.selectedSettingsCategory = .models
                let todayStart = Calendar.current.startOfDay(for: Date())
                let refNow = todayStart.addingTimeInterval(18 * 3600 + 30 * 60)
                // A day on a paired iPhone: idle, a dictation, a recorded meeting whose
                // speakers are then told apart, Ambient Listening, and a photo read.
                var phoneSamples: [PhoneResourceSample] = []
                var t = todayStart.addingTimeInterval(8 * 3600)
                var battery = 96.0
                while t <= refNow {
                    let mins = Int(t.timeIntervalSince(todayStart) / 60)
                    let charging = (760...800).contains(mins)
                    battery = charging ? min(100, battery + 0.9) : max(5, battery - 0.055)
                    var memory = 142 + Double((mins % 17) - 8) * 0.9
                    var cpu = 1.2 + Double(mins % 5) * 0.3
                    var activity = ResourceActivityTag.idle
                    var thermal = PhoneResourceThermalState.nominal
                    switch mins {
                    case 550...556: (memory, cpu, activity) = (318, 96, .dictation)
                    case 660...705: (memory, cpu, activity, thermal) = (402, 62, .meeting, .fair)
                    case 706...712: (memory, cpu, activity, thermal) = (586, 214, .diarization, .serious)
                    case 880...960: (memory, cpu, activity, thermal) = (236, 28, .ambient, .fair)
                    case 1020...1023: (memory, cpu, activity) = (364, 142, .ocr)
                    default: break
                    }
                    phoneSamples.append(PhoneResourceSample(
                        timestamp: t, memoryMB: memory, cpuPercent: cpu, activity: activity, thermalState: thermal,
                        batteryLevel: Int(battery.rounded()), batteryState: charging ? .charging : .unplugged,
                        lowPowerMode: false, isBackgrounded: activity == .ambient))
                    t = t.addingTimeInterval(60)
                }
                let device = PhoneResourceDeviceInfo(
                    deviceId: "0F2A6C1E-7B3D-4C5E-9A6F-1D2E3B4C5A6F",
                    appVersion: "0.1.87 (10)", osVersion: "iOS 27.3", lastReceivedAt: refNow.addingTimeInterval(-140))
                store.resourcePreviewNow = refNow
                store.resourcePreviewMonitor = ResourceUsageMonitor.preview(samples: [], now: refNow)
                // The name is the one the iPhone is paired under, not one kept with its samples.
                store.resourcePreviewPhoneMonitor = PhoneResourceTelemetryMonitor.preview(
                    timelines: [PhoneResourceTimeline(device: device, samples: phoneSamples)],
                    paired: [PhoneSyncDevice(
                        deviceId: device.deviceId, deviceName: "Raj’s iPhone", tokenHash: "", pairedAt: 0)])
                store.resourcePreviewDeviceID = device.deviceId
            }),
            ("people-hub", CGSize(width: 780, height: 560), { store in
                store.selectedTab = .people
                store.peopleVoices = .preview(Self.samplePeople())
            }),
            ("people-hub-narrow", CGSize(width: 580, height: 560), { store in
                store.selectedTab = .people
                store.peopleVoices = .preview(Self.samplePeople())
            }),
            ("people-quick-sort", CGSize(width: 780, height: 620), { store in
                store.selectedTab = .people
                store.peopleVoices = .preview(Self.samplePeople(), sorting: true)
            }),
            ("people-locked", Self.compact, { store in
                store.selectedTab = .people
                store.peopleVoices = .preview(Self.samplePeople())
                store.peopleVoices.gate.setVaultOn(true)
            }),
            ("speaker-profiles-voice-id", CGSize(width: 780, height: 560), { store in
                store.setPreviewSpeakerProfiles([
                    SpeakerVoiceprintStore.Entry(id: "me", name: "Alex", samples: [
                        SpeakerVoiceprintStore.VoiceSample(label: "Voice ID", embedding: [1, 0]),
                    ], isSelf: true),
                    SpeakerVoiceprintStore.Entry(id: "p", name: "Priya", role: "Design", samples: [
                        SpeakerVoiceprintStore.VoiceSample(label: "Synced", embedding: [0, 1], syncedFrom: "Studio Mac"),
                    ]),
                ])
                store.showingSpeakerProfiles = true
                store.selfVoiceEnrollment = .recording(startedAt: Date().addingTimeInterval(-4))
            }),
            ("home-update-available", Self.compact, {
                $0.dismissedUpdateTag = nil
                $0.updateStatus = .available(UpdaterTests.sampleRelease())
            }),
            ("home-update-downloading", Self.compact, {
                $0.dismissedUpdateTag = nil
                $0.updateStatus = .downloading(UpdaterTests.sampleRelease(), progress: 0.42)
            }),
            ("settings-update-ready", CGSize(width: 680, height: 560), {
                $0.dismissedUpdateTag = nil
                $0.selectedTab = .settings
                $0.selectedSettingsCategory = .general
                $0.config.autoUpdate = true
                $0.updateStatus = .waitingForIdle(UpdaterTests.sampleRelease())
            }),
        ]

        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for (screen, size, configure) in screens {
                let store = Self.sampleStore()
                configure(store)
                let image = try render(store, size: size, appearance: appearance)
                XCTAssertEqual(image.pixelsWide, Int(size.width) * 2, screen)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]), screen)
                try png.write(to: directory.appendingPathComponent("\(screen)-\(name).png"))
            }
        }
        // The hooks manager sheet, rendered on its own.
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let store = Self.sampleStore()
            store.setPreviewHooks(Self.sampleHooksSnapshot(), testResults: Self.sampleHookTestResults())
            let size = CGSize(width: 620, height: 520)
            let image = try renderView(HooksManagerSheet(store: store, onDone: {}), size: size, appearance: appearance)
            XCTAssertEqual(image.pixelsWide, Int(size.width) * 2)
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("settings-ai-hooks-sheet-\(name).png"))
        }
        // The Ambient speaker rename popover, rendered on its own (popovers never draw off screen).
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let profiles = [
                SpeakerVoiceprintStore.Entry(name: "Mayank", centroid: [0.2, 0.1]),
                SpeakerVoiceprintStore.Entry(name: "Pooja", centroid: [0.3, 0.4]),
                SpeakerVoiceprintStore.Entry(name: "Raj", centroid: [0.5, 0.1], isSelf: true),
            ]
            let unsure = SpeakerMatchSuggestion(
                assumedName: "Mayank", confidencePercent: 84, runnerUpName: "Bishal", runnerUpPercent: 78,
                originalLabel: "Speaker 3")
            let states: [(String, AmbientSpeakerInfo, Bool, CGFloat)] = [
                ("voice", AmbientSpeakerInfo(id: "S3", name: "Speaker 3", isUnnamed: true, isYou: false, seconds: 14, index: 2, hasEmbedding: true), true, 250),
                ("name-only", AmbientSpeakerInfo(id: "S1", name: "Hitesh", isUnnamed: false, isYou: false, seconds: 6, index: 0, hasEmbedding: false), false, 250),
                // An unsure `Mayank ?` guess: 1-click Confirm / Switch / Mark as Unknown lead.
                ("unsure", AmbientSpeakerInfo(
                    id: "S3", name: "Mayank", isUnnamed: false, isYou: false, seconds: 14, index: 2, hasEmbedding: true,
                    suggestion: unsure, placeholderLabel: "Speaker 3"), true, 330),
                ("unsure-no-runner-up", AmbientSpeakerInfo(
                    id: "S3", name: "Mayank", isUnnamed: false, isYou: false, seconds: 14, index: 2, hasEmbedding: true,
                    suggestion: SpeakerMatchSuggestion(assumedName: "Mayank", confidencePercent: 76, originalLabel: "Speaker 3"),
                    placeholderLabel: "Speaker 3"), true, 310),
            ]
            // "Hear this voice": three clean clips of just this speaker, in the order they were said.
            let samples = [
                AmbientVoiceSample(id: "v1", start: 9, timeLabel: "0:09", text: "The most funniest story I came across this week was about the eval box.", audioStart: 9, audioEnd: 14),
                AmbientVoiceSample(id: "v2", start: 64, timeLabel: "1:04", text: "Wait, twelve? I thought we capped out at eight last week.", audioStart: 64, audioEnd: 72),
                AmbientVoiceSample(id: "v3", start: 152, timeLabel: "2:32", text: "I can rerun the baseline tonight so both sets come from the same build.", audioStart: 152, audioEnd: 160),
            ]
            let sampled: [(String, AmbientSpeakerInfo, Bool, CGFloat)] = [
                ("unsure-samples", states[2].1, true, 412),
                ("voice-samples", states[0].1, true, 330),
            ]
            for (state, speaker, hasVoice, height) in states + sampled {
                let size = CGSize(width: 294, height: height + 80)
                let view = AmbientSpeakerRenamePopover(
                    speaker: speaker, directory: URL(fileURLWithPath: "/nonexistent"), profiles: profiles + [
                        SpeakerVoiceprintStore.Entry(name: "Bishal", centroid: [0.1, 0.6]),
                    ],
                    voiceprintOverride: hasVoice, onCommit: { _, _, _ in }, onConfirm: { _, _ in },
                    onMarkUnknown: {}, onCancel: {}, turn: ("v1", "0:09"), onReview: { _ in },
                    voiceSamplesOverride: state.hasSuffix("samples") ? samples : nil)
                    .frame(maxHeight: .infinity, alignment: .top)
                let image = try renderView(view, size: size, appearance: appearance)
                XCTAssertEqual(image.pixelsWide, Int(size.width) * 2)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("ambient-rename-popover-\(state)-\(name).png"))
            }
        }
        // The open-loop context popover: the conversation around a commitment, the commitment
        // line marked, and Jump / Done / Dismiss.
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let size = CGSize(width: 320, height: 250)
            let view = OpenLoopContextPopover(loop: Self.sampleOpenLoops()[0], onJump: {}, onDone: {}, onDismiss: {})
                .frame(maxHeight: .infinity, alignment: .top)
            let image = try renderView(view, size: size, appearance: appearance)
            XCTAssertEqual(image.pixelsWide, Int(size.width) * 2)
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("open-loop-context-popover-\(name).png"))
        }
        // Nearby Ambient standalone components: floating toast, listener read-only muted popover, and No-Voice-ID voice check sheet.
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let toastModel = NearbyAmbientToastModel()
            toastModel.stage = .prompt(peerId: "yap-raj01", displayName: "Raj")
            let toastView = NearbyAmbientToastView(model: toastModel, onMute: { _ in }, onErase5m: { _ in }, onDismiss: {})
            let toastImg = try renderView(toastView, size: NearbyAmbientToastView.size, appearance: appearance)
            try XCTUnwrap(toastImg.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("nearby-ambient-toast-\(name).png"))

            let cal = Calendar.current
            let mutedSince = cal.date(bySettingHour: 14, minute: 46, second: 0, of: Date()) ?? Date()
            let popView = AmbientMutedPeersPopover(peers: [
                AmbientMutedPeerSummary(id: "p1", displayName: "Hitesh", since: mutedSince, scope: .session, didEraseRecent: true),
            ])
            .background(Color(nsColor: .windowBackgroundColor))
            let popImg = try renderView(popView, size: CGSize(width: 286, height: 156), appearance: appearance)
            try XCTUnwrap(popImg.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("ambient-muted-peers-popover-\(name).png"))

            let sheetStore = Self.sampleStore()
            let req = NearbyAmbientVoiceCheckRequest(peerIds: ["yap-raj01"], primaryDisplayName: "Raj", scope: .session)
            let sheetView = NearbyAmbientVoiceCheckSheet(store: sheetStore, request: req)
            let sheetImg = try renderView(sheetView, size: CGSize(width: 344, height: 372), appearance: appearance)
            try XCTUnwrap(sheetImg.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("nearby-ambient-voice-check-\(name).png"))
        }
        print("Window previews: \(directory.path)")
    }

    @MainActor
    func testAmbientConversationCover() throws {
        let url = try XCTUnwrap(Self.syntheticCoverURL(
            name: "ambient-day-landscape", palette: ["magenta", "cobalt", "gold"], landscape: true))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for mode in ["cover", "missing", "disabled"] {
                let store = Self.sampleStore()
                Self.seedAmbient(store, phase: .idleListening, pending: 0, longEpisode: true)
                store.config.ambientAlbumArtEnabled = mode != "disabled"
                if mode != "missing" { store.ambientPreview?.coverImageURL = url }
                store.openOpenLoopSession(id: "amb-long", at: 1988)
                // Capture the completed artwork crossfade and background chapter preparation.
                let image = try renderView(MainWindowView(store: store), size: CGSize(width: 780, height: 640),
                                           appearance: appearance, settle: 1.0)
                if mode == "cover" {
                    XCTAssertEqual(store.activeWindowCoverBackdrop?.imagePath, url.standardizedFileURL.path)
                    XCTAssertEqual(store.activeWindowCoverBackdrop?.blurStyle, .progressiveCrown)
                } else {
                    XCTAssertNil(store.activeWindowCoverBackdrop)
                }
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("ambient-reader-\(mode)-\(name).png"))
            }
        }
    }

    /// Made-up open loops with the conversation around each.
    private static func sampleOpenLoops(on date: Date = Date()) -> [AmbientOpenLoop] {
        let cal = Calendar.current
        let started = cal.date(bySettingHour: 11, minute: 40, second: 0, of: date) ?? date
        let iso = ISO8601DateFormatter().string(from: started)
        typealias Line = AmbientOpenLoop.ContextLine
        return [
            AmbientOpenLoop(
                id: "ol-1", text: "Send this to my manager", withSpeaker: "Bishal", sessionId: "amb-3",
                sessionTitle: "Q3 benchmark sync", timestampSeconds: 124, createdAt: iso, completed: false,
                contextLines: [
                    Line(speaker: "Bishal", text: "The decoder run finished, the long clips are twelve percent faster now.", isMatch: false),
                    Line(speaker: "Bishal", text: "I put the numbers in a one-page summary with the old baseline next to it.", isMatch: false),
                    Line(speaker: "You", text: "Nice. I have to send this to my manager before the Thursday review.", isMatch: true),
                    Line(speaker: "Bishal", text: "I’ll export it as a PDF so it reads well on a phone.", isMatch: false),
                ]),
            AmbientOpenLoop(
                id: "ol-2", text: "Send link after lunch", withSpeaker: "Pooja", sessionId: "amb-2",
                sessionTitle: "Ambient — Dec 9, 11:40 AM", timestampSeconds: 40, createdAt: iso, completed: false,
                contextLines: [
                    Line(speaker: "Pooja", text: "Where did the staging dashboard move to?", isMatch: false),
                    Line(speaker: "You", text: "I’ll send link after lunch.", isMatch: true),
                ]),
            AmbientOpenLoop(
                id: "ol-3", text: "Add the benchmark script to the repo", withSpeaker: "Bishal", sessionId: "amb-3",
                sessionTitle: "Q3 benchmark sync", timestampSeconds: 310, createdAt: iso, completed: false),
        ]
    }

    /// The Vibes page is gone: its layout is with the other looks, and the mood model is with
    /// Meetings. The links that led to the page still lead to them.
    @MainActor
    func testVibesSettingsMovedToAppearanceAndMeetings() {
        typealias Category = AppStore.SettingsCategory
        XCTAssertEqual(Category.forAnchor("vibes"), .appearance)
        XCTAssertEqual(Category.forAnchor("vibesLayout"), .appearance)
        XCTAssertEqual(Category.forAnchor("vibesMood"), .meetings)
        XCTAssertEqual(Category.forAnchor("homeHeader"), .appearance)
        XCTAssertEqual(Category.forAnchor("updates"), .general)
        XCTAssertNil(Category(rawValue: "vibes"))
    }

    /// The Resources page is gone too: the timeline closes the Models page.
    @MainActor
    func testResourcesSettingsMovedToTheEndOfModels() {
        typealias Category = AppStore.SettingsCategory
        for anchor in ["resources", "usage", "performance", "telemetry"] {
            XCTAssertEqual(MacSettingsSection.forAnchor(anchor), .resources, anchor)
            XCTAssertEqual(Category.forAnchor(anchor), .models, anchor)
        }
        XCTAssertNil(Category(rawValue: "resources"))
        XCTAssertEqual(MacSettingsSection.allCases.last { $0.category == .models }, .resources)
    }

    /// Settings → Agents says how the hooks are doing, also when there are none.
    @MainActor
    func testHooksSummarySaysWhatIsThere() {
        let store = Self.sampleStore()
        XCTAssertFalse(store.hooksSnapshot.hasAnything)
        XCTAssertEqual(HookUIFormat.summary(store.hooksSnapshot), "No hooks yet")
        store.setPreviewHooks(Self.sampleHooksSnapshot())
        XCTAssertTrue(store.hooksSnapshot.hasAnything)
        XCTAssertEqual(store.hooksSnapshot.pendingHooks.map(\.id), ["standup-digest"])
        XCTAssertTrue(HookUIFormat.needsAttention(store.hooksSnapshot))
        XCTAssertTrue(HookUIFormat.summary(store.hooksSnapshot).contains("1 hook waiting for approval"))
    }

    /// The top bar must share the traffic lights' centre line, whatever macOS draws them at.
    @MainActor
    func testTopBarIsMeasuredFromTheTrafficLights() throws {
        let window = SettingsWindowController.makeWindow()
        let chrome = WindowChrome.measure(window)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let centre = window.frame.height - close.convert(close.bounds, to: nil).midY
        XCTAssertEqual(chrome.barHeight / 2, centre, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(chrome.barHeight, 36, "the bar has to fit the tab switcher")
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        XCTAssertGreaterThan(chrome.leadingInset, zoom.convert(zoom.bounds, to: nil).maxX)
    }

    /// Settings' Form scroll view must stay strictly below the top bar so it never scrolls over
    /// or blocks clicks on the tab switcher.
    @MainActor
    func testSettingsScrollViewStaysBelowTopBar() throws {
        let store = Self.sampleStore()
        store.selectedTab = .settings
        let window = SettingsWindowController.makeWindow()
        let chrome = WindowChrome.measure(window)
        let hosting = NSHostingController(rootView: MainWindowView(store: store, chrome: chrome))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        window.contentViewController = hosting
        window.setContentSize(SettingsWindowController.defaultSize)
        window.layoutIfNeeded()
        window.displayIfNeeded()

        func findScrollViews(_ view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let sv = view as? NSScrollView { found.append(sv) }
            for sub in view.subviews { found.append(contentsOf: findScrollViews(sub)) }
            return found
        }
        let scrollViews = findScrollViews(hosting.view)
        XCTAssertFalse(scrollViews.isEmpty)
        let maxTopY = window.frame.height - chrome.barHeight + 0.5
        for sv in scrollViews {
            let rect = sv.convert(sv.bounds, to: nil)
            XCTAssertLessThanOrEqual(rect.maxY, maxTopY, "ScrollView bled into the top bar")
        }

        // Resizing wider must keep the detail scroll view spanning the full detail pane width
        // (1040pt window minus the page sidebar) so scrolling works in the side margins.
        window.setContentSize(NSSize(width: 1040, height: 600))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        let wideScrollViews = findScrollViews(hosting.view)
        XCTAssertTrue(
            wideScrollViews.contains {
                $0.convert($0.bounds, to: nil).width >= 1036 - SettingsWindowController.settingsSidebarWidth
            },
            "Expected Settings detail NSScrollView to span the full detail pane width"
        )
    }

    /// Ambient follow-up cues / open loops belong inside the left column above Meetings so the
    /// right rail starts immediately below the Home stats header with zero vertical gap, and both
    /// columns extend cleanly to the bottom edge without a redundant Home footer bar.
    @MainActor
    func testHomeOpenLoopsStayInLeftColumnAndFooterIsRemoved() throws {
        func measureHomeColumns(withOpenLoops: Bool) throws -> (left: CGRect, right: CGRect) {
            let store = Self.sampleStore()
            Self.configureHomeHorizonCover(store)
            if withOpenLoops {
                store.openLoops = Self.sampleOpenLoops()
            }
            let window = SettingsWindowController.makeWindow()
            let chrome = WindowChrome.measure(window)
            let hosting = NSHostingController(rootView: MainWindowView(store: store, chrome: chrome))
            hosting.sizingOptions = []
            hosting.safeAreaRegions = []
            window.contentViewController = hosting
            window.setContentSize(NSSize(width: 840, height: 674))
            window.layoutIfNeeded()
            window.displayIfNeeded()

            func findScrollViews(_ view: NSView) -> [NSScrollView] {
                var found: [NSScrollView] = []
                if let sv = view as? NSScrollView { found.append(sv) }
                for sub in view.subviews { found.append(contentsOf: findScrollViews(sub)) }
                return found
            }

            let rects = findScrollViews(hosting.view)
                .map { $0.convert($0.bounds, to: nil) }
                .filter { $0.height > 120 && $0.width > 180 }
                .sorted { $0.minX < $1.minX }
            XCTAssertGreaterThanOrEqual(rects.count, 2, "Expected Meetings and Recent dictations scroll views")
            return (try XCTUnwrap(rects.first), try XCTUnwrap(rects.last))
        }

        let withoutLoops = try measureHomeColumns(withOpenLoops: false)
        let withLoops = try measureHomeColumns(withOpenLoops: true)

        // Right rail (Recent dictations) must keep the exact same top Y regardless of open loops.
        XCTAssertEqual(
            withLoops.right.maxY,
            withoutLoops.right.maxY,
            accuracy: 1.0,
            "Open loops must stay inside the left column and never push the right rail downward"
        )

        // Left Meetings list must shift downward to make room for the open loops strip above it.
        XCTAssertLessThan(
            withLoops.left.maxY,
            withoutLoops.left.maxY - 24,
            "Open loops strip should sit above Meetings inside the left column"
        )

        // Without the ~41pt bottom footer bar, both columns extend cleanly to the bottom edge.
        XCTAssertLessThanOrEqual(
            withoutLoops.left.minY,
            4.0,
            "Meetings scroll view should reach the bottom edge without a Home footer bar"
        )
        XCTAssertLessThanOrEqual(
            withoutLoops.right.minY,
            16.0,
            "Recent dictations card should sit ~12pt above the bottom edge without a Home footer bar"
        )
        XCTAssertLessThanOrEqual(
            withLoops.right.minY,
            16.0,
            "Recent dictations card should remain full height when open loops are shown"
        )

        // Narrow window (< 640pt) must collapse cleanly to single-column fallback even with cover art + open loops.
        let narrowStore = Self.sampleStore()
        Self.configureHomeHorizonCover(narrowStore)
        narrowStore.openLoops = Self.sampleOpenLoops()
        let narrowWindow = SettingsWindowController.makeWindow()
        let narrowChrome = WindowChrome.measure(narrowWindow)
        let narrowHost = NSHostingController(rootView: MainWindowView(store: narrowStore, chrome: narrowChrome))
        narrowHost.sizingOptions = []
        narrowHost.safeAreaRegions = []
        narrowWindow.contentViewController = narrowHost
        narrowWindow.setContentSize(NSSize(width: 580, height: 620))
        narrowWindow.layoutIfNeeded()
        narrowWindow.displayIfNeeded()
        func collectScrollViews(_ view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let sv = view as? NSScrollView { found.append(sv) }
            for sub in view.subviews { found.append(contentsOf: collectScrollViews(sub)) }
            return found
        }
        let narrowScrollRects = collectScrollViews(narrowHost.view)
            .map { $0.convert($0.bounds, to: nil) }
            .filter { $0.height > 100 && $0.width > 180 }
        XCTAssertEqual(narrowScrollRects.count, 1, "Narrow Home (< 640pt) should collapse to a single Meetings column")
        if let only = narrowScrollRects.first {
            XCTAssertGreaterThanOrEqual(only.width, 540, "Single-column Meetings list should span the full narrow width")
        }
    }

    @MainActor
    private static func configureHomeHorizonCover(_ store: AppStore) {
        let specs: [(String, Double, [String], [String], TimeInterval)] = [
            ("Bookmark Functionality and Note Generation", 18, ["Raj"], ["cobalt", "cyan", "violet"], -1800),
            ("Multi-Speaker Recording Sync Issues", 66, ["Raj", "Shyam", "Speaker 3"], ["ember", "amber", "cobalt"], -3900),
            ("Feature Visibility for Anya Users", 18, ["Mayank", "You"], ["crimson", "magenta", "indigo"], -86400),
            ("Internal Demo Scripting Discussion", 281, ["Raj", "Mayank"], ["silver", "slate", "cobalt"], -90000),
            ("Onboarding Copy Review", 724, ["Raj", "Pooja"], ["amber", "teal", "copper"], -172800),
            ("Latency Budget Check-in", 542, ["Raj", "Bishal"], ["emerald", "cyan", "gold"], -180000),
        ]
        let sessions: [MeetingSessionRecord] = specs.enumerated().map { idx, item in
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("yap-preview-home-b-\(idx)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let coverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: dir)
            if let png = CoverImageQA.renderFallbackGradientPNG(paletteNames: item.3, width: 128, height: 128) {
                try? png.write(to: coverURL, options: .atomic)
                _ = CoverColorPalette.extractAndCache(forImageAt: coverURL, pngData: png)
            }
            return MeetingStore.summaryRecord(
                for: MeetingTranscriptDocument(
                    id: "preview-home-b-\(idx)",
                    title: item.0,
                    createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(item.4)),
                    captureMode: .dualChannel,
                    speakers: item.2.map { MeetingSpeaker(id: $0, displayName: $0, isYou: $0 == "You" || $0 == "Raj") },
                    metrics: MeetingQualityMetadata(durationSeconds: item.1, wordCount: 48 + idx * 140, speakerCount: item.2.count)
                ),
                directoryPath: dir.path
            )
        }
        store.setPreviewMeeting(
            doc: MeetingTranscriptDocument(id: "preview-home-b-0", title: "", createdAt: ""),
            notes: "",
            sessions: sessions
        )
        store.selectMeeting(id: nil)
        store.ambientSnapshot.isEnabled = true
        store.ambientSnapshot.phase = .idleListening
        if let url = Self.syntheticCoverURL(name: "home-thermal-glass-landscape", palette: ["teal", "amber", "cobalt"], landscape: true) {
            let todayKey = HomeDayCoverEvolution.dayKey(for: Date())
            store.previewHomeCoverURL = url
            store.previewHomeCoverManifest = HomeDayCoverManifest(
                dayKey: todayKey,
                aesthetic: .thermalGlass,
                versions: [
                    HomeDayCoverVersion(
                        version: 1, fileName: url.lastPathComponent, aesthetic: .thermalGlass,
                        wordsThen: 240, daypart: .morning, reason: "Passed 150 words",
                        captionLine: "240 words today. A quiet start.", updatedAt: Date().addingTimeInterval(-7200)
                    ),
                    HomeDayCoverVersion(
                        version: 2, fileName: url.lastPathComponent, aesthetic: .thermalGlass,
                        wordsThen: 1_416, daypart: .afternoon, reason: "Passed 1,000 words",
                        captionLine: "1,416 words today, peaking around 11 AM. Finding a clean rhythm.", updatedAt: Date()
                    ),
                ],
                activeVersion: 2
            )
            store.refreshCachedHomeCover()
        }
        store.selectedTab = .home
    }

    func testHistoryIsGroupedByDay() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 15)))
        let hoursAgo: [Double] = [0.5, 2, 26, 30, 216]
        let entries = hoursAgo.map { Self.entry("Take \($0)", at: now.addingTimeInterval(-$0 * 3600), ms: 50) }
        let days = HistoryDay.group(entries, now: now, calendar: calendar)
        XCTAssertEqual(Array(days.map(\.title).prefix(2)), ["Today", "Yesterday"])
        XCTAssertEqual(days.map(\.items.count), [2, 2, 1])

        let stats = DictationStats(days: days)
        XCTAssertEqual(stats.title, "Today")
        XCTAssertEqual(stats.dictations, 2)
        XCTAssertEqual(stats.words, 4)
        XCTAssertEqual(stats.averageMs, 50)

        // A day with nothing dictated yet falls back to everything recent.
        let later = DictationStats(days: HistoryDay.group(entries, now: now.addingTimeInterval(86_400), calendar: calendar))
        XCTAssertEqual(later.title, "Recently")
        XCTAssertEqual(later.dictations, 5)
    }

    // MARK: - Helpers

    private static let compact = CGSize(width: 680, height: 400)

    private static func samplePeople() -> QuickSortDesk.Contents {
        let day = Date().addingTimeInterval(-2 * 86_400)
        func person(_ id: String, _ name: String, _ samples: Int, _ answers: [Bool], isSelf: Bool = false) -> QuickSortDesk.Person {
            QuickSortDesk.Person(
                entry: .init(id: id, name: name, samples: (0..<samples).map { _ in .init(label: "x", embedding: [1, 0]) }, isSelf: isSelf),
                strength: YapVoiceStrength(samples: samples),
                conversations: samples == 0 ? [] : [.init(
                    id: "c-\(id)", title: "Design review", at: day, isAmbient: false, speakerId: "S1", talkShare: 0.42, turnCount: 17)],
                record: YapRecognitionRecord(answers: answers), habits: PersonHabits())
        }
        var contents = QuickSortDesk.Contents()
        contents.you = person("me", "Alex", 4, [], isSelf: true)
        contents.people = [
            person("h", "Hitesh", 9, Array(repeating: true, count: 41) + [false, false, false]),
            person("p", "Priya Raghunathan-Montgomery", 2, [true]), person("m", "Maya", 0, []),
        ]
        func voice(_ n: Int, _ score: Double?) -> YapUnsortedVoice {
            YapUnsortedVoice(
                id: "s\(n):S1", conversationID: "s\(n)", heardAt: day, speechSeconds: 40 - Double(n), turnCount: 17 - n,
                candidates: score.map { [YapVoiceCandidate(personID: "h", name: "Hitesh", score: $0)] } ?? [])
        }
        contents.cards = YapQuickSort.cards([voice(1, 0.67)])
            + (2..<12).map { YapVoiceGroup([voice($0, $0 % 3 == 0 ? 0.6 : nil)]) }
        for card in contents.cards {
            contents.voices[card.id] = .init(
                id: card.id, conversationTitle: "Design review", heardAt: day, clips: [],
                quotes: ["Can we move the launch to Friday?", "I’ll send the deck tonight."], isClean: true, turnCount: 17)
        }
        contents.proposals = [.init(
            id: "s20:S2", kind: .assign, operationId: "op", agent: "claude", name: "Ben", conversationTitle: "Standup", turnCount: 6,
            isClean: true)]
        return contents
    }

    private static func entry(_ text: String, raw: String? = nil, at date: Date, ms: Double, delivery: String = "pasted")
        -> HistoryEntry
    {
        HistoryEntry(
            at: ISO8601DateFormatter().string(from: date), text: text, raw: raw, audioSeconds: 3, transcribeMs: ms,
            delivery: delivery)
    }

    /// A made-up ambient day: three spoken moments (one saved, one with two saved quotes), a
    /// recorded meeting, room cues, an open loop, plus one saved moment from yesterday.
    @MainActor
    private static func seedAmbient(
        _ store: AppStore,
        phase: AmbientRecordingController.Phase,
        pending: Int,
        enabled: Bool = true,
        muted: Bool = false,
        expandedId: String? = nil,
        showsSaved: Bool = false,
        searchQuery: String? = nil,
        longEpisode: Bool = false,
        playback: AmbientTimelinePreview.Playback? = nil
    ) {
        let iso = ISO8601DateFormatter()
        let today = Calendar.current.startOfDay(for: Date())
        func at(_ h: Int, _ m: Int, dayOffset: Int = 0) -> Date {
            today.addingTimeInterval(Double(dayOffset * 86_400 + h * 3600 + m * 60))
        }
        func rec(
            _ id: String, _ title: String, _ start: Date, _ secs: Double, _ preview: String, _ names: [String],
            words: Int, pinned: Bool = false, quotes: Int = 0, ambient: Bool = true
        ) -> MeetingSessionRecord {
            MeetingSessionRecord(
                id: id, title: title, createdAt: iso.string(from: start),
                endedAt: iso.string(from: start.addingTimeInterval(secs)), status: .completed,
                captureMode: ambient ? .singleMic : .dualChannel, languageMode: .auto, durationSeconds: secs,
                speakerCount: max(1, names.count), wordCount: words, asrEngine: "", diarizerEngine: "",
                previewText: preview, directoryPath: "/nonexistent/\(id)", speakerNames: names, soundLabels: [],
                searchIndexText: preview, isPinned: pinned, isAmbient: ambient, momentCount: quotes)
        }
        func doc(
            _ id: String, speakers: [MeetingSpeaker], _ turns: [(String, String, Double, Double, String, String?)],
            sounds: [MeetingSoundEvent] = [], audioOffset: Double? = nil
        ) -> MeetingTranscriptDocument {
            var d = MeetingTranscriptDocument(
                id: id, title: "Ambient — x", createdAt: "", captureMode: .singleMic, speakers: speakers,
                segments: turns.map { t in
                    MeetingSegment(
                        id: t.0, speakerId: t.1, start: t.2, end: t.3, text: t.4, channel: .mic,
                        emotion: t.5, emotionScore: t.5 == nil ? nil : (t.5 == "neutral" ? 0.6 : 0.82))
                },
                soundEvents: sounds, isAmbient: true)
            d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
            d.metrics.durationSeconds = turns.map(\.3).max() ?? 0
            d.audioStartOffsetSeconds = audioOffset
            return d
        }

        // S3 is an unsure voiceprint guess: `Mayank ?` until confirmed, switched or marked unknown.
        var benchmark = doc(
            "amb-3",
            speakers: [
                MeetingSpeaker(id: "S1", displayName: "Pooja", embedding: [0.1, 0.2]),
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S3", displayName: "Mayank", embedding: [0.2, 0.3]),
            ],
            [
                ("t1", "S1", 0.5, 14, "Can we move the benchmark to Thursday? The eval box is booked solid until then.", "neutral"),
                ("t2", "YOU", 15, 31, "Thursday works. I'll send you the link after lunch so you can check the numbers first.", "neutral"),
                ("t3", "S1", 33, 52, "Perfect, the new decoder is already twelve percent faster on the long clips!", "happy"),
                ("t4", "S3", 64, 82, "Wait, twelve? I thought we capped out at eight last week.", "surprised"),
                ("t5", "S1", 84, 118, "That was before the cache fix. It holds up on every clip over ten minutes.", "happy"),
                ("t6", "YOU", 121, 149, "Then let's put it in the Thursday deck and keep the old run as the baseline.", "neutral"),
                ("t7", "S3", 152, 190, "I can rerun the baseline tonight so both sets come from the same build.", "neutral"),
                ("t8", "S1", 196, 250, "Great. Ping me when it's done and I'll update the chart.", "happy"),
            ],
            sounds: [
                MeetingSoundEvent(id: "k1", label: "Keyboard typing", category: "workspace", start: 4, end: 30, confidence: 0.9),
                MeetingSoundEvent(id: "l1", label: "Laughter", category: "reaction", start: 54, end: 56, confidence: 0.88),
                MeetingSoundEvent(id: "d1", label: "Door knock", category: "workspace", start: 95, end: 96, confidence: 0.8),
                MeetingSoundEvent(id: "m1", label: "Music", category: "music", start: 150, end: 170, confidence: 0.7),
                MeetingSoundEvent(id: "m2", label: "Music", category: "music", start: 178, end: 240, confidence: 0.7),
            ])
        benchmark.speakerRenames["S3"] = "Mayank"
        benchmark.speakerSuggestions = ["S3": SpeakerMatchSuggestion(
            assumedName: "Mayank", confidencePercent: 84, runnerUpName: "Bishal", runnerUpPercent: 78,
            originalLabel: "Speaker 3")]
        let coffee = doc(
            "amb-2", speakers: [MeetingSpeaker(id: "S1", displayName: "Speaker 1")],
            [("c1", "S1", 0.5, 12, "Two oat flat whites and the almond croissant, thanks.", "neutral")])
        // A repaired legacy moment: the first 44 s of audio were not kept.
        let standup = doc(
            "amb-1",
            speakers: [MeetingSpeaker(id: "S1", displayName: "Hitesh"), MeetingSpeaker(id: "S2", displayName: "Pooja")],
            [
                ("s1", "S1", 0.5, 20, "The knock detector fired twice during standup, we should raise the threshold a bit.", "neutral"),
                ("s2", "S2", 22, 42, "Agreed. It also caught the chair, so maybe gate it on the door band.", "neutral"),
                ("s3", "S1", 46, 80, "I'll try 0.7 and replay yesterday's audio against it.", "neutral"),
                ("s4", "S2", 84, 110, "Send me the false positives and I'll label them.", "neutral"),
                ("s5", "S1", 112, 134, "Honestly this one is driving me up the wall.", "angry"),
            ],
            audioOffset: 44)
        let retro = doc(
            "amb-y", speakers: [MeetingSpeaker(id: "S1", displayName: "Mayank")],
            [("y1", "S1", 0.5, 30, "The retro went long but we finally agreed on the storage budget.", "neutral")])

        let quote3 = MeetingMoment(
            id: "q3", timestampSeconds: 33, windowStart: 33, windowEnd: 52,
            sourceQuote: "Perfect, the new decoder is already twelve percent faster on the long clips!",
            speakerNames: ["Pooja"], segmentId: "t3")
        let quotes1 = [
            MeetingMoment(
                id: "q1a", timestampSeconds: 46, windowStart: 46, windowEnd: 80,
                sourceQuote: "I'll try 0.7 and replay yesterday's audio against it.", speakerNames: ["Hitesh"], segmentId: "s3"),
            MeetingMoment(
                id: "q1b", timestampSeconds: 84, windowStart: 84, windowEnd: 110,
                sourceQuote: "Send me the false positives and I'll label them.", speakerNames: ["Pooja"], segmentId: "s4"),
        ]

        let amb3 = rec("amb-3", "Ambient — x", at(11, 42), 252, "Can we move the benchmark to Thursday? I'll send you the link after lunch.", ["Pooja", "You", "Mayank"], words: 318, pinned: true, quotes: 1)
        let amb1 = rec("amb-1", "Ambient — y", at(9, 12), 136, "The knock detector fired twice during standup, we should raise the threshold a bit.", ["Hitesh", "Pooja"], words: 172, quotes: 2)
        let ambY = rec("amb-y", "Storage budget", at(16, 20, dayOffset: -1), 96, "The retro went long but we finally agreed on the storage budget.", ["Mayank"], words: 124, pinned: true)

        // A 43-minute episode with three separate conversations and long quiet stretches between.
        var sessions = [
            amb3,
            rec("mtg-1", "Voice Signature Rollout", at(10, 15), 24 * 60, "Cap voice samples at three or four per speaker.", ["Mayank", "You"], words: 2_840, ambient: false),
            rec("amb-2", "Coffee order", at(10, 5), 64, "Two oat flat whites and the almond croissant, thanks.", [], words: 41),
            amb1,
            ambY,
        ]
        var docs = ["amb-3": benchmark, "amb-2": coffee, "amb-1": standup, "amb-y": retro]
        var loops = [
            AmbientOpenLoop(id: "l1", text: "Send you the link after lunch", withSpeaker: "Pooja", sessionId: "amb-3",
                            sessionTitle: "", timestampSeconds: 40, createdAt: iso.string(from: at(11, 42)), completed: false),
        ]
        if longEpisode {
            var long = doc(
                "amb-long",
                speakers: [
                    MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true),
                    MeetingSpeaker(id: "S1", displayName: "Bishal", embedding: [0.1, 0.4]),
                    MeetingSpeaker(id: "S2", displayName: "Mayank", embedding: [0.2, 0.3]),
                ],
                [
                    ("a1", "YOU", 240, 262, "Did the nightly eval finish? I saw the box was still warm this morning.", "neutral"),
                    ("a2", "S1", 265, 300, "It did, but two of the long clips timed out again around the forty minute mark.", "neutral"),
                    ("a3", "YOU", 330, 400, "Then let's split those clips before they hit the decoder and rerun just the failures.", "neutral"),
                    ("a4", "S1", 460, 540, "Fine. I'll queue them after standup and post the diff in the channel.", "neutral"),
                    ("b1", "S2", 1260, 1300, "Quick one: are we still on for the pricing review on Friday?", "neutral"),
                    ("b2", "YOU", 1310, 1420, "Yes, but I want the annual tier numbers first. The monthly ones look fine.", "neutral"),
                    ("b3", "S2", 1440, 1500, "I'll pull them from the dashboard tonight.", "neutral"),
                    ("c1", "YOU", 1921, 1940, "Bishal, before I forget, the revised pricing sheet is ready.", "neutral"),
                    ("c2", "S1", 1942, 1960, "Great, can you send it over before the call with Mayank?", "happy"),
                    ("c3", "YOU", 1962, 1990, "Yes, I'll send you the revised pricing sheet tonight, with the annual tier split out.", "neutral"),
                    ("c4", "S2", 1994, 2020, "Wait, are we dropping the starter plan entirely?", "surprised"),
                    ("c5", "S1", 2024, 2060, "Only for new teams. Everyone already on it keeps it for a year.", "neutral"),
                    ("c6", "YOU", 2064, 2088, "That's the version I'd put in front of finance.", "neutral"),
                    ("c7", "S2", 2090, 2110, "Okay. Send it to both of us and I'll book the room.", "happy"),
                ],
                sounds: [
                    MeetingSoundEvent(id: "lg1", label: "Laughter", category: "reaction", start: 2021, end: 2023, confidence: 0.86),
                ])
            long.metrics.durationSeconds = 2580
            long.speakerSuggestions = ["S2": SpeakerMatchSuggestion(
                assumedName: "Mayank", confidencePercent: 81, runnerUpName: "Pooja", runnerUpPercent: 74,
                originalLabel: "Speaker 3")]
            long.speakerRenames["S2"] = "Mayank"
            sessions.insert(
                rec("amb-long", "Pricing sheet", at(12, 8), 2580,
                    "Did the nightly eval finish? I saw the box was still warm this morning.", ["Raj", "Bishal", "Mayank"],
                    words: 1_120), at: 0)
            docs["amb-long"] = long
            loops.insert(
                AmbientOpenLoop(id: "l-long", text: "Send Bishal the revised pricing sheet", withSpeaker: "Bishal",
                                sessionId: "amb-long", sessionTitle: "Pricing sheet", timestampSeconds: 1988,
                                createdAt: iso.string(from: at(12, 41)), completed: false),
                at: 0)
        }

        store.config.ambientEnabled = enabled
        store.setPreviewSpeakerProfiles([
            SpeakerVoiceprintStore.Entry(name: "Mayank", centroid: [0.2, 0.1]),
            SpeakerVoiceprintStore.Entry(name: "Pooja", centroid: [0.3, 0.4]),
            SpeakerVoiceprintStore.Entry(name: "Hitesh"),
        ])
        store.setPreviewAmbient(
            sessions: sessions,
            cues: [
                AmbientTimelineCue(id: "c1", kind: "roomSound", symbol: "door.left.hand.closed", title: "Door knock", detail: "", at: at(10, 48), sessionId: nil, confidence: 0.86),
                AmbientTimelineCue(id: "c2", kind: "nameCall", symbol: "person.wave.2.fill", title: "Pooja called your name", detail: "“Raj, got a sec?”", at: at(11, 41), sessionId: "amb-3", confidence: nil),
                AmbientTimelineCue(id: "c3", kind: "roomSound", symbol: "door.left.hand.closed", title: "Door knock", detail: "", at: at(11, 42).addingTimeInterval(95), sessionId: nil, confidence: 0.81),
            ],
            loops: loops,
            snapshot: AmbientRecordingController.Snapshot(
                isEnabled: enabled, phase: phase, routeReason: "MacBook Pro Microphone",
                pendingSlicesCount: pending, isPrivacyMuted: muted, capturingStartedAt: Date().addingTimeInterval(-24)),
            timeline: AmbientTimelinePreview(
                docs: docs,
                savedItems: [
                    AmbientSavedItem(record: amb3, moments: [quote3]),
                    AmbientSavedItem(record: amb1, moments: quotes1),
                    AmbientSavedItem(record: ambY, moments: []),
                ],
                expandedId: expandedId,
                showsSaved: showsSaved,
                searchQuery: searchQuery,
                playback: playback)
        )
    }

    @MainActor
    private static func sampleStore() -> AppStore {
        var state = DaemonState()
        state.phase = "ready"
        state.model = ModelID.v2.rawValue
        state.modelReady = true
        state.hotkey = "fn"
        state.hotkeyActive = true
        state.accessibility = true
        state.microphone = "granted"

        var config = Config()
        config.vocabulary = ["Supabase", "FluidAudio", "Parakeet", "Tailscale"]
        config.replacements = ["clod code": "Claude Code"]

        let store = AppStore(config: config, state: state)
        // Previews never depend on which optional models this Mac happens to have downloaded.
        store.enhancementModels = [.senseVoice: .notDownloaded, .localVqe: .notDownloaded, .campPlus: .ready]
        store.showOnboarding = false
        // Never the real open loops of whoever runs the tests.
        store.openLoops = []
        store.fnKeyFree = true
        store.phaseLabel = "Ready"
        store.statusColor = .green
        let now = Date()
        store.setHistory([
            entry("Thursday works. Let’s meet at 10:30, the usual place.", at: now.addingTimeInterval(-90), ms: 52),
            entry(
                "Can you move the standup to eleven? I have the dentist first thing.",
                raw: "um can you move the stand up to eleven I have the dentist first thing",
                at: now.addingTimeInterval(-1500), ms: 58),
            entry("Sounds good.", at: now.addingTimeInterval(-4000), ms: 47, delivery: "copied"),
            entry(
                "1. Renew the passport\n2. Book the airport cab\n3. Water the plants",
                at: now.addingTimeInterval(-90_000), ms: 61),
            entry("Remind me to call the bank on Monday.", at: now.addingTimeInterval(-96_000), ms: 55),
        ])
        return store
    }

    /// Hosts the real window content off screen and captures what it draws.
    @MainActor
    private func render(_ store: AppStore, size: CGSize, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        try renderView(MainWindowView(store: store), size: size, appearance: appearance)
    }

    @MainActor
    private func renderView<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, settle: TimeInterval = 0.1) throws -> NSBitmapImageRep {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Let `onChange(initial:)` and the first layout pass settle.
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()

        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    // MARK: Agent panels & hooks sample data (made up)

    private static func previewAudio(
        duration: Double, currentTime: Double = 0, bins: Int = 240
    ) -> (duration: Double, currentTime: Double, micBins: [Float], sysBins: [Float]) {
        let mic: [Float] = (0..<bins).map { i in
            Float(min(1.0, max(0.12, abs(sin(Double(i) * 0.42)) * 0.65 + abs(cos(Double(i) * 1.15)) * 0.35)))
        }
        let sys: [Float] = (0..<bins).map { i in
            Float(min(1.0, max(0.14, abs(cos(Double(i) * 0.37)) * 0.6 + abs(sin(Double(i) * 0.93)) * 0.4)))
        }
        return (duration, currentTime, mic, sys)
    }

    /// A made-up 1:20:49 engineering sync: 21 speakers (4 main, a few regulars, 13 one-turn
    /// guests), 639 turns, ~6,900 words and 227 sound events (187 Music). Deterministic.
    private static func longMeetingDoc() -> MeetingTranscriptDocument {
        var rng = SeededRandom(seed: 81)
        let duration = 4_849.0
        let names = [
            ("YOU", "Raj"), ("SPEAKER_01", "Pooja"), ("SPEAKER_02", "Hitesh"), ("SPEAKER_03", "Mayank"),
            ("SPEAKER_04", "Ana"), ("SPEAKER_05", "Speaker 6"), ("SPEAKER_06", "Divya"), ("SPEAKER_07", "Leo"),
        ] + (8..<21).map { ("SPEAKER_\(String(format: "%02d", $0))", $0 % 3 == 0 ? "Guest \($0 - 7)" : "Speaker \($0 + 1)") }
        // Talk-time weights: four main voices, a few regulars, then one-turn guests.
        let weights: [Double] = [0.22, 0.25, 0.18, 0.14, 0.07, 0.05, 0.04, 0.03]
        let phrases = [
            "the pricing page still shows three tiers and we should drop the middle one",
            "agar room mic hai toh noise floor alag hoga so let's test both setups",
            "can we cap voice samples at three or four per speaker",
            "the slice engine finished nine slices in under a minute",
            "let's wire the real waveforms straight into the multitrack lanes",
            "I think the overview strip should stay visible on long meetings",
            "legal still needs to sign off on the EU wording before Friday",
            "we can ship the timeline behind the beta flag first",
            "the music bed during the demo confused the sound detector",
            "pricing for teams should probably start at the annual plan",
            "that one turn speaker was actually the conference room speakerphone",
            "search should show where every match lands on the timeline",
        ]
        var segments: [MeetingSegment] = []
        var t = 6.0
        var guestQueue = Array(8..<21)
        var turn = 0
        while turn < 639 && t < 4_555 {
            let speakerIdx: Int
            if !guestQueue.isEmpty && turn % 48 == 23 {
                speakerIdx = guestQueue.removeFirst()
            } else {
                var r = rng.next() * weights.reduce(0, +)
                var picked = 0
                for (i, w) in weights.enumerated() {
                    if r < w { picked = i; break }
                    r -= w
                    picked = i
                }
                speakerIdx = picked
            }
            let wordCount = speakerIdx >= 8 ? 4 + Int(rng.next() * 4) : 5 + Int(rng.next() * 16)
            var words: [String] = []
            while words.count < wordCount {
                words += phrases[Int(rng.next() * Double(phrases.count))].split(separator: " ").map(String.init)
            }
            let text = words.prefix(wordCount).joined(separator: " ").capitalizingFirst + "."
            let dur = Double(wordCount) * (0.40 + rng.next() * 0.1)
            // Occasional crosstalk.
            let start = rng.next() < 0.08 ? max(0, t - 1.2) : t
            let (id, name) = names[speakerIdx]
            segments.append(MeetingSegment(id: "long-\(turn)", speakerId: id, speakerLabel: name, start: start, end: start + dur, text: text))
            t = start + dur + 0.3 + rng.next() * 1.4
            // A music break (demo video) around 31:30–35:10.
            if t > 1_880 && t < 2_120 { t = 2_125 }
            turn += 1
        }
        let speakers = names.enumerated().map { idx, pair in
            MeetingSpeaker(id: pair.0, displayName: pair.1, isYou: idx == 0)
        }

        var events: [MeetingSoundEvent] = []
        func add(_ label: String, _ category: String, _ start: Double, _ len: Double = 2) {
            events.append(MeetingSoundEvent(id: "snd-\(events.count)", label: label, category: category, start: start, end: start + len, confidence: 0.8))
        }
        for i in 0..<34 { add("Music", "music", 1_895 + Double(i) * 6.6) }          // demo video
        for i in 0..<9 { add("Music", "music", 2 + Double(i) * 0.6, 0.6) }          // intro sting
        for i in 0..<144 { add("Music", "music", 4_560 + Double(i) * 1.6, 1.4) }    // outro while people drop off
        for i in 0..<8 { add("Laughter", "reaction", 400 + Double(i) * 520) }
        for i in 0..<4 { add("Applause", "reaction", 2_130 + Double(i) * 700) }
        for i in 0..<18 { add("Keyboard typing", "workspace", 250 + Double(i) * 180, 4) }
        for i in 0..<3 { add("Door knock", "workspace", 1_200 + Double(i) * 1_100) }
        add("Phone ring", "alert", 980); add("Phone ring", "alert", 3_310)
        add("Dog bark", "animal", 2_750)
        for i in 0..<4 { add("Traffic", "environment", 4_300 + Double(i) * 90, 6) }
        let wordTotal = segments.reduce(0) { $0 + $1.text.split(separator: " ").count }

        return MeetingTranscriptDocument(
            id: "preview-long-meeting",
            title: "Q1 Platform Sync — Timeline, Pricing & Voice ID",
            createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-7_200)),
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: speakers,
            segments: segments.sorted { $0.start < $1.start },
            soundEvents: events.sorted { $0.start < $1.start },
            metrics: MeetingQualityMetadata(durationSeconds: duration, wordCount: wordTotal, speakerCount: speakers.count))
    }

    private static func longMeetingMoments(_ doc: MeetingTranscriptDocument) -> [MeetingMoment] {
        [(612.0, "Drop the middle pricing tier"), (1_890, "Demo video starts"), (2_410, "Cap voice samples at 4"), (4_020, "Follow up with legal")]
            .enumerated().map { i, item in
                MeetingMoment(id: "long-m\(i)", timestampSeconds: item.0, userNote: item.1, createdAt: "2026-12-07T10:00:00Z")
            }
    }

    /// A 10-minute call with mood tags: a calm start, a heated pricing debate, an upbeat close.
    static func moodReviewDoc() -> MeetingTranscriptDocument {
        let turns: [(String, String, Double, Double, String, String, Float)] = [
            ("SPEAKER_01", "Priya", 4, 38, "Okay, let's start with where launch prep stands this week.", "neutral", 0.82),
            ("YOU", "Alex", 42, 80, "Docs are done and the onboarding flow finally feels right.", "happy", 0.74),
            ("SPEAKER_01", "Priya", 84, 120, "That's great. The demo video came out really well too.", "happy", 0.81),
            ("YOU", "Alex", 126, 168, "Pricing is where I'm stuck. Three tiers just confuses people.", "neutral", 0.66),
            ("SPEAKER_01", "Priya", 172, 214, "We can't drop the middle tier a week before launch. No way.", "angry", 0.77),
            ("YOU", "Alex", 218, 250, "We've had this exact argument three times now!", "angry", 0.88),
            ("SPEAKER_01", "Priya", 254, 290, "Because nobody has shown me the conversion numbers yet.", "angry", 0.71),
            ("YOU", "Alex", 300, 344, "Fair. Honestly I'm worried we're shipping something half-baked.", "sad", 0.63),
            ("SPEAKER_01", "Priya", 350, 392, "Let's pull the funnel data tonight and decide tomorrow.", "neutral", 0.79),
            ("YOU", "Alex", 400, 436, "Wait, signups doubled after the beta email? I didn't know that.", "surprised", 0.84),
            ("SPEAKER_01", "Priya", 440, 492, "Yes! Forty percent of them came from the waitlist.", "happy", 0.86),
            ("YOU", "Alex", 498, 552, "Then two tiers it is. This is going to be a great launch.", "happy", 0.9),
            ("SPEAKER_01", "Priya", 556, 590, "I'll send the revised deck before Friday.", "neutral", 0.75),
        ]
        return MeetingTranscriptDocument(
            id: "preview-mood",
            title: "Pricing & Launch Plan",
            createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)),
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "Alex", isYou: true, totalSpeakingSeconds: 280, turnCount: 6, wordCount: 640),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Priya", totalSpeakingSeconds: 290, turnCount: 7, wordCount: 700),
            ],
            segments: turns.map {
                MeetingSegment(
                    speakerId: $0.0, speakerLabel: $0.1, start: $0.2, end: $0.3, text: $0.4,
                    channel: $0.0 == "YOU" ? .mic : .system, emotion: $0.5, emotionScore: $0.6)
            },
            metrics: MeetingQualityMetadata(durationSeconds: 600, wordCount: 1340, speakerCount: 2))
    }

    private static func sampleReviewDoc(id: String) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id,
            title: "Pricing & Launch Plan",
            createdAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)),
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "Alex", isYou: true, totalSpeakingSeconds: 240, turnCount: 6, wordCount: 610),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Priya", totalSpeakingSeconds: 300, turnCount: 7, wordCount: 720),
            ],
            segments: [
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Priya", start: 2, end: 18, text: "Let's lock the launch for Friday if legal signs off on the EU wording."),
                MeetingSegment(speakerId: "YOU", speakerLabel: "Alex", start: 64, end: 90, text: "The pricing deck still shows three tiers. I think we drop the middle one."),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Priya", start: 95, end: 120, text: "Agreed. Keep the free tier and revisit annual discounts in Q2."),
            ],
            metrics: MeetingQualityMetadata(durationSeconds: 600, wordCount: 1330, speakerCount: 2))
    }

    private static func sampleAgentSurface() -> MeetingAgentSurface {
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-240))
        return MeetingAgentSurface(updatedAt: stamp, panels: [
            AgentPanel(
                id: "summary", title: "Meeting Summary", source: AgentPanelSource(agent: "claude-code", updatedAt: stamp),
                blocks: [
                    .markdown(MarkdownBlock(text: "Launch moves to **Friday** pending legal. Pricing drops the middle tier [01:12].")),
                    .callout(CalloutBlock(tone: .accent, title: "Risk", text: "EU copy still needs legal sign-off.")),
                ]),
            AgentPanel(
                id: "action-items", title: "Action Items", source: AgentPanelSource(agent: "claude-code", updatedAt: stamp),
                blocks: [
                    .checklist(ChecklistBlock(items: [
                        ChecklistItem(text: "Send the revised pricing deck", assignee: "Priya", due: "Fri Dec 12", timestampSeconds: 72),
                        ChecklistItem(text: "Book legal review", assignee: "Alex"),
                        ChecklistItem(text: "Draft launch post", checked: true),
                    ])),
                ]),
            AgentPanel(
                id: "decisions", title: "Decisions", source: AgentPanelSource(agent: "codex", updatedAt: stamp),
                blocks: [
                    .list(ListBlock(items: [
                        ListItem(text: "Keep the free tier", detail: "Revisit annual discounts in Q2", timestampSeconds: 95),
                        ListItem(text: "Two paid tiers, not three"),
                    ])),
                    .facts(FactsBlock(items: [
                        FactItem(label: "Launch", value: "Fri Dec 12"),
                        FactItem(label: "Owner", value: "Priya"),
                    ])),
                ]),
        ])
    }

    private static func sampleHooksSnapshot() -> HookEngineSnapshot {
        let now = Date()
        let iso = ISO8601DateFormatter()
        let summarize = EventHook(
            id: "summarize-meeting", name: "Summarize meeting", events: [.meetingFinalized],
            command: "$HOME/bin/summarize-meeting.sh", filter: HookFilter(minDurationSeconds: 120), createdBy: "claude-code",
            approvalSeal: String(repeating: "a", count: 64))
        let digest = EventHook(
            id: "standup-digest", name: "Stand-up digest", events: [.meetingFinalized, .meetingTodoToggled],
            command: "codex exec --sandbox read-only \"Summarize $YAP_TRANSCRIPT_PATH into panels\"", createdBy: "codex")
        func run(_ id: String, _ hook: EventHook, _ status: HookRunStatus, ago: TimeInterval, ms: Int, test: Bool = false) -> HookRunRecord {
            HookRunRecord(
                id: id, hookId: hook.id, hookName: hook.displayName, event: hook.events[0], eventId: "evt_\(id)",
                startedAt: iso.string(from: now.addingTimeInterval(-ago)), durationMs: ms,
                exitCode: status == .succeeded ? 0 : (status == .failed ? 1 : nil), status: status,
                stdoutSnippet: status == .succeeded ? "Wrote 3 panels to agent_panels.json" : nil,
                stderrSnippet: status == .failed ? "error: transcript not found" : nil, diagnosticHint: nil, isTestRun: test)
        }
        return HookEngineSnapshot(
            document: HookStoreDocument(enabled: true, hooks: [summarize, digest]),
            approvals: [summarize.id: .approved, digest.id: .pending],
            recentRuns: [
                run("r1", summarize, .succeeded, ago: 180, ms: 41_200),
                run("r2", digest, .skippedUnapproved, ago: 182, ms: 0),
                run("r3", summarize, .failed, ago: 7200, ms: 1_850),
            ])
    }

    private static func sampleHookTestResults() -> [String: HookRunRecord] {
        let hook = sampleHooksSnapshot().document.hooks[1]
        return [hook.id: HookRunRecord(
            id: "t1", hookId: hook.id, hookName: hook.displayName, event: .meetingFinalized, eventId: "evt_t1",
            startedAt: ISO8601DateFormatter().string(from: Date()), durationMs: 920, exitCode: 0, status: .succeeded,
            stdoutSnippet: "Read 1,330 words · wrote 2 panels", stderrSnippet: nil, diagnosticHint: nil, isTestRun: true)]
    }

    private static func sampleAgentSkillStatuses(installed: Bool = false) -> [AgentSkillManager.AgentStatus] {
        let detectedSpecs: [(id: String, name: String, path: String, via: String)] = [
            ("claude-code", "Claude Code", "~/.claude/skills", "~/.claude"),
            ("codex", "Codex", "~/.codex/skills", "~/.codex"),
            ("cursor", "Cursor", "~/.cursor/skills", "Cursor.app"),
            ("antigravity", "Antigravity", "~/.gemini/antigravity/skills", "Antigravity.app"),
            ("opencode", "OpenCode", "~/.config/opencode/skills", "~/.config/opencode"),
            ("gemini-cli", "Gemini CLI", "~/.gemini/skills", "~/.gemini"),
        ]
        var list = detectedSpecs.map { spec in
            let dir = URL(fileURLWithPath: "/nonexistent/\(spec.id)", isDirectory: true)
            return AgentSkillManager.AgentStatus(
                id: spec.id,
                name: spec.name,
                isCustom: false,
                defaultSkillsPath: spec.path,
                configuredSkillsPath: spec.path,
                resolvedSkillsDir: dir,
                skillTargetURL: dir.appendingPathComponent("yap", isDirectory: true),
                detected: true,
                detectedVia: spec.via,
                isTargeted: true,
                isOverriddenOn: false,
                isOverriddenOff: false,
                hasPathOverride: false,
                installState: installed ? .installed : .notInstalled,
                installedVersion: installed ? AgentSkillManager.skillVersion : nil,
                isSymlink: installed,
                note: nil
            )
        }
        let undetected = AgentSkillManager.AgentStatus(
            id: "windsurf",
            name: "Windsurf",
            isCustom: false,
            defaultSkillsPath: "~/.codeium/windsurf/skills",
            configuredSkillsPath: "~/.codeium/windsurf/skills",
            resolvedSkillsDir: URL(fileURLWithPath: "/nonexistent/windsurf", isDirectory: true),
            skillTargetURL: URL(fileURLWithPath: "/nonexistent/windsurf/yap", isDirectory: true),
            detected: false,
            detectedVia: nil,
            isTargeted: false,
            isOverriddenOn: false,
            isOverriddenOff: false,
            hasPathOverride: false,
            installState: .notInstalled,
            installedVersion: nil,
            isSymlink: false,
            note: nil
        )
        list.append(undetected)
        return list
    }

    private static func syntheticCoverURL(name: String, palette: [String], landscape: Bool = false) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-preview-covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tag = landscape ? "v3" : "v2"
        let url = dir.appendingPathComponent("\(name)-\(tag).png")
        let width = landscape ? LocalImageGenerator.landscapeCoverWidth : 256
        let height = landscape ? LocalImageGenerator.landscapeCoverHeight : 256
        let png: Data? = landscape
            ? renderTexturedLandscapeCoverPNG(paletteNames: palette, width: width, height: height)
            : CoverImageQA.renderFallbackGradientPNG(paletteNames: palette, width: width, height: height)
        guard let png else { return nil }
        try? png.write(to: url, options: .atomic)
        _ = CoverColorPalette.extractAndCache(forImageAt: url, pngData: png)
        return url
    }

    /// Renders a rich textured 2:1 landscape cover with crisp fluted glass ribs and luminous arcs
    /// so off-screen progressive-blur previews genuinely demonstrate crisp-crown → deep-blur progression.
    private static func renderTexturedLandscapeCoverPNG(paletteNames: [String], width: Int, height: Int) -> Data? {
        let p = CoverArtDirector.rgb(forColorName: paletteNames.first ?? "teal")
        let s = CoverArtDirector.rgb(forColorName: paletteNames.dropFirst().first ?? "amber")
        let a = CoverArtDirector.rgb(forColorName: paletteNames.last ?? "cobalt")

        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }

        let w = CGFloat(width)
        let h = CGFloat(height)

        let bg1 = CGColor(colorSpace: cs, components: [p.r * 0.22, p.g * 0.24, p.b * 0.28, 1.0])!
        let bg2 = CGColor(colorSpace: cs, components: [a.r * 0.28, a.g * 0.30, a.b * 0.36, 1.0])!
        if let grad = CGGradient(colorsSpace: cs, colors: [bg1, bg2] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h), options: [])
        }

        // Luminous multi-lobe blooms across upper right & center-top
        let lobes: [(CGFloat, CGFloat, CGFloat, CoverColorPalette.RGBColor, CGFloat)] = [
            (0.76, 0.72, 0.36, s, 0.85),
            (0.56, 0.66, 0.30, p, 0.72),
            (0.28, 0.58, 0.34, a, 0.68),
            (0.88, 0.48, 0.24, p, 0.60),
        ]
        for (cx, cy, rad, rgb, alpha) in lobes {
            let c0 = CGColor(colorSpace: cs, components: [rgb.r, rgb.g, rgb.b, alpha])!
            let c1 = CGColor(colorSpace: cs, components: [rgb.r, rgb.g, rgb.b, 0.0])!
            if let radGrad = CGGradient(colorsSpace: cs, colors: [c0, c1] as CFArray, locations: [0, 1]) {
                let pt = CGPoint(x: w * cx, y: h * cy)
                ctx.drawRadialGradient(radGrad, startCenter: pt, startRadius: 0, endCenter: pt, endRadius: w * rad, options: [])
            }
        }

        // Fine vertical fluted glass ribs + crisp diagonal contour ridges so sharp vs blurred regions are unmistakably visible.
        let ribCount = 36
        let ribW = w / CGFloat(ribCount)
        for i in 0..<ribCount {
            let x = CGFloat(i) * ribW
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, i % 2 == 0 ? 0.08 : 0.02])!)
            ctx.fill(CGRect(x: x, y: 0, width: ribW * 0.35, height: h))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0, 0, 0, 0.16])!)
            ctx.fill(CGRect(x: x + ribW * 0.78, y: 0, width: ribW * 0.22, height: h))
        }

        ctx.setLineWidth(1.5)
        for k in 0..<5 {
            let yOff = h * (0.28 + CGFloat(k) * 0.13)
            ctx.setStrokeColor(CGColor(colorSpace: cs, components: [s.r, s.g, s.b, 0.52 - CGFloat(k) * 0.06])!)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: yOff))
            ctx.addCurve(
                to: CGPoint(x: w, y: yOff + 42),
                control1: CGPoint(x: w * 0.34, y: yOff + 68),
                control2: CGPoint(x: w * 0.68, y: yOff - 52)
            )
            ctx.strokePath()
        }

        guard let cg = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    @MainActor
    func testVibesSpotlightParticipation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let report = Self.sampleVibesReport(recurring: true)
        XCTAssertEqual(report.speakers.map(\.rank), [1, 2, 3, nil])
        for (appearance, width) in [(NSAppearance.Name.darkAqua, 840), (.aqua, 640)] {
            let store = Self.sampleStore()
            store.vibeLayoutStyle = .spotlight
            store.config.vibeAlbumArtEnabled = false
            store.previewVibesReport = report
            store.selectedTab = .vibes
            let bitmap = try render(store, size: CGSize(width: width, height: 610), appearance: appearance)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("vibes-spotlight-\(width).png"))
        }
    }

    private static func sampleVibesReport(recurring: Bool = false) -> VibeAnalytics.Report {
        let iso = ISO8601DateFormatter()
        let now = Date()
        let history: [HistoryEntry] = (0..<24).map { i in
            let emotion = i % 5 == 0 ? "happy" : "neutral"
            return HistoryEntry(
                at: iso.string(from: now.addingTimeInterval(-Double(i) * 3_600)),
                text: "I think we should ship the clean layout with crisp framing and fast cadence right away.",
                raw: nil,
                audioSeconds: 5.2,
                transcribeMs: 42,
                delivery: "pasted",
                model: "fluid-speech-pro",
                emotion: emotion,
                emotionScore: 0.92
            )
        }
        let doc = MeetingTranscriptDocument(
            id: "vibes-preview-mtg",
            title: "Design Review",
            createdAt: iso.string(from: now.addingTimeInterval(-7_200)),
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true, totalSpeakingSeconds: 180, turnCount: 12, wordCount: 380),
                MeetingSpeaker(id: "S1", displayName: "Bishal", totalSpeakingSeconds: 150, turnCount: 10, wordCount: 320),
                MeetingSpeaker(id: "S2", displayName: "Pooja", totalSpeakingSeconds: 140, turnCount: 9, wordCount: 290),
                MeetingSpeaker(id: "S3", displayName: "Mayank", totalSpeakingSeconds: 120, turnCount: 8, wordCount: 240),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 12, text: "I think the layout looks super crisp now.", channel: .mic, emotion: "neutral", emotionScore: 0.91),
                MeetingSegment(speakerId: "S1", speakerLabel: "Bishal", start: 14, end: 26, text: "Agreed, much cleaner without the duplicate boxes.", channel: .system, emotion: "neutral", emotionScore: 0.95),
                MeetingSegment(speakerId: "S2", speakerLabel: "Pooja", start: 28, end: 40, text: "The soft glow behind the Vibes artwork feels great.", channel: .system, emotion: "happy", emotionScore: 0.88),
                MeetingSegment(speakerId: "S3", speakerLabel: "Mayank", start: 42, end: 56, text: "Let's test both dark and light mode renders.", channel: .system, emotion: "happy", emotionScore: 0.90),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 58, end: 72, text: "I think we can ship this right after tests pass.", channel: .mic, emotion: "neutral", emotionScore: 0.93),
                MeetingSegment(speakerId: "S1", speakerLabel: "Bishal", start: 74, end: 88, text: "The right-rail composer gives meetings way more room.", channel: .system, emotion: "happy", emotionScore: 0.89),
                MeetingSegment(speakerId: "S2", speakerLabel: "Pooja", start: 90, end: 104, text: "And the icon-only toolbar keeps everything calm.", channel: .system, emotion: "neutral", emotionScore: 0.92),
                MeetingSegment(speakerId: "S3", speakerLabel: "Mayank", start: 106, end: 120, text: "Tab switching feels completely instant now too.", channel: .system, emotion: "surprised", emotionScore: 0.86),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 122, end: 136, text: "Let's verify both dark and light mode before merging.", channel: .mic, emotion: "neutral", emotionScore: 0.94),
                MeetingSegment(speakerId: "S1", speakerLabel: "Bishal", start: 138, end: 152, text: "Everything in the test suite is green.", channel: .system, emotion: "neutral", emotionScore: 0.91),
                MeetingSegment(speakerId: "S2", speakerLabel: "Pooja", start: 154, end: 168, text: "Awesome, ready to cut the release.", channel: .system, emotion: "happy", emotionScore: 0.90),
                MeetingSegment(speakerId: "S3", speakerLabel: "Mayank", start: 170, end: 184, text: "Ship it!", channel: .system, emotion: "happy", emotionScore: 0.92),
            ]
        )
        let meetings = (0..<(recurring ? 7 : 1)).map { index in
            var call = doc
            call.id += "-\(index)"
            if index > 0 { call.segments.removeAll { $0.speakerId == "S3" } }
            return call
        }
        return VibeAnalytics.buildReport(history: history, meetings: meetings, now: now)
    }
}

private extension String {
    var capitalizingFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension WindowPreviewTests {
    @MainActor
    func testChangelogRendersInBothAppearances() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let notes = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let entries = ChangelogEntry.parse(notes)
        let version = try XCTUnwrap(entries.first?.version)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (appearance, name, size) in [(NSAppearance.Name.darkAqua, "dark", CGSize(width: 540, height: 560)),
                                         (.aqua, "light", CGSize(width: 360, height: 400))] {
            let view = ChangelogView(installedVersion: version, entries: entries)
            let image = try renderView(view, size: size, appearance: appearance)
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("changelog-\(name).png"))
        }
    }
}

extension WindowPreviewTests {
    @MainActor
    func testMakimaSettingsOnAndOff() throws {
        let store = Self.sampleStore()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for enabled in [false, true] {
            store.config.ambientEnabled = enabled
            store.config.lylaEnabled = enabled
            store.state.accessibility = true
            store.state.modelReady = true
            store.ambientSnapshot = .init(isEnabled: enabled, phase: enabled ? .idleListening : .off)
            let view = Form { MakimaSettingsSection(store: store) }.formStyle(.grouped)
            let rep = try renderView(view, size: CGSize(width: 520, height: 440), appearance: enabled ? .darkAqua : .aqua)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("makima-\(enabled).png"))
        }
    }
}

extension WindowPreviewTests {
    @MainActor
    func testMakimaCommandSheet() throws {
        let store = Self.sampleStore()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let me = MakimaSpeaker.Profile(name: "Sam", centroid: Array(repeating: 0.01, count: 256), isSelf: true)
        store.setPreviewSpeakerProfiles([me])
        let calendar = try MakimaTrigger(phrase: "open Calendar", mode: .semantic, threshold: 0.94,
                                       action: .app, value: "Calendar", speaker: MakimaSpeaker(me)).hook(id: "calendar")
        let script = try MakimaTrigger(phrase: "begin recording", requiresWake: true, action: .shell,
                                     value: "/usr/local/bin/start-recording").hook(id: "record")
        store.config.ambientEnabled = true
        store.config.lylaEnabled = true
        let screen = try MakimaTrigger(phrase: "what is this", action: .narrateScreen).hook(id: "screen")
        let speak = try MakimaTrigger(phrase: "packing checklist", action: .speak, value: "Wallet, keys, phone.").hook(id: "fixed")
        for (name, editor) in [("empty", nil), ("one", nil), ("list", nil), ("semantic", calendar), ("script", script),
                               ("screen", screen), ("speak", speak)] {
            if name == "one" {
                store.makimaCommands.document.hooks = [calendar]
                store.makimaCommands.approvals = ["calendar": .approved]
            }
            if name == "list" {
                store.makimaCommands.document.hooks = [calendar, script]
                store.makimaCommands.approvals = ["calendar": .approved, "record": .pending]
            }
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let session = MakimaCommandSheet.Session(editor: editor.map { .init($0) })
                if name == "semantic" { session.test = "Launch Calendar" }
                if name == "screen" { session.test = "What is this?" }
                let view = MakimaCommandSheet(store: store, session: session)
                let size = NSHostingView(rootView: view).fittingSize
                XCTAssertEqual(size.width, 540, accuracy: 1)
                XCTAssertLessThanOrEqual(size.height, 530)
                let rep = try renderView(view, size: size, appearance: appearance)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("makima-commands-\(name)-\(theme).png"))
            }
        }
    }
}

extension WindowPreviewTests {
    /// Exercise teardown with live SwiftUI bindings. Static previews don't catch
    /// a field trying to read its draft again after the editor has gone away.
    @MainActor
    func testMakimaCommandSheetSaveAndCancel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let commands = HookStore(url: directory.appendingPathComponent("commands.json"),
                                 keyProvider: InMemoryHookKeyProvider())
        let store = Self.sampleStore()
        let draft = MakimaTrigger(phrase: "Start my morning", action: .shortcut, value: "Morning")
        let session = MakimaCommandSheet.Session(editor: .init(template: draft), commands: commands)
        let host = NSHostingView(rootView: MakimaCommandSheet(store: store, session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 530),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        store.reloadMakimaCommands = { [weak store] in
            let doc = commands.load().document
            store?.makimaCommands = HookEngineSnapshot(document: doc,
                approvals: Dictionary(uniqueKeysWithValues: doc.hooks.map { ($0.id, commands.approvalStatus(for: $0)) }))
        }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
        }
        func save() throws -> EventHook {
            session.save(reload: store.reloadMakimaCommands)
            let deadline = Date().addingTimeInterval(3)
            repeat { settle() } while session.saving && Date() < deadline
            settle()
            XCTAssertNil(session.error)
            XCTAssertFalse(session.editing)
            let hook = try XCTUnwrap(store.makimaCommands.activeMakimaCommands.first)
            XCTAssertEqual(commands.approvalStatus(for: hook), .approved)
            return hook
        }
        settle()
        let saved = try save()
        XCTAssertEqual(saved.makima, draft)
        session.edit(.init(saved))
        settle()
        session.editor.draft = MakimaCommandSheet.examples[0].trigger
        session.editor.draft.mode = .semantic
        session.test = "Launch my calendar"
        settle()
        let updated = try save()
        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(updated.makima?.action, .app)
        for example in MakimaCommandSheet.examples {
            session.edit(.init(template: example.trigger))
            settle()
            XCTAssertNoThrow(try example.trigger.hook(id: "example"))
            session.cancel()
            settle()
            XCTAssertFalse(session.editing)
            XCTAssertEqual(commands.load().document.hooks, [updated])
        }
    }
}

extension WindowPreviewTests {
    @MainActor
    func testLearnedCorrectionEditorRenders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let entry = LearnedEntry(heard: "cloud", intended: "Claude", kind: .termFromWord, status: .active)
            let editor = LearnedCorrectionEditor(entry: entry) { _, _ in XCTFail("Opening must not save") }
            let size = NSHostingView(rootView: editor).fittingSize
            XCTAssertLessThanOrEqual(size.width, 440)
            XCTAssertLessThanOrEqual(size.height, 300)
            let rep = try renderView(editor, size: size, appearance: appearance)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("learned-edit-\(name).png"))
        }
    }
}

extension WindowPreviewTests {
    @MainActor func testVibeTrendsSheet() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var trends = Self.sampleVibesReport().trends
        let key = VibeAnalytics.Trends.Source.conversations("pooja")
        let day = try XCTUnwrap(trends.days[key]?.keys.first)
        var sample = try XCTUnwrap(trends.days[key]?[day])
        for offset in 1...8 {
            let date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -7 * offset, to: day))
            sample.pace.add(words: 16 + offset, seconds: 6)
            sample.seconds *= 0.9
            trends.days[key]?[date] = sample
        }
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let view = VibeTrendsView(trends: trends, person: "pooja", metric: theme == "light" ? .airtime : .pace,
                                      period: theme == "light" ? .week : .day)
            let size = NSHostingView(rootView: view).fittingSize
            XCTAssertEqual(size.width, 586, accuracy: 1)
            XCTAssertLessThanOrEqual(size.height, 540)
            let rep = try renderView(view, size: size, appearance: appearance)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("trends-\(theme).png"))
        }
    }
}

extension WindowPreviewTests {
    @MainActor func testVibeBriefWindows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-previews")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trends = Self.sampleVibesReport(recurring: true).trends
        for mode in VibeBriefView.Mode.allCases {
            for (width, height, appearance) in [(840, 560, NSAppearance.Name.aqua), (680, 400, .darkAqua), (580, 340, .aqua)] {
                let size = CGSize(width: width, height: height)
                let scheme = appearance == .darkAqua ? ColorScheme.dark : .light
                let view = VibeBriefView(trends: trends, showCards: {}, mode: mode)
                    .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
                let rep = try renderView(view, size: size, appearance: appearance)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("vibes-\(mode.rawValue)-\(width).png"))
            }
        }
    }
}

import Foundation

/// Builds what each widget shows from what is in the shared store.
///
/// Every snapshot comes two ways: from a `YapSharedStore`, which is what a widget's
/// timeline provider calls, and from the values themselves with `now` and `calendar`
/// handed in, which is what the tests call. Nothing here keeps state, asks a language
/// model or touches the network: a timeline provider has a fraction of a second and a few
/// megabytes, so Quick Catch-Up is the extractive summary and nothing else.
///
/// Privacy Lock is applied here, not in the views. With it on, the store-reading builders
/// do not even load what the lock hides: no turns and no photos for Quick Catch-Up, no
/// history for Recent Dictations, no photos for Visual Notes. What comes back holds no
/// spoken word, no text read off a photo, no photo's file, no count of either and no
/// computer's name.
public enum YapWidgetSnapshotBuilder {
    // MARK: - Dates

    /// Midnight at the end of today.
    public static func startOfTomorrow(after now: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(24 * 60 * 60)
    }

    /// "Today", "Yesterday", "Jan 14" for a `yyyy-MM-dd` day.
    public static func dayLabel(forDayKey key: String, now: Date, calendar: Calendar) -> String {
        if key == YapVibesDates.dayKey(for: now, calendar: calendar) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           key == YapVibesDates.dayKey(for: yesterday, calendar: calendar) {
            return "Yesterday"
        }
        guard let date = YapVibesDates.date(fromDayKey: key, calendar: calendar) else { return key }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }

    /// The calendar a Vibes snapshot counts its days in: the paired computer's time zone
    /// when it named one, as `YapLocalVibesBuilder` does.
    static func vibesCalendar(_ calendar: Calendar, timeZone identifier: String) -> Calendar {
        var calendar = calendar
        if let zone = TimeZone(identifier: identifier) {
            calendar.timeZone = zone
        }
        return calendar
    }

    // MARK: - Where Voice Is Processed

    struct Route: Equatable {
        /// A paired computer is asked first.
        var usesComputer: Bool
        /// The computer that is asked first, when one is.
        var computer: YapPairedMac?
        var mode: YapComputeMode
    }

    /// Which computer voice goes to first, as things are set.
    ///
    /// `YapComputeRouter` asks for a computer's token as well. That is in the Keychain,
    /// where the widget extension does not look, and a record read from the shared store
    /// never carries it; a computer that is paired is taken to have one.
    ///
    /// - Parameter gate: what Privacy Lock lets out. A computer it does not is not where voice goes.
    static func resolveRoute(
        preference: YapComputePreference, computers: [YapPairedMac], gate: YapComputeLockGate? = nil
    ) -> Route {
        let computers = computers.filter { gate?.allows($0) ?? true && $0.does(.dictation) }
        let computer: YapPairedMac?
        switch preference.mode {
        case .thisDeviceOnly:
            computer = nil
        case .automatic:
            computer = YapComputeRouter.ordered(computers, priority: preference.macPriorityOrder)
                .first(where: \.computeEnabled)
        case .specificMac(let id):
            computer = computers.first { $0.id == id && $0.computeEnabled }
        }
        return Route(usesComputer: computer != nil, computer: computer, mode: preference.mode)
    }

    /// What the route button switches to: Automatic from This Device Only, and This Device
    /// Only from anything else. One chosen computer counts as "a computer".
    public static func toggledComputeMode(_ mode: YapComputeMode) -> YapComputeMode {
        mode == .thisDeviceOnly ? .automatic : .thisDeviceOnly
    }

    private static func name(of computer: YapPairedMac) -> String {
        let name = computer.macName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? YapWidgetPrivacy.computerLabel : name
    }

    /// The symbol a computer is drawn with: its own, or a plain one with Privacy Lock on.
    private static func symbolName(of computer: YapPairedMac, privacyLockEnabled: Bool) -> String {
        privacyLockEnabled ? YapWidgetPrivacy.computerSymbolName : computer.resolvedIconSymbolName
    }

    /// "Parakeet TDT v3 · Gemma 4 E2B" for a computer. Empty when it has not said.
    static func modelSummary(of computer: YapPairedMac) -> String {
        guard let capabilities = computer.capabilities else { return "" }
        return [YapProcessedBy.shortModel(capabilities.asrModel), YapProcessedBy.shortModel(capabilities.polishModel)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// The speech model on this device.
    static func deviceModelSummary(_ engine: YapSpeechEngine) -> String {
        switch engine {
        case .parakeetLocal: return "Parakeet ANE"
        case .appleOnDevice: return "On-device speech"
        }
    }

    private static func bridgeWarmUntil(_ status: YapBridgeStatus?, now: Date) -> Date? {
        guard let status, YapBridgeLogic.isWarm(status, now: now) else { return nil }
        return Date(timeIntervalSince1970: status.warmUntil)
    }

    // MARK: - Yap Launchpad

    public static func launchpad(store: YapSharedStore, now: Date = Date()) -> YapLaunchpadWidgetSnapshot {
        launchpad(
            isDictating: store.isDictationActive(now: now),
            isMeetingOn: store.isMeetingActive(now: now),
            isAmbientOn: store.isAmbientListeningActiveForWidgets(now: now),
            bridgeStatus: store.loadBridgeStatus(),
            computers: store.loadSyncState().computeNodes,
            computePreference: store.loadComputePreference(),
            privacyLockEnabled: store.loadPrivacyLockEnabled(),
            gate: store.loadComputeLockGate(),
            now: now
        )
    }

    public static func launchpad(
        isDictating: Bool,
        isMeetingOn: Bool,
        isAmbientOn: Bool,
        bridgeStatus: YapBridgeStatus?,
        computers: [YapPairedMac],
        computePreference: YapComputePreference,
        privacyLockEnabled: Bool,
        gate: YapComputeLockGate? = nil,
        now: Date = Date()
    ) -> YapLaunchpadWidgetSnapshot {
        let warmUntil = bridgeWarmUntil(bridgeStatus, now: now)
        let isBridgeWarm = warmUntil != nil
        let route = resolveRoute(preference: computePreference, computers: computers, gate: gate)

        // The computer voice goes to when it goes to one; the Primary Sync one otherwise.
        let shown = route.computer ?? computers.first(where: \.isPrimarySync) ?? computers.first
        let computerLabel = shown.map { privacyLockEnabled ? YapWidgetPrivacy.computerLabel : name(of: $0) }
        let routeLabel: String
        if !route.usesComputer {
            routeLabel = YapComputeWidgetSnapshot.onDeviceLabel
        } else if case .specificMac = route.mode {
            routeLabel = "Direct"
        } else {
            routeLabel = YapComputeWidgetSnapshot.automaticLabel
        }

        return YapLaunchpadWidgetSnapshot(
            activeMode: activeMode(
                isDictating: isDictating, isMeetingOn: isMeetingOn, isAmbientOn: isAmbientOn, isBridgeWarm: isBridgeWarm
            ),
            isDictating: isDictating,
            isAmbientOn: isAmbientOn,
            isMeetingOn: isMeetingOn,
            isBridgeWarm: isBridgeWarm,
            bridgeWarmUntil: warmUntil,
            computerLabel: computerLabel,
            computerSymbolName: shown.map { symbolName(of: $0, privacyLockEnabled: privacyLockEnabled) },
            routeLabel: routeLabel,
            isPrivacyLocked: privacyLockEnabled
        )
    }

    /// One thing at a time is "what is running": a dictation was asked for a moment ago, a
    /// meeting is a recording somebody started, Ambient Listening runs all day, and the
    /// keyboard voice bridge is only standing by.
    public static func activeMode(
        isDictating: Bool,
        isMeetingOn: Bool,
        isAmbientOn: Bool,
        isBridgeWarm: Bool
    ) -> YapLiveSessionMode? {
        if isDictating { return .dictating }
        if isMeetingOn { return .meeting }
        if isAmbientOn { return .ambient }
        if isBridgeWarm { return .voiceBridge }
        return nil
    }

    // MARK: - Quick Catch-Up

    /// - Parameter configuredWindow: the window the widget is pinned to, or `nil` when it is
    ///   left interactive and follows its 5m / 10m / 15m pills.
    public static func catchUp(
        store: YapSharedStore,
        configuredWindow: YapCatchUpWindow? = nil,
        includeVisualNotes: Bool = true,
        showSpeakers: Bool = true,
        now: Date = Date()
    ) -> YapCatchUpWidgetSnapshot {
        let locked = store.loadPrivacyLockEnabled()
        let isLive = store.isMeetingActive(now: now) || store.isAmbientListeningActiveForWidgets(now: now)
        return catchUp(
            // Locked, neither the turns nor the photos are read at all.
            turns: locked ? [] : store.loadTurns(),
            visualMoments: locked || !includeVisualNotes ? [] : store.loadVisualMoments(),
            configuredWindow: configuredWindow,
            defaultWindow: store.loadSettings().defaultCatchUpWindow,
            interaction: store.loadWidgetInteractionState(),
            includeVisualNotes: includeVisualNotes,
            showSpeakers: showSpeakers,
            isLiveListening: isLive,
            privacyLockEnabled: locked,
            now: now
        )
    }

    public static func catchUp(
        turns: [YapTranscriptTurn],
        visualMoments: [YapVisualMoment] = [],
        configuredWindow: YapCatchUpWindow? = nil,
        defaultWindow: YapCatchUpWindow = .tenMinutes,
        interaction: YapWidgetInteractionState = YapWidgetInteractionState(),
        includeVisualNotes: Bool = true,
        showSpeakers: Bool = true,
        isLiveListening: Bool = false,
        privacyLockEnabled: Bool,
        now: Date = Date()
    ) -> YapCatchUpWidgetSnapshot {
        let window = configuredWindow ?? interaction.catchUpWindowOverride ?? defaultWindow
        let isInteractive = configuredWindow == nil

        guard !privacyLockEnabled else {
            return YapCatchUpWidgetSnapshot(
                window: window,
                isWindowInteractive: isInteractive,
                isLiveListening: isLiveListening,
                isPrivacyLocked: true,
                isEmpty: false,
                headline: YapWidgetPrivacy.lockedTitle
            )
        }

        let engine = YapQuickRecapEngine()
        let photos = includeVisualNotes ? visualMoments : []
        let summary = engine.summarizeExtractive(
            turns: turns, window: window, now: now, privacyLockEnabled: false, visualMoments: photos
        )
        let heard = engine.filterAndDeduplicate(turns: turns, window: window, now: now)
        let seen = YapVisualCatchUp.recent(photos, window: window, now: now)

        var bullets = Array(summary.bullets.prefix(YapCatchUpWidgetSnapshot.bulletLimit))
        if !showSpeakers {
            bullets = bullets.map { strippingSpeaker(from: $0, speakers: summary.speakers) }
        }
        bullets = bullets.map { YapWidgetFormat.clipped($0, limit: 160) }

        // One second past the window: a turn exactly `window` old is still in it.
        let oldest = [heard.first?.timestamp, seen.first?.capturedAt].compactMap { $0 }.min()
        let expires = oldest.map { $0.addingTimeInterval(window.seconds + 1) }

        let feedback = interaction.activeCopyFeedback(now: now)
        let isCopied = !summary.isEmpty && feedback?.targetKey == YapWidgetCopyFeedback.catchUpKey

        return YapCatchUpWidgetSnapshot(
            window: window,
            isWindowInteractive: isInteractive,
            isLiveListening: isLiveListening,
            isPrivacyLocked: false,
            isEmpty: summary.isEmpty,
            headline: summary.headline,
            bullets: bullets,
            turnCount: summary.turnCount,
            speakerCount: showSpeakers ? summary.speakerCount : 0,
            visualNoteCount: seen.count,
            timeSpan: summary.timeSpanDescription,
            isCopiedFeedbackActive: isCopied,
            copyFeedbackExpiresAt: isCopied ? feedback?.expiresAt : nil,
            oldestEventExpiresAt: expires
        )
    }

    /// What the Copy button puts on the clipboard. `nil` with Privacy Lock on, and when
    /// there is nothing in the window: then the clipboard is left alone.
    public static func catchUpShareableText(
        turns: [YapTranscriptTurn],
        visualMoments: [YapVisualMoment] = [],
        window: YapCatchUpWindow,
        privacyLockEnabled: Bool,
        now: Date = Date()
    ) -> String? {
        guard !privacyLockEnabled else { return nil }
        let summary = YapQuickRecapEngine().summarizeExtractive(
            turns: turns, window: window, now: now, privacyLockEnabled: false, visualMoments: visualMoments
        )
        guard !summary.isEmpty, !summary.bullets.isEmpty else { return nil }
        return summary.shareableText
    }

    /// "Decision (Maya): Ship Friday" → "Decision: Ship Friday", and "Maya: Ship Friday" →
    /// "Ship Friday". Only a name the summary lists as a speaker is taken off, so
    /// "Whiteboard: Launch plan" keeps its label.
    static func strippingSpeaker(from bullet: String, speakers: [String]) -> String {
        for speaker in speakers.sorted(by: { $0.count > $1.count }) where !speaker.isEmpty {
            let plain = "\(speaker): "
            if bullet.hasPrefix(plain) {
                return String(bullet.dropFirst(plain.count))
            }
            for tag in [YapWidgetBulletTag.decision, .action, .openQuestion] {
                let tagged = "\(tag.label) (\(speaker)): "
                if bullet.hasPrefix(tagged) {
                    return "\(tag.label): \(bullet.dropFirst(tagged.count))"
                }
            }
        }
        return bullet
    }

    // MARK: - Today's Vibe

    public static func vibes(
        store: YapSharedStore,
        style: YapWidgetVibesStyle = .todayCover,
        showArtwork: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapVibesWidgetSnapshot {
        vibes(
            mac: store.loadVibesSnapshot(),
            turns: store.loadTurns(),
            dictations: store.loadHistory(),
            sessions: store.loadMeetings(),
            // Read with the lock on as well: this is how a cover the lock hides is found.
            visualMoments: store.loadVisualMoments(),
            privateCoverArtworkIDs: store.privateCoverArtworkIDs(),
            privateCoverDays: store.privateCoverDays(),
            style: style,
            showArtwork: showArtwork,
            privacyLockEnabled: store.loadPrivacyLockEnabled(),
            now: now,
            calendar: calendar,
            localCoverURL: { store.hasVisualMomentImage(filename: $0) ? store.visualMomentImageURL(filename: $0) : nil },
            mirroredArtworkURL: { store.hasWidgetArtwork(id: $0) ? store.widgetArtworkURL(id: $0) : nil }
        )
    }

    /// With Privacy Lock on, Today's Vibe is a day in its colors and nothing else that
    /// could be a picture or a sentence: no cover at all (not a photo taken in Yap, not a
    /// cover the lock hides, and not one a paired computer painted from nothing private),
    /// no caption, and no title a computer or a model wrote. What is left is the date, the
    /// moods, the chill score and the sounds.
    ///
    /// - Parameters:
    ///   - localCoverURL: the file of a photo taken in Yap, by its file name. Never asked
    ///     with Privacy Lock on.
    ///   - mirroredArtworkURL: the copy of a paired computer's cover kept for the widgets,
    ///     by its artwork id. Never asked for an id in `privateCoverArtworkIDs`, and never
    ///     asked at all with Privacy Lock on.
    public static func vibes(
        mac: YapVibesSnapshot?,
        turns: [YapTranscriptTurn],
        dictations: [YapDictationItem],
        sessions: [YapMeetingSession] = [],
        visualMoments: [YapVisualMoment] = [],
        privateCoverArtworkIDs: Set<String> = [],
        privateCoverDays: [YapPrivateCoverDay] = [],
        style: YapWidgetVibesStyle = .todayCover,
        showArtwork: Bool = true,
        privacyLockEnabled: Bool,
        now: Date = Date(),
        calendar: Calendar = .current,
        localCoverURL: (String) -> URL? = { _ in nil },
        mirroredArtworkURL: (String) -> URL? = { _ in nil }
    ) -> YapVibesWidgetSnapshot {
        // Merged and, with the lock on, stripped of every cover and caption it hides.
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: mac,
            turns: turns,
            dictations: dictations,
            sessions: sessions,
            visualMoments: visualMoments,
            privateCoverArtworkIDs: privateCoverArtworkIDs,
            privateCoverDays: privateCoverDays,
            privacyLockEnabled: privacyLockEnabled,
            now: now,
            calendar: calendar
        )
        let dayCalendar = vibesCalendar(calendar, timeZone: vibes.timeZone)

        // With the lock on there is no cover: of a day, of a tile or of the persona. Which
        // covers are private is not asked, so one that is can never be let through by
        // mistake, and no file is so much as named.
        func mirrored(_ id: String?) -> URL? {
            guard !privacyLockEnabled, showArtwork, let id, YapArtwork.isValidID(id),
                  !privateCoverArtworkIDs.contains(id) else {
                return nil
            }
            return mirroredArtworkURL(id)
        }
        func artwork(of day: YapVibesDay) -> URL? {
            guard !privacyLockEnabled, showArtwork else { return nil }
            // The photo itself first. `YapLocalVibesBuilder` names none the lock hides.
            if let filename = day.localCoverFilename, YapVisualMoment.isValidImageFilename(filename),
               let url = localCoverURL(filename) {
                return url
            }
            return mirrored(day.artworkId)
        }
        /// A paired computer's palette is the colors of a cover. With the lock on a day is
        /// drawn in the colors of its mood instead, which are worked out here.
        func palette(of day: YapVibesDay) -> YapVibesPalette {
            let ofMood = YapLocalVibesBuilder.palette(for: day.vibeMood, seed: day.date)
            return privacyLockEnabled ? ofMood : day.palette ?? vibes.persona?.palette ?? ofMood
        }
        /// With the lock on a day is called by its date, worked out here from the day and
        /// not read from what a paired computer sent: "Friday, Jan 15".
        func title(of day: YapVibesDay) -> String {
            guard privacyLockEnabled else { return day.title }
            guard let date = YapVibesDates.date(fromDayKey: day.date, calendar: dayCalendar) else { return day.date }
            return YapVibesDates.dayTitle(for: date, calendar: dayCalendar)
        }
        func sounds(_ tags: [YapVibesSoundTag]) -> [YapVibesSoundTag] {
            Array(tags.prefix(YapVibesWidgetSnapshot.soundLimit))
        }
        /// With the lock on a subtitle is only ever the name of an archetype, which is
        /// worked out from moods. A caption is what was said about a day.
        func subtitle(caption: String?, archetype: YapVibesArchetype?, title: String) -> String? {
            let chosen = privacyLockEnabled ? archetype?.title : (caption ?? archetype?.title)
            guard let text = chosen?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text != title else {
                return nil
            }
            return YapWidgetFormat.clipped(text, limit: 120)
        }

        let tiles = vibes.days.prefix(YapVibesWidgetSnapshot.recentDayLimit).map { day in
            YapVibesWidgetDayTile(
                date: day.date,
                label: dayLabel(forDayKey: day.date, now: now, calendar: dayCalendar),
                title: title(of: day),
                mood: day.vibeMood,
                chillScore: day.chillScore,
                artworkFileURL: artwork(of: day),
                palette: palette(of: day)
            )
        }

        var snapshot = YapVibesWidgetSnapshot(
            isPrivacyLocked: privacyLockEnabled,
            isAmbientLocked: vibes.ambientLocked,
            chillChange7D: vibes.trends.last7Days.chillChange,
            dailyChillPoints: Array(vibes.trends.daily.suffix(YapVibesWidgetSnapshot.chillPointLimit)),
            palette: YapLocalVibesBuilder.palette(for: nil, seed: "yap"),
            recentDays: Array(tiles)
        )

        switch style {
        case .todayCover, .recentGallery:
            guard let day = vibes.days.first else { break }
            snapshot.isEmpty = false
            snapshot.featuredTitle = title(of: day)
            snapshot.featuredSubtitle = subtitle(
                caption: day.caption, archetype: day.archetype, title: snapshot.featuredTitle
            )
            snapshot.dayLabel = dayLabel(forDayKey: day.date, now: now, calendar: dayCalendar)
            snapshot.dayKey = day.date
            snapshot.chillScore = day.chillScore
            snapshot.dominantMood = day.vibeMood
            snapshot.moodShares = day.moods.isEmpty ? day.conversationMoods : day.moods
            snapshot.topSounds = sounds(day.topSounds)
            snapshot.artworkFileURL = artwork(of: day)
            snapshot.palette = palette(of: day)

        case .persona:
            let window = vibes.trends.last30Days.isEmpty ? vibes.trends.last7Days : vibes.trends.last30Days
            let persona = vibes.persona
            // The persona's own name is written by a model. With the lock on it goes by
            // its archetype, which is one of a fixed few and worked out from moods.
            let title = (privacyLockEnabled ? nil : persona?.title) ?? window.archetype?.title ?? ""
            snapshot.dayLabel = "Voice Persona"
            guard !title.isEmpty || window.chillScore != nil else { break }
            snapshot.isEmpty = false
            snapshot.featuredTitle = title.isEmpty ? "Voice Persona" : title
            snapshot.featuredSubtitle = subtitle(
                caption: persona?.caption ?? persona?.summary ?? window.archetype?.summary,
                archetype: window.archetype,
                title: snapshot.featuredTitle
            )
            snapshot.chillScore = window.chillScore
            snapshot.dominantMood = window.vibeMood
            snapshot.moodShares = window.moods
            snapshot.topSounds = sounds(window.topSounds)
            snapshot.artworkFileURL = mirrored(persona?.artworkId)
            let ofMood = YapLocalVibesBuilder.palette(for: window.vibeMood, seed: "persona")
            snapshot.palette = privacyLockEnabled ? ofMood : persona?.palette ?? ofMood

        case .weeklyMoods:
            let week = vibes.trends.last7Days
            snapshot.dayLabel = "Last 7 Days"
            guard !week.isEmpty || week.chillScore != nil else { break }
            snapshot.isEmpty = false
            snapshot.featuredTitle = week.archetype?.title ?? "7-Day Moods"
            snapshot.featuredSubtitle = subtitle(
                caption: week.archetype?.summary, archetype: nil, title: snapshot.featuredTitle
            )
            snapshot.chillScore = week.chillScore
            snapshot.dominantMood = week.vibeMood
            snapshot.moodShares = week.moods
            snapshot.topSounds = sounds(week.topSounds)
            snapshot.palette = YapLocalVibesBuilder.palette(for: week.vibeMood, seed: "week")
        }
        return snapshot
    }

    // MARK: - Recent Dictations

    public static func dictations(
        store: YapSharedStore,
        filter: YapWidgetDictationSourceFilter = .all,
        showPreview: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapDictationWidgetSnapshot {
        let locked = store.loadPrivacyLockEnabled()
        return dictations(
            // Locked, the history is not read at all.
            history: locked ? [] : store.loadHistory(),
            filter: filter,
            showPreview: showPreview,
            interaction: locked ? YapWidgetInteractionState() : store.loadWidgetInteractionState(),
            privacyLockEnabled: locked,
            now: now,
            calendar: calendar
        )
    }

    public static func dictations(
        history: [YapDictationItem],
        filter: YapWidgetDictationSourceFilter = .all,
        showPreview: Bool = true,
        interaction: YapWidgetInteractionState = YapWidgetInteractionState(),
        privacyLockEnabled: Bool,
        now: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = YapDictationWidgetSnapshot.itemLimit
    ) -> YapDictationWidgetSnapshot {
        guard !privacyLockEnabled else {
            return YapDictationWidgetSnapshot(isPrivacyLocked: true)
        }
        let matching = history
            .filter { filter.includes($0.source) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString }
        let feedback = interaction.activeCopyFeedback(now: now)

        let rows = matching.prefix(max(0, limit)).map { item in
            let text = item.formattedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? item.rawText
                : item.formattedText
            return YapWidgetDictationRow(
                id: item.id,
                // A widget set not to show previews is handed no words to show.
                preview: showPreview ? YapWidgetFormat.clipped(text, limit: YapWidgetDictationRow.previewLimit) : "",
                wordCount: item.wordCount,
                createdAt: item.createdAt,
                sourceSymbol: sourceSymbol(item.source),
                sourceLabel: sourceLabel(item.source),
                isCopied: feedback?.targetKey == YapWidgetCopyFeedback.dictationKey(item.id)
            )
        }
        return YapDictationWidgetSnapshot(
            isPrivacyLocked: false,
            items: Array(rows),
            todayCount: matching.filter { calendar.isDate($0.createdAt, inSameDayAs: now) }.count,
            copyFeedbackExpiresAt: rows.contains(where: \.isCopied) ? feedback?.expiresAt : nil
        )
    }

    /// The text of one dictation for its Copy button. `nil` with Privacy Lock on, and for a
    /// dictation that is gone.
    public static func dictationCopyText(
        history: [YapDictationItem],
        id: UUID,
        privacyLockEnabled: Bool
    ) -> String? {
        guard !privacyLockEnabled, let item = history.first(where: { $0.id == id }) else { return nil }
        let text = item.formattedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = item.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = text.isEmpty ? fallback : text
        return chosen.isEmpty ? nil : chosen
    }

    static func sourceSymbol(_ source: YapDictationSource) -> String {
        switch source {
        case .app, .simulatorDemo: return "mic"
        case .keyboard: return "keyboard"
        case .actionButton: return "mic.badge.plus"
        case .mac: return "desktopcomputer"
        }
    }

    static func sourceLabel(_ source: YapDictationSource) -> String {
        switch source {
        case .app, .simulatorDemo: return "Yap"
        case .keyboard: return "Keyboard"
        case .actionButton: return "Quick Dictate"
        case .mac: return "Computer"
        }
    }

    // MARK: - Voice Rhythm

    /// - Parameter configuredRange: the range the widget is pinned to, or `nil` when it is
    ///   left interactive and follows its Today / 7D / 30D pill.
    public static func stats(
        store: YapSharedStore,
        configuredRange: YapWidgetStatsWindow? = nil,
        dailyGoalWords: Int = YapStatsWidgetSnapshot.defaultDailyGoalWords,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapStatsWidgetSnapshot {
        let locked = store.loadPrivacyLockEnabled()
        return stats(
            // Locked, nothing is counted, so nothing is read.
            mac: locked ? nil : store.loadVibesSnapshot(),
            turns: locked ? [] : store.loadTurns(),
            dictations: locked ? [] : store.loadHistory(),
            sessions: locked ? [] : store.loadMeetings(),
            configuredRange: configuredRange,
            interaction: store.loadWidgetInteractionState(),
            dailyGoalWords: dailyGoalWords,
            privacyLockEnabled: locked,
            now: now,
            calendar: calendar
        )
    }

    public static func stats(
        mac: YapVibesSnapshot?,
        turns: [YapTranscriptTurn],
        dictations: [YapDictationItem],
        sessions: [YapMeetingSession] = [],
        configuredRange: YapWidgetStatsWindow? = nil,
        interaction: YapWidgetInteractionState = YapWidgetInteractionState(),
        dailyGoalWords: Int = YapStatsWidgetSnapshot.defaultDailyGoalWords,
        privacyLockEnabled: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapStatsWidgetSnapshot {
        let range = configuredRange ?? interaction.statsWindowOverride ?? .today
        let goal = max(0, dailyGoalWords)
        // No count and no streak leaves the app with the lock on, as on the Live Activity.
        guard !privacyLockEnabled else {
            return YapStatsWidgetSnapshot(
                isPrivacyLocked: true, range: range, isRangeInteractive: configuredRange == nil, dailyGoalWords: goal
            )
        }

        // The paired computer's days and this device's as one, nothing counted twice.
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: turns, dictations: dictations, sessions: sessions,
            privacyLockEnabled: false, now: now, calendar: calendar
        )
        let dayCalendar = vibesCalendar(calendar, timeZone: vibes.timeZone)
        let activity = DayActivity(vibes: vibes, now: now, calendar: dayCalendar)
        let today = activity.days.last

        let week = vibes.trends.last7Days
        let month = vibes.trends.last30Days
        struct Totals {
            var words: Int
            var dictations: Int
            var speaking: Double
            var listening: Double
            var chill: Int?
            var sounds: [YapVibesSoundTag]
        }
        func totals(_ window: YapVibesWindowSummary) -> Totals {
            Totals(
                words: window.wordCount,
                dictations: window.dictationCount,
                speaking: window.speakingMinutes,
                listening: window.listeningMinutes,
                chill: window.chillScore,
                sounds: window.topSounds
            )
        }
        let shown: Totals
        switch range {
        case .today:
            shown = Totals(
                words: today?.wordCount ?? 0,
                dictations: today?.dictationCount ?? 0,
                speaking: today?.speakingMinutes ?? 0,
                listening: today?.listeningMinutes ?? 0,
                chill: today?.chillScore,
                sounds: today?.topSounds ?? []
            )
        case .week:
            shown = totals(week)
        case .month:
            shown = totals(month)
        }

        let todayWords = today?.wordCount ?? 0
        let lastSeven = Array(activity.days.suffix(7))
        let busiest = lastSeven.map(\.wordCount).max() ?? 0
        let bars = lastSeven.map { day in
            YapWidgetDayBar(
                date: day.key,
                dayLetter: day.letter,
                value: Double(day.wordCount),
                normalizedHeight: busiest > 0 ? Double(day.wordCount) / Double(busiest) : 0,
                mood: day.mood,
                isToday: day.key == today?.key
            )
        }
        let loudest = activity.days.map(\.volume).max() ?? 0
        let heat = activity.days.map { day -> Double in
            guard day.isActive else { return 0 }
            // A day with anything in it shows, however little next to the busiest.
            return loudest > 0 ? min(1, max(0.1, day.volume / loudest)) : 0.1
        }

        return YapStatsWidgetSnapshot(
            isPrivacyLocked: false,
            range: range,
            isRangeInteractive: configuredRange == nil,
            wordCount: shown.words,
            dictationCount: shown.dictations,
            speakingMinutes: shown.speaking,
            listeningMinutes: shown.listening,
            todayWordCount: todayWords,
            activeStreakDays: activeStreak(activity.days.map(\.isActive)),
            chillScore: shown.chill,
            goalProgress: goalProgress(words: todayWords, goal: goal),
            dailyGoalWords: goal,
            last7DayBars: bars,
            last30DayActivity: heat,
            topSounds: Array(shown.sounds.prefix(YapStatsWidgetSnapshot.soundLimit))
        )
    }

    /// 0…1 of the goal. A goal of nothing is never met.
    public static func goalProgress(words: Int, goal: Int) -> Double {
        guard goal > 0 else { return 0 }
        return min(1, max(0, Double(words) / Double(goal)))
    }

    /// How many days in a row have something in them, counted back from today.
    /// `activeDays` is oldest first and ends with today. A day that has not started yet
    /// does not break a streak: with nothing today, it is counted back from yesterday.
    public static func activeStreak(_ activeDays: [Bool]) -> Int {
        var days = activeDays[...]
        if days.last == false { days = days.dropLast() }
        var streak = 0
        for isActive in days.reversed() {
            guard isActive else { break }
            streak += 1
        }
        return streak
    }

    /// The last thirty days, oldest first, each with what the day's Vibes and its point on
    /// the trend say about it.
    struct DayActivity {
        struct Day {
            var key: String
            var letter: String
            var wordCount: Int
            var dictationCount: Int
            var speakingMinutes: Double
            var listeningMinutes: Double
            var chillScore: Int?
            var mood: YapVibeMood?
            var topSounds: [YapVibesSoundTag]
            var isActive: Bool
            /// Words, or the words the minutes spoken come to when no words were counted.
            var volume: Double
        }

        var days: [Day]

        private static let letters = ["S", "M", "T", "W", "T", "F", "S"]

        init(vibes: YapVibesSnapshot, now: Date, calendar: Calendar) {
            let byKey = Dictionary(vibes.days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
            let points = Dictionary(vibes.trends.daily.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
            let today = calendar.startOfDay(for: now)
            days = (0..<YapLocalVibesBuilder.dayLimit).reversed().compactMap { offset in
                guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
                let key = YapVibesDates.dayKey(for: date, calendar: calendar)
                let day = byKey[key]
                let point = points[key]
                let weekday = calendar.component(.weekday, from: date)
                let words = day?.wordCount ?? 0
                let speaking = max(day?.speakingMinutes ?? 0, point?.speakingMinutes ?? 0)
                let isActive = words > 0 || speaking > 0 || (point?.sampleCount ?? 0) > 0
                    || (day?.dictationCount ?? 0) > 0 || (day?.turnCount ?? 0) > 0
                return Day(
                    key: key,
                    letter: Self.letters[(weekday - 1 + 7) % 7],
                    wordCount: words,
                    dictationCount: day?.dictationCount ?? 0,
                    speakingMinutes: speaking,
                    listeningMinutes: day?.listeningMinutes ?? 0,
                    chillScore: day?.chillScore ?? point?.chillScore,
                    mood: day?.vibeMood ?? point?.vibeMood,
                    topSounds: day?.topSounds ?? [],
                    isActive: isActive,
                    volume: max(Double(words), speaking * 60 * YapLocalVibesBuilder.wordsPerSecond)
                )
            }
        }
    }

    // MARK: - Visual Notes

    public static func visualNotes(
        store: YapSharedStore,
        filter: YapWidgetVisualKindFilter = .whiteboardsAndSlides,
        showRecognizedText: Bool = true
    ) -> YapVisualNotesWidgetSnapshot {
        let locked = store.loadPrivacyLockEnabled()
        return visualNotes(
            // Locked, the photos are not read at all: no record, no file, no text.
            moments: locked ? [] : store.loadVisualMoments(),
            filter: filter,
            showRecognizedText: showRecognizedText,
            privacyLockEnabled: locked,
            imageURL: { store.visualMomentImageURL(for: $0) }
        )
    }

    public static func visualNotes(
        moments: [YapVisualMoment],
        filter: YapWidgetVisualKindFilter = .whiteboardsAndSlides,
        showRecognizedText: Bool = true,
        privacyLockEnabled: Bool,
        limit: Int = YapVisualNotesWidgetSnapshot.momentLimit,
        imageURL: (YapVisualMoment) -> URL? = { _ in nil }
    ) -> YapVisualNotesWidgetSnapshot {
        guard !privacyLockEnabled else {
            return YapVisualNotesWidgetSnapshot(isPrivacyLocked: true)
        }
        let matching = moments
            .filter { filter.includes($0.kind) }
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt > $1.capturedAt : $0.id.uuidString < $1.id.uuidString }
        let rows = matching.prefix(max(0, limit)).map { moment in
            YapWidgetVisualRow(
                id: moment.id,
                kind: moment.kind,
                capturedAt: moment.capturedAt,
                imageURL: imageURL(moment),
                ocrPreview: showRecognizedText ? preview(of: moment) : nil,
                isSynced: moment.isSyncedToMac
            )
        }
        return YapVisualNotesWidgetSnapshot(isPrivacyLocked: false, moments: Array(rows), totalCount: matching.count)
    }

    /// What was read in the photo, or failing that what was said about it.
    static func preview(of moment: YapVisualMoment) -> String? {
        if let text = moment.trimmedOCRText {
            let preview = YapVisualOCRText.preview(
                text,
                lines: YapVisualNotesWidgetSnapshot.previewLines,
                limit: YapVisualNotesWidgetSnapshot.previewLimit
            )
            if !preview.isEmpty { return preview }
        }
        return moment.trimmedCaption.map {
            YapWidgetFormat.clipped($0, limit: YapVisualNotesWidgetSnapshot.previewLimit)
        }
    }

    // MARK: - Compute & Sync

    public static func compute(store: YapSharedStore, now: Date = Date()) -> YapComputeWidgetSnapshot {
        let sync = store.loadSyncState()
        let settings = store.loadSettings()
        return compute(
            computers: sync.computeNodes,
            lastSyncedAt: sync.lastSyncedAt.map { Date(timeIntervalSince1970: $0) },
            computePreference: store.loadComputePreference(),
            speechEngine: settings.speechEngine,
            modelTier: settings.modelTier,
            bridgeStatus: store.loadBridgeStatus(),
            privacyLockEnabled: settings.privacyLockEnabled,
            gate: store.loadComputeLockGate(),
            now: now
        )
    }

    public static func compute(
        computers: [YapPairedMac],
        lastSyncedAt: Date? = nil,
        computePreference: YapComputePreference,
        speechEngine: YapSpeechEngine,
        modelTier: YapModelTier,
        bridgeStatus: YapBridgeStatus?,
        privacyLockEnabled: Bool,
        gate: YapComputeLockGate? = nil,
        now: Date = Date()
    ) -> YapComputeWidgetSnapshot {
        let warmUntil = bridgeWarmUntil(bridgeStatus, now: now)
        let route = resolveRoute(preference: computePreference, computers: computers, gate: gate)
        let primary = computers.first(where: \.isPrimarySync) ?? computers.first

        // The Primary Sync computer first, then the rest in the order voice is offered.
        let rest = YapComputeRouter.ordered(computers, priority: computePreference.macPriorityOrder)
            .filter { $0.id != primary?.id }
        let listed = Array(([primary].compactMap { $0 } + rest).prefix(YapComputeWidgetSnapshot.computerLimit))
        let rows = listed.enumerated().map { index, computer in
            YapWidgetComputerRow(
                id: computer.id,
                name: privacyLockEnabled ? lockedName(index: index, of: computers.count) : name(of: computer),
                // Not merely the first: a Linux server is never synced with.
                isPrimary: computer.isPrimarySync,
                computeEnabled: computer.computeEnabled,
                modelSummary: privacyLockEnabled ? YapWidgetPrivacy.protectedModels : modelSummary(of: computer),
                symbolName: symbolName(of: computer, privacyLockEnabled: privacyLockEnabled)
            )
        }

        let chosenName: String? = {
            guard case .specificMac(let id) = computePreference.mode,
                  let index = computers.firstIndex(where: { $0.id == id }) else { return nil }
            return privacyLockEnabled ? YapWidgetPrivacy.computerLabel : name(of: computers[index])
        }()
        let automatic = (YapComputeWidgetSnapshot.automaticLabel, YapComputeWidgetSnapshot.automaticTitle)
        let onDevice = (YapComputeWidgetSnapshot.onDeviceLabel, YapComputeWidgetSnapshot.onDeviceTitle)
        let routeWords: (label: String, title: String)
        switch computePreference.mode {
        case .thisDeviceOnly:
            routeWords = onDevice
        case .automatic:
            // With no computer paired there is nothing to be automatic about.
            routeWords = computers.isEmpty ? onDevice : automatic
        case .specificMac:
            routeWords = chosenName.map { ($0, $0) } ?? automatic
        }

        let models: String
        if privacyLockEnabled {
            models = route.usesComputer ? YapWidgetPrivacy.protectedModels : YapWidgetPrivacy.localEngine
        } else if let computer = route.computer, !modelSummary(of: computer).isEmpty {
            models = modelSummary(of: computer)
        } else {
            models = deviceModelSummary(speechEngine)
        }

        let primaryName: String? = primary.map {
            privacyLockEnabled ? YapWidgetPrivacy.computersLabel(count: computers.count) : name(of: $0)
        }
        return YapComputeWidgetSnapshot(
            isPrivacyLocked: privacyLockEnabled,
            isPaired: !computers.isEmpty,
            pairedCount: computers.count,
            primaryComputerName: primaryName,
            lastSyncedAt: computers.isEmpty ? nil : (lastSyncedAt ?? primary?.lastSyncedAt),
            computeMode: computePreference.mode,
            usesComputer: route.usesComputer,
            routeLabel: routeWords.label,
            routeTitle: routeWords.title,
            activeModelSummary: models,
            deviceTierName: modelTier.displayName,
            isBridgeWarm: warmUntil != nil,
            bridgeWarmUntil: warmUntil,
            canToggleComputeRoute: !computers.isEmpty,
            computers: rows,
            routeComputerSymbolName: route.computer.map { symbolName(of: $0, privacyLockEnabled: privacyLockEnabled) }
        )
    }

    /// "Paired computer" for the only one, "Computer 1" and "Computer 2" for several.
    private static func lockedName(index: Int, of count: Int) -> String {
        count > 1 ? "Computer \(index + 1)" : YapWidgetPrivacy.computerLabel
    }
}

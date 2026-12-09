import AppKit
import SwiftUI

// MARK: - Ambient Timeline (single unified day stream)

/// One calm, chronological page for everything Ambient heard: spoken moments, room cues, and
/// collapsed quiet stretches on a single rail, with a day scrubber and a live status line.
struct AmbientTimelineView: View {
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var player = MeetingAudioPlayer()
    @State private var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    @State private var expandedId: String?
    @State private var query = ""
    @State private var docs: [String: MeetingTranscriptDocument] = [:]
    @State private var pendingPlayId: String?
    @State private var copiedId: String?
    @State private var confirmForget: AmbientTimelineMoment?
    @State private var finalizingPeak = 0

    private static let railX: CGFloat = 86
    private static let timeWidth: CGFloat = 66

    // MARK: Derived data

    private var calendar: Calendar { .current }
    private var snap: AmbientRecordingController.Snapshot { store.ambientSnapshot }

    private var allMoments: [AmbientTimelineMoment] {
        AmbientTimelineStore.moments(from: store.meetingSessions, loops: store.openLoops)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var days: [Date] {
        var set = Set(AmbientTimelineStore.activeDays(moments: allMoments, cues: store.ambientCues))
        set.insert(calendar.startOfDay(for: Date()))
        set.insert(selectedDay)
        return set.sorted(by: >)
    }

    private var dayItems: [AmbientTimelineItem] {
        AmbientTimelineStore.dayItems(for: selectedDay, moments: allMoments, cues: store.ambientCues)
    }

    /// Search runs across every day, grouped by day, without quiet notes.
    private var searchGroups: [(day: Date, items: [AmbientTimelineItem])] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        let lower = q.lowercased()
        var items: [AmbientTimelineItem] = []
        for m in allMoments where MeetingStore.searchMatch(query: q, in: m.record) != nil
            || m.openLoops.contains(where: { $0.text.lowercased().contains(lower) })
        {
            items.append(.moment(m))
        }
        for c in store.ambientCues where c.title.lowercased().contains(lower) || c.detail.lowercased().contains(lower) {
            items.append(.cue(c))
        }
        let grouped = Dictionary(grouping: items) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.start > $1.start })
        }
    }

    private var docsLoadKey: String {
        dayItems.compactMap { item -> String? in
            if case .moment(let m) = item { return "\(m.id)@\(m.record.endedAt ?? "")" }
            return nil
        }.joined(separator: "|") + "|" + (expandedId ?? "")
    }

    // MARK: Body

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                statusLine
                    .padding(.horizontal, 22)
                    .padding(.bottom, 12)

                if trimmedQuery.isEmpty {
                    DayScrubber(
                        day: selectedDay,
                        items: dayItems,
                        isLive: snap.isEnabled && calendar.isDateInToday(selectedDay),
                        scheme: scheme
                    ) { id in
                        withAnimation(.snappy(duration: 0.22)) { expandedId = id }
                        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo("m-\(id)", anchor: .center) }
                    }
                    .frame(height: 38)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 8)
                }

                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

                stream
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
        .task(id: docsLoadKey) { await loadDocs() }
        .onChange(of: player.isAvailable) { _, available in
            if available, let pending = pendingPlayId, pending == player.sessionId {
                pendingPlayId = nil
                player.play(from: 0)
            }
        }
        .onChange(of: snap.pendingSlicesCount) { _, n in
            finalizingPeak = n == 0 ? 0 : max(finalizingPeak, n)
        }
        .onDisappear { player.stop() }
        .confirmationDialog(
            "Forget this moment?",
            isPresented: Binding(get: { confirmForget != nil }, set: { if !$0 { confirmForget = nil } }),
            presenting: confirmForget
        ) { moment in
            Button("Forget Permanently", role: .destructive) { forget(moment) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deletes its audio, transcript, open loops and room cues from this Mac. This can’t be undone.")
        }
    }

    // MARK: Header

    private var header: some View {
        let stats = AmbientTimelineStore.stats(for: dayItems)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    dayStepButton(symbol: "chevron.left", target: previousDay, help: "Earlier day")
                    Text(dayTitle(selectedDay))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 112)
                    dayStepButton(symbol: "chevron.right", target: nextDay, help: "Later day")
                }
                Spacer(minLength: 8)

                if snap.isEnabled && !snap.isPrivacyMuted {
                    Button {
                        store.onPinAmbientNow?()
                    } label: {
                        Label("Pin last 2m", systemImage: "pin")
                    }
                    .buttonStyle(TimelineActionStyle())
                    .help(snap.isCapturing
                        ? "Seal what’s being captured now so it lands on the timeline, and keep its audio"
                        : "Keep the clip sealed in the last 2 minutes")
                }
                if snap.isEnabled {
                    Button {
                        store.onSetAmbientPrivacyMute?(!snap.isPrivacyMuted, nil)
                    } label: {
                        Label(snap.isPrivacyMuted ? "Resume" : "Privacy Mute",
                              systemImage: snap.isPrivacyMuted ? "mic" : "mic.slash")
                    }
                    .buttonStyle(TimelineActionStyle(emphasized: snap.isPrivacyMuted))
                }
                Menu {
                    Button("Last 15 minutes") { store.onForgetAmbient?(.last15Minutes) }
                    Button("Last hour") { store.onForgetAmbient?(.lastHour) }
                    Button("Current episode") { store.onForgetAmbient?(.currentEpisode) }
                } label: {
                    Text("Forget")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .tint(.secondary)
                .fixedSize()
                .help("Permanently delete recent ambient audio, transcripts, cues and open loops")
            }

            HStack(spacing: 10) {
                Text(statsLine(stats))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                searchField
            }
        }
    }

    private func dayStepButton(symbol: String, target: Date?, help: String) -> some View {
        Button {
            if let target {
                withAnimation(.easeOut(duration: 0.16)) {
                    selectedDay = target
                    expandedId = nil
                }
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(target == nil ? Color.secondary.opacity(0.35) : Color.secondary)
        .disabled(target == nil)
        .help(help)
    }

    private var previousDay: Date? { days.first { $0 < selectedDay } }
    private var nextDay: Date? { days.last { $0 > selectedDay } }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            TextField("Search moments", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .onExitCommand { query = "" }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 168)
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Surface.hairline(scheme)).frame(height: 0.5)
        }
    }

    // MARK: Status line

    @ViewBuilder
    private var statusLine: some View {
        switch snap.phase {
        case .capturingEpisode:
            liveRow {
                BlinkingCaret(animate: !reduceMotion)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("Capturing speech · \(elapsed(since: snap.capturingStartedAt, now: ctx.date))")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                }
                routeText
                if snap.pendingSlicesCount > 0 {
                    Text("· transcribing \(snap.pendingSlicesCount)")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 6)
                Button("Pin now") { store.onPinAmbientNow?() }
                    .buttonStyle(TimelineActionStyle(emphasized: true))
            }
        case .idleListening:
            liveRow {
                Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                Text(snap.pendingSlicesCount > 0
                     ? "Listening quietly · transcribing \(snap.pendingSlicesCount) clip\(snap.pendingSlicesCount == 1 ? "" : "s")"
                     : "Listening quietly · 0 bytes written to disk")
                    .font(.system(size: 11.5, weight: .medium))
                routeText
                Spacer(minLength: 6)
                errorText
            }
        case .finalizing(let remaining):
            VStack(alignment: .leading, spacing: 5) {
                liveRow {
                    ProgressView().controlSize(.mini)
                    Text("Finalizing last clip… \(remaining) slice\(remaining == 1 ? "" : "s") remaining")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    Text("mic off")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 6)
                }
                GeometryReader { geo in
                    let peak = max(finalizingPeak, remaining, 1)
                    let done = Double(peak - remaining) / Double(peak)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Surface.hairline(scheme))
                        Rectangle().fill(Palette.accent.opacity(0.8))
                            .frame(width: max(2, geo.size.width * done))
                    }
                }
                .frame(height: 1)
                .animation(.easeOut(duration: 0.3), value: remaining)
            }
        case .privacyMuted(let until):
            closedStrip(
                title: until.map { "Privacy muted until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Privacy muted",
                detail: "Mic closed. Earlier moments stay browsable and searchable.",
                action: ("Resume", { store.onSetAmbientPrivacyMute?(false, nil) })
            )
        case .pausedClamshell, .pausedForManualMeeting, .sleeping:
            closedStrip(title: snap.phase.label, detail: snap.routeReason, action: nil)
        case .off:
            closedStrip(
                title: "Ambient is off",
                detail: "Mic closed. Earlier moments stay browsable and searchable.",
                action: ("Turn on", { store.updateConfig { $0.ambientEnabled = true } })
            )
        }
    }

    private func liveRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 7) { content() }
            .lineLimit(1)
            .frame(height: 20)
    }

    @ViewBuilder
    private var routeText: some View {
        if !snap.routeReason.isEmpty {
            Text(snap.routeReason)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var errorText: some View {
        if let err = snap.lastFinalizeError {
            Text("Last clip not transcribed: \(err)")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .help(err)
        }
    }

    private func closedStrip(title: String, detail: String, action: (String, () -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.slash")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            if let action {
                Button(action.0, action: action.1)
                    .buttonStyle(TimelineActionStyle(emphasized: true))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
        )
    }

    // MARK: Stream

    @ViewBuilder
    private var stream: some View {
        if !trimmedQuery.isEmpty {
            let groups = searchGroups
            if groups.isEmpty {
                emptyNote("No moments match “\(trimmedQuery)”.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups, id: \.day) { group in
                            Text(dayTitle(group.day).uppercased())
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .tracking(1.0)
                                .foregroundStyle(.tertiary)
                                .padding(.leading, Self.railX + 18)
                                .padding(.top, 14)
                                .padding(.bottom, 2)
                            ForEach(group.items) { row($0) }
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.trailing, 22)
                }
            }
        } else if dayItems.isEmpty {
            emptyNote(calendar.isDateInToday(selectedDay)
                ? (snap.isEnabled ? "Nothing heard yet today. Moments appear here once someone speaks." : "Nothing heard today. Turn Ambient on to keep a private timeline.")
                : "Nothing heard this day.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(dayItems) { row($0) }
                }
                .padding(.vertical, 10)
                .padding(.trailing, 22)
            }
        }
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }

    @ViewBuilder
    private func row(_ item: AmbientTimelineItem) -> some View {
        switch item {
        case .moment(let m):
            momentRow(m).id(item.id)
        case .cue(let c):
            cueRow(c).id(item.id)
        case .quiet(let q):
            quietRow(q).id(item.id)
        }
    }

    /// Time column + rail + content. The rail is drawn behind each row so rows join seamlessly.
    private func railRow<Marker: View, Content: View>(
        time: String,
        timeColor: Color = .secondary,
        topPadding: CGFloat,
        @ViewBuilder marker: () -> Marker,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(time)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(timeColor)
                .frame(width: Self.timeWidth, alignment: .trailing)
                .padding(.top, 1)
            marker()
                .frame(width: Self.railX - Self.timeWidth, height: 14)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, topPadding)
        .padding(.bottom, 6)
        .background(alignment: .topLeading) {
            Rectangle()
                .fill(Surface.hairline(scheme))
                .frame(width: 0.5)
                .frame(maxHeight: .infinity)
                .offset(x: Self.timeWidth + (Self.railX - Self.timeWidth) / 2)
        }
    }

    private func momentRow(_ m: AmbientTimelineMoment) -> some View {
        let expanded = expandedId == m.id
        let doc = docs[m.id]
        let mood = doc.flatMap(dominantMood)
        return railRow(time: Self.timeFormatter.string(from: m.start), timeColor: .primary.opacity(0.7), topPadding: 8) {
            Circle()
                .fill(Palette.accent)
                .frame(width: 7, height: 7)
                .padding(.top, 3.5)
                .frame(maxHeight: .infinity, alignment: .top)
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { expandedId = expanded ? nil : m.id }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if let mood {
                                Circle()
                                    .fill(VibePalette.mood(mood, scheme))
                                    .frame(width: 5.5, height: 5.5)
                                    .help(mood.label)
                            }
                            Text(displayTitle(m.record))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if m.record.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 8)
                            Text(metaLine(m))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Text(previewText(m, doc: doc))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(expanded ? 1 : 2)
                            .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let loop = m.openLoops.first {
                    HStack(spacing: 5) {
                        Circle().fill(VibePalette.mood(.surprised, scheme)).frame(width: 4.5, height: 4.5)
                        Text(loop.text)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.primary.opacity(0.75))
                            .lineLimit(1)
                        if m.openLoops.count > 1 {
                            Text("+\(m.openLoops.count - 1)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .help("Open loop from this moment")
                }

                if expanded {
                    drawer(m, doc: doc)
                        .transition(.opacity)
                }
            }
            .padding(.bottom, 6)
        }
    }

    private func cueRow(_ c: AmbientTimelineCue) -> some View {
        railRow(time: Self.timeFormatter.string(from: c.at), timeColor: .secondary.opacity(0.7), topPadding: 3) {
            Image(systemName: c.symbol)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(VibePalette.mood(.neutral, scheme))
                .frame(width: 13, height: 13)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.001)))
        } content: {
            HStack(spacing: 6) {
                Text(c.isNameCall ? c.title : "\(c.title) detected")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if let conf = c.confidence {
                    Text("\(Int((conf * 100).rounded()))%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                } else if c.isNameCall {
                    Text(c.detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .truncationMode(.tail)
                }
            }
            .lineLimit(1)
        }
    }

    private func quietRow(_ q: AmbientQuietGap) -> some View {
        railRow(time: "", topPadding: 2) {
            EmptyView()
        } content: {
            Text("· · ·   \(Self.duration(q.durationSeconds)) quiet · nothing saved")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .padding(.vertical, 1)
        }
    }

    // MARK: Drawer

    private func drawer(_ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?) -> some View {
        let isThis = player.sessionId == m.id
        let playing = isThis && player.isPlaying
        let loading = isThis && player.isLoading
        let noAudio = isThis && !player.isLoading && !player.isAvailable && pendingPlayId == nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    togglePlay(m)
                } label: {
                    HStack(spacing: 5) {
                        if loading {
                            ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                        } else {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 9))
                        }
                        Text(playing ? "Pause" : "Play")
                        if isThis && player.isAvailable {
                            Text("\(MeetingFormatting.clock(player.currentTime)) / \(MeetingFormatting.clock(player.duration))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .buttonStyle(TimelineActionStyle(emphasized: true))
                .disabled(noAudio)
                .help(noAudio ? "No audio kept for this moment" : "Play this moment")

                Button("Promote to Meeting") { store.promoteAmbientToMeeting(id: m.id) }
                    .buttonStyle(TimelineActionStyle())
                    .help("Move into MEETINGS so it’s kept alongside your formal meetings")
                Button(copiedId == m.id ? "Copied" : "Copy text") { copy(m, doc: doc) }
                    .buttonStyle(TimelineActionStyle())
                Button("Open detail") { store.openMeetingDetail(id: m.id) }
                    .buttonStyle(TimelineActionStyle())
                    .help("Open the full view to rename speakers, add notes, and scrub audio")
                Spacer(minLength: 6)
                Button("Forget") { confirmForget = m }
                    .buttonStyle(TimelineActionStyle(destructive: true))
                    .help("Permanently delete this moment")
            }
            .lineLimit(1)

            if let doc {
                let segs = doc.segments.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                let origin = segs.first?.start ?? 0
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(segs.prefix(60)) { seg in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(MeetingFormatting.clock(seg.start - origin))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: 34, alignment: .trailing)
                            Text(doc.resolvedLabel(for: seg.speakerId))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(seg.moodEmotion.map { VibePalette.mood($0, scheme) } ?? Color.primary.opacity(0.8))
                                .frame(width: 74, alignment: .leading)
                                .lineLimit(1)
                            Text(seg.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.85))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if segs.count > 60 {
                        Text("\(segs.count - 60) more turns in the full detail view")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            Rectangle().fill(Palette.accent.opacity(0.45)).frame(width: 1)
        }
    }

    // MARK: Actions

    private func togglePlay(_ m: AmbientTimelineMoment) {
        if player.sessionId == m.id && player.isAvailable {
            player.togglePlayPause()
            return
        }
        pendingPlayId = m.id
        player.load(
            sessionId: m.id,
            directory: URL(fileURLWithPath: m.record.directoryPath, isDirectory: true),
            fallbackDuration: m.durationSeconds,
            revision: m.record.endedAt ?? ""
        )
        // `load` returns early when this revision is already loaded and available.
        if player.isAvailable && !player.isLoading {
            pendingPlayId = nil
            player.play(from: 0)
        }
    }

    private func copy(_ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?) {
        let text: String
        if let doc {
            text = doc.segments.map { "\(doc.resolvedLabel(for: $0.speakerId)): \($0.text)" }.joined(separator: "\n")
        } else {
            text = m.record.previewText
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedId = m.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if copiedId == m.id { copiedId = nil }
        }
    }

    private func forget(_ m: AmbientTimelineMoment) {
        if player.sessionId == m.id { player.reset() }
        if expandedId == m.id { expandedId = nil }
        docs[m.id] = nil
        store.onForgetAmbientMoment?(m.id)
    }

    private func loadDocs() async {
        let wanted: [(String, String)] = dayItems.compactMap {
            if case .moment(let m) = $0 { return (m.id, m.record.directoryPath) }
            return nil
        }
        guard !wanted.isEmpty else { return }
        let loaded = await Task.detached(priority: .utility) { () -> [String: MeetingTranscriptDocument] in
            var out: [String: MeetingTranscriptDocument] = [:]
            for (id, path) in wanted {
                if let doc = MeetingStore.loadTranscript(in: URL(fileURLWithPath: path, isDirectory: true)) {
                    out[id] = doc
                }
            }
            return out
        }.value
        guard !Task.isCancelled else { return }
        docs.merge(loaded) { _, new in new }
    }

    // MARK: Formatting

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    private func dayTitle(_ day: Date) -> String {
        let base = Self.dayFormatter.string(from: day)
        if calendar.isDateInToday(day) { return "Today, \(base)" }
        if calendar.isDateInYesterday(day) { return "Yesterday, \(base)" }
        let weekday = DateFormatter()
        weekday.dateFormat = "EEE"
        return "\(weekday.string(from: day)), \(base)"
    }

    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m" }
        let h = m / 60
        let rem = m % 60
        return rem == 0 ? "\(h)h" : "\(h)h \(rem)m"
    }

    private func statsLine(_ s: AmbientDayStats) -> String {
        var parts = ["\(s.moments) moment\(s.moments == 1 ? "" : "s")"]
        if s.speechSeconds > 0 { parts.append("\(Self.duration(s.speechSeconds)) speech") }
        if s.quietSeconds > 0 { parts.append("\(Self.duration(s.quietSeconds)) quiet") }
        if s.cues > 0 { parts.append("\(s.cues) cue\(s.cues == 1 ? "" : "s")") }
        if s.openLoops > 0 { parts.append("\(s.openLoops) open loop\(s.openLoops == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func metaLine(_ m: AmbientTimelineMoment) -> String {
        var parts = [Self.duration(m.durationSeconds)]
        let named = m.record.speakerNames.filter { !VibeAnalytics.isUnlabeledSpeakerName($0) }
        if !named.isEmpty {
            parts.append(named.prefix(2).joined(separator: ", ") + (named.count > 2 ? " +\(named.count - 2)" : ""))
        } else if m.record.speakerCount > 1 {
            parts.append("\(m.record.speakerCount) voices")
        }
        parts.append("\(m.record.wordCount) words")
        return parts.joined(separator: " · ")
    }

    private func displayTitle(_ rec: MeetingSessionRecord) -> String {
        let t = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Auto titles read "Ambient — Dec 9, 9:46 AM"; the rail already shows the time.
        if t.hasPrefix("Ambient — ") || t.isEmpty { return "Conversation" }
        return t
    }

    private func previewText(_ m: AmbientTimelineMoment, doc: MeetingTranscriptDocument?) -> String {
        if let doc {
            let joined = doc.segments.prefix(4).map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        return m.record.previewText
    }

    private func dominantMood(_ doc: MeetingTranscriptDocument) -> MeetingEmotion? {
        var weight: [MeetingEmotion: Double] = [:]
        for seg in doc.segments {
            guard let mood = seg.moodEmotion else { continue }
            weight[mood, default: 0] += max(0.5, seg.end - seg.start)
        }
        return weight.max { $0.value < $1.value }?.key
    }

    private func elapsed(since start: Date?, now: Date) -> String {
        guard let start else { return "0:00" }
        let s = max(0, Int(now.timeIntervalSince(start)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Day scrubber

/// Hairline ruler across the day's active hours: terracotta speech spans, mist-blue room cues,
/// ochre open-loop dots, and a live needle at "now".
private struct DayScrubber: View {
    let day: Date
    let items: [AmbientTimelineItem]
    let isLive: Bool
    let scheme: ColorScheme
    let onSelect: (String) -> Void

    private var range: ClosedRange<Date> {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let real = items.filter {
            if case .quiet = $0 { return false }
            return true
        }
        let earliest = real.map(\.start).min()
        let latest = real.map(\.end).max()
        var lower = min(earliest ?? dayStart.addingTimeInterval(8 * 3600), dayStart.addingTimeInterval(8 * 3600))
        lower = cal.dateInterval(of: .hour, for: lower)?.start ?? lower
        var upperBase = latest ?? dayStart.addingTimeInterval(18 * 3600)
        if cal.isDateInToday(day) {
            upperBase = max(upperBase, Date())
        } else {
            upperBase = max(upperBase, dayStart.addingTimeInterval(18 * 3600))
        }
        var upper = (cal.dateInterval(of: .hour, for: upperBase)?.end ?? upperBase)
        upper = min(upper, dayEnd)
        if upper.timeIntervalSince(lower) < 3 * 3600 {
            upper = min(dayEnd, lower.addingTimeInterval(3 * 3600))
        }
        return lower...upper
    }

    var body: some View {
        GeometryReader { geo in
            let r = range
            let span = max(1, r.upperBound.timeIntervalSince(r.lowerBound))
            let width = geo.size.width
            let x: (Date) -> CGFloat = { d in
                CGFloat(min(max(0, d.timeIntervalSince(r.lowerBound) / span), 1)) * width
            }
            let hours = hourMarks(in: r)
            let step = hours.count > 12 ? 3 : (hours.count > 6 ? 2 : 1)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Surface.hairline(scheme))
                    .frame(width: width, height: 0.5)
                    .offset(y: 14)

                ForEach(Array(hours.enumerated()), id: \.offset) { idx, h in
                    let major = idx % step == 0
                    Rectangle()
                        .fill(Surface.hairline(scheme))
                        .frame(width: 0.5, height: major ? 5 : 3)
                        .offset(x: x(h), y: 14)
                    if major {
                        Text(Self.hourLabel(h))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .offset(x: x(h) - 6, y: 22)
                    }
                }

                ForEach(items) { item in
                    switch item {
                    case .moment(let m):
                        let x0 = x(m.start)
                        let w = max(3, x(m.end) - x0)
                        Button { onSelect(m.id) } label: {
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(Palette.accent.opacity(0.85))
                                .frame(width: w, height: 9)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(AmbientTimelineView.duration(m.durationSeconds)) · \(m.record.previewText)")
                        .offset(x: x0 - 2, y: 6)
                        if !m.openLoops.isEmpty {
                            Circle()
                                .fill(VibePalette.mood(.surprised, scheme))
                                .frame(width: 4, height: 4)
                                .offset(x: x0 + w / 2 - 2, y: 2)
                                .allowsHitTesting(false)
                        }
                    case .cue(let c):
                        Circle()
                            .fill(VibePalette.mood(.neutral, scheme))
                            .frame(width: 5, height: 5)
                            .offset(x: x(c.at) - 2.5, y: 12)
                            .help(c.title)
                    case .quiet:
                        EmptyView()
                    }
                }

                if isLive {
                    let nx = x(Date())
                    Rectangle()
                        .fill(Palette.accent)
                        .frame(width: 1, height: 20)
                        .offset(x: nx, y: 4)
                    Circle()
                        .fill(Palette.accent)
                        .frame(width: 4, height: 4)
                        .offset(x: nx - 1.5, y: 2)
                }
            }
        }
    }

    private func hourMarks(in r: ClosedRange<Date>) -> [Date] {
        var out: [Date] = []
        var t = r.lowerBound
        while t <= r.upperBound {
            out.append(t)
            t = t.addingTimeInterval(3600)
        }
        return out
    }

    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "ha"
        f.amSymbol = "a"
        f.pmSymbol = "p"
        return f
    }()

    static func hourLabel(_ d: Date) -> String { hourFormatter.string(from: d) }
}

// MARK: - Small pieces

/// The orange text caret from Yap's identity, blinking while speech is being captured.
private struct BlinkingCaret: View {
    let animate: Bool
    @State private var on = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Palette.accent)
            .frame(width: 2, height: 12)
            .opacity(on ? 1 : 0.15)
            .onAppear {
                guard animate else { return }
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { on = false }
            }
    }
}

/// Plain text actions: no pills or boxes, accent on hover / emphasis.
private struct TimelineActionStyle: ButtonStyle {
    var emphasized = false
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        TimelineActionLabel(configuration: configuration, emphasized: emphasized, destructive: destructive)
    }
}

private struct TimelineActionLabel: View {
    let configuration: ButtonStyleConfiguration
    let emphasized: Bool
    let destructive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(isEnabled ? color : Color.secondary.opacity(0.4))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }

    private var color: Color {
        if destructive { return hovering ? Color.red : Color.secondary }
        if emphasized || hovering { return Palette.accent }
        return Color.secondary
    }
}

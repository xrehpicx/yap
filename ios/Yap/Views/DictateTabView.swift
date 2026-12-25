import SwiftUI
import YapCore

/// What a link asked of Dictation: a dictation to open, and how many times the Meetings
/// tab was asked for from its top (`YapTabNavigation.rootResetToken`).
private struct DictationLinkRequest: Equatable {
    var destination: YapWidgetLink.Destination?
    var reset: Int
}

/// Dictation, the second half of the Meetings tab: the microphone, what is being heard,
/// and what was dictated. It has no navigation stack of its own; the Meetings tab's is
/// the one it pushes a dictation onto.
struct DictateContentView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @State private var toast: String? = nil
    @State private var isShowingSnippets = false
    /// A touch is on the microphone, and this is waiting to see whether it is a hold.
    @State private var pressTask: Task<Void, Never>?
    /// This touch started a dictation by being held, so letting go finishes it.
    @State private var isHoldDictating = false
    /// When the last hold was let go, so the touch-up that ended it is not read as a tap.
    @State private var holdEndedAt: Date?

    /// How long a touch has to stay down to count as a hold instead of a tap.
    private static let holdThreshold: Duration = .milliseconds(220)
    /// The dictation being read in full: one tapped in the list, or the one the Recent
    /// Dictations widget was tapped on.
    @State private var openedDictationID: UUID?
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        List {
            if model.showsReturnToAppHint {
                returnToAppRow
            }

            dictateRow

            if let banner = model.dictationStatusBanner {
                bannerRow(banner)
            }

            if isLive {
                liveRow
            }

            canvasRow(top: 4, bottom: 4) {
                NotesEntryRow(notes: model.notes) {
                    model.meetingsNavigation.path.append(.notes)
                }
                .accessibilityIdentifier("dictate_notes_row")
            }

            recentSection
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, 1)
        .yapEditorialCanvas()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingSnippets = true
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                .accessibilityLabel("Snippets")
                .accessibilityIdentifier("dictate_snippets_button")
            }
        }
        .sheet(isPresented: $isShowingSnippets) {
            DictateSnippetsSheet { message in
                show(message)
            }
            .environmentObject(model)
            .presentationDetents([.medium, .large])
        }
        .overlay(alignment: .top) {
            if let toast {
                YapEditorialToast(message: toast)
                    .padding(.top, 6)
            }
        }
        .animation(.snappy(duration: 0.2), value: toast)
        // Raise to Talk: the microphone, tapped by lifting the iPhone to the ear.
        .yapRaiseToTalk(
            isUncovered: !isShowingSnippets && openedDictationID == nil && !searchFocused,
            start: toggleHandsFree
        )
        .task {
            // So the caption under the microphone says where a dictation would go now.
            sync.checkComputeIfStale()
        }
        .navigationDestination(item: $openedDictationID) { id in
            if let item = model.history.first(where: { $0.id == id }) {
                DictationDetailView(item: item)
            }
        }
        // `yap://history`, and `?id=` for one dictation in full. Asked for again when this
        // half is first drawn: a link that launched Yap got here before it did. One
        // handler for the link and for the tab being asked for from its top, so which
        // comes first is never left to chance.
        .onChange(of: DictationLinkRequest(
            destination: model.widgetDestination, reset: model.meetingsNavigation.rootResetToken
        ), initial: true) { before, request in
            guard case .history(let id) = request.destination else {
                // `yap://dictate`: the microphone, not under a dictation opened earlier.
                if request.reset != before.reset {
                    openedDictationID = nil
                }
                return
            }
            model.widgetDestination = nil
            // One that has been deleted since the widget was drawn, or none: the list.
            openedDictationID = id.flatMap { id in
                model.history.contains(where: { $0.id == id }) ? id : nil
            }
        }
    }

    /// True for any dictation in progress, including one Yap Keyboard started by waking the app,
    /// so the main control always offers a way to finish it. Once the audio is with a paired
    /// Mac there is nothing left to finish: the microphone is closed.
    private var isAppDictation: Bool {
        model.isDictating && !sync.isOffloadingDictation
    }

    /// Words are coming in, or the ones that came in are being cleaned up. A finished
    /// dictation is not repeated up here: it is the first row under Recent.
    private var isLive: Bool {
        (isAppDictation || model.isPolishingDictation) && !model.livePartialText.isEmpty
    }

    /// A row that sits straight on the canvas: no fill, no separator of the list's own.
    private func canvasRow<Content: View>(
        top: CGFloat = 0, bottom: CGFloat = 0, @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(
                top: top, leading: YapEditorialPalette.margin, bottom: bottom, trailing: YapEditorialPalette.margin
            ))
    }

    // MARK: - Opened By Yap Keyboard

    /// Shown only while Yap is on screen because the keyboard woke it. The voice bridge's
    /// own switch and settings are in Settings → Keyboard.
    private var returnToAppRow: some View {
        canvasRow(top: 10) {
            HStack(spacing: 10) {
                YapPulsingDot()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Listening")
                        .font(.yap(16, .semibold, relativeTo: .body))
                    // Finishing from the keyboard tells Yap which field the text is for.
                    Text("Head back to your app and tap Done there")
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .yapEditorialCard()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Listening — head back to your app and tap Done there")
            .accessibilityIdentifier("home_return_to_app")
        }
    }

    // MARK: - Dictate

    private var dictateRow: some View {
        canvasRow(top: 22, bottom: 14) {
            VStack(spacing: 12) {
                // A tap starts a hands-free dictation and another tap finishes it. Holding
                // dictates for as long as the finger is down. The button is the tap; the
                // gesture beside it only watches for a hold.
                Button {
                    orbTapped()
                } label: {
                    YapDictateOrb(isListening: isAppDictation)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(holdGesture)
                .accessibilityLabel(isAppDictation ? "Stop Dictation" : "Dictate")
                .accessibilityHint(isAppDictation ? "" : "Tap for hands-free, or touch and hold to dictate while you hold")
                .accessibilityIdentifier("home_dictate_orb")

                VStack(spacing: 4) {
                    // One slot: the prompt while idle, the waveform while listening. They
                    // trade places, so there is no empty band waiting for the waveform.
                    ZStack {
                        if isAppDictation {
                            YapWaveformView(
                                level: model.audioLevel,
                                isActive: true,
                                barCount: 17,
                                tint: YapEditorialPalette.ink,
                                maxBarHeight: 22
                            )
                            .transition(.opacity)
                        } else {
                            Text("Tap or Hold to Dictate")
                                .font(.yap(17, .semibold, relativeTo: .headline))
                                .tracking(-0.2)
                                .transition(.opacity)
                        }
                    }
                    .frame(minHeight: 24)

                    HStack(spacing: 6) {
                        if isAppDictation {
                            YapPulsingDot(size: 7)
                                .transition(.scale.combined(with: .opacity))
                        } else if model.isPolishingDictation || sync.isOffloadingDictation {
                            ProgressView()
                                .controlSize(.mini)
                                .transition(.opacity)
                        }
                        Text(caption)
                    }
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("home_dictate_caption")

                    if sync.isPaired {
                        autoPastePill
                            .padding(.top, 6)
                    }

                    if YapAppleOfflineTranslator.isSupported {
                        YapDictationTranslationPill()
                            .padding(.top, sync.isPaired ? 2 : 6)
                    }

                    lipReadPill
                        .padding(.top, sync.isPaired || YapAppleOfflineTranslator.isSupported ? 2 : 6)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.snappy(duration: 0.2), value: isAppDictation)
            .animation(.snappy(duration: 0.2), value: model.isPolishingDictation)
            .animation(.snappy(duration: 0.2), value: sync.isOffloadingDictation)
            .animation(.snappy(duration: 0.2), value: model.settings.autoPasteToMacEnabled)
        }
    }

    /// The microphone was tapped: start a hands-free dictation, or finish the one running.
    /// The touch-up that ends a hold lands here too, and is the end of that hold, not a tap.
    private func orbTapped() {
        if isHoldDictating {
            endHold()
            return
        }
        if let holdEndedAt, Date().timeIntervalSince(holdEndedAt) < 0.4 {
            return
        }
        toggleHandsFree()
    }

    /// What a tap on the microphone does, and Raise to Talk too: there is no other way in.
    private func toggleHandsFree() {
        YapHaptics.medium()
        model.toggleDictation(source: .app)
    }

    /// Watches the touch on the microphone without taking it from the button. Still down
    /// after `holdThreshold`: a dictation that lasts until the finger lifts. A touch that
    /// wanders off is a scroll that happened to start here, and starts nothing.
    private var holdGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if hypot(value.translation.width, value.translation.height) > 12, !isHoldDictating {
                    pressTask?.cancel()
                    return
                }
                guard pressTask == nil else { return }
                // What is said from here on belongs to the dictation, if it becomes one.
                let touchDown = ProcessInfo.processInfo.systemUptime
                pressTask = Task { @MainActor in
                    try? await Task.sleep(for: Self.holdThreshold)
                    guard !Task.isCancelled, !model.isDictating else { return }
                    isHoldDictating = true
                    YapHaptics.medium()
                    model.startDictation(source: .app, trigger: .hold, touchDownUptime: touchDown)
                }
            }
            .onEnded { _ in
                pressTask?.cancel()
                pressTask = nil
                if isHoldDictating {
                    endHold()
                }
            }
    }

    private func endHold() {
        isHoldDictating = false
        holdEndedAt = Date()
        model.stopDictation()
    }

    /// Whether an Action Button dictation is also pasted on the paired Mac, and a tap to
    /// change it. Only there once a Mac is paired.
    private var autoPastePill: some View {
        let isOn = model.settings.autoPasteToMacEnabled
        let mac = sync.state.macName ?? "Mac"
        return Button {
            YapHaptics.light()
            model.settings.autoPasteToMacEnabled.toggle()
            model.saveSettings()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "desktopcomputer")
                    .imageScale(.small)
                Text(isOn ? "Action Button Auto-Paste → \(mac)" : "Action Button · Copy Only")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.25))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(YapEditorialPalette.control, in: Capsule())
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOn ? "Action Button dictations are pasted on \(mac)" : "Action Button dictations are copied only")
        .accessibilityHint("Double tap to change")
        .accessibilityIdentifier("dictate_auto_paste_pill")
    }

    /// Silent Lip-Reading: the same sentence, without a sound.
    private var lipReadPill: some View {
        Button {
            YapHaptics.light()
            YapLipReadingService.shared.open(in: model)
        } label: {
            Label("Silent Lip-Read (Beta)", systemImage: "mouth")
                .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.25))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                .frame(minHeight: 30)
                .background(YapEditorialPalette.control, in: Capsule())
                .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isAppDictation)
        .accessibilityHint("Reads your lips with the front camera")
        .accessibilityIdentifier("dictate_lip_read")
    }

    private var caption: String {
        if isAppDictation { return "Listening" }
        // The audio is with a paired Mac, which transcribes and cleans it up.
        if sync.isOffloadingDictation {
            return sync.shownComputeRoute.macs.first?.kind == .linuxServer ? "Processing on your server" : "Processing on your Mac"
        }
        // The words are in; the formatting models and the polish are at work.
        if model.isPolishingDictation { return "Polishing" }
        return engineCaption
    }

    /// Where a dictation would really be processed right now. With a paired Mac in line
    /// for it, "Auto · Mac Studio"; otherwise the engine on this iPhone, which is Parakeet
    /// only once its model is here.
    private var engineCaption: String {
        if sync.shownComputeRoute.usesMac {
            let badge = sync.computeBadge
            if badge != YapProcessedBy.thisDevice { return badge }
        }
        switch model.effectiveSpeechEngine {
        case .parakeetLocal: return "On device · Parakeet"
        case .appleOnDevice: return "On device · Apple Speech"
        }
    }

    // MARK: - Error Banner

    private func bannerRow(_ banner: String) -> some View {
        canvasRow(bottom: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label(banner, systemImage: "exclamationmark.circle")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.dictationStatusBanner = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.2))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("home_banner_dismiss")
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 8)
            .yapEditorialCard()
        }
    }

    // MARK: - Live Transcript

    private var liveRow: some View {
        canvasRow(bottom: 10) {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.livePartialText)
                    .font(.yap(16, relativeTo: .body))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("home_transcript_text")
                if model.isPolishingDictation {
                    // The words are in; the formatting models and the polish are at work.
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Polishing…")
                            .font(.yap(13, relativeTo: .footnote))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("home_polishing_row")
                }
            }
            .padding(14)
            .yapEditorialCard()
        }
    }

    // MARK: - Recent

    /// The newest thirty, or every dictation the search matches.
    private var shownHistory: [YapDictationItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return Array(model.history.prefix(30)) }
        return model.history.filter {
            $0.formattedText.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    @ViewBuilder
    private var recentSection: some View {
        canvasRow(top: 14, bottom: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Recent")
                    .font(.yap(22, .bold, relativeTo: .title2, limit: 1.3))
                    .tracking(-0.4)
                    .accessibilityAddTraits(.isHeader)
                if !model.history.isEmpty {
                    YapCountBadge(count: model.history.count)
                }
                Spacer(minLength: 0)
            }
        }

        if model.history.isEmpty {
            canvasRow(bottom: 24) {
                Text("Dictations from Yap, Yap Keyboard, the Action Button and your Mac appear here.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            canvasRow(bottom: 6) {
                YapEditorialSearchField(prompt: "Search dictations", text: $query, isFocused: $searchFocused)
                    .accessibilityIdentifier("dictate_search_field")
            }

            let shown = shownHistory
            if shown.isEmpty {
                canvasRow(top: 18, bottom: 24) {
                    Text("No dictation matches “\(query)”.")
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                canvasRow {
                    Button {
                        openedDictationID = item.id
                    } label: {
                        VStack(spacing: 0) {
                            if index > 0 {
                                YapHairline(faint: true)
                            }
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(item.formattedText)
                                        .font(.yap(16, relativeTo: .body))
                                        .foregroundStyle(YapEditorialPalette.ink)
                                        .lineLimit(4)
                                        .multilineTextAlignment(.leading)
                                    HStack(spacing: 5) {
                                        Image(systemName: item.source.symbolName)
                                            .imageScale(.small)
                                        Text(rowCaption(for: item))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    .font(.yap(12, relativeTo: .caption1).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right")
                                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                                    .foregroundStyle(.quaternary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 12)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dictate_recent_row")
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        model.deleteHistoryItem(item)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .tint(.red)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        model.copyToClipboard(item.formattedText)
                        show("Copied")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .tint(Color(uiColor: .systemGray))
                }
                .contextMenu {
                    Button {
                        model.copyToClipboard(item.formattedText)
                        show("Copied")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: item.formattedText)
                    Button(role: .destructive) {
                        model.deleteHistoryItem(item)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    /// "Keyboard · 3:11 PM · 14 words", and the Mac's name after it for a dictation a
    /// paired Mac processed.
    private func rowCaption(for item: YapDictationItem) -> String {
        let time = item.createdAt.formatted(date: .omitted, time: .shortened)
        var caption = "\(item.source.displayLabel) · \(time) · \(item.wordCount) words"
        if let mac = YapProcessedBy.macName(item.processedBy) {
            caption += " · \(mac)"
        }
        return caption
    }

    private func show(_ message: String) {
        toast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if toast == message {
                toast = nil
            }
        }
    }
}

/// The snippets, a tap away from the microphone: tap one to copy it, or go on to edit them.
struct DictateSnippetsSheet: View {
    /// Says "Copied" on the tab underneath.
    var onCopied: (String) -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.settings.activeSnippets.isEmpty {
                        Text("No snippets yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.settings.activeSnippets) { snippet in
                            Button {
                                model.copyToClipboard(snippet.expansion)
                                YapHaptics.light()
                                onCopied("Copied")
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(snippet.label)
                                        .foregroundStyle(YapTheme.textPrimary)
                                    Text("“\(snippet.trigger)”")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    Text(snippet.expansion)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .accessibilityHint("Copies the snippet")
                        }
                    }
                } footer: {
                    Text("Tap a snippet to copy it, or say its phrase while dictating.")
                }

                Section {
                    NavigationLink {
                        SnippetsSettingsView()
                    } label: {
                        YapRowLabel("Edit Snippets", systemImage: "square.and.pencil")
                    }
                    .accessibilityIdentifier("dictate_snippets_edit")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Snippets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(YapTheme.control)
        .toggleStyle(YapSwitchStyle())
    }
}

/// One dictation in full: all of its text, selectable, with Copy and Share.
struct DictationDetailView: View {
    let item: YapDictationItem

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var wasCleaned: Bool {
        !item.rawText.isEmpty && item.rawText != item.formattedText
    }

    var body: some View {
        List {
            Section {
                Text(item.formattedText)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("dictation_detail_text")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(details)
                    if let processed = YapProcessedBy.detail(item.processedBy) {
                        Label(processed, systemImage: YapProcessedBy.wasOnDevice(item.processedBy) ? "iphone" : "desktopcomputer")
                            .labelStyle(.titleAndIcon)
                            .accessibilityIdentifier("dictation_detail_processed_by")
                    }
                }
            }

            Section {
                Button {
                    model.copyToClipboard(item.formattedText)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .accessibilityIdentifier("dictation_detail_copy")

                ShareLink(item: item.formattedText) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }

            if wasCleaned {
                Section {
                    Text(item.rawText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } header: {
                    Text("As Spoken")
                } footer: {
                    Text("Fillers and restarts were cleaned up on \(YapProcessedBy.macName(item.processedBy) ?? "this iPhone").")
                }
            }

            Section {
                Button("Delete Dictation", role: .destructive) {
                    model.deleteHistoryItem(item)
                    dismiss()
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .navigationTitle("Dictation")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// "Keyboard · Today at 3:11 PM · 14 words".
    private var details: String {
        let when = item.createdAt.formatted(date: .abbreviated, time: .shortened)
        return "\(item.source.displayLabel) · \(when) · \(item.wordCount) words"
    }
}

/// The main dictate control: a clear Liquid Glass disc with a plain microphone. While
/// listening the glyph becomes the red stop square iOS uses for recording; the disc itself
/// never takes on a color.
struct YapDictateOrb: View {
    let isListening: Bool
    var diameter: CGFloat = 92

    var body: some View {
        ZStack {
            surface
            if isListening {
                RoundedRectangle(cornerRadius: diameter * 0.075, style: .continuous)
                    .fill(YapTheme.recording)
                    .frame(width: diameter * 0.3, height: diameter * 0.3)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                Image(systemName: "mic.fill")
                    .font(.system(size: diameter * 0.36, weight: .medium))
                    .foregroundStyle(YapTheme.textPrimary)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .animation(.snappy(duration: 0.2), value: isListening)
    }

    @ViewBuilder
    private var surface: some View {
        if #available(iOS 26.0, *) {
            Circle()
                .fill(Color(uiColor: .tertiarySystemFill))
                .glassEffect(.regular.interactive(), in: .circle)
        } else {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().strokeBorder(YapTheme.border.opacity(0.5), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        }
    }
}

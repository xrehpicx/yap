import SwiftUI
import YapCore

/// What is known about the moment: when and where, what was said around it, its caption, all of its
/// text, its page, its look and its place in Vibes. A sheet of the system's own, at half with the
/// picture whole above it, or over all of it.
///
/// It follows the pager. Of a locked moment that is not open it says only that.
struct YapMomentInspector: View {
    @ObservedObject var model: YapMediaViewerModel
    let clip: YapClipPlayback
    /// It was asked for from the words over the picture.
    let isAtWords: Bool

    @ObservedObject private var looks = YapLookSwitches.shared
    @State private var copied = false
    @State private var isSplittingReceipt = false

    private static let said = "said"

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 12) {
                    if let moment = model.moment, !model.isPrivacyLocked { content(moment) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 26)
                .padding(.bottom, 32)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .task {
                guard isAtWords, model.transcript != nil else { return }
                // Once the sheet has its height.
                try? await Task.sleep(for: .milliseconds(350))
                withAnimation(.easeOut(duration: 0.25)) {
                    scroller.scrollTo(model.transcript?.focusedID ?? Self.said, anchor: .center)
                }
            }
        }
        // What came of something that was done here. The page's own are under the sheet.
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                YapUndoDeletionPill(isInViewer: true) { model.undoDeletion() }
                if let notice = model.notice {
                    Text(notice)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 36)
                        .yapViewerGlass(in: Capsule(), isInteractive: false)
                        .transition(.opacity)
                        .accessibilityIdentifier("visual_detail_sheet_notice")
                }
            }
            .padding(.bottom, 20)
            .animation(.easeOut(duration: 0.18), value: model.notice)
        }
        .onChange(of: model.currentID) { _, _ in
            copied = false
            isSplittingReceipt = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual_detail_drawer")
    }

    @ViewBuilder
    private func content(_ moment: YapVisualMoment) -> some View {
        // Of a locked one too: it says nothing of what is in it.
        let leftovers = model.visual.photosLeftovers.filter { $0.momentID == moment.id }
        if !leftovers.isEmpty { leftoverCard(moment, leftovers) }
        if model.isOpen {
            if let reason = model.visual.hold.reason(moment.id) {
                heldCard(moment, reason)
            } else if isStuck(moment) {
                stuckCard
            }
            whenAndWhere(moment)
            // Not there at all when nothing was said. What was said about the photo is the caption,
            // under it, and never in it.
            if let transcript = model.transcript {
                YapSaidAroundCard(momentID: moment.id, transcript: transcript, clip: moment.isVideo ? clip : nil) { _ in
                    model.jump(toMeeting: transcript.meetingId)
                }
                .id(Self.said)
            }
            YapCaptionCard(model: model, momentID: moment.id)
            if moment.kind.readsText { textCard(moment) }
            if let page = moment.page, !moment.isRedacted, !moment.isLocked { pageCard(moment, page) }
            if let look = moment.look, let state = moment.lookState(looks.rules, words: model.words) {
                YapDrawerCard {
                    YapLookRow(
                        state: state,
                        options: YapLookBypass.options(
                            for: look, isDocument: moment.isDocument(words: model.words),
                            staysOffDocuments: looks.rules.staysOffDocuments
                        )
                    ) { model.visual.setLook(moment.id, YapLookBypass.choice(for: $0)) }
                }
            }
            // A day's cover is a picture: a clip is not offered as one, nor a photo behind a lock.
            if !moment.isVideo, !moment.isLocked { coverCard(moment) }
            actions(moment)
        } else {
            YapDrawerCard {
                Label(YapMomentAuthenticator.lockedLabel, systemImage: "lock.fill")
                    .foregroundStyle(.secondary)
                Button(action: model.unlock) {
                    Label("Unlock", systemImage: YapMomentAuthenticator.symbolName).modifier(YapDrawerKey())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: When and Where

    private func whenAndWhere(_ moment: YapVisualMoment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(moment.capturedAt.formatted(date: .omitted, time: .shortened))
                    .font(.title2.weight(.bold))
                Text(moment.capturedAt.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let sharedBy = moment.sharedBy {
                Label("From \(sharedBy)", systemImage: "person.crop.circle.badge.checkmark").font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("visual_detail_from")
            }
            Button { model.jump(toMeeting: moment.meetingId) } label: {
                HStack(spacing: 8) {
                    Image(systemName: moment.meetingId == nil ? "waveform" : "person.2.wave.2")
                        .foregroundStyle(.secondary)
                    Text(model.place).lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(moment.meetingId == nil ? "Shows it in Ambient" : "Opens the meeting")
            .accessibilityIdentifier("visual_detail_place")
            VibeFlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(facts(moment), id: \.self) { fact in
                    Text(fact)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                if moment.capturedWhileLocked {
                    HStack(spacing: 4) {
                        Image(systemName: YapLockedCaptureCopy.symbolName).imageScale(.small)
                        Text(YapLockedCaptureCopy.badge)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.1), in: Capsule())
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("visual_detail_footer")
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    /// What kind it is, whether it has sound, and whether the Mac has it.
    private func facts(_ moment: YapVisualMoment) -> [String] {
        var facts = [moment.displayLabel]
        if let video = moment.video {
            facts.append("\(video.durationLabel) · \(video.hasAudio ? "Sound" : "No sound")")
        }
        if moment.isRedacted { facts.append("Redacted") }
        if moment.isVideo || moment.isLocked {
            // A clip stays on this iPhone.
            facts.append("Kept on this iPhone")
        } else if model.app.sync.isPaired {
            let name = model.app.sync.state.macName ?? "your Mac"
            // One that is held says so in a card of its own.
            let isKept = model.visual.hold.reason(moment.id) != nil || isStuck(moment)
            facts.append(isKept ? "Not sent" : moment.isSyncedToMac ? "Saved on \(name)" : "Waiting to sync")
        }
        return facts
    }

    // MARK: Actions

    private func actions(_ moment: YapVisualMoment) -> some View {
        VStack(spacing: 0) {
            row("Save to Photos", "square.and.arrow.down", action: model.saveToPhotos)
            Divider().padding(.leading, 46)
            row("Lock with \(YapMomentAuthenticator.name)", "lock", action: model.toggleLock)
            if !moment.isVideo, !moment.isLocked {
                Divider().padding(.leading, 46)
                row("Redact…", "rectangle.fill.on.rectangle.angled.fill") { model.startRedacting(moment) }
            }
        }
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 22).foregroundStyle(.secondary)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func setFlattened(_ moment: YapVisualMoment, _ isFlat: Bool) {
        guard !model.visual.isLockedNow() else { return }
        model.visual.setFlattened(moment, isFlat)
    }

    // MARK: Cards

    /// The receipt this is a photo of, when there is a total to be read on it.
    private func receipt(_ moment: YapVisualMoment) -> YapReceipt? {
        YapReceiptLineReader.receipt(
            ocrText: model.words.ocrText, capturedAt: moment.capturedAt,
            currencyHint: Locale.current.currency?.identifier, gate: model.app.pureYapGate
        )
    }

    /// Photos has a copy from before the blocks or the lock, or may have.
    private func leftoverCard(_ moment: YapVisualMoment, _ leftovers: [YapPhotosLeftover]) -> some View {
        YapDrawerCard(YapPhotosLeftover.title(for: leftovers)) {
            Text(YapPhotosLeftover.message(for: leftovers))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_photos_leftover")
            Button {
                model.visual.forgetPhotosLeftovers(of: moment.id)
            } label: {
                Label("I Deleted It", systemImage: "checkmark.circle")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Stops showing this")
            .accessibilityIdentifier("visual_detail_photos_leftover_done")
        }
    }

    /// A photo that waits for the user's word, and the way to give it.
    private func heldCard(_ moment: YapVisualMoment, _ reason: YapCaptureHold.Reason) -> some View {
        YapDrawerCard("Kept on this iPhone") {
            Text(heldBecause(reason))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_held")
            Button {
                model.visual.sendAsItIs(moment.id)
                model.say("No longer held")
            } label: {
                Label("Stop Holding It", systemImage: "arrow.up.circle")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Lets it go where your photos go")
            .accessibilityIdentifier("visual_detail_stop_holding")
            if reason == .recordLost {
                Button {
                    model.visual.sendAllThatWereLostTrackOf()
                    model.say("No longer held")
                } label: {
                    Label("Stop Holding All of Them", systemImage: "arrow.up.circle")
                        .modifier(YapDrawerKey())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Lets every photo kept for this reason go where your photos go")
                .accessibilityIdentifier("visual_detail_stop_holding_all")
            }
        }
    }

    private func heldBecause(_ reason: YapCaptureHold.Reason) -> String {
        switch reason {
        case .lockFailed:
            return "It couldn't be locked, so it stays here until you say otherwise."
        case .interrupted:
            return "Yap closed while this was open, so it stays here until you say otherwise."
        case .recordLost:
            return "Yap lost track of which photos to keep here, so every photo that hadn't been sent stays until you say otherwise."
        }
    }

    /// Nothing goes anywhere now, this photo included: what is held could not be read or written.
    private func isStuck(_ moment: YapVisualMoment) -> Bool {
        model.visual.hold.isBlocked && moment.goesToMac && !moment.isSyncedToMac
    }

    private var stuckCard: some View {
        YapDrawerCard("Kept on this iPhone") {
            Text("Yap can't save which photos to keep here, so none are sent to your Mac or copied to Photos. This iPhone's storage may be full.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_stuck")
            Button {
                model.say(model.visual.keepHoldAgain() ? "Saved" : "Still can't be saved")
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("visual_detail_stuck_retry")
        }
    }

    /// Everything that was read, for VoiceOver and for a photo Live Text finds nothing in.
    private func textCard(_ moment: YapVisualMoment) -> some View {
        YapDrawerCard("All text") {
            if let text = model.words.ocrText {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("visual_detail_ocr")
                HStack(spacing: 8) {
                    Button { model.sendToKeyboard(text) } label: {
                        Label("Send to Keyboard", systemImage: "keyboard")
                            .modifier(YapDrawerKey())
                    }
                    .accessibilityIdentifier("visual_detail_send_to_keyboard")
                    Button {
                        model.copy(text)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .modifier(YapDrawerKey())
                    }
                    .accessibilityIdentifier("visual_detail_copy_ocr")
                }
                .buttonStyle(.plain)
                if let receipt = receipt(moment) {
                    Button {
                        isSplittingReceipt = true
                    } label: {
                        Label("Split Receipt", systemImage: "person.2")
                            .modifier(YapDrawerKey())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("visual_detail_split_receipt")
                    .sheet(isPresented: $isSplittingReceipt) {
                        YapReceiptSplitView(receipt: receipt).environmentObject(model.app)
                    }
                }
            } else if model.visual.readingIDs.contains(moment.id) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Reading text…")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(moment.isRedacted ? "No text outside the blocks." : "No text found in this photo.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Both pictures of a page are kept. This says which one the moment is.
    private func pageCard(_ moment: YapVisualMoment, _ page: YapVisualPage) -> some View {
        YapDrawerCard("Page") {
            Picker("Page", selection: Binding(
                get: { page.usesFlattened },
                set: { setFlattened(moment, $0) }
            )) {
                Text("Use flattened").tag(true)
                Text("Keep original").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("visual_detail_page_picker")
        }
    }

    private func coverCard(_ moment: YapVisualMoment) -> some View {
        YapDrawerCard {
            Toggle(isOn: Binding(
                get: { moment.useAsDayCover },
                set: { model.setCover($0) }
            )) {
                Label("Use as Vibes Cover", systemImage: "sparkles")
            }
            .accessibilityIdentifier("visual_detail_cover_toggle")
            // With "Real-Photo Day Covers" off the switch still keeps the choice, and
            // the line under it says that Vibes does not show it, and where to change
            // that.
            Text(YapPhotoCoverCopy.detailFooter(
                day: moment.capturedAt.formatted(.dateTime.weekday(.wide).month().day()),
                useRealPhotoDayCovers: model.app.settings.useRealPhotoDayCovers
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("visual_detail_cover_footer")
        }
    }
}

/// The caption, written where it is read. It is kept as the field is left, or with Done.
private struct YapCaptionCard: View {
    @ObservedObject var model: YapMediaViewerModel
    let momentID: UUID
    @State private var draft = ""
    /// The moment the draft is of: the pager may have turned since it was written.
    @State private var draftOf: UUID?
    @FocusState private var isWriting: Bool

    var body: some View {
        let isCaptioning = model.captioningID == momentID
        YapDrawerCard("Caption") {
            HStack(alignment: .bottom, spacing: 8) {
                if isCaptioning {
                    // What has been heard so far.
                    Text(model.captionPartial.isEmpty ? "Listening…" : model.captionPartial)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("visual_detail_caption_partial")
                } else {
                    TextField("Add a caption", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($isWriting)
                        .submitLabel(.done)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("visual_detail_caption")
                }
                // Say it: a short dictation that becomes the caption, on this iPhone.
                Button {
                    isWriting = false
                    if let moment = model.moment, !model.visual.isLockedNow() { model.visual.toggleVoiceCaption(for: moment) }
                } label: {
                    Image(systemName: isCaptioning ? "checkmark" : "mic")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(isCaptioning ? 0.28 : 0.12), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!isCaptioning && !model.visual.canRecordCaption)
                .accessibilityLabel(isCaptioning ? "Finish Voice Caption" : "Record Voice Caption")
                .accessibilityIdentifier("visual_detail_voice_caption")
            }
        }
        .onChange(of: draft) { _, text in
            // Return is Done: a caption is a line or two, and not a page.
            guard text.contains("\n") else { return }
            draft = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            isWriting = false
        }
        .onChange(of: isWriting) { _, isWriting in if !isWriting { keep() } }
        .onChange(of: Written(id: momentID, caption: model.words.caption), initial: true) { before, now in
            if before.id != now.id { keep() }
            guard !isWriting || before.id != now.id else { return }
            isWriting = false
            draftOf = now.id
            draft = now.caption ?? ""
        }
        .onDisappear(perform: keep)
    }

    private struct Written: Equatable {
        var id: UUID
        var caption: String?
    }

    private func keep() {
        guard let draftOf, draftOf == momentID else { return }
        model.setCaption(draft, of: draftOf)
    }
}

/// A key in the sheet.
private struct YapDrawerKey: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
    }
}

import AppKit
import SwiftUI

// MARK: - The viewer, drawn

/// A photo or clip edge to edge on black. The controls lie over it and leave when nothing is
/// happening; what was said around it stays beside it.
struct MediaViewerView: View {
    @ObservedObject var model: MediaViewerModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let railWidth: CGFloat = 292

    private var chrome: Bool { model.chromeVisible || model.draft != nil || model.phase == .locked }
    private var hasRail: Bool { MediaViewerRail.hasContent(model) }

    var body: some View {
        GeometryReader { geo in page(width: geo.size.width) }
            .ignoresSafeArea()
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: chrome)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.toast)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.railOpen)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(model.item.map { "\($0.kindLabel), \(MediaViewerToolbar.when($0.capturedAt))" } ?? "Photo")
    }

    private func page(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                stage
                if chrome {
                    VStack(spacing: 0) {
                        MediaViewerToolbar(model: model, hasRail: hasRail)
                            .onHover { model.setPointerOnChrome($0) }
                        Spacer(minLength: 0)
                        VStack(spacing: 8) {
                            if let clip = model.clip, let transcript = model.transcript {
                                MediaPhraseMarkers(clip: clip, transcript: transcript) { model.play($0) }
                            }
                            if model.draft != nil {
                                redactionHint
                            } else if model.strip.items.count > 1 {
                                MediaFilmstripBar(model: model)
                            }
                        }
                        .padding(.bottom, 12)
                        .onHover { model.setPointerOnChrome($0) }
                    }
                    .transition(.opacity)
                }
                if let toast = model.toast { toastView(toast).transition(.opacity) }
            }
            // The picture gives way to the rail, and never the other way round or off the edge.
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in if case .active = phase { model.noteActivity() } }

            if hasRail, model.railOpen {
                Rectangle().fill(Color.white.opacity(0.09)).frame(width: 0.5)
                MediaViewerRail(model: model).frame(width: min(Self.railWidth, width * 0.34))
            }
        }
    }

    // MARK: The picture

    @ViewBuilder
    private var stage: some View {
        switch model.phase {
        case .loading:
            ProgressView().controlSize(.small)
        case .failed:
            VStack(spacing: 6) {
                Image(systemName: "photo").font(.system(size: 24)).foregroundStyle(.tertiary)
                Text("This picture isn’t on this Mac any more.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        case .locked:
            locked
        case .ready:
            if let clip = model.clip {
                // The player's own controls stay clear of the strip, whether or not it is showing.
                MediaClipStage(clip: clip).padding(.bottom, model.strip.items.count > 1 ? 100 : 40)
            } else if let image = model.shownImage {
                MediaImageCanvas(
                    image: image, analysis: model.analysis, textRegions: model.textRegions, draft: model.draft,
                    mosaic: model.mosaic, delegate: model, onMake: { model.attach($0) })
                .id(model.item?.id)
                .accessibilityLabel(model.item.map { $0.caption.isEmpty ? $0.kindLabel : $0.caption } ?? "")
                .overlay(alignment: .top) {
                    if model.isPeeking {
                        Text("Original")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.black.opacity(0.72)))
                            .padding(.top, 52)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private var locked: some View {
        ZStack {
            if let image = model.image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            }
            VStack(spacing: 10) {
                Spacer()
                Text(MediaLockCopy.status(model.lockKey)).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(MediaLockCopy.detail(model.lockKey)).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                if model.lockKey != .none {
                    Button { model.unlock() } label: {
                        HStack(spacing: 6) {
                            if model.isBusy { ProgressView().controlSize(.mini) } else {
                                Image(systemName: model.lockKey == .touchID ? "touchid" : "key")
                            }
                            Text(MediaLockCopy.unlockTitle(model.lockKey))
                        }
                        .onOneLine()
                    }
                    .buttonStyle(MediaPillStyle(prominent: true))
                    .disabled(model.isBusy)
                }
            }
            .padding(.bottom, 128)
        }
    }

    private var redactionHint: some View {
        Text("Drag over anything private. It snaps to text and faces. Every copy you share shows a solid block.")
            .font(.system(size: 11.5))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
    }

    private func toastView(_ toast: MediaViewerModel.Toast) -> some View {
        Label(toast.text, systemImage: toast.symbol)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Capsule().fill(Color.black.opacity(0.78)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A clip, or a line saying it cannot be played.
private struct MediaClipStage: View {
    @ObservedObject var clip: MediaClipPlayback

    var body: some View {
        if clip.failed {
            Text("This clip can’t be played.").font(.system(size: 12)).foregroundStyle(.secondary)
        } else {
            MediaClipView(player: clip.player).accessibilityLabel("Clip")
        }
    }
}

// MARK: - Controls

/// A quiet button on dark: a pill with words, or a glyph.
struct MediaPillStyle: ButtonStyle {
    var prominent = false
    var active = false

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, style: self) }

    private struct Label: View {
        let configuration: Configuration
        let style: MediaPillStyle
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(style.active ? Palette.accent : .white.opacity(isEnabled ? 0.94 : 0.35))
                .padding(.horizontal, 10)
                .frame(minWidth: 28, minHeight: 28, maxHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(style.prominent ? (hovering ? 0.3 : 0.22) : (hovering && isEnabled ? 0.16 : 0.08))))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

struct MediaViewerToolbar: View {
    @ObservedObject var model: MediaViewerModel
    let hasRail: Bool
    @State private var shareAnchor = MediaShareAnchor.Holder()

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, MMM d · h:mm a"
        return formatter
    }()

    static func when(_ date: Date) -> String { formatter.string(from: date) }

    var body: some View {
        HStack(spacing: 7) {
            if let item = model.item {
                ViewThatFits(in: .horizontal) {
                    heading(item, kind: true, time: true)
                    heading(item, kind: true, time: false)
                    heading(item, kind: false, time: false)
                }
                if model.isUnlockedForNow {
                    Image(systemName: "lock.open").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.65))
                        .help("Unlocked while it is open here. It is still encrypted on this Mac.")
                        .accessibilityLabel("Unlocked while it is open here")
                }
            }
            Spacer(minLength: 10)
            if model.draft != nil { redacting } else { actions }
        }
        .foregroundStyle(.white)
        .frame(minHeight: 28)
        // Past the traffic lights.
        .padding(.leading, 84)
        .padding(.trailing, 12)
        .padding(.top, 9)
        .padding(.bottom, 26)
        .background(
            LinearGradient(colors: [.black.opacity(0.7), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .overlay { WindowDragArea() })
    }

    private func heading(_ item: MediaViewerItem, kind: Bool, time: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: item.symbol).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
            if kind { Text(item.kindLabel).onOneLine().font(.system(size: 12.5, weight: .semibold)) }
            if time {
                Text(Self.when(item.capturedAt)).onOneLine().font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
        .help(Self.when(item.capturedAt))
    }

    @ViewBuilder
    private var redacting: some View {
        Button { model.undoRedaction() } label: { Image(systemName: "arrow.uturn.backward") }
            .buttonStyle(MediaPillStyle())
            .disabled(model.draft?.canUndo != true)
            .help("Undo (⌘Z)")
            .accessibilityLabel("Undo")
        Button("Cancel") { model.cancelRedaction() }.buttonStyle(MediaPillStyle()).help("Leave without changing it (Esc)")
        Button("Done") { model.finishRedaction() }
            .buttonStyle(MediaPillStyle(prominent: true))
            .disabled(model.isBusy || model.draft?.hasChanges != true)
            .help("Cover these parts in every copy of this picture")
    }

    @ViewBuilder
    private var actions: some View {
        if model.phase == .ready {
            Button { model.insertOrCopy() } label: { Text(model.primaryTitle).lineLimit(1).truncationMode(.middle) }
                .buttonStyle(MediaPillStyle(prominent: true))
                .frame(maxWidth: 220)
                .fixedSize(horizontal: true, vertical: false)
                .onHover { if $0 { model.refreshVerdict() } }
                .help(
                    model.verdict.inserts(model.selectedText)
                        ? "Put the selected text where you were typing (Return)"
                        : model.selectedText.isEmpty
                            ? (model.graded == nil ? "Copy the picture (⌘C)" : "Copy the picture (⌘C), or the original (⌥⌘C)")
                            : "Copy the selected text (⌘C)")
            Button { shareAnchor.view.map(model.share(from:)) } label: { Image(systemName: "square.and.arrow.up") }
                .buttonStyle(MediaPillStyle())
                .background { MediaShareAnchor(holder: shareAnchor) }
                .disabled(!model.canShare)
                .help(model.canShare ? "Share" : "Remove the lock to share this clip")
                .accessibilityLabel("Share")
            Button { model.beginRedaction() } label: {
                Image(systemName: model.isRedacted ? "eye.slash.fill" : "eye.slash")
            }
            .buttonStyle(MediaPillStyle(active: model.isRedacted))
            .disabled(!model.canRedact)
            .help(redactHelp)
            .accessibilityLabel(model.isRedacted ? "Change redaction" : "Redact")
            if model.isUnlockedForNow {
                Button { model.lockAgain() } label: { Image(systemName: "lock.fill") }
                    .buttonStyle(MediaPillStyle())
                    .help("Lock it again now")
                    .accessibilityLabel("Lock again")
            } else {
                Button { model.lock() } label: { Image(systemName: "lock") }
                    .buttonStyle(MediaPillStyle())
                    .disabled(!model.canLock)
                    .help(MediaLockCopy.lockHelp(model.lockKey))
                    .accessibilityLabel(MediaLockCopy.lockHelp(model.lockKey))
            }
            more
        }
        if hasRail {
            Button { model.railOpen.toggle() } label: { Image(systemName: "sidebar.right") }
                .buttonStyle(MediaPillStyle(active: model.railOpen))
                .help(model.railOpen ? "Hide what was said" : "Show what was said")
                .accessibilityLabel(model.railOpen ? "Hide side rail" : "Show side rail")
        }
    }

    private var redactHelp: String {
        if model.clip != nil { return "Only pictures can be redacted" }
        if model.isUnlockedForNow { return "Remove the lock to redact this" }
        return model.isRedacted ? "Change what is covered" : "Cover something private"
    }

    private var more: some View {
        Menu {
            if model.graded != nil { Button("Copy Original") { model.copy(original: true) } }
            Button("Export…") { model.export() }
            if model.cardPicture != nil {
                Button("Glimpse…") { model.makeCard(.glimpse) }
                Button("Postcard…") { model.makeCard(.postcard) }
            }
            Button("Show in Finder") { model.revealInFinder() }.disabled(model.isUnlockedForNow)
            if model.clip == nil {
                Divider()
                Button("Zoom In") { model.zoom(by: 1.5) }
                Button("Zoom Out") { model.zoom(by: 1 / 1.5) }
                Button("Fit in Window") { model.resetZoom() }
            }
            if model.isUnlockedForNow {
                Divider()
                Button("Remove Lock") { model.removeLock() }
            } else if model.isRedacted {
                Divider()
                Button("Remove Redaction") { model.removeRedaction() }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(MediaPillStyle())
        .fixedSize()
        .disabled(model.isBusy)
        .help("More")
        .accessibilityLabel("More")
    }
}

/// The view the share sheet points at.
private struct MediaShareAnchor: NSViewRepresentable {
    final class Holder { weak var view: NSView? }
    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}

// MARK: - The day along the bottom

struct MediaFilmstripBar: View {
    @ObservedObject var model: MediaViewerModel
    static let size = CGSize(width: 62, height: 44)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 5) {
                    ForEach(model.strip.items) { item in frame(item).id(item.id) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .frame(maxWidth: CGFloat(model.strip.items.count) * (Self.size.width + 5) + 15)
            .frame(height: Self.size.height + 14)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.black.opacity(0.62)))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .padding(.horizontal, 14)
            .onAppear { proxy.scrollTo(model.strip.selectedID, anchor: .center) }
            .onChange(of: model.strip.selectedID) { _, id in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photos and clips that day")
    }

    private func frame(_ item: MediaViewerItem) -> some View {
        let selected = item.id == model.strip.selectedID
        return Button { model.select(item.id) } label: {
            Group {
                switch item.content {
                case .photo(let photo):
                    AmbientPhotoThumbnail(
                        photo: photo, width: Self.size.width, height: Self.size.height,
                        previewImage: model.previewImages[item.id])
                case .attachment(let attachment):
                    AmbientAttachmentThumbnail(
                        attachment: attachment, width: Self.size.width, height: Self.size.height,
                        privacy: model.store?.attachments.privacy ?? .open, previewImage: model.previewImages[item.id])
                }
            }
            .opacity(selected ? 1 : 0.62)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(selected ? Color.white : .clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(item.kindLabel) · \(AmbientFormat.time.string(from: item.capturedAt))")
        .accessibilityLabel("\(item.kindLabel) at \(AmbientFormat.time.string(from: item.capturedAt))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Where each phrase begins along a clip. Clicking one plays from it.
struct MediaPhraseMarkers: View {
    @ObservedObject var clip: MediaClipPlayback
    let transcript: MediaTranscriptContext
    let onPlay: (MediaTranscriptLine) -> Void

    var body: some View {
        let marks = MediaTranscriptWindow.markers(
            transcript.lines, clipStart: transcript.captureTime, duration: clip.duration)
        if !marks.isEmpty {
            let active = MediaTranscriptWindow.active(in: transcript.lines, at: transcript.captureTime + clip.time)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2)).frame(height: 3)
                    Capsule().fill(Color.white.opacity(0.55))
                        .frame(width: geo.size.width * min(1, max(0, clip.time / max(clip.duration, 0.01))), height: 3)
                    ForEach(marks, id: \.id) { mark in
                        if let line = transcript.lines.first(where: { $0.id == mark.id }) {
                            Button { onPlay(line) } label: {
                                Capsule().fill(mark.id == active ? Palette.accent : .white)
                                    .frame(width: 3, height: 11)
                                    .frame(width: 13, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(line.text)
                            .accessibilityLabel("Play from: \(line.text)")
                            .offset(x: geo.size.width * mark.fraction - 6.5)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 20)
            .padding(.horizontal, 24)
        }
    }
}

// MARK: - The side rail

/// Beside the picture: the user's own caption, what was said around it, and the words in it. The
/// three are never run together.
struct MediaViewerRail: View {
    @ObservedObject var model: MediaViewerModel
    @AppStorage("yap.mediaViewer.allTextOpen") private var allTextOpen = false

    @MainActor
    static func hasContent(_ model: MediaViewerModel) -> Bool {
        guard model.phase == .ready else { return false }
        return model.transcript != nil || !model.allText.isEmpty || !caption(model).isEmpty || model.lookState != nil
    }

    @MainActor
    private static func caption(_ model: MediaViewerModel) -> String { model.item?.caption ?? "" }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    let caption = Self.caption(model)
                    if !caption.isEmpty {
                        section("Your caption") {
                            Text(caption)
                                .font(.system(size: 13, weight: .medium))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let transcript = model.transcript {
                        section("Said around this") {
                            if let clip = model.clip {
                                MediaClipLines(model: model, clip: clip, transcript: transcript)
                            } else {
                                MediaLines(model: model, transcript: transcript, highlighted: transcript.closestID)
                            }
                        }
                    }
                    if !model.allText.isEmpty { allText }
                    if let state = model.lookState { MediaLookRow(state: state, options: model.lookOptions) { model.setLook($0) } }
                }
                .padding(.horizontal, 16)
                .padding(.top, 44)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.transcript?.closestID, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .foregroundStyle(.white)
        .background(Color(white: 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Beside the picture")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private var allText: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { allTextOpen.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold))
                        .rotationEffect(.degrees(allTextOpen ? 90 : 0))
                    Text("All text").font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("All text in the picture")
            .accessibilityValue(allTextOpen ? "Expanded" : "Collapsed")
            if allTextOpen {
                Text(model.allText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.86))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// `Look`, and how the photo is shown: its day, `Off · Document` or `Original`.
private struct MediaLookRow: View {
    let state: YapLookState
    let options: [YapLookState]
    let onPick: (YapLookState) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Look").onOneLine().font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Menu {
                Picker("Look", selection: Binding(get: { state }, set: { onPick($0) })) {
                    ForEach(options, id: \.self) { Text($0.label()).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(state.label()).font(.system(size: 12))
            }
            .menuStyle(.button)
            .buttonStyle(MediaPillStyle())
            .fixedSize()
        }
        .help("Press and hold the picture to see it as it was taken")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Look")
        .accessibilityValue(state.label())
    }
}

/// The lines around a clip, following it as it plays.
private struct MediaClipLines: View {
    let model: MediaViewerModel
    @ObservedObject var clip: MediaClipPlayback
    let transcript: MediaTranscriptContext

    var body: some View {
        let now = transcript.captureTime + clip.time
        MediaLines(
            model: model, transcript: transcript,
            highlighted: MediaTranscriptWindow.active(in: transcript.lines, at: now), now: now)
    }
}

private struct MediaLines: View {
    @ObservedObject var model: MediaViewerModel
    let transcript: MediaTranscriptContext
    let highlighted: String?
    /// The clip's time on the transcript's clock, to mark the word being said.
    var now: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(transcript.lines) { line in row(line).id(line.id) }
        }
    }

    private func row(_ line: MediaTranscriptLine) -> some View {
        let marked = line.id == highlighted, playing = line.id == model.playingLine
        return Button { model.play(line) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(line.speaker).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                    if playing { Image(systemName: "speaker.wave.2.fill").font(.system(size: 8.5)) }
                    Spacer(minLength: 4)
                    Text(offset(line)).onOneLine().font(.system(size: 10).monospacedDigit())
                }
                .foregroundStyle(playing ? Palette.accent : .white.opacity(0.55))
                words(line, marked: marked)
                    .font(.system(size: 12.5))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(marked ? 0.12 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -9)
        .help("Play from here")
        .contextMenu {
            Button("Open in Transcript") { model.openTranscript(at: line) }
            Button("Copy Line") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line.text, forType: .string)
            }
        }
        .accessibilityLabel("\(line.speaker): \(line.text)")
        .accessibilityHint("Plays from here")
        .accessibilityAddTraits(marked ? .isSelected : [])
    }

    private func words(_ line: MediaTranscriptLine, marked: Bool) -> Text {
        guard marked, let now, let word = MediaTranscriptWindow.activeWord(in: line, at: now) else {
            return Text(line.text).foregroundColor(.white.opacity(marked ? 1 : 0.78))
        }
        return line.words.enumerated().reduce(Text("")) { text, next in
            let gap = next.offset == 0 ? "" : " "
            return text + Text(gap + next.element.text.trimmingCharacters(in: .whitespaces))
                .foregroundColor(next.offset == word ? Palette.accent : .white)
        }
    }

    /// `−12s`, `now`, `+8s`: when it was said, seen from the picture.
    private func offset(_ line: MediaTranscriptLine) -> String {
        if line.start <= transcript.captureTime, transcript.captureTime <= line.end { return "now" }
        let seconds = Int((line.start - transcript.captureTime).rounded())
        return seconds < 0 ? "−\(-seconds)s" : "+\(seconds)s"
    }
}

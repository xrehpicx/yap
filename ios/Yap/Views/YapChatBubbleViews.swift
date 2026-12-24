import SwiftUI
import UIKit
import YapCore
import YapMesh

/// One message: words, a voice note, a photo, a moment, a part of a meeting, or what is left of one that is gone.
struct YapChatBubble: View {
    let message: YapMeshMessage
    let name: String
    let isFirst: Bool
    let isLast: Bool
    let maxWidth: CGFloat
    /// A quote led here.
    var isFlashing = false
    @ObservedObject var thread: YapChatThreadModel
    let chats: YapChatsModel
    @ObservedObject var player: YapChatPlayer
    let onOpen: (YapMeshMessage) -> Void
    let onQuote: (Data) -> Void

    @State private var isLong = false

    private var isMine: Bool { message.isMine }
    private var ink: Color { isMine ? YapChatPalette.mineText : YapEditorialPalette.ink }
    private var quiet: Color { isMine ? YapChatPalette.mineQuiet : YapChatPalette.theirsQuiet }
    private var shape: YapChatBubbleShape { YapChatBubbleShape(isMine: isMine, isFirst: isFirst, isLast: isLast) }

    var body: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
            if isFirst, !isMine, !message.authorName.isEmpty {
                Text(name).font(.yap(12, .semibold, relativeTo: .caption1, limit: 2)).foregroundStyle(.secondary).padding(.leading, 12)
            }
            content
                .foregroundStyle(ink)
                .background { background }
                .clipShape(shape)
                .overlay { if !isMine { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) } }
                .overlay { if isFlashing { shape.fill(YapEditorialPalette.accent.opacity(0.22)) } }
                .frame(maxWidth: maxWidth, alignment: isMine ? .trailing : .leading)
            if !message.reactions.isEmpty { reactions }
        }
        .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
    }

    @ViewBuilder private var background: some View {
        if case .removed = message.body { shape.fill(YapEditorialPalette.stage) } else {
            shape.fill(isMine ? YapChatPalette.mine : YapEditorialPalette.card)
        }
    }

    // MARK: What is in it

    @ViewBuilder private var content: some View {
        switch message.body {
        case .text(let text): padded { withFooter(text) }
        case .media(let media):
            switch media.attachment.kind {
            case .photo: photo(media)
            case .voice: padded { voice(media) }
            case .moment, .clip: padded { card(media) }
            case .video, .file, .meeting:
                padded {
                    YapChatFileCard(
                        message: message, media: media, name: name, width: maxWidth - 24, ink: ink, quiet: quiet, thread: thread, chats: chats,
                        onOpen: onOpen)
                    strip(media)
                }
                .frame(width: maxWidth)
            }
        case .removed(let why, let kind):
            padded { stub(YapMeshWords.stub(why, kind, isMine: isMine, name: name)) }
        case .event(let event): padded { stub(YapMeshWords.line(event, isMine: isMine, name: name)) }
        case .unsupported: padded { stub("Update Yap to see this.") }
        }
    }

    private func padded<Inner: View>(@ViewBuilder _ inner: () -> Inner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let quote = message.quote { quoted(quote) }
            inner()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The time stands on the last line where there is room for it: as much is kept free at the end of the words.
    private func withFooter(_ text: String) -> some View {
        (Text(text).font(.yap(16, relativeTo: .body, limit: 3.2))
            + Text("  \(footerText)\(isMine ? "      " : "")").font(footerFont).foregroundStyle(.clear))
            .fixedSize(horizontal: false, vertical: true)
            .overlay(alignment: .bottomTrailing) { footer }
    }

    private func stub(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text).font(.yap(15, relativeTo: .subheadline, limit: 3.2)).italic().foregroundStyle(YapChatPalette.theirsQuiet)
                .fixedSize(horizontal: false, vertical: true)
            Text(YapMeshWords.time(message.date)).font(footerFont).foregroundStyle(YapChatPalette.theirsQuiet)
        }
    }

    private var footerFont: Font { .yap(11, mono: true, relativeTo: .caption2, limit: 1.3) }
    private var footerText: String { (message.editedAt == nil ? "" : "edited ") + YapMeshWords.time(message.date) }

    private var footer: some View {
        HStack(spacing: 4) {
            Text(footerText).font(footerFont)
            if let state = message.state { YapChatStateGlyph(state: state) }
        }
        .foregroundStyle(quiet)
        .fixedSize()
    }

    private func quoteName(_ quote: YapMeshQuote) -> String { quote.authorName.isEmpty ? name : quote.authorName }

    private func quoted(_ quote: YapMeshQuote) -> some View {
        Button { onQuote(quote.id) } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(quote.isMine ? ink : thread.contact.tint).frame(width: 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(quote.isMine ? "You" : quoteName(quote)).font(.yap(13, .semibold, relativeTo: .footnote, limit: 2.6))
                    Text(quote.body.map { YapMeshWords.line($0, isMine: quote.isMine, name: quoteName(quote)).text } ?? "Message not available")
                        .font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(quiet).lineLimit(1)
                }
            }
            .padding(.vertical, 2)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Voice

    private func voice(_ media: YapMeshMedia) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            YapChatSoundBar(message: message, media: media, ink: ink, quiet: quiet, thread: thread, chats: chats, player: player)
            transcript(media)
            strip(media)
        }
        .frame(minWidth: min(maxWidth - 24, 220))
    }

    @ViewBuilder private func transcript(_ media: YapMeshMedia) -> some View {
        if let transcript = media.transcript, !transcript.lines.isEmpty {
            Button { withAnimation(.snappy(duration: 0.2)) { isLong.toggle() } } label: {
                lines(transcript, media).lineLimit(isLong ? nil : 2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if media.attachment.kind == .voice, !isMine, media.standing == .here {
            Button("Transcribe") { thread.transcribe(message) }
                .font(.yap(14, .medium, relativeTo: .subheadline, limit: 2.6)).yapChatTarget()
        }
    }

    /// Whoever has a name is named in front of what they said.
    private func lines(_ transcript: YapMeshAttachment.Transcript, _ media: YapMeshMedia) -> Text {
        let names = media.attachment.attribution.names, isTold = media.attachment.kind != .voice
        return transcript.lines.enumerated().reduce(Text("")) { text, line in
            let (index, line) = line, start = index == 0 ? Text("") : Text(isTold ? "\n" : " ")
            guard isTold, let voice = line.voice else { return text + start + Text(line.text) }
            let name = names.indices.contains(voice) && !names[voice].isEmpty ? names[voice] : "Voice \(voice + 1)"
            let tint = isMine ? ink : YapSpeakerPalette.others[voice % YapSpeakerPalette.others.count].textColor(scheme)
            return text + start + Text("\(name) ").fontWeight(.semibold).foregroundColor(tint) + Text(line.text)
        }
        .font(.yap(14, relativeTo: .subheadline, limit: 3))
    }

    @Environment(\.colorScheme) private var scheme

    // MARK: Moment and clip

    private func card(_ media: YapMeshMedia) -> some View {
        let from = media.attachment.attribution
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                YapEditorialCoverSleeve(
                    seed: "\(from.ownerID)-\(Int(from.time.timeIntervalSince1970))", style: .crispThumb,
                    glyph: YapMeshWords.symbol(media.attachment.kind))
                VStack(alignment: .leading, spacing: 2) {
                    Text(from.title.isEmpty ? YapMeshWords.moment(from.time) : from.title)
                        .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2.8)).lineLimit(2)
                    Text([
                        media.attachment.duration > 0 ? YapMeshWords.clock(media.attachment.duration) : nil,
                        from.voices > 0 ? "\(from.voices) voice\(from.voices == 1 ? "" : "s")" : nil
                    ].compactMap { $0 }.joined(separator: " · "))
                        .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.6)).foregroundStyle(quiet)
                }
                Spacer(minLength: 0)
            }
            if media.attachment.bytes > 0 {
                YapChatSoundBar(message: message, media: media, ink: ink, quiet: quiet, thread: thread, chats: chats, player: player)
            }
            transcript(media)
            if !media.caption.isEmpty { Text(media.caption).font(.yap(16, relativeTo: .body, limit: 3)).fixedSize(horizontal: false, vertical: true) }
            strip(media)
        }
        .frame(width: maxWidth - 24)
    }

    /// Whose it is, where it is from, how long it stays, and the time.
    @ViewBuilder private func strip(_ media: YapMeshMedia) -> some View {
        // Only what runs out has something to count down.
        if media.attachment.expires == nil { strip(media, now: Date()) } else {
            TimelineView(.everyMinute) { strip(media, now: $0.date) }
        }
    }

    private func strip(_ media: YapMeshMedia, now: Date) -> some View {
        let words = YapMeshWords.strip(media.attachment, isMine: isMine, name: name, now: now)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: 10) {
                Text(words).font(.yap(12, relativeTo: .caption1, limit: 2)).lineLimit(1)
                Spacer(minLength: 0)
                footer
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(words).font(.yap(12, relativeTo: .caption1, limit: 2)).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    footer
                }
            }
        }
        .foregroundStyle(quiet)
    }

    // MARK: Photo

    private func photo(_ media: YapMeshMedia) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let quote = message.quote { quoted(quote).padding(.horizontal, 12).padding(.top, 6) }
            Button { media.standing == .asks || isStopped(media) ? thread.attempt { try await $0.fetch(message.id) } : onOpen(message) } label: {
                YapChatPhoto(message: message, media: media, chats: chats, width: maxWidth)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 6) {
                if let progress = YapMeshWords.progress(media, name: name, isNear: chats.status.linked.contains(message.author)), !isMine {
                    Text(progress).font(.yap(12, relativeTo: .caption1, limit: 2)).foregroundStyle(quiet).accessibilityIdentifier("chat_file_progress")
                }
                if !media.caption.isEmpty {
                    Text(media.caption).font(.yap(16, relativeTo: .body, limit: 3)).fixedSize(horizontal: false, vertical: true)
                }
                if media.standing == .here, YapChatKeeper.mayKeep(message) != nil { YapChatAddToAmbient(message: message, name: name, thread: thread, chats: chats) }
                strip(media)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(width: maxWidth)
    }

    private func isStopped(_ media: YapMeshMedia) -> Bool {
        switch media.standing {
        case .paused, .noRoom: return true
        default: return false
        }
    }

    // MARK: Reactions

    private var reactions: some View {
        let groups = Dictionary(grouping: message.reactions, by: \.emoji).sorted { $0.key < $1.key }
        return HStack(spacing: 6) {
            ForEach(groups, id: \.key) { emoji, all in
                let isMine = all.contains(where: \.isMine)
                Button { thread.react(message, emoji) } label: {
                    HStack(spacing: 4) {
                        Text(emoji)
                        if all.count > 1 { Text("\(all.count)").font(.yap(12, .medium, mono: true, relativeTo: .caption1, limit: 1.6)) }
                    }
                    .font(.yap(15, relativeTo: .subheadline, limit: 2))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(YapEditorialPalette.card, in: Capsule())
                    .overlay { Capsule().strokeBorder(isMine ? YapEditorialPalette.ink : YapEditorialPalette.hairline, lineWidth: isMine ? 1 : 0.5) }
                    .yapChatTarget()
                }
                .buttonStyle(.plain)
            }
        }
        // The chips are lower than what a thumb hits.
        .padding(.vertical, -8)
        .padding(.horizontal, 4)
    }
}

/// Play, the waveform, how long it is, and a dot until it was heard.
struct YapChatSoundBar: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let ink: Color
    let quiet: Color
    let thread: YapChatThreadModel
    let chats: YapChatsModel
    @ObservedObject var player: YapChatPlayer

    private var isCurrent: Bool { player.current == message.id }
    private var isPlaying: Bool { isCurrent && player.isPlaying }
    private var seconds: TimeInterval { media.attachment.duration }

    var body: some View {
        HStack(spacing: 8) {
            Button { thread.press(message) } label: {
                Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).yapChatTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "Pause" : media.standing == .here ? "Play" : "Get It")
            .accessibilityIdentifier("chat_play")
            YapChatWaveform(bars: bars, progress: player.progress(of: message.id), filled: ink, rest: quiet.opacity(0.75))
                .frame(height: 28)
                .overlay { scrubber }
            if isPlaying {
                Button { player.nextRate() } label: {
                    Text(player.rate == 1.5 ? "1.5×" : "\(Int(player.rate))×")
                        .font(.yap(12, .semibold, mono: true, relativeTo: .caption1, limit: 1.3)).yapChatTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Speed")
                .accessibilityValue("\(player.rate.formatted()) times")
            } else {
                Text(YapMeshWords.clock(isCurrent ? player.position : seconds))
                    .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.3)).foregroundStyle(quiet).fixedSize()
            }
            if !media.isPlayed { Circle().fill(ink).frame(width: 7, height: 7).accessibilityLabel("Not played yet") }
        }
        .padding(.leading, -10)
        .frame(minHeight: 44)
    }

    private var bars: [UInt8] { media.attachment.waveform.isEmpty ? Array(repeating: 6, count: YapMeshWaveform.bars) : media.attachment.waveform }

    private var symbol: String {
        switch media.standing {
        case .here: return isPlaying ? "pause.fill" : "play.fill"
        case .asks, .paused, .noRoom: return "arrow.down.circle"
        case .coming, .waiting: return "clock"
        }
    }

    private var scrubber: some View {
        GeometryReader { place in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 6).onChanged { player.seek(message.id, to: $0.location.x / max(1, place.size.width)) })
        }
        .environment(\.layoutDirection, .leftToRight)
    }

}

/// One thing to VoiceOver, whatever is in it: read in one go, and with everything that can be done to it. What
/// can be heard plays on a double tap, and is wound with a swipe up or down.
struct YapChatSpoken: ViewModifier {
    let message: YapMeshMessage
    let name: String
    let thread: YapChatThreadModel
    @ObservedObject var player: YapChatPlayer
    let onOpen: (YapMeshMessage) -> Void

    private var attachment: YapMeshAttachment? { if case .media(let media) = message.body { return media.attachment } else { return nil } }

    func body(content: Content) -> some View {
        let one = content.accessibilityElement(children: .ignore).accessibilityLabel(YapMeshWords.spoken(message, name: name))
        if let attachment, attachment.kind == .photo || attachment.kind.isFile {
            one.accessibilityAddTraits(.isButton).accessibilityAction { onOpen(message) }
        } else if let attachment, attachment.bytes > 0 {
            one.accessibilityValue(
                player.current == message.id ? "\(YapMeshWords.clock(player.position)) of \(YapMeshWords.clock(attachment.duration))" : "")
                .accessibilityAction { thread.press(message) }
                .accessibilityAdjustableAction { thread.step(message, isForward: $0 == .increment) }
        } else { one }
    }
}

/// The photo in its bubble: the small picture from the message until the whole one is here.
private struct YapChatPhoto: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let chats: YapChatsModel
    let width: CGFloat
    @State private var picture: UIImage?

    private var ratio: CGFloat {
        let attachment = media.attachment
        guard attachment.width > 0, attachment.height > 0 else { return 1 }
        // Neither a ribbon nor a tower.
        return min(max(CGFloat(attachment.width) / CGFloat(attachment.height), 0.7), 2)
    }

    var body: some View {
        ZStack {
            YapEditorialPalette.stage
            if let image = picture ?? UIImage(data: media.attachment.thumbnail) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: width, height: width / ratio).clipped()
                    .blur(radius: picture == nil && media.standing != .here ? 6 : 0, opaque: true)
            }
            switch media.standing {
            case .here: EmptyView()
            case .coming(let part):
                ProgressView(value: part).progressViewStyle(.circular).padding(12).background(.regularMaterial, in: Circle())
            case .waiting: badge("clock")
            case .asks, .paused, .noRoom: badge("arrow.down")
            }
        }
        .frame(width: width, height: width / ratio)
        .contentShape(Rectangle())
        .task(id: media.standing == .here) {
            guard media.standing == .here, let media = chats.media else { return }
            picture = await media.picture(message, engine: chats.engine)
        }
    }

    private func badge(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(YapEditorialPalette.ink)
            .frame(width: 48, height: 48).background(.regularMaterial, in: Circle())
    }
}

/// A copy in this person's Ambient, with who it is from. There only when the sender allows it.
struct YapChatAddToAmbient: View {
    let message: YapMeshMessage
    let name: String
    let thread: YapChatThreadModel
    let chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var isWorking = false

    /// Asked of Ambient: deleted there, it can be added again.
    private var isKept: Bool { YapChatKeeper.mayKeep(message).map { YapChatKeeper.isInAmbient($0, visual.moments) } ?? false }

    var body: some View {
        Button {
            isWorking = true
            Task {
                do {
                    try await YapChatKeeper(app: model, chats: chats).addToAmbient(message, from: name)
                    YapHaptics.light()
                } catch { thread.show(YapMeshWords.problem(error)) }
                isWorking = false
            }
        } label: {
            Label(isKept ? "In My Ambient" : "Add to My Ambient", systemImage: isKept ? "checkmark" : "plus.rectangle.on.rectangle")
                .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 2.4)).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(isKept || isWorking).accessibilityIdentifier("chat_add_ambient")
    }
}

// MARK: - The whole photo

/// A photo from a chat on the whole screen. It is on loan: there is nothing here to save it, share it or pass it
/// on, whoever sent it. It goes with Privacy Lock, and when it is taken back while somebody looks at it.
struct YapChatPhotoViewer: View {
    let message: YapMeshMessage
    let name: String
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var picture: UIImage?
    @State private var pull: CGFloat = 0
    @State private var isZoomed = false
    @State private var showsWords = true

    private var media: YapMeshMedia? {
        guard case .media(let media)? = thread.messages.first(where: { $0.id == message.id })?.body else { return nil }
        return media
    }

    /// Asked of both: whichever hears of the lock first empties the page.
    private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group {
            if isLocked { YapChatsLockedView() } else {
                YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken) { picturePage }.ignoresSafeArea()
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!showsWords)
        .task(id: media?.standing == .here) {
            let read = await chats.media.picture(message, engine: chats.engine)
            if !isLocked { picture = read }
        }
        .onChange(of: isLocked, initial: true) { _, isLocked in
            guard isLocked else { return }
            picture = nil
            dismiss()
        }
        .onChange(of: media == nil) { _, isGone in if isGone { dismiss() } }
        .accessibilityAction(.escape) { dismiss() }
        .accessibilityIdentifier("chat_photo_viewer")
    }

    private var picturePage: some View {
        ZStack {
            Color.black.opacity(1 - min(0.5, abs(pull) / 500)).ignoresSafeArea()
            if let media, let image = picture ?? UIImage(data: media.attachment.thumbnail) {
                YapChatZoom(image: image, isZoomed: $isZoomed)
                    .offset(y: pull)
                    .ignoresSafeArea()
                    .onTapGesture { showsWords.toggle() }
                    .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged {
                        if !isZoomed, $0.translation.height > 0 { pull = $0.translation.height }
                    }.onEnded {
                        if !isZoomed, $0.translation.height > 120 { dismiss() } else { withAnimation(.snappy) { pull = 0 } }
                    })
                    .accessibilityLabel(YapMeshWords.strip(media.attachment, isMine: message.isMine, name: name))
                if showsWords { words(media) }
            }
        }
    }

    private func words(_ media: YapMeshMedia) -> some View {
        VStack(alignment: .leading) {
            Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).frame(width: 48, height: 48) }
                .yapChatGlass(in: Circle())
                .accessibilityLabel("Close")
                .accessibilityIdentifier("chat_photo_close")
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                if !media.caption.isEmpty { Text(media.caption).font(.yap(16, relativeTo: .body, limit: 2)).lineLimit(4) }
                Text(YapMeshWords.strip(media.attachment, isMine: message.isMine, name: name)).font(.yap(13, relativeTo: .footnote, limit: 2))
                if media.standing != .here { Text("The whole photo comes when you’re near each other.").font(.yap(13, relativeTo: .footnote, limit: 2)) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .yapChatGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), isInteractive: false)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct YapChatZoom: UIViewRepresentable {
    let image: UIImage
    @Binding var isZoomed: Bool

    final class Zoom: UIScrollView {
        let picture = UIImageView()
        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == 1, picture.frame.size != bounds.size {
                picture.frame = bounds
                contentSize = bounds.size
            }
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var isZoomed: Binding<Bool>
        init(_ isZoomed: Binding<Bool>) { self.isZoomed = isZoomed }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? Zoom)?.picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let isIn = scrollView.zoomScale > 1.01
            scrollView.isScrollEnabled = isIn
            if isZoomed.wrappedValue != isIn { isZoomed.wrappedValue = isIn }
        }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view as? Zoom else { return }
            if view.zoomScale > 1 { return view.setZoomScale(1, animated: true) }
            let place = tap.location(in: view.picture), size = CGSize(width: view.bounds.width / 2.5, height: view.bounds.height / 2.5)
            view.zoom(to: CGRect(origin: CGPoint(x: place.x - size.width / 2, y: place.y - size.height / 2), size: size), animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($isZoomed) }

    func makeUIView(context: Context) -> Zoom {
        let view = Zoom()
        view.delegate = context.coordinator
        view.maximumZoomScale = 5
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        view.picture.contentMode = .scaleAspectFit
        view.addSubview(view.picture)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped))
        tap.numberOfTapsRequired = 2
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: Zoom, context: Context) { if view.picture.image !== image { view.picture.image = image } }
}

import AppKit
import SwiftUI

/// Yours is ink, theirs is paper, and orange is only what is live and now.
enum ChatInk {
    static func mine(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(red: 0.227, green: 0.227, blue: 0.239) : Color(white: 0.071) }
    static func mineText(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(white: 0.96) : Color(red: 0.969, green: 0.953, blue: 0.918) }
    static func quiet(_ isMine: Bool, _ scheme: ColorScheme) -> Color {
        isMine ? Color(white: scheme == .dark ? 0.79 : 0.72) : Color(white: scheme == .dark ? 0.67 : 0.38)
    }
    static let ochre = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(red: 0.847, green: 0.690, blue: 0.416, alpha: 1)
            : NSColor(red: 0.604, green: 0.443, blue: 0.188, alpha: 1)
    })
    static let emoji: [(emoji: String, name: String)] = [
        ("❤️", "Heart"), ("👍", "Thumbs Up"), ("😂", "Laughing"), ("😮", "Surprised"), ("😢", "Sad"), ("🙏", "Thank You")
    ]
}

extension View {
    /// Liquid Glass where there is any. Before that, and with Reduce Transparency, a card with a hairline.
    func chatGlass<S: InsettableShape>(in shape: S) -> some View { modifier(ChatGlass(shape: shape)) }
}

private struct ChatGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if !reduceTransparency, #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            card(content)
        }
        #else
        card(content)
        #endif
    }

    private func card(_ content: Content) -> some View {
        content.background(shape.fill(Surface.card(scheme))).overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}

struct ChatStateGlyph: View {
    let state: YapMeshDeliveryState
    var body: some View {
        HStack(spacing: -4) {
            Image(systemName: YapMeshWords.state(state).symbol)
            if case .read = state { Image(systemName: "checkmark") }
        }
        .font(.system(size: 9, weight: .semibold))
        .help(YapMeshWords.state(state).word)
    }
}

struct ChatWaveform: View {
    let bars: [UInt8]
    let progress: Double
    let filled: Color
    let rest: Color

    var body: some View {
        Canvas { context, size in
            guard !bars.isEmpty else { return }
            let step = size.width / CGFloat(bars.count), width = max(1.5, step * 0.58)
            for (index, bar) in bars.enumerated() {
                let height = max(width, CGFloat(bar) / CGFloat(YapMeshWaveform.steps) * size.height)
                let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2, width: width, height: height)
                let isHeard = progress > 0 && Double(index) + 0.5 <= progress * Double(bars.count)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(isHeard ? filled : rest))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// One message on the Mac. There is nothing here to save or share what somebody else sent.
struct ChatBubble: View {
    let message: YapMeshMessage
    let name: String
    let isFirst: Bool
    let isLast: Bool
    let maxWidth: CGFloat
    @ObservedObject var thread: ChatThreadModel
    let model: ChatsModel
    @ObservedObject var player: ChatPlayer
    let onOpen: (YapMeshMessage) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var isLong = false

    private var isMine: Bool { message.isMine }
    private var ink: Color { isMine ? ChatInk.mineText(scheme) : Palette.ink(scheme) }
    private var quiet: Color { ChatInk.quiet(isMine, scheme) }

    private var shape: UnevenRoundedRectangle {
        let top: CGFloat = isFirst ? 14 : 5, bottom: CGFloat = isLast ? 14 : 5
        return UnevenRoundedRectangle(
            topLeadingRadius: isMine ? 14 : top, bottomLeadingRadius: isMine ? 14 : bottom,
            bottomTrailingRadius: isMine ? bottom : 14, topTrailingRadius: isMine ? top : 14, style: .continuous)
    }

    private var isRemoved: Bool { if case .removed = message.body { return true } else { return false } }

    var body: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
            if isFirst, !isMine, !message.authorName.isEmpty { Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 10) }
            content.foregroundStyle(ink)
                .background(shape.fill(isRemoved ? Surface.stage(scheme) : isMine ? ChatInk.mine(scheme) : Surface.card(scheme)))
                .clipShape(shape)
                .overlay { if !isMine { shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5) } }
                .frame(maxWidth: maxWidth, alignment: isMine ? .trailing : .leading)
            if !message.reactions.isEmpty { reactions }
        }
    }

    @ViewBuilder private var content: some View {
        switch message.body {
        case .text(let text):
            padded {
                (Text(text).font(.system(size: 13)) + Text("  \(footerText)\(isMine ? "     " : "")").font(footerFont).foregroundColor(.clear))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .overlay(alignment: .bottomTrailing) { footer }
            }
        case .media(let media):
            if media.attachment.kind == .photo { photo(media) } else if media.attachment.kind.isFile {
                padded {
                    ChatFileCard(message: message, media: media, name: name, ink: ink, quiet: quiet, thread: thread, model: model, onOpen: onOpen)
                    strip(media)
                }
                .frame(width: min(maxWidth, 310))
            } else { padded { sound(media) } }
        case .event(let event): padded { stub(YapMeshWords.line(event, isMine: isMine, name: name)) }
        case .removed(let why, let kind):
            padded { stub(YapMeshWords.stub(why, kind, isMine: isMine, name: name)) }
        case .unsupported: padded { stub("Update Yap to see this.") }
        }
    }

    private func stub(_ text: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Text(text).font(.system(size: 12.5)).italic()
            Text(YapMeshWords.time(message.date)).font(footerFont)
        }
        .foregroundStyle(ChatInk.quiet(false, scheme))
    }

    private func padded<Inner: View>(@ViewBuilder _ inner: () -> Inner) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let quote = message.quote { quoted(quote) }
            inner()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func other(_ quote: YapMeshQuote) -> String { quote.authorName.isEmpty ? name : quote.authorName }

    private func quoted(_ quote: YapMeshQuote) -> some View {
        HStack(spacing: 6) {
            Rectangle().fill(quote.isMine ? ink : YapperCard.tint(thread.contact.color)).frame(width: 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(quote.isMine ? "You" : other(quote)).font(.system(size: 11, weight: .semibold))
                Text(quote.body.map { YapMeshWords.line($0, isMine: quote.isMine, name: other(quote)).text } ?? "Message not available")
                    .font(.system(size: 11)).foregroundStyle(quiet).lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var footerFont: Font { .system(size: 10, design: .monospaced) }
    private var footerText: String { (message.editedAt == nil ? "" : "edited ") + YapMeshWords.time(message.date) }
    private var footer: some View {
        HStack(spacing: 3) {
            Text(footerText).font(footerFont)
            if let state = message.state { ChatStateGlyph(state: state) }
        }
        .foregroundStyle(quiet).fixedSize()
    }

    // MARK: Voice, moments and clips

    @ViewBuilder private func sound(_ media: YapMeshMedia) -> some View {
        let attachment = media.attachment, from = attachment.attribution
        VStack(alignment: .leading, spacing: 6) {
            if attachment.kind != .voice {
                HStack(spacing: 8) {
                    Image(systemName: YapMeshWords.symbol(attachment.kind)).font(.system(size: 13, weight: .medium)).frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(YapperCard.tint(thread.contact.color).opacity(0.28)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(from.title.isEmpty ? YapMeshWords.moment(from.time) : from.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                        Text("\(YapMeshWords.clock(attachment.duration)) · \(from.voices) voice\(from.voices == 1 ? "" : "s")")
                            .font(footerFont).foregroundStyle(quiet)
                    }
                }
            }
            if attachment.bytes > 0 { bar(media) }
            if let transcript = media.transcript, !transcript.lines.isEmpty {
                Button { isLong.toggle() } label: {
                    lines(transcript, media).font(.system(size: 12)).lineLimit(isLong ? nil : 2).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if attachment.kind == .voice, !isMine, media.standing == .here {
                Button("Transcribe") { thread.transcribe(message) }.buttonStyle(QuietButtonStyle())
            }
            if !media.caption.isEmpty { Text(media.caption).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) }
            strip(media)
        }
        .frame(width: min(maxWidth - 20, 290), alignment: .leading)
    }

    private func bar(_ media: YapMeshMedia) -> some View {
        let isCurrent = player.current == message.id
        return HStack(spacing: 7) {
            Button { thread.press(message) } label: {
                Image(systemName: media.standing == .here ? isCurrent && player.isPlaying ? "pause.fill" : "play.fill"
                    : media.standing == .asks ? "arrow.down.circle" : "clock")
                    .font(.system(size: 13, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ChatWaveform(
                bars: media.attachment.waveform.isEmpty ? Array(repeating: 6, count: YapMeshWaveform.bars) : media.attachment.waveform,
                progress: player.progress(of: message.id), filled: ink, rest: quiet.opacity(0.75))
                .frame(height: 22)
                .overlay {
                    GeometryReader { place in
                        Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged {
                            player.seek(message.id, to: $0.location.x / max(1, place.size.width))
                        })
                    }
                }
            if isCurrent, player.isPlaying {
                Button(player.rate == 1.5 ? "1.5×" : "\(Int(player.rate))×") { player.nextRate() }.buttonStyle(.plain).font(footerFont)
            } else { Text(YapMeshWords.clock(isCurrent ? player.position : media.attachment.duration)).font(footerFont).foregroundStyle(quiet) }
            if !media.isPlayed { Circle().fill(ink).frame(width: 6, height: 6) }
        }
    }

    private func lines(_ transcript: YapMeshAttachment.Transcript, _ media: YapMeshMedia) -> Text {
        let names = media.attachment.attribution.names, isTold = media.attachment.kind != .voice
        return transcript.lines.enumerated().reduce(Text("")) { text, one in
            let start = Text(one.offset == 0 ? "" : isTold ? "\n" : " ")
            guard isTold, let voice = one.element.voice else { return text + start + Text(one.element.text) }
            let name = names.indices.contains(voice) && !names[voice].isEmpty ? names[voice] : "Voice \(voice + 1)"
            return text + start + Text("\(name) ").fontWeight(.semibold) + Text(one.element.text)
        }
    }

    @ViewBuilder private func strip(_ media: YapMeshMedia) -> some View {
        // Only what runs out has something to count down.
        if media.attachment.expires == nil { strip(media, now: Date()) } else {
            TimelineView(.everyMinute) { strip(media, now: $0.date) }
        }
    }

    private func strip(_ media: YapMeshMedia, now: Date) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Text(YapMeshWords.strip(media.attachment, isMine: isMine, name: name, now: now))
                .font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            footer
        }
        .foregroundStyle(quiet)
    }

    // MARK: Photo

    private func photo(_ media: YapMeshMedia) -> some View {
        let attachment = media.attachment
        let ratio = attachment.width > 0 && attachment.height > 0 ? min(max(CGFloat(attachment.width) / CGFloat(attachment.height), 0.7), 2) : 1
        let width = min(maxWidth, 300)
        return VStack(alignment: .leading, spacing: 0) {
            if let quote = message.quote { quoted(quote).padding(.horizontal, 10).padding(.top, 6) }
            Button { media.standing == .asks ? thread.attempt { try await $0.fetch(message.id) } : onOpen(message) } label: {
                ChatPicture(message: message, media: media, model: model).frame(width: width, height: width / ratio).clipped().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 5) {
                if !media.caption.isEmpty { Text(media.caption).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) }
                if media.standing == .here, MeshKeeper.mayKeep(message) != nil {
                    HStack(spacing: 6) {
                        Button("Add to My Ambient") { model.addToAmbient(message, from: name) }
                        Button("Download…") { model.download(message) }
                    }
                    .buttonStyle(QuietButtonStyle())
                }
                strip(media)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .frame(width: width)
    }

    private var reactions: some View {
        HStack(spacing: 4) {
            ForEach(Dictionary(grouping: message.reactions, by: \.emoji).sorted { $0.key < $1.key }, id: \.key) { emoji, all in
                Button { thread.react(message, emoji) } label: {
                    Text(all.count > 1 ? "\(emoji) \(all.count)" : emoji).font(.system(size: 12)).padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Surface.card(scheme)))
                        .overlay(Capsule().strokeBorder(all.contains(where: \.isMine) ? Palette.ink(scheme) : Surface.hairline(scheme), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
    }
}

/// The small picture from the message until the whole one is here.
struct ChatPicture: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let model: ChatsModel
    var isWhole = false
    @State private var picture: NSImage?

    var body: some View {
        ZStack {
            Color.primary.opacity(isWhole ? 0 : 0.05)
            if let image = picture ?? NSImage(data: media.attachment.thumbnail) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: isWhole ? .fit : .fill)
                    .blur(radius: picture == nil && media.standing != .here ? 5 : 0)
            }
            if media.standing != .here {
                Image(systemName: media.standing == .asks ? "arrow.down" : "clock").font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34).background(.regularMaterial, in: Circle())
            }
        }
        .task(id: media.standing == .here) { if media.standing == .here { picture = await model.picture(message) } }
    }
}

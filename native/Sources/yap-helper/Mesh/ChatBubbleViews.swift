import AppKit
import SwiftUI

/// Yours is ink, theirs is paper, and orange is what is live and now, and the two ticks of a message that was read.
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
    /// Times, lengths and counts: the face of everything else, with figures that are all as wide as each other. The
    /// codes that two people compare keep the typewriter face.
    static let figures = Font.system(size: ChatStateGlyph.size).monospacedDigit()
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

/// As wide as what is in it, and never wider than `maxWidth`. A frame with a largest width takes all of it: the two
/// buttons beside "helo" would stand a hand away from it.
struct ChatHug: Layout {
    let maxWidth: CGFloat

    private func offer(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(offer(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: offer(ProposedViewSize(bounds.size)))
    }
}

/// A bubble as Messages draws it: round all the way, and the last of those that one person sent one after the other
/// has a tail at the foot, on the sender's side. The tail is drawn beyond its frame, so every bubble of a burst
/// stands on the same line, with or without one.
struct ChatBubbleShape: InsettableShape {
    let isMine: Bool
    let isLast: Bool
    var inset: CGFloat = 0

    static let radius: CGFloat = 15
    static let tail: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: inset, dy: inset)
        let radius = min(Self.radius - inset, box.height / 2, box.width / 2)
        guard isLast, box.height >= 24 else { return Path(roundedRect: box, cornerRadius: radius, style: .continuous) }
        // Drawn for a tail at the right, and turned over for one at the left.
        let (w, h) = (box.width, box.height), tail = Self.tail
        var path = Path()
        path.move(to: CGPoint(x: radius, y: 0))
        path.addLine(to: CGPoint(x: w - radius, y: 0))
        path.addArc(tangent1End: CGPoint(x: w, y: 0), tangent2End: CGPoint(x: w, y: radius), radius: radius)
        path.addLine(to: CGPoint(x: w, y: h - 9))
        // Down the side, out to the tip, and back under the bubble.
        path.addCurve(to: CGPoint(x: w + tail, y: h), control1: CGPoint(x: w, y: h - 3.5), control2: CGPoint(x: w + tail * 0.4, y: h - 0.5))
        path.addCurve(to: CGPoint(x: w - 7.5, y: h - 3), control1: CGPoint(x: w - 1, y: h + 0.3), control2: CGPoint(x: w - 4.5, y: h - 1))
        path.addCurve(to: CGPoint(x: w - radius - 2, y: h), control1: CGPoint(x: w - 10, y: h - 1), control2: CGPoint(x: w - radius + 2, y: h))
        path.addLine(to: CGPoint(x: radius, y: h))
        path.addArc(tangent1End: CGPoint(x: 0, y: h), tangent2End: CGPoint(x: 0, y: h - radius), radius: radius)
        path.addLine(to: CGPoint(x: 0, y: radius))
        path.addArc(tangent1End: CGPoint(x: 0, y: 0), tangent2End: CGPoint(x: radius, y: 0), radius: radius)
        path.closeSubpath()
        let turned = isMine ? CGAffineTransform.identity : CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -w, y: 0)
        return path.applying(turned.concatenating(CGAffineTransform(translationX: box.minX, y: box.minY)))
    }

    func inset(by amount: CGFloat) -> ChatBubbleShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}

/// The clock, the tick or the two ticks of `YapMeshTicks`, as high as `rect` and drawn from its leading edge.
struct ChatTicks: Shape {
    let state: YapMeshDeliveryState

    func path(in rect: CGRect) -> Path {
        let unit = rect.height / YapMeshTicks.height
        func place(_ point: YapMeshTicks.Point) -> CGPoint { CGPoint(x: rect.minX + point.x * unit, y: rect.minY + point.y * unit) }
        var path = Path()
        if let face = YapMeshTicks.circle(state) {
            let middle = place(face.center), radius = face.radius * unit
            path.addEllipse(in: CGRect(x: middle.x - radius, y: middle.y - radius, width: radius * 2, height: radius * 2))
        }
        for line in YapMeshTicks.lines(state) { path.addLines(line.map(place)) }
        return path
    }
}

/// Waiting, delivered, read or not sent: told by its shape. Two ticks are orange as well, which is never the only sign.
/// It is as wide for each of them, so the time beside it stays where it is.
struct ChatStateGlyph: View {
    let state: YapMeshDeliveryState
    /// Beside the time of a message. Otherwise in a row of the list, on the window, where the orange of a bubble is
    /// under 3 to 1 in Light.
    var isInBubble = false
    /// What the pointer is told over it, when a click does something.
    var hint: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    /// Of the time beside it.
    static let size: CGFloat = 10.5

    private var read: Color {
        if contrast == .increased { return isInBubble ? ChatInk.mineText(scheme) : Palette.ink(scheme) }
        return isInBubble || scheme == .dark ? Palette.accent : Color(red: 0.831, green: 0.275, blue: 0.055)
    }

    var body: some View {
        let unit = Self.size / YapMeshTicks.height, line = StrokeStyle(lineWidth: YapMeshTicks.stroke * unit, lineCap: .round, lineJoin: .round)
        Group {
            switch state {
            case .notSent: Image(systemName: YapMeshWords.state(state).symbol).font(.system(size: Self.size, weight: .semibold)).foregroundStyle(ChatInk.ochre)
            case .read: ChatTicks(state: state).stroke(read, style: line)
            default: ChatTicks(state: state).stroke(style: line)
            }
        }
        .frame(width: YapMeshTicks.width * unit, height: Self.size)
        .help(hint ?? YapMeshWords.state(state).word)
        .accessibilityElement()
        .accessibilityLabel(YapMeshWords.state(state).word)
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

/// What a bubble does when it is pressed, and whom it asks. Nothing of it is looked at to tell whether the bubble is
/// to be drawn again: none of them is observed here.
struct ChatBubbleDoing {
    let thread: ChatThreadModel
    let model: ChatsModel
    let player: ChatPlayer
    var open: (YapMeshMessage) -> Void = { _ in }
}

/// One message on the Mac. There is nothing here to save or share what somebody else sent.
///
/// It is what it is given, and is drawn again only when that is something else: not with a key in the field, and not
/// ten times a second while a note plays.
struct ChatBubble: View, Equatable {
    let message: YapMeshMessage
    let name: String
    let isFirst: Bool
    let isLast: Bool
    let maxWidth: CGFloat
    /// The colour of whoever the chat is with, beside what of theirs is quoted.
    let tint: Color
    /// Whoever sent it is in reach.
    var isNear = false
    let doing: ChatBubbleDoing
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLong = false
    /// It has been on the page for a moment: a reaction that comes now is new.
    @State private var isSettled = false

    static func == (a: ChatBubble, b: ChatBubble) -> Bool {
        a.message == b.message && a.name == b.name && a.isFirst == b.isFirst && a.isLast == b.isLast && a.maxWidth == b.maxWidth
            && a.tint == b.tint && a.isNear == b.isNear
    }

    private var thread: ChatThreadModel { doing.thread }
    private var model: ChatsModel { doing.model }
    private var isMine: Bool { message.isMine }
    private var ink: Color { isMine ? ChatInk.mineText(scheme) : Palette.ink(scheme) }
    private var quiet: Color { ChatInk.quiet(isMine, scheme) }

    private var shape: ChatBubbleShape { ChatBubbleShape(isMine: isMine, isLast: isLast) }

    private var isRemoved: Bool { if case .removed = message.body { return true } else { return false } }

    var body: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
            if isFirst, !isMine, !message.authorName.isEmpty { Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 10) }
            ChatHug(maxWidth: maxWidth) {
                content.foregroundStyle(ink)
                    .background(shape.fill(isRemoved ? Surface.stage(scheme) : isMine ? ChatInk.mine(scheme) : Surface.card(scheme)))
                    .clipShape(shape)
                    .overlay { if !isMine { shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5) } }
            }
            if !message.reactions.isEmpty { reactions }
        }
        .onAppear { DispatchQueue.main.async { isSettled = true } }
    }

    @ViewBuilder private var content: some View {
        switch message.body {
        case .text(let text):
            padded {
                // As much is kept free at the end of the words as the time takes, in its own face. Two em for the
                // mark and what is between them: an em is as wide as that face is high, and the mark is 1.6 of them.
                (Text(text).font(.system(size: 13)) + Text("  \(footerText)\(message.state == nil ? "" : "\u{2003}\u{2003}")").font(footerFont).foregroundColor(.clear))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .overlay(alignment: .bottomTrailing) { footer }
            }
        case .media(let media):
            if media.attachment.kind == .photo { photo(media) } else if media.attachment.kind.isFile {
                padded {
                    ChatFileCard(message: message, media: media, name: name, ink: ink, quiet: quiet, thread: thread, model: model, onOpen: doing.open)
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
        .padding(.horizontal, 11).padding(.vertical, 6)
    }

    private func other(_ quote: YapMeshQuote) -> String { quote.authorName.isEmpty ? name : quote.authorName }

    private func quoted(_ quote: YapMeshQuote) -> some View {
        HStack(spacing: 6) {
            Rectangle().fill(quote.isMine ? ink : tint).frame(width: 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(quote.isMine ? "You" : other(quote)).font(.system(size: 11, weight: .semibold))
                Text(quote.body.map { YapMeshWords.line($0, isMine: quote.isMine, name: other(quote)).text } ?? "Message not available")
                    .font(.system(size: 11)).foregroundStyle(quiet).lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The face of everything else, with figures that are all as wide as each other.
    private var footerFont: Font { ChatInk.figures }
    private var footerText: String { (message.editedAt == nil ? "" : "edited ") + YapMeshWords.time(message.date) }
    private var footer: some View {
        HStack(spacing: 3) {
            Text(footerText).font(footerFont)
            if let state = message.state {
                if case .notSent = state {
                    // A click says why, and puts the words back into the field to go again.
                    Button { thread.again(message, name: name) } label: {
                        ChatStateGlyph(state: state, isInBubble: true, hint: "Not sent. Click to see why.").padding(5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(-5)
                    .accessibilityHint("Says why, and puts it back in the field")
                } else { ChatStateGlyph(state: state, isInBubble: true) }
            }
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
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.28)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(from.title.isEmpty ? YapMeshWords.moment(from.time) : from.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                        Text("\(YapMeshWords.clock(attachment.duration)) · \(from.voices) voice\(from.voices == 1 ? "" : "s")")
                            .font(footerFont).foregroundStyle(quiet)
                    }
                }
            }
            if attachment.bytes > 0 { ChatSoundBar(message: message, media: media, ink: ink, quiet: quiet, thread: thread, player: doing.player) }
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
            Button { media.standing == .asks ? thread.attempt { try await $0.fetch(message.id) } : doing.open(message) } label: {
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
                ChatReactionChip(emoji: emoji, count: all.count, isMine: all.contains(where: \.isMine), isNew: isSettled) { thread.react(message, emoji) }
            }
        }
        .padding(.horizontal, 4)
    }
}

/// One reaction and how many gave it. It pops when it comes, and when another one gives or takes it.
private struct ChatReactionChip: View {
    let emoji: String
    let count: Int
    let isMine: Bool
    /// It came to a message that was on the page already, and not with it.
    let isNew: Bool
    let press: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pops = 0

    var body: some View {
        Button(action: press) {
            Text(count > 1 ? "\(emoji) \(count)" : emoji).font(.system(size: 12).monospacedDigit()).padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Surface.card(scheme)))
                .overlay(Capsule().strokeBorder(isMine ? Palette.ink(scheme) : Surface.hairline(scheme), lineWidth: 0.75))
                .phaseAnimator([false, true], trigger: "\(count)\(isMine)\(pops)") { chip, isBig in
                    chip.scaleEffect(isBig && !reduceMotion ? 1.25 : 1)
                } animation: { _ in .spring(duration: 0.25, bounce: 0.45) }
        }
        .buttonStyle(.plain)
        .onAppear { if isNew { pops += 1 } }
    }
}

/// Draws again with every tenth of a second of what plays. Whatever does not play is given a clock that stands still.
struct ChatPlayhead<Content: View>: View {
    @ObservedObject var clock: ChatPlayerClock
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Play, the waveform, how long it is, and a dot until it was heard.
struct ChatSoundBar: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let ink: Color
    let quiet: Color
    let thread: ChatThreadModel
    /// Which one plays, whether it does, and how fast: each changes with a click. How far it is, is the clock's.
    @ObservedObject var player: ChatPlayer

    var body: some View {
        let isCurrent = player.current == message.id
        return HStack(spacing: 7) {
            Button { thread.press(message) } label: {
                Image(systemName: media.standing == .here ? isCurrent && player.isPlaying ? "pause.fill" : "play.fill"
                    : media.standing == .asks ? "arrow.down.circle" : "clock")
                    .font(.system(size: 13, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ChatPlayhead(clock: player.clock(of: message.id)) {
                ChatWaveform(
                    bars: media.attachment.waveform.isEmpty ? Array(repeating: 6, count: YapMeshWaveform.bars) : media.attachment.waveform,
                    progress: player.progress(of: message.id), filled: ink, rest: quiet.opacity(0.75))
            }
            .frame(height: 22)
            .overlay {
                GeometryReader { place in
                    Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged {
                        player.seek(message.id, to: $0.location.x / max(1, place.size.width))
                    })
                }
            }
            if isCurrent, player.isPlaying {
                Button(player.rate == 1.5 ? "1.5×" : "\(Int(player.rate))×") { player.nextRate() }.buttonStyle(.plain).font(ChatInk.figures)
            } else {
                ChatPlayhead(clock: player.clock(of: message.id)) {
                    Text(YapMeshWords.clock(isCurrent ? player.position : media.attachment.duration)).font(ChatInk.figures).foregroundStyle(quiet)
                }
            }
            if !media.isPlayed { Circle().fill(ink).frame(width: 6, height: 6) }
        }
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

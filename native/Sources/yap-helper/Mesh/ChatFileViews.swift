import AppKit
import AVKit
import Quartz
import SwiftUI

/// How much of a file is here, as a ring that is also the button for it.
struct ChatTransferRing: View {
    let standing: YapMeshMedia.Standing
    let ink: Color
    var size: CGFloat = 26

    private var part: Double {
        switch standing {
        case .here: return 1
        case .coming(let part), .paused(let part): return part
        default: return 0
        }
    }

    private var symbol: String {
        switch standing {
        case .here: return "checkmark"
        case .coming, .waiting: return "pause.fill"
        case .paused, .asks: return "arrow.down"
        case .noRoom: return "exclamationmark"
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(ink.opacity(0.2), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(part, 0.001)).stroke(ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
            Image(systemName: symbol).font(.system(size: size * 0.36, weight: .bold))
        }
        .foregroundStyle(ink).frame(width: size, height: size).contentShape(Circle())
    }
}

/// A video, a file or a meeting in its bubble.
struct ChatFileCard: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let name: String
    let ink: Color
    let quiet: Color
    /// Asked, and not listened to: a key in the field is nothing to draw a file again for.
    let thread: ChatThreadModel
    let model: ChatsModel
    let onOpen: (YapMeshMessage) -> Void
    @State private var saved: (id: String, isSaved: Bool, hasSound: Bool)?
    /// `ChatsModel.keptRevision`, as this card last heard of it. The bubble around it is drawn again for nothing but
    /// its message, so what was kept since is listened for here, and only that.
    @State private var kept = 0

    private var attachment: YapMeshAttachment { media.attachment }
    private var isNear: Bool { message.isMine || model.desk.status.linked.contains(message.author) }
    private var hasSound: Bool { attachment.bytes > attachment.headBytes }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Group {
                    if let image = NSImage(data: attachment.thumbnail) { Image(nsImage: image).resizable().scaledToFill() } else {
                        Image(systemName: YapMeshWords.symbol(attachment.kind)).font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ink.opacity(0.1))
                    }
                }
                .frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(2).truncationMode(.middle)
                    Text(detail).font(ChatInk.figures).foregroundStyle(quiet)
                }
                Spacer(minLength: 0)
                if media.standing != .here {
                    Button(action: press) { ChatTransferRing(standing: media.standing, ink: ink) }.buttonStyle(.plain).accessibilityLabel(ringLabel).help(ringLabel)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if media.standing == .here || attachment.kind == .meeting { onOpen(message) } else { press() } }
            if let progress = YapMeshWords.progress(media, name: name, isNear: isNear) {
                Text(progress).font(.system(size: 10.5)).foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
            }
            if !media.caption.isEmpty { Text(media.caption).font(.system(size: 12)).lineLimit(4).fixedSize(horizontal: false, vertical: true) }
            // To wait for it is no copy: also what is only lent can be looked at in Yap once it is here.
            let mayKeep = MeshKeeper.mayKeep(message) != nil, mayWait = media.standing == .asks && message.canWaitForSender(isNear: isNear)
            if mayKeep || mayWait {
                HStack(spacing: 6) {
                    if !mayKeep { EmptyView() } else if attachment.kind == .meeting {
                        let isDone = saved.map { $0.isSaved && ($0.hasSound || !hasSound || media.standing != .here) } ?? false
                        Button(saved?.isSaved == true ? isDone ? "In My Meetings" : "Add Its Audio" : "Save to My Meetings") { model.saveMeeting(message, from: name) }
                            .disabled(isDone || saved == nil)
                    } else if media.standing == .here { Button("Download…") { model.download(message) } }
                    if mayWait { Button("Get It When Nearby") { thread.attempt { try await $0.fetch(message.id) } } }
                }
                .buttonStyle(QuietButtonStyle())
            }
        }
        .onReceive(model.$keptRevision.dropFirst()) { if $0 != kept { kept = $0 } }
        .task(id: "\(media.standing == .here)-\(kept)") { saved = attachment.kind == .meeting ? await model.keeper.saved(message) : nil }
    }

    private var title: String {
        attachment.kind == .meeting ? attachment.attribution.title.isEmpty ? "Meeting" : attachment.attribution.title
            : attachment.name.isEmpty ? attachment.kind == .video ? "Video" : "File" : attachment.name
    }

    private var detail: String {
        switch attachment.kind {
        case .meeting:
            return [YapMeshWords.moment(attachment.attribution.time), YapMeshWords.clock(attachment.duration), hasSound ? "with audio" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        case .video: return "\(YapMeshWords.clock(attachment.duration)) · \(YapMeshWords.bytes(Int64(attachment.bytes)))"
        default: return YapMeshWords.bytes(Int64(attachment.bytes))
        }
    }

    private var ringLabel: String {
        switch media.standing {
        case .coming, .waiting: return "Pause"
        case .paused: return "Resume"
        default: return "Get It"
        }
    }

    private func press() {
        let id = message.id
        switch media.standing {
        case .coming, .waiting: thread.attempt { try await $0.pause(id) }
        case .paused, .asks, .noRoom: thread.attempt { try await $0.fetch(id) }
        case .here: onOpen(message)
        }
    }
}

/// Over the chat: what was opened goes when this does, and with the lock.
struct ChatFileViewer: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let name: String
    let model: ChatsModel
    let close: () -> Void
    @State private var url: URL?
    @State private var meeting: YapMeshMeeting?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(media.attachment.kind == .meeting ? media.attachment.attribution.title : media.attachment.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer()
                Button("Done", action: close).buttonStyle(QuietButtonStyle())
            }
            .padding(.horizontal, 14).frame(height: 44)
            Divider()
            if let meeting { words(meeting) } else if let url {
                if media.attachment.kind == .video { ChatFilm(url: url) } else { ChatQuickLook(url: url) }
            } else if let problem { YapperHint(problem).frame(maxWidth: .infinity, maxHeight: .infinity) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await open() }
        .onDisappear { if let url { MeshKeeper.remove(url) } }
    }

    private func words(_ meeting: YapMeshMeeting) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text("Shared by \(name) · \(YapMeshWords.moment(meeting.startedAt)) · \(YapMeshWords.clock(meeting.duration))").font(.system(size: 11.5)).foregroundStyle(.secondary)
                if !meeting.notes.isEmpty { Text(meeting.notes).font(.system(size: 13)).padding(.bottom, 6) }
                ForEach(Array(meeting.lines.enumerated()), id: \.offset) { _, line in
                    (Text("\(line.speaker) ").fontWeight(.semibold) + Text(line.text)).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func open() async {
        let engine = model.desk.engine
        do {
            if media.attachment.kind == .meeting {
                meeting = try YapMeshMeeting(head: await engine.head(of: message.id))
                return
            }
            let place = try MeshKeeper.place(media.attachment.name.isEmpty ? "Video.mov" : media.attachment.name)
            try await engine.open(message.id, into: place)
            guard !model.desk.isLockedNow, !Task.isCancelled else { return MeshKeeper.remove(place) }
            url = place
        } catch { problem = YapMeshWords.problem(error) }
    }
}

private struct ChatFilm: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView(), player = AVPlayer(url: url)
        // Not to a television: that is another screen.
        player.allowsExternalPlayback = false
        view.player = player
        view.showsSharingServiceButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player?.pause() }
}

private struct ChatQuickLook: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

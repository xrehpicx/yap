import AVKit
import QuickLook
import SwiftUI
import UIKit
import YapCore
import YapMesh

/// How much of a file is here, as a ring that is also the button for it: get it, pause it, go on.
struct YapChatTransferRing: View {
    let media: YapMeshMedia
    let isNear: Bool
    let ink: Color
    var size: CGFloat = 34

    private var part: Double {
        switch media.standing {
        case .here: return 1
        case .coming(let part), .paused(let part): return part
        default: return 0
        }
    }

    private var symbol: String {
        switch media.standing {
        case .here: return "checkmark"
        case .coming, .waiting: return "pause.fill"
        case .paused, .asks: return "arrow.down"
        case .noRoom: return "exclamationmark"
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(ink.opacity(0.2), lineWidth: 3)
            Circle().trim(from: 0, to: max(part, 0.001)).stroke(ink, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.25), value: part)
            Image(systemName: symbol).font(.system(size: size * 0.36, weight: .bold))
        }
        .foregroundStyle(ink)
        .frame(width: size, height: size)
    }
}

/// A video, a file or a meeting in its bubble: what it is, how much of it is here, and what can be done with it.
struct YapChatFileCard: View {
    let message: YapMeshMessage
    let media: YapMeshMedia
    let name: String
    let width: CGFloat
    let ink: Color
    let quiet: Color
    /// Asked, and not listened to: a key in the field is nothing to draw a file again for.
    let thread: YapChatThreadModel
    @ObservedObject var chats: YapChatsModel
    let onOpen: (YapMeshMessage) -> Void
    @EnvironmentObject private var model: YapAppModel
    @State private var kept: YapChatKept?

    private var attachment: YapMeshAttachment { media.attachment }
    private var isNear: Bool { message.isMine || chats.status.linked.contains(message.author) }
    private var isHere: Bool { media.standing == .here }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if attachment.kind == .video { poster } else { head }
            if let progress = YapMeshWords.progress(media, name: name, isNear: isNear) {
                Text(progress).font(.yap(12, relativeTo: .caption1, limit: 2)).foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat_file_progress")
            }
            if attachment.kind == .meeting, !media.caption.isEmpty {
                Text(media.caption).font(.yap(14, relativeTo: .subheadline, limit: 3)).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            } else if !media.caption.isEmpty {
                Text(media.caption).font(.yap(16, relativeTo: .body, limit: 3)).fixedSize(horizontal: false, vertical: true)
            }
            if !message.isMine { actions }
        }
        .frame(width: width)
        .task(id: "\(isHere)-\(model.meetings.count)") { await look() }
    }

    // MARK: What it is

    private var head: some View {
        HStack(spacing: 10) {
            if attachment.kind == .meeting {
                YapEditorialCoverSleeve(
                    seed: "\(attachment.attribution.ownerID)-\(Int(attachment.attribution.time.timeIntervalSince1970))", style: .crispThumb, glyph: "person.2.wave.2")
            } else {
                Image(systemName: YapMeshWords.symbol(attachment.kind)).font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44)
                    .background(ink.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2.8)).lineLimit(2).truncationMode(.middle)
                Text(detail).font(YapChatType.figures(12, relativeTo: .caption1, limit: 1.6)).foregroundStyle(quiet)
            }
            Spacer(minLength: 0)
            ring
        }
        .contentShape(Rectangle())
        .onTapGesture { open() }
    }

    @ViewBuilder private var ring: some View {
        if !isHere {
            Button(action: press) { YapChatTransferRing(media: media, isNear: isNear, ink: ink).yapChatTarget() }.buttonStyle(.plain)
                .accessibilityLabel(ringLabel).accessibilityIdentifier("chat_file_ring")
        }
    }

    private var ringLabel: String {
        switch media.standing {
        case .coming, .waiting: return "Pause"
        case .paused: return "Resume"
        default: return "Get It"
        }
    }

    private var poster: some View {
        let ratio = attachment.width > 0 && attachment.height > 0 ? min(max(CGFloat(attachment.width) / CGFloat(attachment.height), 0.7), 2) : 16 / 9
        return ZStack {
            YapEditorialPalette.stage
            if let image = UIImage(data: attachment.thumbnail) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: width, height: width / ratio).clipped()
            }
            if isHere {
                Image(systemName: "play.fill").font(.system(size: 20, weight: .semibold)).frame(width: 52, height: 52).background(.regularMaterial, in: Circle())
                    .foregroundStyle(YapEditorialPalette.ink)
            } else {
                YapChatTransferRing(media: media, isNear: isNear, ink: YapEditorialPalette.ink, size: 40).padding(8).background(.regularMaterial, in: Circle())
            }
        }
        .frame(width: width, height: width / ratio)
        .overlay(alignment: .bottomTrailing) {
            Text(YapMeshWords.clock(attachment.duration)).font(YapChatType.figures(12, .semibold, relativeTo: .caption1, limit: 1.3)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.6), in: Capsule()).padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { isHere ? open() : press() }
    }

    private var title: String {
        switch attachment.kind {
        case .meeting: return attachment.attribution.title.isEmpty ? "Meeting" : attachment.attribution.title
        default: return attachment.name.isEmpty ? "File" : attachment.name
        }
    }

    private var detail: String {
        guard attachment.kind == .meeting else { return YapMeshWords.bytes(Int64(attachment.bytes)) }
        return [
            YapMeshWords.moment(attachment.attribution.time), YapMeshWords.clock(attachment.duration), hasSound ? "with audio" : nil
        ].compactMap { $0 }.joined(separator: " · ")
    }

    private var hasSound: Bool { attachment.bytes > attachment.headBytes }

    // MARK: What can be done

    @ViewBuilder private var actions: some View {
        if YapChatKeeper.mayKeep(message) != nil {
            switch attachment.kind {
            case .meeting:
                // The words are enough to save it, and with the sound here it is saved with that.
                action(kept == nil ? "Save to My Meetings" : kept == .withoutSound && isHere && hasSound ? "Add Its Audio" : "In My Meetings",
                       kept == nil ? "tray.and.arrow.down" : "checkmark", isDone: kept == .whole || kept == .withoutSound && !(isHere && hasSound),
                       id: "chat_save_meeting") { keep { try await $0.saveMeeting(message, from: name) } }
            case .video where isHere:
                action(kept == nil ? "Add to My Ambient" : "In My Ambient", kept == nil ? "plus.rectangle.on.rectangle" : "checkmark", isDone: kept != nil,
                       id: "chat_add_ambient") { keep { try await $0.addToAmbient(message, from: name) } }
            default: EmptyView()
            }
        }
        // Also of what is only lent: it can be looked at in Yap once it is here.
        if message.canWaitForSender(isNear: isNear) {
            Toggle("Get it when \(name) is nearby", isOn: Binding(
                get: { media.standing != .asks }, set: { wants in thread.attempt { wants ? try await $0.fetch(message.id) : try await $0.letGo(of: message.id) } }))
                .font(.yap(13, relativeTo: .footnote, limit: 2.4)).frame(minHeight: 44).accessibilityIdentifier("chat_auto_fetch")
        }
    }

    private func action(_ title: String, _ symbol: String, isDone: Bool, id: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Label(title, systemImage: symbol).font(.yap(14, .semibold, relativeTo: .subheadline, limit: 2.4))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(ink.opacity(isDone ? 0.05 : 0.1), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(isDone).accessibilityIdentifier(id)
    }

    private func press() {
        let id = message.id
        switch media.standing {
        case .coming, .waiting: thread.attempt { try await $0.pause(id) }
        case .paused, .asks, .noRoom: thread.attempt { try await $0.fetch(id) }
        case .here: open()
        }
    }

    private func open() {
        // The words of a meeting can be read before its sound is here.
        if isHere || attachment.kind == .meeting { onOpen(message) } else { press() }
    }

    private func look() async {
        if attachment.kind == .video { kept = YapChatKeeper.isInAmbient(media, YapVisualCaptureService.shared.moments) ? .whole : nil }
        guard attachment.kind == .meeting, !message.isMine, let saved = await YapChatKeeper(app: model, chats: chats).savedMeeting(message) else { return }
        kept = !saved.isSaved ? nil : saved.hasSound || !hasSound ? .whole : .withoutSound
    }

    private func keep(_ body: @escaping (YapChatKeeper) async throws -> Void) {
        let keeper = YapChatKeeper(app: model, chats: chats)
        Task {
            do {
                try await body(keeper)
                YapHaptics.light()
                if attachment.kind == .meeting { await look() } else { kept = .whole }
            } catch { thread.show(YapMeshWords.problem(error)) }
        }
    }
}

enum YapChatKept { case whole, withoutSound }

// MARK: - Opened

/// A video, a file or a meeting on the whole screen. What it was opened into goes when this does, and with Privacy Lock.
struct YapChatFileViewer: View {
    let message: YapMeshMessage
    let name: String
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var meeting: YapMeshMeeting?
    @State private var problem: String?
    @State private var isExporting = false

    private var media: YapMeshMedia? {
        guard case .media(let media)? = thread.messages.first(where: { $0.id == message.id })?.body else { return nil }
        return media
    }

    /// Asked of both: whichever hears of the lock first empties the page.
    private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group { if isLocked { YapChatsLockedView() } else { viewer } }
            .task { await open() }
            .onDisappear(perform: letGo)
            .onChange(of: isLocked, initial: true) { _, isLocked in
                guard isLocked else { return }
                letGo()
                dismiss()
            }
            .onChange(of: media == nil) { _, isGone in if isGone { dismiss() } }
            .accessibilityIdentifier("chat_file_viewer")
    }

    private func letGo() {
        if let url { chats.opened.remove(url) }
        (url, meeting, isExporting) = (nil, nil, false)
    }

    private var viewer: some View {
        NavigationStack {
            YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken) { page }
                .ignoresSafeArea(.container, edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    if let url, media?.attachment.kind == .file, YapChatKeeper.mayKeep(message) != nil {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Download", systemImage: "arrow.down.to.line") { isExporting = true }.accessibilityIdentifier("chat_file_download")
                                .sheet(isPresented: $isExporting) { YapChatDownload(url: url).ignoresSafeArea() }
                        }
                    }
                }
        }
    }

    private var title: String { media.map { $0.attachment.kind == .meeting ? $0.attachment.attribution.title : $0.attachment.name } ?? "" }

    @ViewBuilder private var page: some View {
        if let meeting { YapChatMeetingPage(meeting: meeting, from: name) } else if let url, let media {
            if media.attachment.kind == .video { YapChatFilm(url: url, app: model) } else { YapChatQuickLook(url: url) }
        } else if let problem {
            ContentUnavailableView("Can’t Be Opened", systemImage: "doc", description: Text(problem)).yapEditorialCanvas()
        } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).yapEditorialCanvas() }
    }

    private func open() async {
        guard let media, !isLocked else { return }
        do {
            if media.attachment.kind == .meeting {
                let read = try YapMeshMeeting(head: await chats.engine.head(of: message.id))
                if !isLocked, !Task.isCancelled { meeting = read }
                return
            }
            let kind = media.attachment.kind, name = media.attachment.name
            let place = try chats.opened.place(for: message.id, name: name.isEmpty ? kind == .video ? "Video.mov" : "File" : name)
            try await chats.engine.open(message.id, into: place)
            guard !isLocked, !Task.isCancelled else { return chats.opened.remove(place) }
            url = place
        } catch { problem = YapMeshWords.problem(error) }
    }
}

/// Plays a video of a chat. Without its sound while Yap is recording, or the sound would be in that.
@MainActor
private final class YapChatFilmPlayer: ObservableObject {
    let player: AVPlayer
    private var observers: [NSObjectProtocol] = []

    init(url: URL, app: YapAppModel) {
        let player = AVPlayer(url: url)
        self.player = player
        // Not to a television: that is another screen.
        player.allowsExternalPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.isMuted = app.isAmbientListening || app.activeMeeting != nil || app.isDictating || app.chats.voice.isRecording
        // Raise to Talk does not listen over it.
        YapAudiblePlayback.shared.register(self) { [weak player] in player.map { $0.rate > 0 && !$0.isMuted } ?? false }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak player] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                // AirPods taken out: it does not go on out loud.
                if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { MainActor.assumeIsolated { player?.pause() } }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak player] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.began.rawValue { MainActor.assumeIsolated { player?.pause() } }
            }
        ]
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

private struct YapChatFilm: View {
    @StateObject private var film: YapChatFilmPlayer

    init(url: URL, app: YapAppModel) { _film = StateObject(wrappedValue: YapChatFilmPlayer(url: url, app: app)) }

    var body: some View { VideoPlayer(player: film.player).onDisappear { film.player.pause() } }
}

/// The system's own page for a file, without its bar: what is in there shares and prints.
private struct YapChatQuickLook: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}

/// A copy into Files. Only offered for a file whose sender allows it.
private struct YapChatDownload: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController { UIDocumentPickerViewController(forExporting: [url], asCopy: true) }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

/// The notes and the words of a meeting somebody shared.
private struct YapChatMeetingPage: View {
    let meeting: YapMeshMeeting
    let from: String

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.title).font(.yap(22, .bold, relativeTo: .title2, limit: 2.4))
                    Text("Shared by \(from) · \(YapMeshWords.moment(meeting.startedAt)) · \(YapMeshWords.clock(meeting.duration))")
                        .font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary)
                }
            }
            if !meeting.notes.isEmpty { Section("Notes") { Text(meeting.notes).font(.yap(15, relativeTo: .subheadline, limit: 2.8)) } }
            Section("Transcript") {
                if meeting.lines.isEmpty { Text("No transcript was shared.").foregroundStyle(.secondary) }
                ForEach(Array(meeting.lines.enumerated()), id: \.offset) { _, line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(line.speaker) · \(YapMeshWords.clock(line.time.timeIntervalSince(meeting.startedAt)))")
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 2)).foregroundStyle(.secondary)
                        Text(line.text).font(.yap(15, relativeTo: .subheadline, limit: 2.8))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .accessibilityIdentifier("chat_meeting_page")
    }
}

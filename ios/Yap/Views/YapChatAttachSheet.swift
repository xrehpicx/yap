import PhotosUI
import SwiftUI
import YapCore
import YapMesh

/// What can go into a chat, in the order of the menu on the `+`.
enum YapChatAttachSource: String, CaseIterable, Identifiable {
    case photos, camera, file, moments, meetings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photos: return "Photo Library"
        case .camera: return "Camera"
        case .file: return "File"
        case .moments: return "Moment from Today"
        case .meetings: return "Meeting Clip"
        }
    }

    var symbol: String {
        switch self {
        case .photos: return "photo.on.rectangle"
        case .camera: return "camera"
        case .file: return "doc"
        case .moments: return "waveform"
        case .meetings: return "person.2.wave.2"
        }
    }

    /// What somebody would not expect of it.
    var note: String? { self == .camera ? "Also kept in Ambient" : nil }
}

/// What of choosing an attachment is on the screen, or under way. All of it lies over the chat: nothing that comes in
/// meanwhile is read. Privacy Lock puts it back to nothing.
struct YapChatAttaching: Equatable {
    var isPickingPhoto = false
    var isPickingFile = false
    /// Today's moments, or the meetings.
    var list: YapChatAttachSource?
    /// Yap's camera is open for a chat since then. What it takes after that is what is meant.
    var cameraOpened: Date?
    /// Something was chosen, and is being made ready.
    var isWorking = false

    var isUp: Bool { isPickingPhoto || isPickingFile || list != nil || cameraOpened != nil || isWorking }

    /// Chosen in the menu. Whoever calls this has asked the lock, as it is saved.
    @MainActor
    mutating func begin(_ source: YapChatAttachSource) {
        guard !isUp else { return }
        switch source {
        case .photos: isPickingPhoto = true
        case .file: isPickingFile = true
        case .moments, .meetings: list = source
        case .camera:
            cameraOpened = Date()
            // Yap's own camera, over everything. What it takes is kept in Ambient like every photo of it.
            YapVisualCaptureService.shared.openCamera(from: .ambientTab)
        }
    }
}

/// The `+` of a chat: a menu of the system, which grows out of the button by itself. While something is made ready
/// it turns.
struct YapChatAttachMenu: View {
    let isWorking: Bool
    let choose: (YapChatAttachSource) -> Void

    var body: some View {
        Menu {
            ForEach(YapChatAttachSource.allCases) { source in
                Button { choose(source) } label: {
                    Label(source.title, systemImage: source.symbol)
                    if let note = source.note { Text(note) }
                }
                .accessibilityIdentifier("chat_attach_\(source.rawValue)")
            }
        } label: {
            ZStack {
                if isWorking { ProgressView() } else { Image(systemName: "plus").font(.system(size: 18, weight: .medium)) }
            }
            .yapChatTarget()
        }
        // The first is at the top, also when the menu opens upward.
        .menuOrder(.fixed)
        .tint(YapEditorialPalette.ink)
        .disabled(isWorking)
        .accessibilityLabel(isWorking ? "Getting It Ready" : "Attach")
        .accessibilityIdentifier("chat_attach")
    }
}

/// Everything the menu leads to, on the page of a chat: the system's photo picker and its files by themselves at full
/// height, Yap's camera, and a list of moments or meetings. What is chosen becomes a draft, and goes to `chosen`.
struct YapChatAttachFlow: ViewModifier {
    @Binding var attaching: YapChatAttaching
    let chats: YapChatsModel
    /// Privacy Lock as it is saved, and as the page was told.
    let isLocked: () -> Bool
    let failed: (String) -> Void
    let chosen: (YapChatDraft) -> Void

    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var picked: PhotosPickerItem?
    @State private var work: Task<Void, Never>?
    /// Which of them `work` is: one that was called off says nothing of the one that came after it.
    @State private var turn = 0
    /// When what was on the screen has gone from it. The look at a draft is another sheet, and waits for that.
    @State private var settled = Date.distantPast

    func body(content: Content) -> some View {
        content
            // The system's own: it runs apart from Yap, which needs no leave to see the library.
            .photosPicker(isPresented: $attaching.isPickingPhoto, selection: $picked, matching: .images)
            .fileImporter(isPresented: $attaching.isPickingFile, allowedContentTypes: [.item]) { result in
                guard case .success(let url) = result else { return }
                make { await $0.draft(file: url) }
            }
            .sheet(item: $attaching.list) { source in
                NavigationStack {
                    Group {
                        if source == .moments {
                            YapChatAttachMoments { episode in make { await $0.draft(moment: episode) } }
                        } else {
                            YapChatAttachMeetings { entry, first, last in make { await $0.draft(meeting: entry, from: first, to: last) } }
                        }
                    }
                    .yapEditorialCanvas()
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { attaching.list = nil } } }
                }
                .presentationDetents([.medium, .large])
            }
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                make { media in
                    guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
                    return await media.draft(photo: data, source: .library, takenAt: Date())
                }
            }
            // Yap's camera is over everything, and what it took is the newest photo there is.
            .onChange(of: visual.isCameraPresented) { _, isOpen in
                guard !isOpen, let opened = attaching.cameraOpened else { return }
                attaching.cameraOpened = nil
                if let taken = visual.moments.filter({ $0.capturedAt >= opened }).max(by: { $0.capturedAt < $1.capturedAt }) {
                    make { taken.isVideo ? await $0.draft(clip: taken) : await $0.draft(visual: taken) }
                }
            }
            // The lock, or the page went: nobody waits for what was being made.
            .onChange(of: attaching.isWorking) { _, isWorking in if !isWorking { stop() } }
            .onDisappear(perform: stop)
    }

    /// Nothing is being made any more, and the `+` says so: it is a button again when the page comes back.
    private func stop() {
        turn += 1
        work?.cancel()
        work = nil
        picked = nil
        if attaching.isWorking { attaching.isWorking = false }
    }

    private func make(_ body: @escaping (YapChatMediaService) async -> YapChatDraft?) {
        guard !attaching.isWorking, let media = chats.media else { return }
        // Locked since the list was put up: it goes, and nothing is made.
        guard !isLocked() else { return attaching.list = nil }
        attaching.list = nil
        attaching.isWorking = true
        settled = Date().addingTimeInterval(0.55)
        turn += 1
        let mine = turn
        work = Task {
            let draft = await body(media)
            // One sheet at a time: what was chosen from goes first.
            let wait = settled.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            // Called off by the lock or by leaving, while it was being made. Whichever it was, the `+` does not go on
            // turning for it, unless another one has begun since.
            guard !Task.isCancelled, attaching.isWorking, !isLocked() else {
                draft?.discard()
                if turn == mine {
                    work = nil
                    attaching.isWorking = false
                }
                return
            }
            work = nil
            if let draft { chosen(draft) } else { failed("That couldn’t be read. Try another one.") }
            attaching.isWorking = false
        }
    }
}

/// What Ambient heard today, the newest first.
private struct YapChatAttachMoments: View {
    let chosen: (YapAmbientEpisode) -> Void
    @EnvironmentObject private var library: YapEditorialLibraryModel

    var body: some View {
        let calendar = Calendar.current
        let today = library.ambient.days.first {
            YapVibesDates.date(fromDayKey: $0.key, calendar: calendar).map(calendar.isDateInToday) ?? false
        }
        let episodes: [YapAmbientEpisode] = (today?.episodes ?? []).sorted { a, b in a.start > b.start }
        return List(episodes) { episode in
            Button { chosen(episode) } label: {
                YapChatAttachRow(seed: episode.id, glyph: "waveform", title: episode.headline, detail: "\(YapMeshWords.time(episode.start)) · \(episode.metaLine)")
            }
            .buttonStyle(.plain).listRowBackground(Color.clear).accessibilityIdentifier("chat_attach_moment")
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .overlay {
            if episodes.isEmpty {
                ContentUnavailableView("No Moments Today", systemImage: "waveform", description: Text("What Ambient hears today shows up here."))
            }
        }
        .navigationTitle(YapChatAttachSource.moments.title)
    }
}

/// The meetings of this iPhone, and then which lines of one.
private struct YapChatAttachMeetings: View {
    let chosen: (YapMeetingLibraryEntry, UUID, UUID) -> Void
    @EnvironmentObject private var library: YapEditorialLibraryModel

    var body: some View {
        let entries = library.entries.filter { !$0.isLocked && !$0.isRecording && $0.hasTranscript }.prefix(30)
        return List(entries) { entry in
            NavigationLink(value: entry.id) {
                YapChatAttachRow(
                    seed: entry.id, glyph: "person.2.wave.2", title: entry.title,
                    detail: "\(YapMeshWords.day(entry.startedAt)) · \(YapMeshWords.clock(entry.durationSeconds))")
            }
            .listRowBackground(Color.clear).accessibilityIdentifier("chat_attach_meeting")
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("No Meetings", systemImage: "person.2.wave.2", description: Text("Meetings recorded on this iPhone show up here."))
            }
        }
        .navigationTitle(YapChatAttachSource.meetings.title)
        .navigationDestination(for: String.self) { id in
            if let entry = library.entry(id) { YapChatMeetingRange(entry: entry) { first, last in chosen(entry, first, last) } }
        }
    }
}

private struct YapChatAttachRow: View {
    let seed: String
    let glyph: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            YapEditorialCoverSleeve(seed: seed, style: .crispThumb, glyph: glyph)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.yap(16, .semibold, relativeTo: .callout, limit: 2.8)).foregroundStyle(YapEditorialPalette.ink).lineLimit(2)
                Text(detail).font(YapChatType.figures(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

/// "Send in a Chat", in the menu of a moment, a photo or a line of a meeting. Not there without a Chats tab.
struct YapSendInChatButton: View {
    let make: (YapChatMediaService) async -> YapChatDraft?
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        if model.chats.hasIdentity, !model.settings.privacyLockEnabled {
            Button { model.chats.share(make) } label: { Label("Send in a Chat", systemImage: "bubble.left.and.bubble.right") }
                .accessibilityIdentifier("send_in_chat")
        }
    }
}

/// Which part of a meeting: from one line to another, two minutes at most.
struct YapChatMeetingRange: View {
    let entry: YapMeetingLibraryEntry
    let chosen: (UUID, UUID) -> Void
    @State private var first: UUID?
    @State private var last: UUID?

    private var range: ClosedRange<Int>? {
        guard let from = entry.turns.firstIndex(where: { $0.id == first }) else { return nil }
        let to = entry.turns.firstIndex(where: { $0.id == last }) ?? from
        return min(from, to)...max(from, to)
    }

    var body: some View {
        List {
            Text(first == nil ? "Tap the first line." : last == nil ? "Tap the last line, or send this one." : "Tap to begin again.")
                .font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary).listRowBackground(Color.clear)
            ForEach(Array(entry.turns.enumerated()), id: \.element.id) { index, turn in
                let isIn = range?.contains(index) == true
                Button { tap(turn.id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(turn.speaker) · \(YapMeshWords.clock(turn.timestamp.timeIntervalSince(entry.startedAt)))")
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 2)).foregroundStyle(.secondary)
                        Text(turn.text).font(.yap(15, relativeTo: .subheadline, limit: 2.8)).foregroundStyle(YapEditorialPalette.ink)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(isIn ? YapEditorialPalette.control : Color.clear)
                .accessibilityAddTraits(isIn ? .isSelected : [])
                .accessibilityIdentifier("chat_range_line")
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Next") { if let range { chosen(entry.turns[range.lowerBound].id, entry.turns[range.upperBound].id) } }
                    .disabled(range == nil).accessibilityIdentifier("chat_range_next")
            }
        }
    }

    private func tap(_ id: UUID) {
        if first == nil || last != nil { (first, last) = (id, nil) } else { last = id }
    }
}

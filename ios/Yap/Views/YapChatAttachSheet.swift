import PhotosUI
import SwiftUI
import YapCore
import YapMesh

/// What to send: a photo, one from Yap's camera, a moment of today, or a part of a meeting.
struct YapChatAttachSheet: View {
    @ObservedObject var chats: YapChatsModel
    let chosen: (YapChatDraft) -> Void

    private enum Source: String, CaseIterable, Identifiable {
        case photos = "Photos", camera = "Camera", moments = "Moments", meetings = "Meetings", files = "Files"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .photos: return "photo.on.rectangle"
            case .camera: return "camera"
            case .moments: return "waveform"
            case .meetings: return "person.2.wave.2"
            case .files: return "folder"
            }
        }
    }

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var source = Source.photos
    @State private var picked: PhotosPickerItem?
    @State private var cameraOpened: Date?
    @State private var isWorking = false
    @State private var problem: String?
    @State private var isChoosingFile = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let problem { YapPeopleProblem(text: problem).padding(.horizontal, 16) }
                Group {
                    switch source {
                    case .photos:
                        // The system's own: it runs apart from Yap, which needs no leave to see the library.
                        PhotosPicker(selection: $picked, matching: .images) { Text("Photos") }
                            .photosPickerStyle(.inline)
                            .photosPickerDisabledCapabilities([.selectionActions, .collectionNavigation])
                    case .camera: camera
                    case .moments: moments
                    case .meetings: meetings
                    case .files: files
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                strip
            }
            .overlay { if isWorking { ProgressView().controlSize(.large).padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
            .yapEditorialCanvas()
            .navigationTitle(source.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .navigationDestination(for: String.self) { id in
                if let entry = library.entry(id) { YapChatMeetingRange(entry: entry) { first, last in make { await $0.draft(meeting: entry, from: first, to: last) } } }
            }
        }
        .presentationDetents([.medium, .large])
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
            guard !isOpen, let opened = cameraOpened else { return }
            cameraOpened = nil
            if let taken = visual.moments.filter({ $0.capturedAt >= opened }).max(by: { $0.capturedAt < $1.capturedAt }) {
                make { taken.isVideo ? await $0.draft(clip: taken) : await $0.draft(visual: taken) }
            }
        }
    }

    private func make(_ body: @escaping (YapChatMediaService) async -> YapChatDraft?) {
        guard !isWorking, let media = chats.media else { return }
        isWorking = true
        problem = nil
        Task {
            let draft = await body(media)
            isWorking = false
            if let draft { chosen(draft) } else if !chats.isLocked { problem = "That couldn’t be read. Try another one." }
        }
    }

    private var strip: some View {
        HStack(spacing: 0) {
            ForEach(Source.allCases) { one in
                Button { source = one } label: {
                    VStack(spacing: 3) {
                        Image(systemName: one.symbol).font(.system(size: 18, weight: .medium))
                        Text(one.rawValue).font(.yap(11, .medium, relativeTo: .caption2, limit: 1.3)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(source == one ? YapEditorialPalette.ink : Color.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(source == one ? .isSelected : [])
                .accessibilityIdentifier("chat_attach_\(one.rawValue.lowercased())")
            }
        }
        .yapChatGlass(in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var files: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc").font(.system(size: 34, weight: .light)).accessibilityHidden(true)
            Text("Any file, of any size. It stays on this iPhone, and they get it from here while you’re near each other.")
                .font(.yap(15, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Choose a File") { isChoosingFile = true }.buttonStyle(YapMatteButtonStyle(height: 44)).accessibilityIdentifier("chat_choose_file")
        }
        .padding(24)
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            make { await $0.draft(file: url) }
        }
    }

    private var camera: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera").font(.system(size: 34, weight: .light)).accessibilityHidden(true)
            Text("Take a photo or a clip with Yap’s camera. It’s kept in Ambient too.").font(.yap(15, relativeTo: .subheadline, limit: 2.4))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Open Camera") {
                cameraOpened = Date()
                visual.openCamera(from: .ambientTab)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
        }
        .padding(24)
    }

    private var moments: some View {
        let calendar = Calendar.current
        let today = library.ambient.days.first {
            YapVibesDates.date(fromDayKey: $0.key, calendar: calendar).map(calendar.isDateInToday) ?? false
        }
        let episodes: [YapAmbientEpisode] = (today?.episodes ?? []).sorted { a, b in a.start > b.start }
        return List(episodes) { episode in
            Button { make { await $0.draft(moment: episode) } } label: {
                row(seed: episode.id, glyph: "waveform", title: episode.headline, detail: "\(YapMeshWords.time(episode.start)) · \(episode.metaLine)")
            }
            .buttonStyle(.plain).listRowBackground(Color.clear).accessibilityIdentifier("chat_attach_moment")
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .overlay {
            if episodes.isEmpty {
                ContentUnavailableView("No Moments Today", systemImage: "waveform", description: Text("What Ambient hears today shows up here."))
            }
        }
    }

    private var meetings: some View {
        let entries = library.entries.filter { !$0.isLocked && !$0.isRecording && $0.hasTranscript }.prefix(30)
        return List(entries) { entry in
            NavigationLink(value: entry.id) {
                row(seed: entry.id, glyph: "person.2.wave.2", title: entry.title,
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
    }

    private func row(seed: String, glyph: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            YapEditorialCoverSleeve(seed: seed, style: .crispThumb, glyph: glyph)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.yap(16, .semibold, relativeTo: .callout, limit: 2.8)).foregroundStyle(YapEditorialPalette.ink).lineLimit(2)
                Text(detail).font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary).lineLimit(2)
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

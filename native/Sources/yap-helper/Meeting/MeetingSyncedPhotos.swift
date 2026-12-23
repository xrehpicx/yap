import AppKit
import SwiftUI

// MARK: - Synced photos in Meetings (loader, deletion, the strip in a meeting)

/// The whiteboards, slides and photos a paired iPhone took for a meeting on this Mac
/// (`POST /v1/media`, kept in `SyncedMedia`): read for the meeting being recorded and for a saved
/// one, and removed with the meeting when it is deleted. They are the same files Ambient shows
/// when a picture belongs to both, drawn with the same pieces (`AmbientSyncedPhotoView.swift`).
enum MeetingSyncedPhotos {
    /// Every picture kept with a session, oldest first, each naming the meeting it is kept with
    /// (`meetingId`) and the Ambient moment it belongs to (`sessionId`). `photos(for:in:)` picks
    /// one meeting's out of it.
    ///
    /// As careful as the Ambient loader: only what the endpoint wrote, the newest version of an
    /// edited photo, never through a link. A `dayCover` is a picture chosen for a day, not a
    /// meeting's. Changes no photo but one: the new version of a photo that was redacted or locked
    /// arrives whole, and is redacted or locked before it is returned
    /// (`MediaMomentStore.sweepSyncedMedia`), which also clears what the viewer kept beside
    /// photos that are gone.
    ///
    /// The Ambient Vault still decides what is Ambient's. While it is locked an `ambientPhoto`
    /// is not returned even when it was kept with a meeting, and neither is anything kept with
    /// an Ambient moment (one that was later made a meeting keeps its photos under its name). A
    /// whiteboard or slide kept with a meeting is the meeting's, and is returned whatever the
    /// vault says and whether or not it is Ambient's as well.
    static func load(
        root: URL = PhoneSyncMedia.rootDirectory,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        ambientVaultLocked: Bool,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) },
        calendar: Calendar = .current
    ) -> [AmbientSyncedPhoto] {
        if MediaMomentStore.sweepSyncedMedia(root: root) {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .yapMediaMomentsChanged, object: nil) }
        }
        var sealed: [String: Bool] = [:]
        var photos: [AmbientSyncedPhoto] = []
        for (record, directory) in AmbientTimelineStore.newestSyncedRecords(root: root, calendar: calendar) {
            guard record.kind != PhoneSyncMediaKind.dayCover.rawValue, let session = record.sessionId,
                  let safe = PhoneSyncMedia.sessionComponent(session)
            else { continue }
            let isAmbients = !record.isKeptWithMeeting || record.kind == PhoneSyncMediaKind.ambientPhoto.rawValue
            if isAmbients {
                if ambientVaultLocked { continue }
                let isSealed = sealed[safe] ?? isSessionEncrypted(meetingsRoot.appendingPathComponent(safe, isDirectory: true))
                sealed[safe] = isSealed
                if isSealed { continue }
            }
            guard var photo = AmbientTimelineStore.syncedPhoto(record, in: directory) else { continue }
            // Whatever it is kept with, this is the session a meeting's view finds it under.
            photo.meetingId = session
            photos.append(photo)
        }
        return photos.sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
    }

    /// The pictures of one meeting out of `all`, oldest first. Identifiers are compared as the
    /// endpoint compares them, without regard to case.
    static func photos(for meetingId: String?, in all: [AmbientSyncedPhoto]) -> [AmbientSyncedPhoto] {
        guard let meetingId, !meetingId.isEmpty else { return [] }
        return all.filter { $0.meetingId.map { PhoneSyncText.sameID($0, meetingId) } ?? false }
    }

    /// A meeting was deleted on this Mac: its pictures go with it, and so does a day cover made
    /// from one. A picture that is Ambient's as well stays for Ambient
    /// (`PhoneSyncMediaFiles.pruneMeeting`). Under XCTest the folders of a real install are
    /// never touched.
    @discardableResult
    static func forgetMeeting(
        id: String,
        mediaRoot: URL = PhoneSyncMedia.rootDirectory,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        homeCovers: URL = PhoneSyncVibes.coversDirectory("home")
    ) -> PhoneSyncMediaFiles.Pruned {
        var environment = PhoneSyncMediaEnvironment()
        environment.root = mediaRoot
        environment.meetingsRoot = meetingsRoot
        environment.homeCovers = homeCovers
        let pruned = PhoneSyncMediaFiles.pruneMeeting(id: id, environment: environment)
        // A redacted photo's original, and a locked one's sealed copy, go with the photo.
        MediaMomentStore.sweepSyncedMedia(root: mediaRoot)
        return pruned
    }

    /// `1 photo from iPhone`, `3 photos from iPhone`.
    static func countLabel(_ count: Int) -> String {
        "\(count) \(count == 1 ? "photo" : "photos") from iPhone"
    }
}

/// The pictures an iPhone took for a meeting, as one calm row under the meeting's title: a small
/// heading, then each picture with what kind it is and when it was taken. Clicking one opens it
/// large, in the same viewer Ambient uses. Draws nothing when there are none.
struct MeetingSyncedPhotosBar: View {
    let photos: [AmbientSyncedPhoto]
    /// Pictures supplied by a preview, so an off-screen render never reads a file.
    var previewImages: [String: NSImage] = [:]

    @State private var lightboxPhoto: AmbientSyncedPhoto?

    static let thumbWidth: CGFloat = 84
    static let thumbHeight: CGFloat = 60

    var body: some View {
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "iphone")
                        .font(.system(size: 9.5))
                    Text(MeetingSyncedPhotos.countLabel(photos.count))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 9) {
                        ForEach(photos) { photo in
                            tile(photo)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            .mediaViewer($lightboxPhoto, among: photos, previews: previewImages)
            .onChange(of: photos.map(\.id)) { _, ids in
                // Taken back by the iPhone, or gone with a Forget, while it was open.
                if let open = lightboxPhoto, !ids.contains(open.id) { lightboxPhoto = nil }
            }
        }
    }

    private func tile(_ photo: AmbientSyncedPhoto) -> some View {
        Button { lightboxPhoto = photo } label: {
            VStack(alignment: .leading, spacing: 3) {
                AmbientPhotoThumbnail(
                    photo: photo, width: Self.thumbWidth, height: Self.thumbHeight, cornerRadius: 6,
                    previewImage: previewImages[photo.id])
                // One under the other: `Whiteboard` and a time do not fit side by side.
                AmbientPhotoKindBadge(photo: photo, size: 9.5)
                Text(AmbientFormat.time.string(from: photo.capturedAt))
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(width: Self.thumbWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(AmbientPhotoStrip.help(for: photo))
        .accessibilityLabel("\(photo.kindLabel) taken at \(AmbientFormat.time.string(from: photo.capturedAt))")
        .accessibilityHint("Opens the picture")
    }
}

import Foundation
import LockedCameraCapture
import YapCore

/// Brings the photos taken in Yap's locked camera into Yap.
///
/// The locked camera (`YapLockedCameraCapture`, a separate extension) runs while the
/// iPhone is locked and can only write into a folder the system lends it. iOS hands those
/// folders to the app once it runs: all of them when it starts, and each new one as it
/// appears. Every photo in one goes through `YapVisualCaptureService.capture`, the same
/// door a photo from Yap's own camera uses, so its text is read, it joins the meeting that
/// was being recorded when it was taken, and it syncs like the rest. A folder is handed
/// back to the system once everything in it is in.
///
/// The order of that work, and the rule that one folder is never imported twice at once,
/// are `YapLockedCaptureIntake`'s, in YapCore, where they are tested. This class gives it
/// the disk, the photo store and the system.
@available(iOS 18.0, *)
@MainActor
final class YapLockedCaptureImporter {
    static let shared = YapLockedCaptureImporter()

    private var listening: Task<Void, Never>?
    /// The last context sent to the locked camera, so the next is sent after it.
    private var publishing: Task<Void, Never>?

    private lazy var intake = YapLockedCaptureIntake(
        mayImport: { !YapVisualCaptureService.shared.isLockedNow() },
        listing: { directory in
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        },
        take: { url, file in
            guard !YapVisualCaptureService.shared.isLockedNow() else { return false }
            let data = await Task.detached(priority: .utility) { Self.read(url, file) }.value
            // Asked again: Privacy Lock may have come on while it was being read.
            guard let data, !YapVisualCaptureService.shared.isLockedNow() else { return false }
            // Through the same door as a photo from Yap's own camera, at the time it was
            // taken and for the meeting it was taken in: that meeting may have ended since.
            return await YapVisualCaptureService.shared.capture(
                photoData: data, kind: file.kind, capturedAt: file.capturedAt, meetingId: file.meetingId,
                flattensPage: file.setup.isDocument ? true : nil, subject: file.setup.isDocument ? .document : nil,
                look: file.shutterLook, capturedWhileLocked: file.capturedWhileLocked
            ) != nil
        },
        remove: { url in
            try? FileManager.default.removeItem(at: url)
        },
        handBack: { directory in
            // Everything Yap could read is in: the folder goes back to the system.
            try? await LockedCameraCaptureManager.shared.invalidateSessionContent(at: directory)
        },
        report: { pass in
            yapLog(.app, "locked_camera.imported", ["photos": pass.imported, "failed": pass.failed, "files": pass.files])
        }
    )

    private init() {}

    /// The photo as it was ordered: Natural and its shape are put into it here, as they are into one from
    /// Yap's own camera. One that cannot be developed is the camera's own.
    private nonisolated static func read(_ url: URL, _ file: YapLockedCaptureFile) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let order = YapFilmOrder(
            isNatural: file.setup.isNatural && !YapFilmRecipe.isBypassed(kind: file.kind, hasPage: false),
            ratio: file.setup.ratio, viewport: file.setup.viewport)
        guard order.isAnything else { return data }
        return autoreleasepool { YapFilmDeveloper.develop(data, order) } ?? data
    }

    /// Starts following the system's list of session folders. Safe to call more than once.
    func start() {
        guard listening == nil else { return }
        listening = Task { [weak self] in
            for await update in LockedCameraCaptureManager.shared.sessionContentUpdates {
                guard let self else { return }
                switch update {
                case .initial(let urls):
                    for url in urls {
                        await self.importSession(at: url)
                    }
                case .added(let url):
                    await self.importSession(at: url)
                case .removed:
                    break
                @unknown default:
                    break
                }
            }
        }
    }

    /// Tells the locked camera what to open on the next time it is used, and whose its
    /// photos are: a whiteboard for the meeting being recorded, a moment otherwise. And how the
    /// user's own camera is drawn and set, and whether Privacy Lock is on. Written when any of
    /// that changes and as Yap leaves the screen, which is the last chance before the phone is
    /// locked.
    func publishContext(meetingId: UUID?) {
        var context = YapCameraCaptureContext(activeMeetingId: meetingId)
        YapVisualCaptureService.shared.describeCamera(in: &context)
        // One after the other: a meeting that ended must not be overwritten by the write
        // that said it had started.
        publishing = Task { [previous = publishing] in
            await previous?.value
            try? await YapCaptureVisualNoteIntent.updateAppContext(context)
        }
    }

    /// Takes in what is waiting, now: the locked camera handed over to Yap ("Open Yap"), or Privacy
    /// Lock, under which nothing comes in, is off again.
    func importPending() async {
        await reportLaunches()
        guard !YapVisualCaptureService.shared.isLockedNow() else { return }
        for url in LockedCameraCaptureManager.shared.sessionContentURLs {
            await importSession(at: url)
        }
    }

    private func importSession(at directory: URL) async {
        await reportLaunches(in: directory)
        guard !YapVisualCaptureService.shared.isLockedNow() else { return }
        await intake.importSession(at: directory)
    }

    // MARK: - How the Locked Camera's Launches Went

    /// Every folder's, whatever Privacy Lock says.
    private func reportLaunches() async {
        for url in LockedCameraCaptureManager.shared.sessionContentURLs {
            await reportLaunches(in: url)
        }
    }

    /// The locked camera cannot write to Yap's log. It leaves a breadcrumb in its session folder for
    /// each time it was opened (`YapLockedCameraBreadcrumb`), and those are reported here and deleted.
    /// Under Privacy Lock too, before anything asks for the lock: one is words from a fixed list and
    /// numbers, with nothing of the user's in it, and only those are read out of the file. No photo
    /// or clip is opened, moved or counted by this.
    private func reportLaunches(in directory: URL) async {
        let read = await Task.detached(priority: .utility) { Self.takeBreadcrumbs(in: directory) }.value
        for crumb in read.crumbs {
            yapLog(.app, "locked_camera.launch", [
                "phase": crumb.phase.rawValue, "read": crumb.read.rawValue, "reads": crumb.reads, "read_ms": crumb.readMilliseconds,
                "camera": crumb.camera.rawValue, "camera_ms": crumb.cameraMilliseconds, "access": crumb.access.rawValue,
                "scene": crumb.scene.rawValue, "leaves": crumb.leaves, "stalls": crumb.stalls, "up_ms": crumb.upMilliseconds
            ])
        }
        if read.unreadable > 0 {
            yapLog(.app, "locked_camera.launch", ["unreadable": read.unreadable])
        }
    }

    /// Reads the breadcrumbs of one folder, oldest first, and deletes each. One that cannot be read
    /// is deleted all the same, and only counted.
    private nonisolated static func takeBreadcrumbs(in directory: URL) -> (crumbs: [YapLockedCameraBreadcrumb], unreadable: Int) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var crumbs: [YapLockedCameraBreadcrumb] = []
        var unreadable = 0
        for name in YapLockedCameraBreadcrumb.names(inDirectoryListing: names) {
            let url = directory.appendingPathComponent(name)
            if let crumb = YapLockedCameraBreadcrumb(contentsOf: url) {
                crumbs.append(crumb)
            } else {
                unreadable += 1
            }
            try? FileManager.default.removeItem(at: url)
        }
        return (crumbs, unreadable)
    }
}

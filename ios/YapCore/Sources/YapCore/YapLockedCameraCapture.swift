import Foundation

// What Yap's app and its locked camera extension agree on. The extension runs while the
// phone is locked: it cannot reach the shared container or the network, so everything it
// has to say goes through two narrow channels. The capture intent's app context carries
// what the camera should open on, how it is drawn, and which meeting is being recorded, and
// the names of the files it leaves in its session folder carry what each photo is, whose it
// is and what it is to become.

/// What the camera opens on. Shared between the capture intent in the app and the locked
/// camera extension: the app writes it, the extension reads it before it shows a frame.
public struct YapCameraCaptureContext: Codable, Equatable, Sendable {
    /// The kind of photo the shutter takes first.
    public var preferredKind: YapVisualMomentKind
    /// A meeting was being recorded when the context was written: photos belong to it.
    public var isMeetingActive: Bool
    /// Which meeting that was. The locked camera writes it into the name of every photo it
    /// takes, so the photo is still that meeting's when Yap brings it in, which may be
    /// after the meeting has ended. `nil` with no meeting, or from a build that did not
    /// say.
    public var meetingId: UUID?
    /// How the user's own camera is drawn and set. Nothing in it says who the user is.
    public var selectedThemeID: YapCameraThemeID
    /// The hardware deck, which is what `.classic` is drawn as.
    public var deckStyle: YapHardwareDeckStyle
    /// Natural is on.
    public var opticsNatural: Bool
    public var aspectRatio: YapCameraAspectRatio
    /// The locked camera may tap back.
    public var hapticsEnabled: Bool
    /// The sharpest a clip is to be.
    public var clipQuality: YapCameraReadout.VideoQuality
    /// Privacy Lock is on, and the locked camera is off, as Yap's own is. Off only when Yap has said so:
    /// one that is missing, as from a build before it, or that cannot be read, is on.
    public var isPrivacyLocked: Bool

    public init(
        preferredKind: YapVisualMomentKind = .whiteboard,
        isMeetingActive: Bool = false,
        meetingId: UUID? = nil,
        selectedThemeID: YapCameraThemeID = .default,
        deckStyle: YapHardwareDeckStyle = .default,
        opticsNatural: Bool = false,
        aspectRatio: YapCameraAspectRatio = .native,
        hapticsEnabled: Bool = true,
        clipQuality: YapCameraReadout.VideoQuality = .hd1080,
        isPrivacyLocked: Bool = true
    ) {
        self.preferredKind = preferredKind
        self.isMeetingActive = isMeetingActive
        self.meetingId = meetingId
        self.selectedThemeID = selectedThemeID
        self.deckStyle = deckStyle
        self.opticsNatural = opticsNatural
        self.aspectRatio = aspectRatio
        self.hapticsEnabled = hapticsEnabled
        self.clipQuality = clipQuality
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// What the app tells the locked camera: a whiteboard for the meeting being recorded,
    /// a moment when there is none.
    public init(activeMeetingId: UUID?) {
        self.init(
            preferredKind: activeMeetingId != nil ? .whiteboard : .ambientPhoto,
            isMeetingActive: activeMeetingId != nil,
            meetingId: activeMeetingId
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        // None written, or not a string: a whiteboard, the camera's first mode. A kind from
        // a newer build reads as a photo, which is `YapVisualMomentKind`'s own rule.
        preferredKind = (try? container?.decodeIfPresent(YapVisualMomentKind.self, forKey: .preferredKind)) ?? .whiteboard
        isMeetingActive = (try? container?.decodeIfPresent(Bool.self, forKey: .isMeetingActive)) ?? false
        // None written, by an older build, or not a UUID: no meeting to name.
        meetingId = try? container?.decodeIfPresent(UUID.self, forKey: .meetingId)
        // Each by itself: one that is missing or from a newer build costs none of the others.
        selectedThemeID = (try? container?.decodeIfPresent(YapCameraThemeID.self, forKey: .selectedThemeID)) ?? .default
        deckStyle = (try? container?.decodeIfPresent(YapHardwareDeckStyle.self, forKey: .deckStyle)) ?? .default
        opticsNatural = (try? container?.decodeIfPresent(Bool.self, forKey: .opticsNatural)) ?? false
        aspectRatio = (try? container?.decodeIfPresent(YapCameraAspectRatio.self, forKey: .aspectRatio)) ?? .native
        hapticsEnabled = (try? container?.decodeIfPresent(Bool.self, forKey: .hapticsEnabled)) ?? true
        clipQuality = (try? container?.decodeIfPresent(YapCameraReadout.VideoQuality.self, forKey: .clipQuality)) ?? .hd1080
        // Missing, `null`, of another type, or no context at all: there is no telling, and it is on.
        isPrivacyLocked = (try? container?.decodeIfPresent(Bool.self, forKey: .isPrivacyLocked)) ?? true
    }

    /// The kinds the locked camera offers. A day's cover is chosen in Yap, with the day in
    /// front of the user, so it is not one of them.
    public static let lockedKinds: [YapVisualMomentKind] = [.whiteboard, .slide, .ambientPhoto]

    /// The kind the locked camera starts on: the preferred one when it is offered there.
    public var lockedKind: YapVisualMomentKind {
        Self.lockedKinds.contains(preferredKind) ? preferredKind : .whiteboard
    }
}

/// A photo or a silent clip the locked camera left for Yap to pick up, as its file name says it.
///
/// `yap-snap_<kind>_<milliseconds since 1970>_<uuid>.jpg`, and for a photo taken while a
/// meeting was being recorded, `yap-snap_<kind>_<milliseconds>_<uuid>_<meeting uuid>.jpg`. A
/// clip is the same with `.mov`. While it is being recorded it has another name
/// (`unfinishedClipName`), which is not one of these: half a clip is never picked up.
/// One that is to become anything but the camera's own photo ends in `_opt-…`, which says what
/// (`YapLockedCaptureSetup`).
///
/// The name is all there is: the extension writes no index and no sidecar, so a session
/// folder is read with a directory listing and nothing else, and a photo and the meeting
/// it belongs to are written in one atomic step.
public struct YapLockedCaptureFile: Equatable, Sendable {
    public static let prefix = "yap-snap"
    public static let fileExtension = "jpg"
    public static let clipExtension = "mov"

    public var kind: YapVisualMomentKind
    public var capturedAt: Date
    public var id: UUID
    /// The meeting that was being recorded when the photo was taken, as the locked camera
    /// was told it (`YapCameraCaptureContext.meetingId`). `nil` when there was none.
    public var meetingId: UUID?
    /// A clip, which never has sound: the locked camera has no microphone.
    public var isClip: Bool
    /// What Yap does with the photo as it takes it in.
    public var setup: YapLockedCaptureSetup

    /// Taken with the iPhone locked. All of them are: nothing else writes a name like this. It stays
    /// with the moment (`YapVisualMoment.capturedWhileLocked`).
    public var capturedWhileLocked: Bool { true }

    public init(
        kind: YapVisualMomentKind,
        capturedAt: Date = Date(),
        id: UUID = UUID(),
        meetingId: UUID? = nil,
        isClip: Bool = false,
        setup: YapLockedCaptureSetup = YapLockedCaptureSetup()
    ) {
        self.isClip = isClip
        self.setup = setup
        self.kind = kind
        self.capturedAt = capturedAt
        self.id = id
        self.meetingId = meetingId
    }

    public var fileName: String {
        let milliseconds = Int64((capturedAt.timeIntervalSince1970 * 1000).rounded())
        let meeting = meetingId.map { "_\($0.uuidString)" } ?? ""
        let options = setup.namePart.map { "_\($0)" } ?? ""
        return "\(Self.prefix)_\(kind.rawValue)_\(milliseconds)_\(id.uuidString)\(meeting)\(options).\(isClip ? Self.clipExtension : Self.fileExtension)"
    }

    /// What a clip is called until it is whole.
    public static func unfinishedClipName(id: UUID = UUID()) -> String {
        "unfinished-\(id.uuidString).\(clipExtension)"
    }

    /// Reads a name written by `fileName`. `nil` for anything else in the folder.
    public init?(fileName: String) {
        let url = URL(fileURLWithPath: fileName)
        let ending = url.pathExtension.lowercased()
        guard ending == Self.fileExtension || ending == Self.clipExtension else { return nil }
        var parts = url.deletingPathExtension().lastPathComponent.components(separatedBy: "_")
        // One that a newer build wrote and this one cannot read costs itself, and not the photo.
        setup = YapLockedCaptureSetup()
        if parts.count > 4, let last = parts.last, last.hasPrefix(YapLockedCaptureSetup.nameMark) {
            setup = YapLockedCaptureSetup(namePart: last) ?? setup
            parts.removeLast()
        }
        guard parts.count == 4 || parts.count == 5, parts[0] == Self.prefix,
              let kind = YapVisualMomentKind(rawValue: parts[1]),
              let milliseconds = Int64(parts[2]), milliseconds > 0,
              let id = UUID(uuidString: parts[3]) else { return nil }
        if parts.count == 5 {
            // A fifth part is a meeting or the name is not one of Yap's.
            guard let meetingId = UUID(uuidString: parts[4]) else { return nil }
            self.meetingId = meetingId
        } else {
            self.meetingId = nil
        }
        isClip = ending == Self.clipExtension
        self.kind = kind
        self.capturedAt = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
        self.id = id
    }

    /// The photos in a session folder, oldest first. Files that are not Yap's are skipped.
    public static func photos(inDirectoryListing names: [String]) -> [YapLockedCaptureFile] {
        names.compactMap(YapLockedCaptureFile.init(fileName:))
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id.uuidString < $1.id.uuidString }
    }
}

/// What the locked camera was set to as the shutter was pressed.
///
/// It has neither the reader nor the developer of Yap's own camera, so a photo is kept as the camera
/// took it, and Yap reads it, lays it flat and cuts it to its shape as it takes it in: with the same
/// code, and so the same way, as one of its own.
public struct YapLockedCaptureSetup: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case snap
        /// There to be read: laid flat, and its text read, once Yap has it.
        case scan
        /// One of several pages of paper.
        case page
    }

    public var mode: Mode
    public var isNatural: Bool
    public var ratio: YapCameraAspectRatio
    /// What the viewfinder showed, for the lines, in whole points. 0 when nobody said.
    public var viewWidth: Int
    public var viewHeight: Int

    public init(
        mode: Mode = .snap, isNatural: Bool = false, ratio: YapCameraAspectRatio = .native, viewWidth: Int = 0, viewHeight: Int = 0
    ) {
        self.mode = mode
        // What is there to be read is taken as it is, all of it.
        self.isNatural = isNatural && mode == .snap
        let hasLines = mode == .snap && ratio != .native && viewWidth > 0 && viewHeight > 0
        self.ratio = hasLines ? ratio : .native
        self.viewWidth = hasLines ? viewWidth : 0
        self.viewHeight = hasLines ? viewHeight : 0
    }

    public var viewport: YapFramelineViewport {
        YapFramelineViewport(width: Double(viewWidth), height: Double(viewHeight), isLandscape: viewWidth > viewHeight)
    }

    /// A page is looked for in it, and laid flat.
    public var isDocument: Bool { mode != .snap }

    static let nameMark = "opt-"

    /// `opt-snap-n-16x9-402x874`. `nil` for a photo that is only the camera's.
    var namePart: String? {
        guard self != YapLockedCaptureSetup() else { return nil }
        let shape = ratio.label.replacingOccurrences(of: ":", with: "x")
        return "\(Self.nameMark)\(mode.rawValue)-\(isNatural ? "n" : "s")-\(shape)-\(viewWidth)x\(viewHeight)"
    }

    init?(namePart: String) {
        guard namePart.hasPrefix(Self.nameMark) else { return nil }
        let parts = namePart.dropFirst(Self.nameMark.count).components(separatedBy: "-")
        guard parts.count == 4, let mode = Mode(rawValue: parts[0]), ["n", "s"].contains(parts[1]),
              let ratio = YapCameraAspectRatio(rawValue: parts[2].replacingOccurrences(of: "x", with: ":")) else { return nil }
        let size = parts[3].components(separatedBy: "x").compactMap { Int($0) }
        guard size.count == 2, size.allSatisfy({ (0...20_000).contains($0) }) else { return nil }
        self.init(mode: mode, isNatural: parts[1] == "n", ratio: ratio, viewWidth: size[0], viewHeight: size[1])
    }
}

/// Which meeting a photo is filed under.
public enum YapCaptureAttribution {
    /// - Parameters:
    ///   - recorded: the meeting the photo itself names: the one being recorded when it
    ///     was taken. A photo from the locked camera carries it in its file name.
    ///   - active: the meeting being recorded now, as the photo is stored.
    ///
    /// The photo's own meeting wins, whatever is being recorded now and when nothing is:
    /// a photo taken in a meeting is brought in the next time Yap runs, which is often
    /// after that meeting has ended and sometimes during the next one. Only a photo that
    /// names no meeting goes to the one being recorded.
    public static func meetingId(recorded: UUID?, active: UUID?) -> UUID? {
        recorded ?? active
    }
}

/// The activity the locked camera hands over to Yap with ("Open Yap").
public enum YapLockedCameraHandoffActivity {
    /// The value of `NSUserActivityTypeLockedCameraCapture`, spelled out.
    ///
    /// The app must not name that constant. Its header gives it no availability, so a
    /// reference to it is a strong one, and a single strong reference makes the linker
    /// load `LockedCameraCapture.framework` unconditionally: on iOS 17, where the
    /// framework does not exist, Yap would not launch. Everything else the app uses from
    /// the framework is marked iOS 18 and is weakly linked. The locked camera extension,
    /// which only runs on iOS 18, uses the constant itself.
    ///
    /// Checked against the iOS 27.3 SDK: the constant's value is its own name.
    public static let type = "NSUserActivityTypeLockedCameraCapture"
}

/// Which locked-camera photos Yap has already taken in, so one is never imported twice.
///
/// A session folder is announced when the app starts and again as files are added, and
/// the app may be asked to continue a capture while an import is still under way. Every
/// path that finds a photo asks here first.
public struct YapLockedCaptureLedger: Equatable, Sendable {
    public private(set) var claimed: Set<UUID> = []

    public init() {}

    /// Marks `file` as being imported. `false` when it already was.
    public mutating func claim(_ file: YapLockedCaptureFile) -> Bool {
        claimed.insert(file.id).inserted
    }

    /// The import failed and the file is still there: it may be tried again.
    public mutating func release(_ file: YapLockedCaptureFile) {
        claimed.remove(file.id)
    }
}

/// Which session folders are being imported, so one is never read by two imports at once
/// and never handed back to the system under one that is still reading it.
///
/// The system announces a folder when Yap starts and again as it changes, and "Open Yap"
/// asks for every folder there is. Any of those can arrive while an earlier import of the
/// same folder is waiting on the disk. The later one must not go through the folder
/// itself: every photo in it is already claimed, it would find nothing to do, count no
/// failures, and hand the folder back while the first is still reading a file in it. So it
/// only leaves word here, and the import that is under way looks at the folder again
/// before it decides anything.
public struct YapLockedCaptureSessionGate: Equatable, Sendable {
    /// The folders being imported, by key. `true`: asked for again since the import last
    /// looked.
    private var importing: [String: Bool] = [:]

    public init() {}

    /// One folder, however its URL is spelled: with a trailing slash or without, through
    /// `.`, `..` or a symlink. An import takes the key once and uses it throughout, so the
    /// folder being deleted under it changes nothing.
    public static func key(for directory: URL) -> String {
        var path = directory.resolvingSymlinksInPath().standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// `true`: the caller imports the folder, and must call `end` when it is done.
    /// `false`: an import of it is under way and has been told to look again.
    public mutating func begin(_ key: String) -> Bool {
        guard importing[key] == nil else {
            importing[key] = true
            return false
        }
        importing[key] = false
        return true
    }

    /// Whether the folder was asked for again since the import began or last asked this.
    /// Asking takes the request: the caller goes through the folder once more.
    public mutating func takeRequest(_ key: String) -> Bool {
        guard importing[key] == true else { return false }
        importing[key] = false
        return true
    }

    public mutating func end(_ key: String) {
        importing[key] = nil
    }

    public func isImporting(_ key: String) -> Bool {
        importing[key] != nil
    }
}

/// Takes in the photos of the locked camera's session folders, one folder at a time.
///
/// What it does to a photo and to a folder is handed to it, so the order it does them in
/// can be tested without a camera: the app reads the file and stores the photo (`take`),
/// deletes the file, and gives the folder back to the system (`handBack`), which deletes
/// what is left in it.
///
/// A folder is handed back only when every photo in it is in: the last pass through it
/// had no failure, nothing new has appeared in it since, and nobody asked for it again
/// meanwhile. One with a photo that would not import is kept for the next launch.
@MainActor
public final class YapLockedCaptureIntake {
    /// One reading of a folder.
    public struct Pass: Equatable, Sendable {
        /// Everything in the folder, Yap's photos or not.
        public var files = 0
        public var imported = 0
        public var failed = 0

        public init(files: Int = 0, imported: Int = 0, failed: Int = 0) {
            self.files = files
            self.imported = imported
            self.failed = failed
        }
    }

    private let mayImport: @MainActor () -> Bool
    private let listing: @MainActor (URL) -> [String]
    private let take: @MainActor (URL, YapLockedCaptureFile) async -> Bool
    private let remove: @MainActor (URL) -> Void
    private let handBack: @MainActor (URL) async -> Void
    private let report: @MainActor (Pass) -> Void

    private var ledger = YapLockedCaptureLedger()
    private var gate = YapLockedCaptureSessionGate()
    /// Folders with everything in that Privacy Lock came on over before they were handed back.
    private var owed: Set<String> = []

    /// Takes in a clip: moves the movie out of the folder and stores it. A clip is far too
    /// large to be read into memory as a photo is, so it never goes through `take`. Installed
    /// by whoever keeps the photos, once that is ready; until then a clip stays in its folder,
    /// which is not handed back.
    public static var takeClip: (@MainActor (URL, YapLockedCaptureFile) async -> Bool)?

    /// - Parameters:
    ///   - mayImport: Privacy Lock is off, as saved right now. Asked before each file and before a folder
    ///     is handed back: while it is on everything stays where it is, for a later import.
    ///   - listing: the names of the files in a folder; none when it cannot be read.
    ///   - take: reads one photo and stores it. `false` when either failed.
    ///   - remove: deletes a photo that is in.
    ///   - handBack: gives the folder back to the system.
    ///   - report: called after each pass that found anything in the folder.
    public init(
        mayImport: @escaping @MainActor () -> Bool,
        listing: @escaping @MainActor (URL) -> [String],
        take: @escaping @MainActor (URL, YapLockedCaptureFile) async -> Bool,
        remove: @escaping @MainActor (URL) -> Void,
        handBack: @escaping @MainActor (URL) async -> Void,
        report: @escaping @MainActor (Pass) -> Void = { _ in }
    ) {
        self.mayImport = mayImport
        self.listing = listing
        self.take = take
        self.remove = remove
        self.handBack = handBack
        self.report = report
    }

    /// Whether `directory` is being imported right now.
    public func isImporting(_ directory: URL) -> Bool {
        gate.isImporting(YapLockedCaptureSessionGate.key(for: directory))
    }

    /// Imports what is in `directory`. While an import of the same folder is under way
    /// this returns at once, and that import goes through the folder again.
    public func importSession(at directory: URL) async {
        guard mayImport() else { return }
        let key = YapLockedCaptureSessionGate.key(for: directory)
        guard gate.begin(key) else { return }
        // Whether there has been anything in the folder since it was last handed back. An
        // empty folder is left alone.
        var found = owed.remove(key) != nil
        var again = true
        while again {
            let pass = await importOnce(at: directory)
            found = found || pass.files > 0
            // Asked for again while that pass was reading: look again before deciding.
            if gate.takeRequest(key) { continue }
            if found, pass.failed == 0 {
                // A photo written since the folder was listed goes in first.
                if hasUnclaimedPhoto(in: directory) { continue }
                guard mayImport() else {
                    owed.insert(key)
                    break
                }
                await handBack(directory)
                found = false
            }
            // Asked for while it was being handed back. Nothing runs between a "no" here
            // and `end`, so no request is lost.
            again = gate.takeRequest(key)
        }
        gate.end(key)
    }

    private func hasUnclaimedPhoto(in directory: URL) -> Bool {
        YapLockedCaptureFile.photos(inDirectoryListing: listing(directory)).contains { !ledger.claimed.contains($0.id) }
    }

    private func importOnce(at directory: URL) async -> Pass {
        let names = listing(directory)
        let files = YapLockedCaptureFile.photos(inDirectoryListing: names)
        var pass = Pass(files: names.count)
        for file in files {
            // Privacy Lock came on: this one and the rest wait in the folder.
            guard mayImport() else {
                pass.failed += 1
                break
            }
            // Already in, with a file that would not delete.
            guard ledger.claim(file) else { continue }
            let url = directory.appendingPathComponent(file.fileName)
            guard await file.isClip ? (Self.takeClip?(url, file) ?? false) : take(url, file) else {
                pass.failed += 1
                ledger.release(file)
                continue
            }
            pass.imported += 1
            remove(url)
        }
        if !names.isEmpty {
            report(pass)
        }
        return pass
    }
}

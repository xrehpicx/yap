import Foundation
import ImageIO
import UIKit
import YapCore

/// Cover art from the paired Mac (`GET /v1/artwork/<id>`), kept on disk so the Vibes tab
/// shows its covers at once and away from the Mac.
///
/// Each cover is two files in `Caches/vibes-artwork/`: the image as the Mac sent it, and the
/// validator (`ETag`) it came with. A cover already on disk is asked for with
/// `If-None-Match`, and a `304` costs no bytes.
///
/// A cover is its id and its version together. The Mac calls a day's cover the same whatever
/// it was painted from, so one made from Ambient Listening and one made from what was dictated
/// differ in nothing but the `ETag`. A picture is only read, shown, kept or copied for a
/// reference whose version is the picture's own: another version on disk is not shown in its
/// place, and one the Mac answers with instead is thrown away. The newest Vibes will name it.
///
/// The directory is in Caches, so iOS may empty
/// it when space is short and it is never part of a backup; Yap itself keeps it under
/// `maxImages` covers and `maxBytes`, removing the ones looked at longest ago.
///
/// A cover that the Mac's newest Vibes no longer name is removed (`purge(keeping:)`), and so
/// is one the Mac answers it does not have (`YapArtworkResponse.gone`): it was deleted there,
/// or what it was painted from has been locked. A Mac that is out of reach removes nothing.
///
/// Privacy Lock leaves the covers it is told it may (`seal`), by id and version. Everything
/// else is removed from here and from the widgets' container, whether or not anybody knows
/// what it is a cover of, and none of it is fetched or kept again until the lock is off.
///
/// Views draw thumbnails (`thumbnail`), decoded at the size they are drawn at.
///
/// The widget extension cannot read this app's Caches. The covers Today's Vibe draws, the
/// persona's and the newest days' and never a meeting's or a moment's, are
/// also kept as a small JPEG in `widget-artwork/` in the shared container (`YapWidgetArtwork`:
/// 360 pixels, 16 covers, 2 MB), which is what Today's Vibe draws. A cover read from
/// memory has its copy seen to like one read from the file, and made from the decoded
/// cover when iOS has emptied Caches. The copies Today's Vibe draws are the last to make
/// room. A cover the Mac made from a photo Privacy Lock hides is never copied there, and
/// the copies go when the covers do.
actor YapArtworkCache {
    static let shared = YapArtworkCache()

    static let directoryName = "vibes-artwork"
    /// The Vibes name 91 covers at most: 30 days, 30 meetings, 30 moments and the persona.
    static let maxImages = 96
    static let maxBytes = 48 * 1024 * 1024
    /// No cover is decoded larger than this on its longest side. The Mac sends 1024 at most.
    static let maxPixels = 1024
    /// The sizes covers are decoded at: a row of 56 points, a card of up to 158, and a whole
    /// cover, at three pixels a point.
    static let thumbnailSizes = [168, 474, maxPixels]
    /// What the decoded covers may take together, whole ones and smaller ones.
    static let maxMemoryBytes = 32 * 1024 * 1024
    /// Posted when a copy for the widgets was written or removed, on whatever thread that
    /// happened. `YapWidgetReloader` reloads Today's Vibe for it.
    static let widgetArtworkDidChange = Notification.Name("com.yap-dictate.ios.widgetArtworkDidChange")

    /// Posted when the Mac has taken a cover back, with its id as the object, on whatever
    /// thread that happened. A view that has it up takes it down.
    static let artworkGone = Notification.Name("com.yap-dictate.ios.artworkGone")

    /// Asks the Mac for a cover. `nil` means it could not be reached.
    typealias Fetcher = @Sendable (_ id: String, _ cachedEtag: String?) async -> YapArtworkResponse?

    enum Policy: Sendable {
        /// Use what is on disk when it is the version the Vibes named; ask the Mac otherwise.
        case ifStale
        /// Always ask the Mac, conditionally. Pull-to-refresh.
        case revalidate
    }

    /// What became of one request, for the diagnostic log.
    enum Outcome: String, Sendable {
        /// Already on disk in the right version; the Mac was not asked.
        case cached
        /// `304 Not Modified`.
        case notModified = "not_modified"
        /// `200 OK`, saved.
        case downloaded
        /// `404` or `410`: the Mac has no such cover any more, and now neither has this iPhone.
        case gone
        /// The Mac could not be reached, or sent something that is not an image or not the
        /// version that was asked for.
        case failed
    }

    private let directory: URL
    /// Where the copies for the widgets go. `nil`: this cache keeps none.
    private let widgetStore: YapSharedStore?
    private let fileManager = FileManager.default
    private let memory = Memory()
    private var inFlight: [YapArtworkReference: Task<(UIImage?, Outcome), Never>] = [:]
    /// Goes up when the cache is emptied, so a download that was under way is not kept.
    private var generation = 0
    /// Covers that were purged while a request for them was under way: what comes back is
    /// not kept.
    private var unwanted = Set<YapArtworkReference>()
    /// What Privacy Lock leaves. Read and changed without waiting for the actor.
    private let lock = PrivacyLock()
    /// The covers Today's Vibe draws, as the last saved Vibes name them. Read once, and
    /// again after a purge.
    private var widgetIDs: Set<String>?

    /// Decoded covers. `NSCache` is safe to use from any thread, which is what lets a view
    /// read one without waiting for the actor.
    ///
    /// Whole covers and thumbnails are kept apart: a few covers of four megabytes each would
    /// otherwise push out every row of a list.
    private final class Memory: @unchecked Sendable {
        private static let wholeBytes = 12 * 1024 * 1024

        private let whole = Memory.cache(bytes: wholeBytes)
        private let small = Memory.cache(bytes: YapArtworkCache.maxMemoryBytes - wholeBytes)
        /// Which covers were ever put in here, and the version of each: `NSCache` does not say
        /// what it holds. There is one version of a cover at a time. Held for every look, so a
        /// picture is never taken for another version of it.
        private let lock = NSLock()
        private var versions: [String: String?] = [:]

        private static func cache(bytes: Int) -> NSCache<NSString, UIImage> {
            let cache = NSCache<NSString, UIImage>()
            cache.totalCostLimit = bytes
            return cache
        }

        private static func cost(_ image: UIImage) -> Int {
            let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
            return max(1, pixels * 4)
        }

        private static func key(_ id: String, _ size: Int) -> NSString {
            "\(id)@\(size)" as NSString
        }

        func image(_ reference: YapArtworkReference) -> UIImage? {
            lock.withLock { isHeld(reference) ? whole.object(forKey: reference.id as NSString) : nil }
        }

        func set(_ image: UIImage, id: String, version: String?) {
            lock.withLock {
                hold(id, version)
                whole.setObject(image, forKey: id as NSString, cost: Self.cost(image))
            }
        }

        func thumbnail(_ reference: YapArtworkReference, size: Int) -> UIImage? {
            lock.withLock { isHeld(reference) ? small.object(forKey: Self.key(reference.id, size)) : nil }
        }

        func setThumbnail(_ image: UIImage, id: String, version: String?, size: Int) {
            lock.withLock {
                hold(id, version)
                small.setObject(image, forKey: Self.key(id, size), cost: Self.cost(image))
            }
        }

        /// What is held, each as the reference that names exactly that.
        func references() -> [YapArtworkReference] {
            lock.withLock { versions.map { YapArtworkReference(id: $0.key, etag: $0.value) } }
        }

        /// Every size of a cover.
        func remove(_ id: String) {
            lock.withLock { drop(id) }
        }

        func removeAll() {
            lock.withLock {
                versions.removeAll()
                whole.removeAllObjects()
                small.removeAllObjects()
            }
        }

        private func isHeld(_ reference: YapArtworkReference) -> Bool {
            versions[reference.id].map { YapArtworkCache.isVersion($0, of: reference) } ?? false
        }

        /// The sizes of another version go first.
        private func hold(_ id: String, _ version: String?) {
            if let held = versions[id], held != version { drop(id) }
            versions[id] = .some(version)
        }

        private func drop(_ id: String) {
            versions[id] = nil
            whole.removeObject(forKey: id as NSString)
            for size in YapArtworkCache.thumbnailSizes {
                small.removeObject(forKey: Self.key(id, size))
            }
        }
    }

    /// The covers there may be while Privacy Lock is on; `nil` while it is off.
    private final class PrivacyLock: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed: Set<YapArtworkReference>?

        func set(_ next: Set<YapArtworkReference>?) {
            lock.withLock { allowed = next }
        }

        var isOn: Bool {
            lock.withLock { allowed != nil }
        }

        /// Whether this very version may be here. One allowed with no version named is allowed
        /// in any.
        func allows(_ reference: YapArtworkReference) -> Bool {
            lock.withLock {
                guard let allowed else { return true }
                return allowed.contains(reference) || allowed.contains(YapArtworkReference(id: reference.id))
            }
        }
    }

    /// Whether a picture of this version is what `reference` names. A reference with no version,
    /// from a Mac that sent none, names whatever there is.
    private static func isVersion(_ version: String?, of reference: YapArtworkReference) -> Bool {
        reference.etag == nil || version == reference.etag
    }

    /// - Parameter widgetStore: the shared container the widgets' copies are kept in. Left
    ///   out, the cache in Caches copies into the App Group and a cache somewhere else
    ///   copies nowhere.
    init(directory: URL? = nil, widgetStore: YapSharedStore? = nil) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = directory ?? caches.appendingPathComponent(Self.directoryName, isDirectory: true)
        self.widgetStore = widgetStore ?? (directory == nil ? YapSharedStore.shared : nil)
    }

    // MARK: - Reading

    /// A cover that is already decoded, without waiting.
    nonisolated func memoryImage(for reference: YapArtworkReference) -> UIImage? {
        lock.allows(reference) ? memory.image(reference) : nil
    }

    /// Privacy Lock leaves these covers, in these versions, and no others. From this call on
    /// nothing else is fetched, read or copied for the widgets, and nothing else is in memory;
    /// the files, and the widgets' copies, go as soon as the cache gets to it. An empty set
    /// leaves none, which is right when it is not known what the covers here are of. `nil` is
    /// the lock switched off: a cover is then fetched again when it is looked at.
    @discardableResult
    nonisolated func seal(allowing allowed: Set<YapArtworkReference>?) -> Task<Void, Never> {
        lock.set(allowed)
        for held in memory.references() where !lock.allows(held) { memory.remove(held.id) }
        return Task { await self.removeSealed() }
    }

    /// Also what was being written, or decoded, while the covers were sealed: that was done by
    /// the time this has its turn.
    private func removeSealed() {
        guard lock.isOn else { return }
        let held = memory.references()
        for reference in held where !lock.allows(reference) { memory.remove(reference.id) }
        let left = Set(memory.references().map(\.id))
        let files = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        let ids = Set(files.map { ($0 as NSString).deletingPathExtension })
            .union(widgetStore?.widgetArtworkIDs() ?? [])
        for id in ids where YapArtwork.isValidID(id) {
            // The widgets' copy was made from the file, or, with the file gone, from the decoded
            // cover. With neither there is nothing to say which version it is.
            let isAllowed = hasFile(id) ? lock.allows(YapArtworkReference(id: id, etag: storedEtag(id))) : left.contains(id)
            if !isAllowed { removeFiles(id) }
        }
    }

    /// The smallest of `thumbnailSizes` that is enough for `maxPixel`.
    nonisolated static func thumbnailSize(for maxPixel: Int) -> Int {
        thumbnailSizes.first { $0 >= maxPixel } ?? maxPixels
    }

    /// A cover that is already decoded at this size, without waiting.
    nonisolated func memoryThumbnail(for reference: YapArtworkReference, maxPixel: Int) -> UIImage? {
        let size = Self.thumbnailSize(for: maxPixel)
        guard size < Self.maxPixels else { return memoryImage(for: reference) }
        return lock.allows(reference) ? memory.thumbnail(reference, size: size) : nil
    }

    /// The cover for `reference`, decoded no larger than it is drawn. From disk when that is
    /// the version the Vibes named, and from the Mac otherwise. `nil` means there is no such
    /// cover here, and one that was shown is to be taken down; a Mac that cannot be reached
    /// removes nothing.
    func thumbnail(for reference: YapArtworkReference, maxPixel: Int, fetch: Fetcher?) async -> UIImage? {
        guard YapArtwork.isValidID(reference.id), lock.allows(reference) else { return nil }
        if let fetch, !isCurrent(reference) {
            _ = await load(reference, fetch: fetch)
        }
        return cachedThumbnail(for: reference, size: Self.thumbnailSize(for: maxPixel))
    }

    private func cachedThumbnail(for reference: YapArtworkReference, size: Int) -> UIImage? {
        guard size < Self.maxPixels else { return cachedImage(for: reference) }
        guard lock.allows(reference) else { return nil }
        let id = reference.id
        if let image = memory.thumbnail(reference, size: size) {
            // The smallest is too small to make the widgets' copy from.
            refreshWidgetCopy(of: id, decoded: size >= YapWidgetArtwork.maxPixels ? image : nil)
            return image
        }
        guard isCurrent(reference),
              let data = try? Data(contentsOf: imageURL(id), options: .mappedIfSafe) else { return nil }
        guard let image = Self.decode(data, maxPixels: size) else {
            removeFiles(id)
            return nil
        }
        memory.setThumbnail(image, id: id, version: storedEtag(id), size: size)
        touch(id)
        refreshWidgetCopy(of: id, data: data)
        return image
    }

    /// The cover that is here, in the version `reference` names, without asking the Mac.
    func cachedImage(for reference: YapArtworkReference) -> UIImage? {
        let id = reference.id
        guard YapArtwork.isValidID(id), lock.allows(reference) else { return nil }
        if let image = memory.image(reference) {
            // Decoded already, so the file is not read, and the widgets' copy would be
            // forgotten: never marked as used, and never made again once it had to make
            // room. A cover Yap goes on showing from memory stays a cover on the widget,
            // made from the decoded cover itself when the file is no longer in Caches.
            refreshWidgetCopy(of: id, decoded: image)
            return image
        }
        guard isCurrent(reference) else { return nil }
        return loadFromDisk(id)
    }

    /// Whether the cover on disk is the version `reference` names.
    func isCurrent(_ reference: YapArtworkReference) -> Bool {
        guard YapArtwork.isValidID(reference.id), hasFile(reference.id) else { return false }
        return Self.isVersion(storedEtag(reference.id), of: reference)
    }

    private func hasFile(_ id: String) -> Bool {
        fileManager.fileExists(atPath: imageURL(id).path)
    }

    /// The cover for `reference`: from disk when that is good enough, from the Mac otherwise.
    /// When the Mac cannot be reached, the cover on disk is still returned if it is the version
    /// that was asked for.
    func image(for reference: YapArtworkReference, policy: Policy = .ifStale, fetch: Fetcher?) async -> UIImage? {
        await load(reference, policy: policy, fetch: fetch).0
    }

    /// As `image(for:)`, and says what happened.
    func load(
        _ reference: YapArtworkReference,
        policy: Policy = .ifStale,
        fetch: Fetcher?
    ) async -> (UIImage?, Outcome) {
        let id = reference.id
        // An id that is not 32 lowercase hex characters never becomes a file name or a path.
        guard YapArtwork.isValidID(id), lock.allows(reference) else { return (nil, .failed) }

        if policy == .ifStale, isCurrent(reference), let image = cachedImage(for: reference) {
            return (image, .cached)
        }
        guard let fetch else {
            let image = cachedImage(for: reference)
            return (image, image == nil ? .failed : .cached)
        }
        // Several views asking for the same cover share one request. Another version of it is
        // another cover.
        if let running = inFlight[reference] {
            return await running.value
        }
        let task = Task { await self.download(reference, fetch: fetch) }
        inFlight[reference] = task
        let result = await task.value
        inFlight[reference] = nil
        return result
    }

    /// Has the cover on disk, ready for when it is looked at. One that is there in the right
    /// version is not decoded for it.
    func prefetch(_ reference: YapArtworkReference, policy: Policy = .ifStale, fetch: Fetcher?) async -> Outcome {
        guard lock.allows(reference) else { return .failed }
        if policy == .ifStale, isCurrent(reference) {
            touch(reference.id)
            refreshWidgetCopy(of: reference.id)
            return .cached
        }
        return await load(reference, policy: policy, fetch: fetch).1
    }

    private func download(_ reference: YapArtworkReference, fetch: Fetcher) async -> (UIImage?, Outcome) {
        let id = reference.id
        // Only a cover that is really there may be answered with "not modified".
        let etag = hasFile(id) ? storedEtag(id) : nil
        let startedIn = generation
        let response = await fetch(id, etag)
        // Emptied while the request was under way (unpaired): this cover is not wanted.
        guard startedIn == generation else { return (nil, .failed) }
        // The Vibes stopped naming it meanwhile: neither is this one.
        guard unwanted.remove(reference) == nil else { return (nil, .failed) }
        // Privacy Lock came on meanwhile, and hides it.
        guard lock.allows(reference) else { return (nil, .failed) }
        switch response {
        case .notModified?:
            touch(id)
            // Reading it sees to the widgets' copy as well, from memory or from the file. It is
            // not read when it is the copy here, and not the version asked for, that the Mac
            // still has.
            if let image = cachedImage(for: reference) {
                return (image, .notModified)
            }
            // The file went missing between the two: nothing to show this time.
            if !hasFile(id) { removeFiles(id) }
            return (nil, .failed)
        case .image(let data, let newEtag)?:
            // The Mac sends what the cover is now, which may have been painted from something
            // else since the Vibes named this version of it. That is not kept, and not shown.
            guard Self.isVersion(newEtag, of: reference), let image = Self.decode(data) else {
                return (cachedImage(for: reference), .failed)
            }
            store(data, etag: newEtag, id: id)
            // The smaller ones in memory are of the version before.
            memory.remove(id)
            memory.set(image, id: id, version: newEtag)
            // Nor does the widgets' copy stay one of the version before.
            if !mirrorForWidgets(data, id: id) { removeWidgetCopy(id) }
            return (image, .downloaded)
        case .gone?:
            // Off the disk, out of memory and out of the widgets' container, now.
            removeFiles(id)
            NotificationCenter.default.post(name: Self.artworkGone, object: id)
            return (nil, .gone)
        case nil:
            return (cachedImage(for: reference), .failed)
        }
    }

    // MARK: - Disk

    private func imageURL(_ id: String) -> URL {
        directory.appendingPathComponent("\(id).img", isDirectory: false)
    }

    private func etagURL(_ id: String) -> URL {
        directory.appendingPathComponent("\(id).etag", isDirectory: false)
    }

    private func storedEtag(_ id: String) -> String? {
        guard let data = try? Data(contentsOf: etagURL(id)), data.count <= 256,
              let text = String(data: data, encoding: .utf8), YapArtwork.isValidEtag(text) else { return nil }
        return text
    }

    private func loadFromDisk(_ id: String) -> UIImage? {
        guard let data = try? Data(contentsOf: imageURL(id), options: .mappedIfSafe) else { return nil }
        guard let image = Self.decode(data) else {
            // Not an image any more: forget it so it is downloaded again.
            removeFiles(id)
            return nil
        }
        memory.set(image, id: id, version: storedEtag(id))
        touch(id)
        refreshWidgetCopy(of: id, data: data)
        return image
    }

    private func store(_ data: Data, etag: String?, id: String) {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // The version goes first and comes last: if Yap ends in between, the picture there is
        // has none, and is not taken for the one before.
        try? fileManager.removeItem(at: etagURL(id))
        do {
            try data.write(to: imageURL(id), options: .atomic)
        } catch {
            // The one before is not left to be taken for this one.
            try? fileManager.removeItem(at: imageURL(id))
            return
        }
        if let etag, YapArtwork.isValidEtag(etag) {
            try? Data(etag.utf8).write(to: etagURL(id), options: .atomic)
        }
        prune(keeping: id)
    }

    private func removeFiles(_ id: String) {
        try? fileManager.removeItem(at: imageURL(id))
        try? fileManager.removeItem(at: etagURL(id))
        memory.remove(id)
        // A cover that is gone is not left behind for the widgets.
        removeWidgetCopy(id)
    }

    private func removeWidgetCopy(_ id: String) {
        guard let widgetStore, widgetStore.hasWidgetArtwork(id: id) else { return }
        widgetStore.removeWidgetArtwork(id: id)
        announceWidgetArtworkChange()
    }

    /// Marks a cover as just used, which is what the pruning goes by.
    private func touch(_ id: String) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: imageURL(id).path)
    }

    /// Removes the covers used longest ago until at most `maxImages` and `maxBytes` are left.
    /// The cover that was just saved always stays.
    private func prune(keeping kept: String) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }

        var covers: [(id: String, used: Date, bytes: Int)] = []
        for file in files {
            let id = file.deletingPathExtension().lastPathComponent
            guard YapArtwork.isValidID(id) else {
                // Nothing but covers belongs here.
                try? fileManager.removeItem(at: file)
                continue
            }
            guard file.pathExtension == "img" else {
                if !hasFile(id) { try? fileManager.removeItem(at: file) }
                continue
            }
            let values = try? file.resourceValues(forKeys: Set(keys))
            covers.append((id, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0))
        }
        covers.sort { $0.used > $1.used }

        var count = 0
        var bytes = 0
        for cover in covers {
            let fits = count < Self.maxImages && bytes + cover.bytes <= Self.maxBytes
            if cover.id == kept || fits {
                count += 1
                bytes += cover.bytes
            } else {
                removeFiles(cover.id)
            }
        }
    }

    /// Removes every cover whose id is not in `keep`: from disk, from memory and from the
    /// widgets' container, which keeps no more than the covers Today's Vibe draws. Called with
    /// what the Mac's newest Vibes name, once they are saved.
    func purge(keeping keep: Set<String>) {
        unwanted.formUnion(inFlight.keys.filter { !keep.contains($0.id) })
        let files = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        // In memory too, with no file: iOS may have emptied Caches under a cover still decoded.
        let ids = Set(files.map { ($0 as NSString).deletingPathExtension }).union(memory.references().map(\.id))
        for id in ids where YapArtwork.isValidID(id) && !keep.contains(id) {
            removeFiles(id)
        }
        widgetIDs = nil
        guard let widgetStore else { return }
        let drawn = drawnByWidgets(widgetStore).intersection(keep)
        let stale = widgetStore.widgetArtworkIDs().filter { !drawn.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale { widgetStore.removeWidgetArtwork(id: id) }
        announceWidgetArtworkChange()
    }

    /// How many covers are on disk.
    func count() -> Int {
        let files = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".img") }.count
    }

    /// Unpairing: the covers belonged to that Mac.
    func removeAll() {
        generation += 1
        inFlight.removeAll()
        unwanted.removeAll()
        widgetIDs = nil
        memory.removeAll()
        try? fileManager.removeItem(at: directory)
        // So did the copies the widgets were drawing.
        if let widgetStore {
            widgetStore.clearWidgetArtwork()
            announceWidgetArtworkChange()
        }
    }

    // MARK: - Copies For The Widgets

    /// How many covers the widgets have a copy of.
    func widgetCopyCount() -> Int {
        widgetStore?.widgetArtworkIDs().count ?? 0
    }

    /// Removes the widgets' copy of every cover Privacy Lock hides. The copies are checked
    /// each time one is written; this is for the moment a photo becomes private, or the
    /// lock is switched on, with nothing being downloaded.
    func purgePrivateWidgetArtwork() {
        guard let widgetStore, widgetStore.purgePrivateWidgetArtwork() > 0 else { return }
        announceWidgetArtworkChange()
    }

    /// The covers there may be a copy of: what the saved Vibes have Today's Vibe draw. A
    /// meeting's or a moment's cover is none of them, and never leaves Caches.
    private func drawnByWidgets(_ widgetStore: YapSharedStore) -> Set<String> {
        if let widgetIDs { return widgetIDs }
        let ids = widgetStore.loadVibesSnapshot()?.widgetArtworkIDs() ?? []
        widgetIDs = ids
        return ids
    }

    /// Writes the widgets' copy of a cover: at most `YapWidgetArtwork.maxPixels` on its
    /// longer side, as a JPEG. Says whether a copy was written.
    @discardableResult
    private func mirrorForWidgets(_ data: Data, id: String) -> Bool {
        guard let widgetStore else { return false }
        // The Mac made this cover from a photo Privacy Lock hides: no copy, lock on or off.
        let privateIDs = widgetStore.privateCoverArtworkIDs()
        guard !privateIDs.contains(id) else {
            if widgetStore.hasWidgetArtwork(id: id) {
                widgetStore.removeWidgetArtwork(id: id)
                announceWidgetArtworkChange()
            }
            return false
        }
        guard drawnByWidgets(widgetStore).contains(id) else { return false }
        guard let jpeg = YapWidgetArtwork.thumbnailJPEG(from: data) else { return false }
        keepCopiesTheWidgetsDraw(in: widgetStore)
        guard widgetStore.saveWidgetArtwork(jpegData: jpeg, id: id, privateIDs: privateIDs) else { return false }
        announceWidgetArtworkChange()
        return true
    }

    /// Room is made by removing the copies used longest ago, and looking through a month
    /// of Vibes reads more covers than there is room for, the newest day's first. So
    /// before a copy is written, the ones Today's Vibe draws (the persona's and the newest
    /// days') are marked as used, and they are never the ones that go.
    private func keepCopiesTheWidgetsDraw(in widgetStore: YapSharedStore) {
        guard let vibes = widgetStore.loadVibesSnapshot() else { return }
        let drawn = [vibes.persona?.artworkId]
            + vibes.days.prefix(YapVibesWidgetSnapshot.recentDayLimit).map(\.artworkId)
        for id in drawn.compactMap({ $0 }) where widgetStore.hasWidgetArtwork(id: id) {
            widgetStore.touchWidgetArtwork(id: id)
        }
    }

    /// A cover was read, not downloaded: its copy is marked as used, and made if it is
    /// missing (a cover from before the widgets, or one that had to make room).
    ///
    /// - Parameter decoded: the cover as it is in memory. The copy is made from it when
    ///   the file cannot be: iOS empties Caches when space is short, and a cover that is
    ///   still decoded goes on being shown in Yap with no file behind it.
    private func refreshWidgetCopy(of id: String, data: Data? = nil, decoded: UIImage? = nil) {
        guard let widgetStore else { return }
        let privateIDs = widgetStore.privateCoverArtworkIDs()
        if widgetStore.hasWidgetArtwork(id: id) {
            if privateIDs.contains(id) {
                widgetStore.removeWidgetArtwork(id: id)
                announceWidgetArtworkChange()
            } else {
                widgetStore.touchWidgetArtwork(id: id)
            }
            return
        }
        guard !privateIDs.contains(id) else { return }
        // Asked before anything is read or encoded: most covers get no copy.
        guard drawnByWidgets(widgetStore).contains(id) else { return }
        if let data = data ?? (try? Data(contentsOf: imageURL(id), options: .mappedIfSafe)),
           mirrorForWidgets(data, id: id) {
            return
        }
        // No file, or not one a copy can be made from. As a PNG the decoded cover loses
        // nothing, and it goes the way the file would have: the same size, the same JPEG,
        // the same check for a private cover and the same room kept for today's.
        guard let decoded, let lossless = decoded.pngData() else { return }
        mirrorForWidgets(lossless, id: id)
    }

    private func announceWidgetArtworkChange() {
        NotificationCenter.default.post(name: Self.widgetArtworkDidChange, object: nil)
    }

    // MARK: - Decoding

    /// Decodes at most `maxPixels` on the longest side, ready to draw. `nil` for anything
    /// that is not an image.
    private static func decode(_ data: Data, maxPixels: Int = YapArtworkCache.maxPixels) -> UIImage? {
        guard !data.isEmpty, data.count <= YapArtwork.maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

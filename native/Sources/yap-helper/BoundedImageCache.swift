import AppKit
import ImageIO

/// A small least-recently-used cache of decoded pictures with one decode per picture at a time.
///
/// `evict` is a promise, which `NSCache` cannot make: once it returns, the picture is not in the
/// cache, and a decode of it already under way neither puts it back nor hands it to anyone. That
/// is what lets a picture leave memory the instant the Ambient Vault locks.
final class BoundedImageCache: @unchecked Sendable {
    /// A decoded image crossing from the decoding task. Never changed after it is made.
    struct Decoded: @unchecked Sendable {
        let image: CGImage
    }

    private struct Entry {
        let image: NSImage
        let cost: Int
        var used: UInt64
    }

    private struct Flight {
        let id: UInt64
        let task: Task<Decoded?, Never>
        var waiters: Int
    }

    let countLimit: Int
    let costLimit: Int

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var flights: [String: Flight] = [:]
    private var cost = 0
    private var clock: UInt64 = 0

    init(countLimit: Int, costLimit: Int) {
        self.countLimit = max(1, countLimit)
        self.costLimit = max(1, costLimit)
        ImageMemoryPressure.shared.register(self)
    }

    var count: Int { lock.withLock { entries.count } }
    var totalCost: Int { lock.withLock { cost } }

    /// The picture if it is decoded already. No I/O; safe while drawing.
    func cached(_ key: String) -> NSImage? {
        lock.withLock { touch(key) }
    }

    /// The picture, decoded on a background task the first time. Asking again while it is being
    /// decoded waits for that decode; when nobody waits any more (every row scrolled away), a
    /// decode that has not begun never does. Nil when it could not be read, or was evicted.
    func image(_ key: String, priority: TaskPriority = .utility, decode: @escaping @Sendable () -> CGImage?) async -> NSImage? {
        let (hit, flight) = lock.withLock { () -> (NSImage?, Flight?) in
            if let hit = touch(key) { return (hit, nil) }
            if var running = flights[key] {
                running.waiters += 1
                flights[key] = running
                return (nil, running)
            }
            clock &+= 1
            let started = Flight(
                id: clock,
                task: Task.detached(priority: priority) { Task.isCancelled ? nil : decode().map(Decoded.init) },
                waiters: 1)
            flights[key] = started
            return (nil, started)
        }
        if let hit { return hit }
        guard let flight else { return nil }
        let decoded = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            leave(key, flight.id)
        }
        return finish(key, flight.id, decoded, cancelled: Task.isCancelled)
    }

    func evict(_ keys: some Sequence<String>) {
        lock.withLock {
            for key in keys {
                flights.removeValue(forKey: key)?.task.cancel()
                if let gone = entries.removeValue(forKey: key) { cost -= gone.cost }
            }
        }
    }

    /// Everything, and every decode under way.
    func removeAll() {
        lock.withLock {
            for flight in flights.values { flight.task.cancel() }
            flights = [:]
            entries = [:]
            cost = 0
        }
    }

    /// Gives memory back without disturbing decodes a visible view is waiting for.
    func trim(toFraction fraction: Double) {
        lock.withLock { shrink(count: Int(Double(countLimit) * fraction), cost: Int(Double(costLimit) * fraction)) }
    }

    // MARK: Under the lock

    private func touch(_ key: String) -> NSImage? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.used = clock
        entries[key] = entry
        return entry.image
    }

    private func shrink(count: Int, cost limit: Int) {
        guard entries.count > count || cost > limit else { return }
        for (key, entry) in entries.sorted(by: { $0.value.used < $1.value.used }) {
            guard entries.count > count || cost > limit else { return }
            entries[key] = nil
            cost -= entry.cost
        }
    }

    // MARK: Flights

    /// One waiter gave up. The decode is cancelled with the last of them.
    private func leave(_ key: String, _ id: UInt64) {
        lock.withLock {
            guard var flight = flights[key], flight.id == id else { return }
            flight.waiters -= 1
            if flight.waiters <= 0 {
                flight.task.cancel()
                flights[key] = nil
            } else {
                flights[key] = flight
            }
        }
    }

    private func finish(_ key: String, _ id: UInt64, _ decoded: Decoded?, cancelled: Bool) -> NSImage? {
        lock.withLock {
            guard flights[key]?.id == id else {
                // Another waiter stored it first, or it was evicted while it was being decoded.
                return cancelled || decoded == nil ? nil : touch(key)
            }
            flights[key] = nil
            guard let image = decoded?.image else { return nil }
            let picture = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            let bytes = max(1, image.bytesPerRow * image.height)
            clock &+= 1
            if let old = entries.updateValue(Entry(image: picture, cost: bytes, used: clock), forKey: key) { cost -= old.cost }
            cost += bytes
            shrink(count: countLimit, cost: costLimit)
            return cancelled ? nil : picture
        }
    }
}

/// Shrinks every `BoundedImageCache` when macOS says memory is short. One kernel event source:
/// it costs nothing while memory is fine.
final class ImageMemoryPressure: @unchecked Sendable {
    static let shared = ImageMemoryPressure()

    private struct Weak { weak var cache: BoundedImageCache? }

    private let lock = NSLock()
    private var caches: [Weak] = []
    private let source: DispatchSourceMemoryPressure

    private init() {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            relieve(critical: source.data.contains(.critical))
        }
        source.activate()
    }

    func register(_ cache: BoundedImageCache) {
        lock.withLock {
            caches.removeAll { $0.cache == nil }
            caches.append(Weak(cache: cache))
        }
    }

    func relieve(critical: Bool) {
        for entry in lock.withLock({ caches }) { entry.cache?.trim(toFraction: critical ? 0 : 0.25) }
    }
}

/// Covers as small as a meeting row draws them. A row is 46 points wide: decoding the whole
/// 768×384 painting for it held 1.1 MB per row and let only some twenty rows stay in memory, so
/// scrolling the library back decoded them all over again.
enum CoverThumbnailCache {
    /// Longest edge in pixels: the square crop of a 2:1 cover at 46 pt, on a Retina display.
    static let pixels = 256

    static let cache: BoundedImageCache = {
        let cache = BoundedImageCache(countLimit: 240, costLimit: 24 * 1024 * 1024)
        // A cover painted again at the same path. Posted from whichever thread saved it, and
        // handled there, before any view hears of it.
        repaint = NotificationCenter.default.addObserver(
            forName: LocalImageGenerator.coverPaletteDidChangeNotification, object: nil, queue: nil
        ) { note in
            if let path = note.object as? String { cache.evict([key(URL(fileURLWithPath: path))]) }
        }
        return cache
    }()

    nonisolated(unsafe) private static var repaint: NSObjectProtocol?

    static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    static func memory(_ url: URL) -> CoverAsset? {
        cache.cached(key(url)).map { CoverAsset(image: $0, palette: CoverColorPalette.memoryPalette(at: url)) }
    }

    static func load(_ url: URL) async -> CoverAsset? {
        let image = await cache.image(key(url), priority: .userInitiated) {
            // The palette is read here too, so drawing the row finds it in memory.
            guard let image = decode(url) else { return nil }
            _ = CoverColorPalette.loadOrExtract(forImageAt: url)
            return image
        }
        return image.map { CoverAsset(image: $0, palette: CoverColorPalette.memoryPalette(at: url)) }
    }

    static func decode(_ url: URL, maxPixels: Int = pixels) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

import Foundation
import YapCore

/// The film recipes on this iPhone, in Yap's own Application Support: what each is called and how it
/// is set, and its colour table in a file that Yap named. No extension reads any of it.
///
/// Under Privacy Lock what they are called is not shown, and no file is taken in (`YapFilmRecipeAccess`).
/// The one that is chosen goes on being used: a photo cannot be given its recipe later.
@MainActor
final class YapFilmRecipeStore: ObservableObject {
    static let shared = YapFilmRecipeStore()

    enum Outcome: Equatable {
        case kept(UUID)
        case locked
        case full
        case refused(YapCubeLUTParser.Failure)
        /// It could not be read, or not be kept.
        case failed

        var message: String? {
            switch self {
            case .kept, .locked: return nil
            case .full: return "Delete a recipe first. There is room for \(YapFilmRecipeStore.limit)."
            case .failed: return "That file couldn't be added."
            case .refused(let failure):
                switch failure {
                case .oneDimensional: return "Yap needs a 3D .cube file. This one is 1D."
                case .tooLarge: return "That file is over 10 MB."
                case .badSize: return "Yap reads 3D .cube files up to 65 points a side."
                default: return "That isn't a .cube file Yap can read."
                }
            }
        }
    }

    /// Each has a table of about 430 KB.
    nonisolated static let limit = 40

    @Published private var recipes: [YapFilmRecipe] = []
    @Published private var stockTweaks: [UUID: YapFilmRecipe] = [:]

    private init() {
        recipes = Self.load()
        stockTweaks = Self.loadStockTweaks()
    }

    /// The saved settings say, as of now, that Privacy Lock is off.
    func isOpen() -> Bool { YapFilmRecipeAccess.isOpen(.shared) }

    /// The user-imported recipes as they may be shown: none under Privacy Lock.
    var shown: [YapFilmRecipe] {
        YapFilmRecipeAccess.shown(recipes, isOpen: isOpen())
    }

    /// Built-in film stocks with any saved user adjustments: none under Privacy Lock.
    var builtInShown: [YapFilmRecipe] {
        guard isOpen() else { return [] }
        return YapBuiltInFilmStock.all.map { stock in
            stockTweaks[stock.id] ?? stock.makeRecipe()
        }
    }

    /// All selectable film stocks & imported `.cube` recipes: none under Privacy Lock.
    var allShown: [YapFilmRecipe] {
        builtInShown + shown
    }

    func isBuiltIn(_ id: UUID) -> Bool {
        YapBuiltInFilmStock.stock(id: id) != nil
    }

    /// The one that is chosen, to be used and not to be named.
    func armed(_ id: String) -> YapFilmRecipe? {
        guard !id.isEmpty else { return nil }
        if let custom = recipes.first(where: { $0.id.uuidString == id }) { return custom }
        guard let uuid = UUID(uuidString: id), let stock = YapBuiltInFilmStock.stock(id: uuid) else { return nil }
        return stockTweaks[uuid] ?? stock.makeRecipe()
    }

    // MARK: Changes

    /// Takes in a `.cube` file the user picked.
    func bringIn(_ url: URL) async -> Outcome {
        guard isOpen() else { return .locked }
        guard recipes.count < Self.limit else { return .full }
        let startedAt = Date()
        let result = await Task.detached(priority: .userInitiated) { Self.read(url) }.value
        // The lock can have come on while it was read.
        guard isOpen() else { return .locked }
        switch result {
        case .failure(let failure as YapCubeLUTParser.Failure):
            yapLog(.app, "camera.film_refused", ["ms": Int(Date().timeIntervalSince(startedAt) * 1000)])
            return .refused(failure)
        case .failure:
            return .failed
        case .success(let table):
            return keep(table, called: url.deletingPathExtension().lastPathComponent, since: startedAt)
        }
    }

    private func keep(_ table: YapCubeLUT, called name: String, since startedAt: Date) -> Outcome {
        let id = UUID(), stored = table.stored
        guard recipes.count < Self.limit,
              let recipe = YapFilmRecipe(id: id, name: name, cubeFileName: YapFilmRecipe.cubeFileName(for: UUID())),
              let file = Self.file(of: recipe), Self.write(stored, to: file) else { return .failed }
        guard save(recipes + [recipe]) else {
            try? FileManager.default.removeItem(at: file)
            return .failed
        }
        yapLog(.app, "camera.film_added", [
            "side": table.side, "bytes": stored.count, "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        return .kept(id)
    }

    func change(_ recipe: YapFilmRecipe) {
        guard isOpen() else { return }
        if let index = recipes.firstIndex(where: { $0.id == recipe.id }) {
            guard recipes[index] != recipe else { return }
            var changed = recipes
            changed[index] = recipe
            save(changed)
        } else if YapBuiltInFilmStock.stock(id: recipe.id) != nil {
            guard stockTweaks[recipe.id] != recipe else { return }
            var next = stockTweaks
            next[recipe.id] = recipe
            saveStockTweaks(next)
        }
    }

    func resetBuiltIn(_ id: UUID) {
        guard isOpen(), stockTweaks[id] != nil else { return }
        var next = stockTweaks
        next.removeValue(forKey: id)
        saveStockTweaks(next)
    }

    func remove(_ id: UUID) {
        guard isOpen(), let recipe = recipes.first(where: { $0.id == id }) else { return }
        guard save(recipes.filter { $0.id != id }) else { return }
        if let file = Self.file(of: recipe) { try? FileManager.default.removeItem(at: file) }
    }

    @discardableResult
    private func save(_ next: [YapFilmRecipe]) -> Bool {
        guard let list = Self.folder?.appendingPathComponent("recipes.json"), let data = try? JSONEncoder().encode(next),
              Self.write(data, to: list) else { return false }
        recipes = next
        return true
    }

    private func saveStockTweaks(_ next: [UUID: YapFilmRecipe]) {
        guard let list = Self.folder?.appendingPathComponent("stock-tweaks.json"),
              let data = try? JSONEncoder().encode(Array(next.values)),
              Self.write(data, to: list) else { return }
        stockTweaks = next
    }

    // MARK: Files

    private nonisolated static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Film Recipes", isDirectory: true)

    /// `nil` for a name that Yap did not make.
    private nonisolated static func file(of recipe: YapFilmRecipe) -> URL? {
        guard YapFilmRecipe.isCubeFileName(recipe.cubeFileName) else { return nil }
        return folder?.appendingPathComponent(recipe.cubeFileName, isDirectory: false)
    }

    private nonisolated static func write(_ data: Data, to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
            return true
        } catch {
            return false
        }
    }

    /// One recipe that cannot be read costs none of the others.
    private nonisolated static func load() -> [YapFilmRecipe] {
        struct Kept: Decodable {
            let recipe: YapFilmRecipe?
            init(from decoder: Decoder) throws { recipe = try? YapFilmRecipe(from: decoder) }
        }
        guard let list = folder?.appendingPathComponent("recipes.json"), let data = bytes(of: list, atMost: 1_000_000),
              let kept = try? JSONDecoder().decode([Kept].self, from: data) else { return [] }
        return Array(kept.compactMap(\.recipe).prefix(limit))
    }

    private nonisolated static func loadStockTweaks() -> [UUID: YapFilmRecipe] {
        struct Kept: Decodable {
            let recipe: YapFilmRecipe?
            init(from decoder: Decoder) throws { recipe = try? YapFilmRecipe(from: decoder) }
        }
        guard let list = folder?.appendingPathComponent("stock-tweaks.json"), let data = bytes(of: list, atMost: 200_000),
              let kept = try? JSONDecoder().decode([Kept].self, from: data) else { return [:] }
        var map: [UUID: YapFilmRecipe] = [:]
        for item in kept.compactMap(\.recipe) where YapBuiltInFilmStock.stock(id: item.id) != nil {
            map[item.id] = item
        }
        return map
    }

    /// No more of a file than `most`. One byte more is asked for, to see that there is none.
    private nonisolated static func bytes(of url: URL, atMost most: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: most + 1), data.count <= most else { return nil }
        return data
    }

    private nonisolated static func read(_ url: URL) -> Result<YapCubeLUT, Error> {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<YapCubeLUT, Error> = .failure(CocoaError(.fileReadUnknown))
        // One in iCloud Drive may still have to be fetched, which this waits for.
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: nil) { url in
            result = Result {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                // The reader refuses one byte too many.
                return try YapCubeLUTParser.parse(try handle.read(upToCount: YapCubeLUTParser.maxBytes + 1) ?? Data())
            }
        }
        return result
    }

    // MARK: Drawing

    /// The last recipe that was drawn, as it was set. The viewfinder and the photo ask for the same one.
    /// Under Privacy Lock nothing is read, and nothing is kept.
    private final class Drawn: @unchecked Sendable {
        private let lock = NSLock()
        private var table: (file: String, lut: YapCubeLUT)?
        private var last: (recipe: YapFilmRecipe, grade: YapFilmGrade)?

        func forget() {
            lock.withLock { (table, last) = (nil, nil) }
        }

        func grade(_ recipe: YapFilmRecipe, isOpen: () -> Bool, load: () -> YapCubeLUT?) -> YapFilmGrade? {
            lock.withLock {
                guard isOpen() else { return nil }
                if let last, last.recipe == recipe { return last.grade }
                if table?.file != recipe.cubeFileName {
                    let read = load()
                    // The lock can have come on meanwhile, and what was kept was forgotten before this.
                    guard isOpen() else { return nil }
                    table = read.map { (recipe.cubeFileName, $0) }
                }
                guard let table else { return nil }
                let grade = recipe.grade(table.lut)
                last = (recipe, grade)
                return grade
            }
        }
    }

    private nonisolated static let drawn = Drawn()

    /// Privacy Lock came on.
    nonisolated static func forgetDrawn() { drawn.forget() }

    /// `recipe` for the filter. Reads the table's file the first time: not on the main thread. `nil` when
    /// that is gone, and under Privacy Lock.
    nonisolated static func grade(_ recipe: YapFilmRecipe) -> YapFilmGrade? {
        drawn.grade(recipe, isOpen: { YapFilmRecipeAccess.isOpen(.shared) }) {
            if let stock = YapBuiltInFilmStock.stock(id: recipe.id) {
                return stock.lut()
            }
            return file(of: recipe).flatMap { bytes(of: $0, atMost: YapCubeLUT.maxStoredBytes) }.flatMap { YapCubeLUT(stored: $0) }
        }
    }
}

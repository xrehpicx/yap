import Combine
import SwiftUI
import YapCore

// What the photographer sets on the camera besides the lens: Natural, the shape and the film recipe.
// The camera has one of these and asks it at a few places: as the shutter is pressed, for what the
// viewfinder shows, and for what a deck shows.

/// The film recipe over the viewfinder's picture. Its grain is only in the photo.
///
/// Natural by itself is not drawn: what it leaves out is done to photos and never to the viewfinder.
struct YapFilmStage: YapViewfinderStage, Equatable {
    let grade: YapFilmGrade
    private let cube: Cube

    init(grade: YapFilmGrade) {
        self.grade = grade
        cube = Cube(grade)
    }

    func draw(_ frame: CIImage) -> CIImage { cube.draw(frame) }

    static func == (one: YapFilmStage, other: YapFilmStage) -> Bool { one.grade == other.grade }

    /// The one filter for every frame, with the table in it, and not a new one 60 times a second. A
    /// filter is for one thread at a time.
    private final class Cube: @unchecked Sendable {
        private let lock = NSLock()
        private let filter: CIFilter
        private let halation: Double

        init(_ grade: YapFilmGrade) {
            filter = YapFilmDeveloper.filter(for: grade)
            halation = grade.halation
        }

        func draw(_ frame: CIImage) -> CIImage {
            lock.withLock {
                let input = halation > 0.04 ? YapFilmDeveloper.halation(halation, over: frame, radiusScale: 0.75) : frame
                filter.setValue(input, forKey: kCIInputImageKey)
                // The camera wants its frame back.
                defer { filter.setValue(nil, forKey: kCIInputImageKey) }
                return filter.outputImage ?? frame
            }
        }
    }
}

@MainActor
final class YapCameraCraft: ObservableObject {
    nonisolated static let naturalKey = "yap.camera.natural"
    nonisolated static let ratioKey = "yap.camera.ratio"
    nonisolated static let rebateKey = "yap.camera.rebate"

    @AppStorage(naturalKey) var isNatural = false
    @AppStorage(ratioKey) var ratio = YapCameraAspectRatio.native
    @AppStorage(rebateKey) var rebate = YapFilmRebateStyle.none
    /// The recipe that is chosen, by its number. What it is called is only asked for to be shown.
    @AppStorage("yap.camera.recipe") private(set) var recipeID = ""

    /// The row under the button at the top is open.
    @Published var isOpen = false
    /// The page with the recipes is up.
    @Published var isShowingRecipes = false
    /// The recipe for the viewfinder. `nil` without one, and nothing is drawn then.
    @Published private(set) var stage: YapFilmStage?
    /// Where the camera's picture is on the screen.
    var viewport = YapFramelineViewport(width: 0, height: 0, isLandscape: false)

    let store: YapFilmRecipeStore
    private var subscription: AnyCancellable?
    private var loading: Task<Void, Never>?

    init(store: YapFilmRecipeStore? = nil) {
        self.store = store ?? .shared
        // It says so before it changes.
        subscription = self.store.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.recipesChanged() }
        refreshStage()
    }

    /// The camera is closed. Privacy Lock coming on later finds nothing in memory.
    deinit {
        loading?.cancel()
        YapFilmRecipeStore.forgetDrawn()
    }

    private var recipe: YapFilmRecipe? { store.armed(recipeID) }

    func choose(_ id: UUID?) {
        recipeID = id?.uuidString ?? ""
        refreshStage()
    }

    /// Privacy Lock came on. What is chosen stays chosen, and nothing of its table is kept in memory.
    func close() {
        isOpen = false
        isShowingRecipes = false
        loading?.cancel()
        if stage != nil { stage = nil }
        YapFilmRecipeStore.forgetDrawn()
    }

    /// - Parameter showsName: the name is asked for, and with it the saved settings whether it may be shown.
    func state(showsName: Bool) -> YapCameraCraftState {
        let activeName: String? = {
            guard showsName, !recipeID.isEmpty else { return nil }
            return store.allShown.first { $0.id.uuidString == recipeID }?.name
        }()
        return YapCameraCraftState(
            isNatural: isNatural, ratio: ratio, hasRecipe: recipe != nil,
            recipeName: activeName, rebate: rebate
        )
    }

    func applyKit(_ kit: YapCameraKit) {
        isNatural = kit.isNatural
        ratio = kit.ratio
        rebate = kit.rebate
        choose(kit.stockID)
    }

    /// What the photo that is about to be taken is to become.
    ///
    /// - Parameter kind: what it is taken as. What is there to be read is taken as it is, as Day Look
    ///   leaves it: the recipe could not be taken out of it again, and its text is read from the photo.
    /// - Parameter hasPage: a page's edge is on the screen. It is laid flat, and there is no shape to cut.
    func atShutter(kind: YapVisualMomentKind, hasPage: Bool) -> YapFilmOrder? {
        let isBypassed = YapFilmRecipe.isBypassed(kind: kind, hasPage: hasPage)
        let activeRecipe = isBypassed ? nil : recipe
        let stockCode: String? = activeRecipe.map { rec in
            YapBuiltInFilmStock.stock(id: rec.id)?.code ?? String(rec.name.prefix(8))
        }
        let order = YapFilmOrder(
            recipe: activeRecipe,
            isNatural: isNatural && !isBypassed,
            ratio: hasPage ? .native : ratio,
            rebate: isBypassed ? .none : rebate,
            stockCode: stockCode,
            capturedAt: Date(),
            viewport: viewport
        )
        return order.isAnything ? order : nil
    }

    private func recipesChanged() {
        if !recipeID.isEmpty, recipe == nil { recipeID = "" }
        refreshStage()
    }

    /// The table is read and set up off the main thread. The photo does not wait for this. Under Privacy
    /// Lock there is none, and whoever starts the camera again asks for it again.
    func refreshStage() {
        loading?.cancel()
        guard let recipe, store.isOpen() else {
            if stage != nil { stage = nil }
            YapFilmRecipeStore.forgetDrawn()
            return
        }
        loading = Task { [weak self] in
            let grade = await Task.detached(priority: .userInitiated) { YapFilmRecipeStore.grade(recipe) }.value
            guard !Task.isCancelled, let self else { return }
            // The lock can have come on while it was read.
            let next = store.isOpen() ? grade.map(YapFilmStage.init) : nil
            if stage != next { stage = next }
        }
    }
}

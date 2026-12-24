import Combine
import SwiftUI
import YapCore

// What the photographer sets on the camera besides the lens: Natural, the shape and the film recipe.
// The camera has one of these and asks it at a few places: as the shutter is pressed, for what the
// viewfinder shows, and for what a deck shows.

/// What a deck may show of it.
struct YapCameraCraftState: Equatable {
    var isNatural: Bool
    var ratio: YapCameraAspectRatio
    var hasRecipe: Bool
    /// `nil` without a recipe, and under Privacy Lock.
    var recipeName: String?

    /// A photo taken now is not the camera's own.
    var isAnythingOn: Bool { isNatural || hasRecipe || ratio != .native }
}

struct YapCameraCraftActions {
    var toggleNatural: () -> Void
    var setRatio: (YapCameraAspectRatio) -> Void
    var openRecipes: () -> Void
}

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

        init(_ grade: YapFilmGrade) {
            filter = YapFilmDeveloper.filter(for: grade)
        }

        func draw(_ frame: CIImage) -> CIImage {
            lock.withLock {
                filter.setValue(frame, forKey: kCIInputImageKey)
                // The camera wants its frame back.
                defer { filter.setValue(nil, forKey: kCIInputImageKey) }
                return filter.outputImage ?? frame
            }
        }
    }
}

@MainActor
final class YapCameraCraft: ObservableObject {
    @AppStorage("yap.camera.natural") var isNatural = false
    @AppStorage("yap.camera.ratio") var ratio = YapCameraAspectRatio.native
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
    /// Takes the shutter for something that is not one photo, and says whether it has. It is asked once
    /// Privacy Lock is known to be off, and asks again itself before it keeps anything.
    var takeover: ((YapCaptureLook) -> Bool)?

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
        YapCameraCraftState(
            isNatural: isNatural, ratio: ratio, hasRecipe: recipe != nil,
            recipeName: !showsName || recipeID.isEmpty ? nil : store.shown.first { $0.id.uuidString == recipeID }?.name
        )
    }

    /// What the photo that is about to be taken is to become.
    ///
    /// - Parameter kind: what it is taken as. What is there to be read is taken as it is, as Day Look
    ///   leaves it: the recipe could not be taken out of it again, and its text is read from the photo.
    /// - Parameter hasPage: a page's edge is on the screen. It is laid flat, and there is no shape to cut.
    func atShutter(kind: YapVisualMomentKind, hasPage: Bool) -> YapFilmOrder? {
        let isBypassed = YapFilmRecipe.isBypassed(kind: kind, hasPage: hasPage)
        let order = YapFilmOrder(
            recipe: isBypassed ? nil : recipe, isNatural: isNatural && !isBypassed, ratio: hasPage ? .native : ratio, viewport: viewport)
        return order.isAnything ? order : nil
    }

    func takesOver(_ look: YapCaptureLook) -> Bool { takeover?(look) ?? false }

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

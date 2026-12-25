import SwiftUI
import UniformTypeIdentifiers
import YapCore

// The page with the film recipes. The row that leads to it is `YapCameraCraftStrip`.

// MARK: - The Page

/// The recipes there are, how the chosen one is set, and a file for another. Nothing of it is there
/// under Privacy Lock.
struct YapFilmRecipePage: View {
    @ObservedObject var craft: YapCameraCraft
    @ObservedObject var store: YapFilmRecipeStore
    let isPrivacyLocked: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var isImporting = false
    @State private var isReading = false
    @State private var problem: String?
    /// The recipe as its sliders have it, until that is saved.
    @State private var draft: YapFilmRecipe?

    /// `.cube` has no type of its own on iOS, and other files that end in it are refused as they are read.
    private static let types = [UTType(filenameExtension: "cube"), UTType(filenameExtension: "CUBE")].compactMap { $0 }

    var body: some View {
        NavigationStack {
            Group {
                if isPrivacyLocked || !store.isOpen() {
                    ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                } else {
                    list
                }
            }
            .navigationTitle("Film Recipes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("film_recipes_done")
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Color(hex: 0xFF5A1F))
        .onChange(of: isPrivacyLocked) { _, locked in
            guard locked else { return }
            isImporting = false
            draft = nil
            problem = nil
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: Self.types) { bringIn($0) }
    }

    private var list: some View {
        List {
            Section {
                row("None", isChosen: craft.recipeID.isEmpty) { craft.choose(nil) }
                    .accessibilityIdentifier("film_recipe_none")
                ForEach(store.shown) { recipe in
                    row(recipe.name, isChosen: craft.recipeID == recipe.id.uuidString) { craft.choose(recipe.id) }
                        .accessibilityIdentifier("film_recipe_row")
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                guard isOpenNow() else { return }
                                store.remove(recipe.id)
                            }
                            .tint(.red)
                        }
                }
                Button(action: startImport) {
                    HStack {
                        Label("Import .cube File", systemImage: "plus")
                        Spacer(minLength: 0)
                        if isReading { ProgressView() }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .disabled(isReading)
                .accessibilityIdentifier("film_recipe_import")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let problem {
                        Text(problem).foregroundStyle(.red).accessibilityIdentifier("film_recipe_problem")
                    }
                    Text("A recipe becomes part of the photo and can't be removed later. Documents and clips stay as they are.")
                }
            }
            if let recipe = draft ?? chosen {
                Section("Adjust") {
                    slider("Strength", \.strength, in: YapFilmRecipe.strengthBounds, of: recipe)
                    slider("Grain", \.grain, in: YapFilmRecipe.grainBounds, of: recipe)
                    slider("Warmth", \.warmth, in: YapFilmRecipe.tweakBounds, of: recipe)
                    slider("Contrast", \.contrast, in: YapFilmRecipe.tweakBounds, of: recipe)
                }
            }
        }
        // Once a slider rests, whatever moved it: not every way to do that says when it is over.
        .task(id: draft) {
            guard draft != nil, (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
            saveDraft()
        }
        .onChange(of: craft.recipeID) { saveDraft() }
        .onDisappear(perform: saveDraft)
    }

    /// Refused by the store under Privacy Lock.
    private func saveDraft() {
        guard let draft, isOpenNow() else { return }
        store.change(draft)
        self.draft = nil
    }

    private var chosen: YapFilmRecipe? {
        store.shown.first { $0.id.uuidString == craft.recipeID }
    }

    private func row(_ title: String, isChosen: Bool, action: @escaping () -> Void) -> some View {
        Button {
            guard isOpenNow() else { return }
            YapHaptics.light()
            action()
        } label: {
            HStack {
                Text(title).foregroundStyle(Color.primary).lineLimit(1)
                Spacer(minLength: 12)
                if isChosen { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func slider(
        _ title: String, _ path: WritableKeyPath<YapFilmRecipe, Double>, in bounds: ClosedRange<Double>, of recipe: YapFilmRecipe
    ) -> some View {
        HStack(spacing: 14) {
            Text(title).frame(width: 78, alignment: .leading)
            Slider(value: Binding(
                get: { recipe[keyPath: path] },
                set: { value in
                    var next = draft ?? recipe
                    next[keyPath: path] = value
                    draft = next
                }
            ), in: bounds)
            .accessibilityLabel(title)
            .accessibilityIdentifier("film_recipe_\(title.lowercased())")
        }
        .frame(minHeight: 44)
    }

    /// Asked at every touch. The lock can be on in the saved settings before this page has heard of it,
    /// and then the camera is told as well, which closes the page.
    private func isOpenNow() -> Bool {
        guard isPrivacyLocked || !store.isOpen() else { return true }
        isImporting = false
        YapVisualCaptureService.shared.refreshPrivacyLock()
        return false
    }

    private func startImport() {
        guard isOpenNow() else { return }
        problem = nil
        isImporting = true
    }

    private func bringIn(_ picked: Result<URL, Error>) {
        guard case .success(let url) = picked, isOpenNow() else { return }
        isReading = true
        Task { @MainActor in
            let outcome = await store.bringIn(url)
            isReading = false
            guard isOpenNow() else { return }
            problem = outcome.message
            guard case .kept(let id) = outcome else {
                if problem != nil { YapHaptics.warning() }
                return
            }
            craft.choose(id)
            YapHaptics.success()
        }
    }
}

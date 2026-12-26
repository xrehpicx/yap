import CoreMedia
import CoreVideo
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
                row("None", subtitle: "Natural sensor color", swatch: nil, isChosen: craft.recipeID.isEmpty) {
                    craft.choose(nil)
                }
                .accessibilityIdentifier("film_recipe_none")
            }

            Section("Built-In Film Stocks") {
                ForEach(store.builtInShown) { recipe in
                    let stock = YapBuiltInFilmStock.stock(id: recipe.id)
                    row(
                        recipe.name,
                        subtitle: stock.map { "\($0.isoLabel) · \($0.subtitle)" },
                        swatch: stock.map { ($0.swatchLow, $0.swatchHigh) },
                        isChosen: craft.recipeID == recipe.id.uuidString
                    ) {
                        craft.choose(recipe.id)
                    }
                    .accessibilityIdentifier("film_stock_row_\(stock?.code.lowercased() ?? recipe.id.uuidString)")
                }
            }

            Section {
                ForEach(store.shown) { recipe in
                    row(recipe.name, subtitle: "Imported .cube LUT", swatch: nil, isChosen: craft.recipeID == recipe.id.uuidString) {
                        craft.choose(recipe.id)
                    }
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
            } header: {
                Text("Custom .cube LUTs")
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
                    slider("Strength", \.strength, in: YapFilmRecipe.strengthBounds, of: recipe, readout: "\(Int((recipe.strength * 100).rounded()))%")
                    slider("Push / Pull", \.pushPull, in: YapFilmRecipe.pushPullBounds, of: recipe, readout: String(format: "%+.1f EV", recipe.pushPull))
                    slider("Halation", \.halation, in: YapFilmRecipe.halationBounds, of: recipe, readout: "\(Int((recipe.halation * 100).rounded()))%")
                    slider("Grain", \.grain, in: YapFilmRecipe.grainBounds, of: recipe, readout: "\(Int((recipe.grain * 100).rounded()))%")
                    slider("Warmth", \.warmth, in: YapFilmRecipe.tweakBounds, of: recipe, readout: String(format: "%+.0f", recipe.warmth * 100))
                    slider("Contrast", \.contrast, in: YapFilmRecipe.tweakBounds, of: recipe, readout: String(format: "%+.0f", recipe.contrast * 100))
                    if store.isBuiltIn(recipe.id) {
                        Button("Reset to Stock Defaults") {
                            guard isOpenNow() else { return }
                            YapHaptics.light()
                            draft = nil
                            store.resetBuiltIn(recipe.id)
                        }
                        .foregroundStyle(.secondary)
                    }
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
        store.allShown.first { $0.id.uuidString == craft.recipeID }
    }

    private func row(
        _ title: String,
        subtitle: String?,
        swatch: (YapBuiltInFilmStock.Swatch, YapBuiltInFilmStock.Swatch)?,
        isChosen: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            guard isOpenNow() else { return }
            YapHaptics.light()
            action()
        } label: {
            HStack(spacing: 12) {
                if let (low, high) = swatch {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: low.r, green: low.g, blue: low.b),
                                    Color(red: high.r, green: high.g, blue: high.b)
                                ],
                                startPoint: .bottomLeading,
                                endPoint: .topTrailing
                            )
                        )
                        .frame(width: 26, height: 26)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                        )
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.primary).lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                if isChosen { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func slider(
        _ title: String,
        _ path: WritableKeyPath<YapFilmRecipe, Double>,
        in bounds: ClosedRange<Double>,
        of recipe: YapFilmRecipe,
        readout: String
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline)
                Text(readout).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .frame(width: 82, alignment: .leading)
            Slider(value: Binding(
                get: { recipe[keyPath: path] },
                set: { value in
                    var next = draft ?? recipe
                    next[keyPath: path] = value
                    draft = next
                }
            ), in: bounds)
            .accessibilityLabel(title)
            .accessibilityIdentifier("film_recipe_\(title.lowercased().replacingOccurrences(of: " ", with: "_"))")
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

// MARK: - Live 16-Bin Luminance Histogram Watcher

/// Lightweight throttled (8 Hz) luminance histogram sampled directly from camera Y-plane pixels.
/// Active only while the Studio drawer is open; tears down immediately on close or Privacy Lock.
@MainActor
final class YapCameraHistogramWatcher: ObservableObject {
    @Published private(set) var bins: [Float] = Array(repeating: 0, count: 16)
    @Published private(set) var isActive = false

    private final class Throttle: @unchecked Sendable {
        private let lock = NSLock()
        private var lastSampleAt: CFAbsoluteTime = 0

        func shouldSample(now: CFAbsoluteTime, minInterval: CFAbsoluteTime = 0.125) -> Bool {
            lock.withLock {
                guard now - lastSampleAt >= minInterval else { return false }
                lastSampleAt = now
                return true
            }
        }
    }

    private let throttle = Throttle()
    private var attachedTap: YapCameraFrameTap?

    func attach(to frames: YapCameraFrameTap?, isLocked: @escaping @Sendable () -> Bool) {
        attachedTap?.listen("histogram", nil)
        attachedTap = frames
        guard let frames else {
            isActive = false
            bins = Array(repeating: 0, count: 16)
            return
        }
        isActive = true
        let throttle = self.throttle
        frames.listen("histogram") { [weak self] sample in
            guard let self else { return }
            if isLocked() {
                Task { @MainActor [weak self] in self?.purge() }
                return
            }
            guard throttle.shouldSample(now: CFAbsoluteTimeGetCurrent()),
                  let pb = CMSampleBufferGetImageBuffer(sample) else { return }
            let computed = Self.sampleBins(from: pb)
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.bins = computed
            }
        }
    }

    func purge() {
        attachedTap?.listen("histogram", nil)
        attachedTap = nil
        isActive = false
        bins = Array(repeating: 0, count: 16)
    }

    private nonisolated static func sampleBins(from pixelBuffer: CVPixelBuffer) -> [Float] {
        var counts = [Int](repeating: 0, count: 16)
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        if planeCount > 0, let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard w >= 16, h >= 16 else { return Array(repeating: 0, count: 16) }
            let stepX = max(1, w / 16)
            let stepY = max(1, h / 16)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in Swift.stride(from: stepY / 2, to: h, by: stepY) {
                let row = ptr.advanced(by: y * stride)
                for x in Swift.stride(from: stepX / 2, to: w, by: stepX) {
                    let luma = Int(row[x])
                    counts[min(15, luma >> 4)] += 1
                }
            }
        } else if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard w >= 16, h >= 16 else { return Array(repeating: 0, count: 16) }
            let stepX = max(1, w / 16)
            let stepY = max(1, h / 16)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in Swift.stride(from: stepY / 2, to: h, by: stepY) {
                let row = ptr.advanced(by: y * stride)
                for x in Swift.stride(from: stepX / 2, to: w, by: stepX) {
                    let b = Int(row[x * 4])
                    let g = Int(row[x * 4 + 1])
                    let r = Int(row[x * 4 + 2])
                    let luma = (77 * r + 150 * g + 29 * b) >> 8
                    counts[min(15, luma >> 4)] += 1
                }
            }
        }
        let peak = max(1, counts.max() ?? 1)
        return counts.map { min(1.0, Float($0) / Float(peak)) }
    }
}

/// Compact 16-zone live exposure histogram bar.
struct YapCameraHistogramStrip: View {
    let bins: [Float]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<16, id: \.self) { index in
                let value = index < bins.count ? CGFloat(bins[index]) : 0
                let isClip = index == 0 || index == 15
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(isClip && value > 0.65 ? Color(hex: 0xFF5A1F) : Color.white.opacity(0.78))
                    .frame(width: 2.5, height: max(2, value * 20))
            }
        }
        .frame(height: 22, alignment: .bottom)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.32), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75))
        .animation(.easeOut(duration: 0.14), value: bins)
        .accessibilityHidden(true)
    }
}

// MARK: - Viewfinder EV Compensation Hairline HUD

/// Subtle vertical EV scale shown along the right edge during viewfinder vertical-drag gestures.
struct YapCameraEVOverlay: View {
    let ev: Double
    let isDragging: Bool

    var body: some View {
        VStack(spacing: 8) {
            Text(YapExposureCompensationPolicy.label(for: ev))
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(ev == 0 ? .white.opacity(0.85) : Color(hex: 0xFF5A1F))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.55), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))

            ZStack(alignment: .center) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 2, height: 132)
                Rectangle()
                    .fill(Color.white.opacity(0.75))
                    .frame(width: 10, height: 1.5)
                let normalized = max(-1, min(1, ev / 2.0))
                Circle()
                    .fill(ev == 0 ? Color.white : Color(hex: 0xFF5A1F))
                    .frame(width: isDragging ? 11 : 8, height: isDragging ? 11 : 8)
                    .shadow(color: .black.opacity(0.5), radius: 3)
                    .offset(y: CGFloat(-normalized) * 60)
            }
            .frame(width: 24, height: 136)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Exposure \(YapExposureCompensationPolicy.label(for: ev))")
    }
}

// MARK: - Live Film Stock, Rebate & Camera Kits Strip (Expandable Camera Studio)

/// Horizontal visual carousel of Personal Camera Kits, Built-In Film Stocks, Imported `.cube` LUTs,
/// and archival rebates — tactile 1-tap switching directly over the live viewfinder.
struct YapCameraFilmStrip: View {
    @ObservedObject var craft: YapCameraCraft
    @ObservedObject var store: YapFilmRecipeStore
    let activeTheme: YapCameraThemeID
    let exposureBias: Double
    let onApplyKit: (YapCameraKit) -> Void
    let onSetRebate: (YapFilmRebateStyle) -> Void
    let onResetEV: () -> Void
    let onOpenRecipes: () -> Void
    let isLockedNow: () -> Bool

    var body: some View {
        VStack(spacing: 8) {
            // 1. Personal Camera Kits ("My Camera")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(YapCameraKit.all) { kit in
                        let isSelected = isKitActive(kit)
                        Button {
                            guard !isLockedNow() else { return }
                            YapHaptics.light()
                            onApplyKit(kit)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(kit.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isSelected ? .black : .white)
                                Text(kit.subtitle)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(isSelected ? .black.opacity(0.72) : .white.opacity(0.6))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.white : Color.white.opacity(0.11),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.white.opacity(isSelected ? 0 : 0.14), lineWidth: 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("camera_kit_\(kit.id)")
                    }
                }
                .padding(.horizontal, 10)
            }

            // 2. Live Film Stocks + Imported .cube LUTs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filmChip(
                        code: "STD",
                        name: "Clean",
                        low: YapBuiltInFilmStock.Swatch(0.24, 0.24, 0.26),
                        high: YapBuiltInFilmStock.Swatch(0.55, 0.55, 0.58),
                        isSelected: craft.recipeID.isEmpty
                    ) {
                        guard !isLockedNow() else { return }
                        YapHaptics.light()
                        craft.choose(nil)
                    }

                    ForEach(store.builtInShown) { recipe in
                        let stock = YapBuiltInFilmStock.stock(id: recipe.id)
                        filmChip(
                            code: stock?.code ?? "FILM",
                            name: recipe.name,
                            low: stock?.swatchLow ?? YapBuiltInFilmStock.Swatch(0.2, 0.2, 0.25),
                            high: stock?.swatchHigh ?? YapBuiltInFilmStock.Swatch(0.8, 0.7, 0.55),
                            isSelected: craft.recipeID == recipe.id.uuidString
                        ) {
                            guard !isLockedNow() else { return }
                            YapHaptics.light()
                            craft.choose(recipe.id)
                        }
                    }

                    ForEach(store.shown) { recipe in
                        filmChip(
                            code: "LUT",
                            name: recipe.name,
                            low: YapBuiltInFilmStock.Swatch(0.18, 0.22, 0.36),
                            high: YapBuiltInFilmStock.Swatch(0.92, 0.52, 0.24),
                            isSelected: craft.recipeID == recipe.id.uuidString
                        ) {
                            guard !isLockedNow() else { return }
                            YapHaptics.light()
                            craft.choose(recipe.id)
                        }
                    }

                    Button {
                        guard !isLockedNow() else { return }
                        onOpenRecipes()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13, weight: .semibold))
                            Text("LUTs")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 52, height: 48)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tune Film and Import LUTs")
                    .accessibilityIdentifier("camera_studio_luts_button")
                }
                .padding(.horizontal, 10)
            }

            // 3. Archival Rebate / Date Stamp + EV Reset
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(YapFilmRebateStyle.allCases) { style in
                        let selected = craft.rebate == style
                        Button {
                            guard !isLockedNow() else { return }
                            YapHaptics.light()
                            onSetRebate(style)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: style.symbol).imageScale(.small)
                                Text(style.label)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(selected ? .black : .white.opacity(0.8))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(selected ? Color.white : Color.white.opacity(0.11), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("camera_rebate_\(style.id)")
                    }
                    if exposureBias != 0 {
                        Button {
                            guard !isLockedNow() else { return }
                            YapHaptics.light()
                            onResetEV()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plusminus.circle.fill").imageScale(.small)
                                Text(YapExposureCompensationPolicy.label(for: exposureBias))
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(hex: 0xFF5A1F))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(Color(hex: 0xFF5A1F).opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color(hex: 0xFF5A1F).opacity(0.45), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset Exposure Compensation")
                        .accessibilityIdentifier("camera_ev_reset_button")
                    }
                }
                .padding(.horizontal, 10)
            }
        }
    }

    private func isKitActive(_ kit: YapCameraKit) -> Bool {
        activeTheme == kit.theme
            && craft.ratio == kit.ratio
            && craft.rebate == kit.rebate
            && craft.isNatural == kit.isNatural
            && craft.recipeID == (kit.stockID?.uuidString ?? "")
    }

    private func filmChip(
        code: String,
        name: String,
        low: YapBuiltInFilmStock.Swatch,
        high: YapBuiltInFilmStock.Swatch,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(code)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(red: low.r, green: low.g, blue: low.b),
                                Color(red: high.r, green: high.g, blue: high.b)
                            ],
                            startPoint: .bottomLeading,
                            endPoint: .topTrailing
                        ),
                        in: Capsule()
                    )
                Text(name)
                    .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.75))
                    .lineLimit(1)
            }
            .frame(minWidth: 62, maxWidth: 84)
            .frame(height: 48)
            .padding(.horizontal, 6)
            .background(
                Color.white.opacity(isSelected ? 0.22 : 0.08),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? Color(hex: 0xFF5A1F) : Color.white.opacity(0.12), lineWidth: isSelected ? 1.5 : 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}

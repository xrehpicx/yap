import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Blurred 64px Cover Backdrop Cache

/// Caches downsampled (`64×64`) + `CIGaussianBlur(radius: 5)` + `CIColorControls(saturation: 1.35)`
/// backdrop images keyed by file path & modification time so `AppleMusicCoverBackdrop` renders
/// with zero per-frame allocation and identical fidelity in live windows and off-screen previews.
enum BlurredCoverBackdropCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 48
        return c
    }()
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func cacheKey(forFileAt url: URL, fileManager: FileManager = .default) -> String {
        let path = url.standardizedFileURL.path
        let attrs = try? fileManager.attributesOfItem(atPath: path)
        let mtime = ((attrs?[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince1970
        let mtimeMs = Int64((mtime * 1000.0).rounded())
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return "\(path)@\(mtimeMs)#\(fileSize)"
    }

    static func blurredBackdrop(for image: NSImage, cacheKey: String) -> NSImage? {
        let key = cacheKey as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let rendered = renderBlurred64(from: image) else { return nil }
        cache.setObject(rendered, forKey: key)
        return rendered
    }

    static func blurredBackdrop(forFileAt url: URL) -> NSImage? {
        let key = cacheKey(forFileAt: url)
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }
        guard let img = LocalImageGenerator.loadCachedImage(at: url) else { return nil }
        return blurredBackdrop(for: img, cacheKey: key)
    }

    static func removeAll() {
        cache.removeAllObjects()
    }

    private static func renderBlurred64(from nsImage: NSImage) -> NSImage? {
        var rect = CGRect(origin: .zero, size: nsImage.size)
        guard let cgSource = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }

        // Step 1: Downsample cleanly to 64×64 sRGB bitmap.
        let dim = 64
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let downCtx = CGContext(
                  data: nil,
                  width: dim,
                  height: dim,
                  bitsPerComponent: 8,
                  bytesPerRow: dim * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }
        downCtx.interpolationQuality = .medium
        downCtx.draw(cgSource, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        // Measure mean perceptual lightness on the 64×64 buffer so thin-line dark aesthetics
        // (e.g. Obsidian Contours, Groove Light) don't blur to near-black.
        var lightnessLift: CGFloat = 1.0
        if let rawData = downCtx.data {
            let bytes = rawData.bindMemory(to: UInt8.self, capacity: dim * dim * 4)
            var sumL = 0.0
            let count = dim * dim
            for i in 0..<count {
                let off = i * 4
                let r = Double(bytes[off]) / 255.0
                let g = Double(bytes[off + 1]) / 255.0
                let b = Double(bytes[off + 2]) / 255.0
                sumL += 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
            let meanL = sumL / Double(count)
            if meanL > 0.005 && meanL < 0.16 {
                lightnessLift = CGFloat(min(2.2, 0.16 / max(0.04, meanL)))
            }
        }

        guard let smallCG = downCtx.makeImage() else { return nil }

        // Step 2: Optional thin-line lightness lift (up to 2.2×) + saturation 1.35 + clamped 5px Gaussian blur.
        let extent = CGRect(x: 0, y: 0, width: dim, height: dim)
        var ciImg = CIImage(cgImage: smallCG)
        if lightnessLift > 1.01, let liftFilter = CIFilter(name: "CIColorMatrix") {
            liftFilter.setValue(ciImg, forKey: kCIInputImageKey)
            liftFilter.setValue(CIVector(x: lightnessLift, y: 0, z: 0, w: 0), forKey: "inputRVector")
            liftFilter.setValue(CIVector(x: 0, y: lightnessLift, z: 0, w: 0), forKey: "inputGVector")
            liftFilter.setValue(CIVector(x: 0, y: 0, z: lightnessLift, w: 0), forKey: "inputBVector")
            liftFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            if let out = liftFilter.outputImage {
                ciImg = out
            }
        }
        if let satFilter = CIFilter(name: "CIColorControls") {
            satFilter.setValue(ciImg, forKey: kCIInputImageKey)
            satFilter.setValue(1.35, forKey: kCIInputSaturationKey)
            satFilter.setValue(1.0, forKey: kCIInputContrastKey)
            if let out = satFilter.outputImage {
                ciImg = out
            }
        }
        let clamped = ciImg.clampedToExtent()
        if let blurFilter = CIFilter(name: "CIGaussianBlur") {
            blurFilter.setValue(clamped, forKey: kCIInputImageKey)
            blurFilter.setValue(5.0, forKey: kCIInputRadiusKey)
            if let blurred = blurFilter.outputImage?.cropped(to: extent),
               let outCG = ciContext.createCGImage(blurred, from: extent)
            {
                return NSImage(cgImage: outCG, size: NSSize(width: dim, height: dim))
            }
        }
        return NSImage(cgImage: smallCG, size: NSSize(width: dim, height: dim))
    }
}

// MARK: - Window-Level Full-Bleed Backdrop State

/// Describes the top-scrim tuning for `AppleMusicCoverBackdrop`:
/// - `.standard`: Ambient / Meeting Detail / Voice Vibes scrim (`paper 34% → 10% at 55% → window 50%`)
/// - `.horizon`: Home `B. Horizon` scrim (`paper 40% → 10% at 50% → window 42%`, half strength in light mode)
enum BackdropScrimStyle: Equatable {
    case standard
    case horizon
}

/// Describes an active full-bleed Apple Music cover atmosphere rendered from `y = 0`
/// behind the window titlebar/tabs, header, and hero.
struct WindowCoverBackdrop: Equatable {
    let imagePath: String?
    let palette: CoverColorPalette?
    let height: CGFloat
    let opacity: Double
    /// Incremented whenever the underlying PNG at `imagePath` changes so the backdrop crossfades.
    var revision: Int = 0
    /// Linear mask opaque stop before fading cleanly to transparent at `1.0` (`0.34` standard, `0.40` Home Horizon).
    var maskOpaqueStop: Double = 0.34
    var scrimStyle: BackdropScrimStyle = .standard
}

// MARK: - AppleMusicCoverBackdrop (Full-Bleed Blurred Atmosphere)

/// Full-bleed Apple Music–style blurred cover atmosphere:
/// - 64 px downsampled cover with ~60 pt equivalent Gaussian blur & saturation `1.35`
///   (plus automatic lightness lift up to `2.2×` for thin-line dark covers with mean lightness `< 0.16`)
/// - Opaque to `maskOpaqueStop` (`34%` standard / `40%` Home Horizon), fading linearly to clear at `100%`
/// - Tuned dark/light scrim so titlebar & header stay crisp (half strength in light mode)
/// - Crossfades smoothly in `1.2 s` (`0.2 s` under Reduce Motion).
struct AppleMusicCoverBackdrop: View {
    let image: NSImage?
    let imagePath: String?
    let palette: CoverColorPalette?
    var height: CGFloat = 176
    var opacity: Double = 0.52
    var revision: Int = 0
    var maskOpaqueStop: Double = 0.34
    var scrimStyle: BackdropScrimStyle = .standard

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var blurredImage: NSImage? {
        if let imagePath {
            return BlurredCoverBackdropCache.blurredBackdrop(forFileAt: URL(fileURLWithPath: imagePath))
        }
        if let image {
            return BlurredCoverBackdropCache.blurredBackdrop(for: image, cacheKey: "mem-\(ObjectIdentifier(image))-\(revision)")
        }
        return nil
    }

    var body: some View {
        let isDark = scheme == .dark
        let effectiveOpacity: Double = {
            if isDark { return opacity }
            switch scrimStyle {
            case .standard: return min(0.28, opacity * 0.44)
            case .horizon: return opacity * 0.5
            }
        }()
        let crossfadeDuration = reduceMotion ? 0.2 : 1.2
        let transitionKey = "\(imagePath ?? "none")|\(palette?.dominant.hex ?? "none")|\(revision)"

        ZStack {
            if let blurred = blurredImage {
                Image(nsImage: blurred)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(1.16)
                    .opacity(effectiveOpacity)
                    .id(transitionKey)
                    .transition(.opacity)
            } else if let palette {
                // Smooth fallback atmosphere when only palette is resolved (before cover PNG decodes).
                let top = palette.clampedWashRGB(palette.dominant, isDark: isDark).swiftUIColor
                let mid = palette.clampedWashRGB(palette.accent, isDark: isDark).swiftUIColor
                LinearGradient(
                    colors: [
                        top.opacity(effectiveOpacity * 0.92),
                        mid.opacity(effectiveOpacity * 0.45),
                        Color.clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .id(transitionKey)
                .transition(.opacity)
            }

            // Scrim preserving chrome/text legibility across top nav bar + header.
            if blurredImage != nil || palette != nil {
                if isDark {
                    switch scrimStyle {
                    case .standard:
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 19/255, green: 19/255, blue: 21/255).opacity(0.34), location: 0.0),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.10), location: 0.55),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.50), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    case .horizon:
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 19/255, green: 19/255, blue: 21/255).opacity(0.40), location: 0.0),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.10), location: 0.50),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.42), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else {
                    switch scrimStyle {
                    case .standard:
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.38), location: 0.0),
                                .init(color: Color.white.opacity(0.16), location: 0.55),
                                .init(color: Color.white.opacity(0.55), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    case .horizon:
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.44), location: 0.0),
                                .init(color: Color.white.opacity(0.16), location: 0.50),
                                .init(color: Color.white.opacity(0.54), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0.0),
                    .init(color: .black, location: maskOpaqueStop),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .animation(.easeInOut(duration: crossfadeDuration), value: transitionKey)
        .allowsHitTesting(false)
    }
}

// MARK: - Legacy Palette Backdrop Wash (used by Focused Conversation View)

/// Reusable multi-stop radial + top atmospheric wash driven by a `CoverColorPalette`.
struct CoverPaletteBackdropWash: View {
    let palette: CoverColorPalette?
    var cornerRadius: CGFloat = 0
    var radialOffsetY: CGFloat = -0.22
    var intensity: Double = 1.0

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        let topColor: Color = palette.map {
            let rgb = $0.clampedWashRGB($0.dominant, isDark: isDark)
            return rgb.swiftUIColor.opacity($0.washOpacity(isDark: isDark, prominence: 1.0) * intensity)
        } ?? .clear
        let midColor: Color = palette.map {
            let rgb = $0.clampedWashRGB($0.secondary, isDark: isDark)
            return rgb.swiftUIColor.opacity($0.washOpacity(isDark: isDark, prominence: 0.35) * intensity)
        } ?? .clear
        let accentGlow: Color = palette.map {
            let rgb = $0.clampedWashRGB($0.accent, isDark: isDark)
            return rgb.swiftUIColor.opacity($0.washOpacity(isDark: isDark, prominence: 0.55) * intensity)
        } ?? .clear

        ZStack {
            LinearGradient(
                colors: [topColor, midColor, Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [accentGlow, Color.clear],
                center: UnitPoint(x: 0.18, y: max(0.0, 0.25 + radialOffsetY)),
                startRadius: 12,
                endRadius: 340
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .animation(.easeInOut(duration: 0.35), value: palette)
        .allowsHitTesting(false)
    }
}

// MARK: - Frameless Apple Music Album Sleeve

/// Frameless square album sleeve with specular top rim, smooth crossfade, fallback mood gradient tile,
/// and surface-tuned ambient glow:
/// - `.crispThumb` (Meetings list `46×46`): clean elevation shadow only, zero muddy smudge halo.
/// - `.ambientSmall` (Ambient header `48×48`): subtle diffused glow + soft contact shadow.
/// - `.heroMedium` (Meeting detail `92×92`): diffused cover bloom + crisp contact shadow.
/// - `.vibesFloating` (Voice Vibes `148×148`): ultra-smooth wide-feathered blurred cover bloom (`opacity 0.26`,
///   `blur 32 pt`) + dark contact shadow (`radius 10, y 4, opacity 0.45`) so art floats effortlessly like Apple Music macOS.
struct FramelessAlbumSleeve: View {
    enum GlowStyle {
        case crispThumb
        case ambientSmall
        case heroMedium
        case vibesFloating
    }

    let image: NSImage?
    let palette: CoverColorPalette?
    let fallbackColors: (Color, Color)
    let size: CGFloat
    let cornerRadius: CGFloat
    var glowStyle: GlowStyle = .crispThumb
    var isGenerating: Bool = false
    var showHoverRegenerate: Bool = false
    var imageRevision: Int = 0
    var onRegenerate: (() -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        let crossfade = reduceMotion ? 0.2 : 0.6
        let dominantColor = palette?.dominant.swiftUIColor ?? fallbackColors.0
        let secondaryColor = palette?.accent.swiftUIColor ?? fallbackColors.1

        ZStack(alignment: .bottomTrailing) {
            // 1. Rich two-stop fallback gradient tile (never a grey placeholder or shared default icon).
            LinearGradient(
                colors: [fallbackColors.0, fallbackColors.1],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // 2. Generated cover PNG with smooth crossfade.
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
                    .id("img-\(imageRevision)-\(ObjectIdentifier(image))")
                    .transition(.opacity)
            }

            // 3. Subtle top specular light catch clipped strictly inside the continuous rounded shape.
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        Color.white.opacity(scheme == .dark ? 0.20 : 0.28),
                        Color.clear,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 1.5)
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)

            // 4. Subtle activity indicator while actively generating a fresh cover.
            if isGenerating && image == nil {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(size < 54 ? 0.62 : 0.78)
                    .frame(width: size, height: size)
                    .background(Color.black.opacity(0.22))
            }

            // 5. Optional hover-to-regenerate button (Meeting Detail).
            if showHoverRegenerate && isHovered && !isGenerating && LocalImageGenerator.isCached, let onRegenerate {
                Button(action: onRegenerate) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Color.black.opacity(0.66), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .padding(6)
                .help("Regenerate cover art")
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        // Crisp 0.5 pt inner glass rim.
        .overlay(
            shape
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(scheme == .dark ? 0.30 : 0.42), location: 0.0),
                            .init(color: Color.white.opacity(scheme == .dark ? 0.14 : 0.14), location: 0.35),
                            .init(color: Color.white.opacity(scheme == .dark ? 0.18 : 0.10), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
        )
        // True unbounded CoreAnimation layered ambient bloom + crisp dark contact shadow (zero hard clipping edges).
        .shadow(
            color: Color.black.opacity(contactShadowOpacity),
            radius: contactShadowRadius,
            x: 0,
            y: contactShadowY
        )
        .shadow(
            color: dominantColor.opacity(primaryBloomOpacity),
            radius: primaryBloomRadius,
            x: 0,
            y: primaryBloomY
        )
        .shadow(
            color: secondaryColor.opacity(secondaryBloomOpacity),
            radius: secondaryBloomRadius,
            x: 0,
            y: secondaryBloomY
        )
        .animation(.easeInOut(duration: crossfade), value: imageRevision)
        .onHover { isHovered = $0 }
    }

    private var primaryBloomOpacity: Double {
        switch glowStyle {
        case .crispThumb: return 0.0 // Zero muddy smudge halo behind small 46×46 meeting list thumbs.
        case .ambientSmall: return scheme == .dark ? 0.34 : 0.18
        case .heroMedium: return scheme == .dark ? 0.34 : 0.18
        case .vibesFloating: return scheme == .dark ? 0.32 : 0.22
        }
    }

    private var primaryBloomRadius: CGFloat {
        switch glowStyle {
        case .crispThumb: return 0
        case .ambientSmall: return 11
        case .heroMedium: return 18
        case .vibesFloating: return 30
        }
    }

    private var primaryBloomY: CGFloat {
        switch glowStyle {
        case .crispThumb: return 0
        case .ambientSmall: return 5
        case .heroMedium: return 8
        case .vibesFloating: return 12
        }
    }

    private var secondaryBloomOpacity: Double {
        switch glowStyle {
        case .vibesFloating: return scheme == .dark ? 0.20 : 0.12
        default: return 0.0
        }
    }

    private var secondaryBloomRadius: CGFloat {
        switch glowStyle {
        case .vibesFloating: return 15
        default: return 0
        }
    }

    private var secondaryBloomY: CGFloat {
        switch glowStyle {
        case .vibesFloating: return 6
        default: return 0
        }
    }

    private var contactShadowOpacity: Double {
        switch glowStyle {
        case .crispThumb: return scheme == .dark ? 0.28 : 0.12
        case .ambientSmall: return scheme == .dark ? 0.28 : 0.12
        case .heroMedium: return scheme == .dark ? 0.40 : 0.16
        case .vibesFloating: return scheme == .dark ? 0.45 : 0.18
        }
    }

    private var contactShadowRadius: CGFloat {
        switch glowStyle {
        case .crispThumb: return 4.5
        case .ambientSmall: return 4.5
        case .heroMedium: return 8
        case .vibesFloating: return 10
        }
    }

    private var contactShadowY: CGFloat {
        switch glowStyle {
        case .crispThumb: return 2
        case .ambientSmall: return 2
        case .heroMedium: return 4
        case .vibesFloating: return 4
        }
    }
}

// MARK: - CoverArtPopover (268 pt Apple Music HUD Popover)

/// Crisp `268 pt` HUD popover opened by clicking an Ambient, Meeting, or Voice Vibes sleeve:
/// - `240×240` cover image (radius `9`, `0.5 pt` white 20% inner rim)
/// - One italic serif caption line written by the art director
/// - Optional last-4 version strip (`34×34` thumbs, active ring, version/time label)
/// - `Regenerate` and `Save image…` actions.
struct CoverArtPopover: View {
    let image: NSImage?
    let fallbackColors: (Color, Color)
    let captionLine: String
    let accentColor: Color
    let suggestedSaveName: String
    /// Optional eyebrow line above the caption (e.g. `"Today's cover · version 3 of the day"`).
    var eyebrowLabel: String? = nil
    var versions: [CoverVersionEntry] = []
    var activeVersion: Int? = nil
    var versionDirectory: URL? = nil
    var versionCountUnit: String = "moments"
    /// Optional Home cover aesthetic stepper (`< Thermal Glass >`).
    var aestheticLabel: String? = nil
    var onStepAesthetic: ((Int) -> Void)? = nil
    var isRegenerating: Bool = false
    var showRegenerateButton: Bool = true
    var canRegenerate: Bool = LocalImageGenerator.isCached
    var onSelectVersion: ((CoverVersionEntry) -> Void)? = nil
    var onRegenerate: () -> Void = {}

    @Environment(\.colorScheme) private var scheme

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 240×240 full-bleed artwork
            ZStack {
                LinearGradient(
                    colors: [fallbackColors.0, fallbackColors.1],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 240, height: 240)
                        .clipped()
                }
            }
            .frame(width: 240, height: 240)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(scheme == .dark ? 0.20 : 0.14), lineWidth: 0.5)
            )

            // Optional mono eyebrow (e.g. "Today's cover · version 3 of the day")
            if let eyebrowLabel, !eyebrowLabel.isEmpty {
                Text(eyebrowLabel)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // One italic serif caption line
            if !captionLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(captionLine)
                    .font(.system(size: 13, design: .serif))
                    .italic()
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Evolution strip (Ambient last-4 or Home today's versions up to 6)
            if !versions.isEmpty, let dir = versionDirectory {
                let displayedVersions = Array(versions.suffix(HomeDayCoverEvolution.maxVersionsPerDay))
                let current = displayedVersions.first(where: { $0.version == activeVersion }) ?? displayedVersions.last
                let showInlineMeta = (eyebrowLabel == nil && displayedVersions.count <= AmbientDayCoverEvolution.maxVersionsPerDay)
                HStack(spacing: displayedVersions.count > 4 ? 5 : 6) {
                    ForEach(displayedVersions) { entry in
                        let isCur = entry.version == current?.version
                        let thumbURL = dir.appendingPathComponent(entry.fileName)
                        let thumbImg = LocalImageGenerator.loadCachedImage(at: thumbURL)
                        Button {
                            onSelectVersion?(entry)
                        } label: {
                            Group {
                                if let thumbImg {
                                    Image(nsImage: thumbImg)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    LinearGradient(
                                        colors: [fallbackColors.0, fallbackColors.1],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }
                            }
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .opacity(isCur ? 1.0 : 0.72)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(isCur ? accentColor : Color.white.opacity(0.14), lineWidth: isCur ? 1.5 : 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Version \(entry.version) · \(entry.momentCount) \(versionCountUnit) · \(Self.timeFormatter.string(from: entry.updatedAt))")
                    }

                    if showInlineMeta {
                        Spacer(minLength: 4)

                        if let current {
                            VStack(alignment: .trailing, spacing: 1.5) {
                                Text("Version \(current.version)")
                                Text("updated \(Self.timeFormatter.string(from: current.updatedAt))")
                            }
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        }
                    }
                }
            }

            // Optional Home cover aesthetic stepper (< Thermal Glass >)
            if let aestheticLabel, let onStepAesthetic {
                HStack(spacing: 6) {
                    Button {
                        onStepAesthetic(-1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRegenerating)
                    .help("Previous aesthetic")

                    Spacer(minLength: 4)

                    Text(aestheticLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        onStepAesthetic(1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRegenerating)
                    .help("Next aesthetic")
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Surface.control(scheme).opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.08 : 0.06), lineWidth: 0.5)
                )
            }

            // Action row: Regenerate (optional) + Save image…
            HStack(spacing: 6) {
                if showRegenerateButton {
                    Button {
                        onRegenerate()
                    } label: {
                        HStack(spacing: 5) {
                            if isRegenerating {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            }
                            Text(isRegenerating ? "Painting…" : "Regenerate")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRegenerate || isRegenerating)
                    .opacity((!canRegenerate || isRegenerating) ? 0.5 : 1)
                }

                Button {
                    saveImagePanel()
                } label: {
                    Text("Save image…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Surface.control(scheme))
                        )
                }
                .buttonStyle(.plain)
                .disabled(image == nil)
                .opacity(image == nil ? 0.45 : 1)
            }
        }
        .padding(14)
        .frame(width: 268)
        .background(VibePalette.popoverSurface(scheme))
    }

    private func saveImagePanel() {
        guard let image,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let pngData = rep.representation(using: .png, properties: [:])
        else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedSaveName.hasSuffix(".png")
            ? suggestedSaveName
            : "\(suggestedSaveName).png"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? pngData.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Fallback Gradient Helper

enum CoverFallbackGradient {
    /// Deterministic rich dark 2-stop gradient colors for a cover before its PNG is generated.
    static func colors(forBrief brief: CoverArtBrief) -> (Color, Color) {
        let p = CoverArtDirector.rgb(forColorName: brief.palette.first ?? "sapphire")
        let s = CoverArtDirector.rgb(forColorName: brief.palette.dropFirst().first ?? "cyan")
        let pHSL = p.hsl
        let sHSL = s.hsl
        let c1 = CoverColorPalette.RGBColor.fromHSL(h: pHSL.h, s: max(0.58, pHSL.s), l: 0.22).swiftUIColor
        let c2 = CoverColorPalette.RGBColor.fromHSL(h: sHSL.h, s: max(0.64, sHSL.s), l: 0.36).swiftUIColor
        return (c1, c2)
    }

    /// Deterministic rich dark 2-stop gradient colors for a meeting row with no cover PNG yet.
    static func colors(forMeetingTitle title: String, id: String, mood: String? = nil) -> (Color, Color) {
        let input = CoverArtInput(
            kind: .meeting,
            id: id,
            title: title,
            localTime: "12:00",
            durationSeconds: 300,
            speakers: 2,
            words: 200,
            mood: mood.map { [$0.lowercased(): 1.0] } ?? ["focused": 1.0],
            topics: [title],
            recent: []
        )
        return colors(forBrief: CoverArtDirector.fallbackBrief(for: input))
    }
}

// MARK: - Meeting-ID Scoped Cover Resolution

/// In-memory cover state held by the Meetings view, explicitly tagged with the `meetingId` it belongs to.
struct MeetingCoverActiveState {
    var meetingId: String?
    var image: NSImage?
    var path: String?
    var palette: CoverColorPalette?
    var caption: String = ""
}

/// Strictly meeting-scoped cover values ready for rendering in Meeting Detail.
struct ResolvedMeetingCover {
    let image: NSImage?
    let path: String?
    let palette: CoverColorPalette?
    let caption: String?
}

/// Pure, unit-testable resolver guaranteeing that in-memory `activeMeetingCover*` state for Meeting A
/// can NEVER bleed onto Meeting B when switching meetings, during deferral, or while generating.
enum MeetingCoverStateResolver {
    static func resolve(
        forMeetingId meetingId: String,
        active: MeetingCoverActiveState,
        albumArtEnabled: Bool,
        previewCoverURL: URL? = nil,
        diskCoverURL: URL? = nil,
        loadImage: (URL) -> NSImage? = { LocalImageGenerator.loadCachedImage(at: $0) },
        loadPalette: (URL) -> CoverColorPalette? = { CoverColorPalette.loadOrExtract(forImageAt: $0) },
        loadCaption: (URL) -> String? = { CoverImageMetadata.load(forImageAt: $0)?.line },
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> ResolvedMeetingCover {
        let isActiveForThisMeeting = (active.meetingId == meetingId)
        let activeCaption = isActiveForThisMeeting && !active.caption.isEmpty ? active.caption : nil

        if let previewCoverURL {
            let previewImage = (isActiveForThisMeeting ? active.image : nil) ?? loadImage(previewCoverURL)
            let previewPath = (isActiveForThisMeeting ? active.path : nil)
                ?? (previewImage != nil ? previewCoverURL.standardizedFileURL.path : nil)
            let previewPalette = (isActiveForThisMeeting ? active.palette : nil)
                ?? (previewImage != nil ? loadPalette(previewCoverURL) : nil)
            let previewCaption = activeCaption ?? loadCaption(previewCoverURL)
            return ResolvedMeetingCover(
                image: previewImage,
                path: previewPath,
                palette: previewPalette,
                caption: previewCaption
            )
        }

        guard albumArtEnabled else {
            return ResolvedMeetingCover(image: nil, path: nil, palette: nil, caption: nil)
        }

        let diskExists = diskCoverURL.map(fileExists) ?? false
        if isActiveForThisMeeting {
            let image = active.image ?? (diskExists ? diskCoverURL.flatMap(loadImage) : nil)
            let path = active.path ?? (image != nil ? diskCoverURL?.standardizedFileURL.path : nil)
            let palette = active.palette ?? (image != nil ? diskCoverURL.flatMap(loadPalette) : nil)
            let caption = activeCaption ?? (diskExists ? diskCoverURL.flatMap(loadCaption) : nil)
            return ResolvedMeetingCover(image: image, path: path, palette: palette, caption: caption)
        }

        // Strict isolation: active state belongs to a different meeting (or nil) — ignore it completely
        // and read only this meeting's own `cover-v2.png` on disk (or nil -> unique CoverFallbackGradient).
        guard diskExists, let diskCoverURL else {
            return ResolvedMeetingCover(image: nil, path: nil, palette: nil, caption: nil)
        }
        let diskImage = loadImage(diskCoverURL)
        let diskPath = diskImage != nil ? diskCoverURL.standardizedFileURL.path : nil
        let diskPalette = diskImage != nil ? loadPalette(diskCoverURL) : nil
        let diskCaption = diskImage != nil ? loadCaption(diskCoverURL) : nil
        return ResolvedMeetingCover(image: diskImage, path: diskPath, palette: diskPalette, caption: diskCaption)
    }
}

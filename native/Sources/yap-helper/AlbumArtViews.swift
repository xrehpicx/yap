import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Blurred Cover Backdrop Cache (Uniform 64px + Progressive-Blur Crown)

/// Progressive-blur style for full-bleed cover backdrops:
/// - `.uniform`: legacy 64 px uniform atmospheric blur (Meeting Detail)
/// - `.progressiveHome`: Home `B1` Raised Right-Horizon progressive blur (deep calm blur under left
///   stats typography & lower band; crisp dimmed artwork revealing cleanly across the top-right crown)
/// - `.progressiveCrown`: symmetric raised dimmed progressive-blur crown (Ambient Timeline & Voice Vibes)
enum BackdropBlurStyle: String, Equatable, Sendable {
    case uniform
    case progressiveHome
    case progressiveCrown
}

/// Caches pre-composited CoreImage backdrop images keyed by file path, modification time, blur style,
/// and dark/light appearance so `AppleMusicCoverBackdrop` renders a single cached `NSImage` with
/// zero per-frame blur shaders, `0%` idle CPU/GPU, and identical fidelity in live windows and previews.
enum BlurredCoverBackdropCache {
    static let cacheCountLimit = 12
    static let cacheTotalCostLimit = 24 * 1024 * 1024 // 24 MB max blurred backdrop RAM

    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = cacheCountLimit
        c.totalCostLimit = cacheTotalCostLimit
        return c
    }()

    static var cacheLimits: (countLimit: Int, totalCostLimit: Int) {
        (cache.countLimit, cache.totalCostLimit)
    }
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let maskCache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 12
        return c
    }()

    static func cacheKey(forFileAt url: URL, fileManager: FileManager = .default) -> String {
        let path = url.standardizedFileURL.path
        let attrs = try? fileManager.attributesOfItem(atPath: path)
        let mtime = ((attrs?[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince1970
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return "\(path)@\(mtime.bitPattern)-\(inode)#\(fileSize)"
    }

    static func cached(_ key: String, style: BackdropBlurStyle, isDark: Bool) -> NSImage? {
        cache.object(forKey: (style == .uniform ? key : "\(key)|\(style.rawValue)|\(isDark ? "d" : "l")") as NSString)
    }

    static func blurredBackdrop(
        for image: NSImage,
        cacheKey: String,
        style: BackdropBlurStyle = .uniform,
        isDark: Bool = true
    ) -> NSImage? {
        let fullKey = (style == .uniform ? cacheKey : "\(cacheKey)|\(style.rawValue)|\(isDark ? "d" : "l")") as NSString
        if let hit = cache.object(forKey: fullKey) {
            return hit
        }
        let evictions = LocalImageGenerator.decodedImageEvictionCount
        let rendered: NSImage?
        switch style {
        case .uniform:
            rendered = renderBlurred64(from: image)
        case .progressiveHome, .progressiveCrown:
            rendered = renderProgressiveCrown(from: image, style: style, isDark: isDark)
        }
        guard let rendered else { return nil }
        let byteCost: Int
        if let rep = rendered.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            byteCost = rep.pixelsWide * rep.pixelsHigh * 4
        } else {
            byteCost = Int(rendered.size.width * rendered.size.height * 4)
        }
        if LocalImageGenerator.decodedImageEvictionCount == evictions {
            cache.setObject(rendered, forKey: fullKey, cost: max(1, byteCost))
        }
        return rendered
    }

    static func blurredBackdrop(
        forFileAt url: URL,
        style: BackdropBlurStyle = .uniform,
        isDark: Bool = true
    ) -> NSImage? {
        let baseKey = cacheKey(forFileAt: url)
        let fullKey = (style == .uniform ? baseKey : "\(baseKey)|\(style.rawValue)|\(isDark ? "d" : "l")") as NSString
        if let hit = cache.object(forKey: fullKey) {
            return hit
        }
        guard let img = LocalImageGenerator.loadCachedImage(at: url) else { return nil }
        return blurredBackdrop(for: img, cacheKey: baseKey, style: style, isDark: isDark)
    }

    static func removeAll() {
        cache.removeAllObjects()
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = max(0.0, min(1.0, (x - edge0) / max(0.0001, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Generates and caches analytic 8-bit grayscale alpha masks for the two progressive-blur passes
    /// (`crisp → medium`, then `→ deep`) so mask generation happens at most once per process.
    private static func progressiveMasks(
        width: Int,
        height: Int,
        style: BackdropBlurStyle
    ) -> (medMask: CIImage, deepMask: CIImage)? {
        let medKey = "med-\(style.rawValue)-\(width)x\(height)" as NSString
        let deepKey = "deep-\(style.rawValue)-\(width)x\(height)" as NSString
        if let m1 = maskCache.object(forKey: medKey), let m2 = maskCache.object(forKey: deepKey) {
            return (m1, m2)
        }

        let count = width * height
        var medBytes = [UInt8](repeating: 0, count: count)
        var deepBytes = [UInt8](repeating: 0, count: count)

        let invW = 1.0 / Double(max(1, width - 1))
        let invH = 1.0 / Double(max(1, height - 1))

        for y in 0..<height {
            let ty = Double(y) * invH // 0 = top, 1 = bottom
            for x in 0..<width {
                let tx = Double(x) * invW // 0 = left, 1 = right
                let blurAmount: Double
                switch style {
                case .progressiveHome:
                    // B1 Raised Right-Horizon: deep calm blur under left typography (`tx < 0.42`)
                    // and across the lower stats/sparkline band, crisp dimmed artwork on top-right crown.
                    let leftProtection = 1.0 - smoothstep(0.28, 0.62, tx)
                    let verticalBlur = smoothstep(0.26, 0.78, ty)
                    blurAmount = 1.0 - (1.0 - verticalBlur) * (1.0 - leftProtection * 0.94)
                case .progressiveCrown, .uniform:
                    // Symmetric raised progressive-blur crown: crisp dimmed artwork across upper sky,
                    // smoothly transitioning into creamy medium and calm deep blur behind header & scrubber.
                    blurAmount = smoothstep(0.16, 0.80, ty)
                }

                let wMed = smoothstep(0.02, 0.56, blurAmount)
                let wDeep = smoothstep(0.40, 0.94, blurAmount)
                let idx = y * width + x
                medBytes[idx] = UInt8(max(0, min(255, Int((wMed * 255.0).rounded()))))
                deepBytes[idx] = UInt8(max(0, min(255, Int((wDeep * 255.0).rounded()))))
            }
        }

        guard let medCI = makeAlphaMaskCIImage(bytes: medBytes, width: width, height: height),
              let deepCI = makeAlphaMaskCIImage(bytes: deepBytes, width: width, height: height)
        else { return nil }

        maskCache.setObject(medCI, forKey: medKey)
        maskCache.setObject(deepCI, forKey: deepKey)
        return (medCI, deepCI)
    }

    private static func makeAlphaMaskCIImage(bytes: [UInt8], width: Int, height: Int) -> CIImage? {
        // CIBlendWithAlphaMask uses the alpha channel of inputMaskImage.
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let v = bytes[i]
            let off = i * 4
            rgba[off] = v
            rgba[off + 1] = v
            rgba[off + 2] = v
            rgba[off + 3] = v
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else { return nil }
        return CIImage(cgImage: cg)
    }

    /// Pre-composites a dimmed 3-tier CoreImage progressive-blur backdrop (`768×256`) so scrolling
    /// and idle rendering cost `0%` CPU/GPU and bright neon covers stay calm behind UI chrome.
    private static func renderProgressiveCrown(
        from nsImage: NSImage,
        style: BackdropBlurStyle,
        isDark: Bool
    ) -> NSImage? {
        var rect = CGRect(origin: .zero, size: nsImage.size)
        guard let cgSource = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }

        let targetW = 768
        let targetH = 256
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: targetW * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }

        // Aspect-fill source cleanly into 768×256 (works for both 768×384 2:1 landscape and legacy 512×512 square).
        let srcW = CGFloat(max(1, cgSource.width))
        let srcH = CGFloat(max(1, cgSource.height))
        let scale = max(CGFloat(targetW) / srcW, CGFloat(targetH) / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawX = (CGFloat(targetW) - drawW) * 0.5
        let drawY = (CGFloat(targetH) - drawH) * 0.5
        ctx.interpolationQuality = .high
        ctx.draw(cgSource, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))

        // Fast strided luminance probe to calibrate dimming (prevents bright neon covers from overpowering chrome).
        var meanL = 0.22
        if let rawData = ctx.data {
            let bytes = rawData.bindMemory(to: UInt8.self, capacity: targetW * targetH * 4)
            var sumL = 0.0
            var sampleCount = 0
            for y in stride(from: 0, to: targetH, by: 8) {
                for x in stride(from: 0, to: targetW, by: 8) {
                    let off = (y * targetW + x) * 4
                    let r = Double(bytes[off]) / 255.0
                    let g = Double(bytes[off + 1]) / 255.0
                    let b = Double(bytes[off + 2]) / 255.0
                    sumL += 0.2126 * r + 0.7152 * g + 0.0722 * b
                    sampleCount += 1
                }
            }
            if sampleCount > 0 {
                meanL = sumL / Double(sampleCount)
            }
        }

        guard let fittedCG = ctx.makeImage(),
              let masks = progressiveMasks(width: targetW, height: targetH, style: style)
        else { return nil }

        let extent = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        var baseCI = CIImage(cgImage: fittedCG)

        // Explicit dimming calibration: ~58–64% visual brightness in Dark mode with automatic neon damping;
        // calm desaturated watercolor tint in Light mode.
        let gain: CGFloat
        let saturation: Double
        if isDark {
            if meanL > 0.26 {
                gain = CGFloat(max(0.40, min(0.62, 0.165 / meanL)))
            } else if meanL < 0.09 {
                gain = CGFloat(min(1.05, 0.075 / max(0.045, meanL)))
            } else {
                gain = 0.62
            }
            saturation = 1.06
        } else {
            gain = meanL > 0.35 ? 0.80 : 0.92
            saturation = 0.88
        }

        if let matrix = CIFilter(name: "CIColorMatrix") {
            matrix.setValue(baseCI, forKey: kCIInputImageKey)
            matrix.setValue(CIVector(x: gain, y: 0, z: 0, w: 0), forKey: "inputRVector")
            matrix.setValue(CIVector(x: 0, y: gain, z: 0, w: 0), forKey: "inputGVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: gain, w: 0), forKey: "inputBVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            if let out = matrix.outputImage { baseCI = out }
        }
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(baseCI, forKey: kCIInputImageKey)
            controls.setValue(saturation, forKey: kCIInputSaturationKey)
            controls.setValue(isDark ? 0.98 : 0.92, forKey: kCIInputContrastKey)
            if let out = controls.outputImage { baseCI = out }
        }

        func gaussian(_ input: CIImage, radius: Double) -> CIImage {
            guard let f = CIFilter(name: "CIGaussianBlur") else { return input }
            f.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
            f.setValue(radius, forKey: kCIInputRadiusKey)
            return f.outputImage?.cropped(to: extent) ?? input
        }

        let crisp = gaussian(baseCI, radius: 1.4)
        let medium = gaussian(baseCI, radius: 14.0)
        let deep = gaussian(baseCI, radius: 38.0)

        var composited = crisp
        if let blend1 = CIFilter(name: "CIBlendWithAlphaMask") {
            blend1.setValue(medium, forKey: kCIInputImageKey)
            blend1.setValue(composited, forKey: kCIInputBackgroundImageKey)
            blend1.setValue(masks.medMask, forKey: kCIInputMaskImageKey)
            if let out = blend1.outputImage { composited = out }
        }
        if let blend2 = CIFilter(name: "CIBlendWithAlphaMask") {
            blend2.setValue(deep, forKey: kCIInputImageKey)
            blend2.setValue(composited, forKey: kCIInputBackgroundImageKey)
            blend2.setValue(masks.deepMask, forKey: kCIInputMaskImageKey)
            if let out = blend2.outputImage { composited = out }
        }

        guard let outCG = ciContext.createCGImage(composited, from: extent) else {
            return NSImage(cgImage: fittedCG, size: NSSize(width: targetW, height: targetH))
        }
        return NSImage(cgImage: outCG, size: NSSize(width: targetW, height: targetH))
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

/// Describes an active full-bleed cover atmosphere rendered from `y = 0`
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
    var blurStyle: BackdropBlurStyle = .uniform
}

// MARK: - AppleMusicCoverBackdrop (Full-Bleed Blurred & Progressive-Blur Atmosphere)

/// Full-bleed cover atmosphere supporting both uniform 64 px wash (Meeting Detail) and
/// pre-composited dimmed progressive-blur crowns (`progressiveHome` & `progressiveCrown`) with
/// `0%` idle CPU/GPU and crisp typography/toolbar contrast in both dark and light modes.
struct AppleMusicCoverBackdrop: View {
    let image: NSImage?
    let imagePath: String?
    let palette: CoverColorPalette?
    /// Optional fallback colors rendered as a soft atmospheric wash while a cover is actively generating.
    var fallbackColors: (Color, Color)? = nil
    var height: CGFloat = 176
    var opacity: Double = 0.52
    var revision: Int = 0
    var maskOpaqueStop: Double = 0.34
    var scrimStyle: BackdropScrimStyle = .standard
    var blurStyle: BackdropBlurStyle = .uniform

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var rendered: (key: String, image: NSImage)?

    var body: some View {
        let isDark = scheme == .dark
        let effectiveOpacity: Double = {
            if blurStyle != .uniform {
                if isDark { return min(0.60, max(0.46, opacity)) }
                return min(0.36, opacity * 0.58)
            }
            if isDark { return opacity }
            switch scrimStyle {
            case .standard: return min(0.28, opacity * 0.44)
            case .horizon: return opacity * 0.5
            }
        }()
        let crossfadeDuration = reduceMotion ? 0.2 : 0.65
        let transitionKey = "\(imagePath ?? "none")|\(palette?.dominant.hex ?? (fallbackColors != nil ? "fallback" : "none"))|\(revision)|\(blurStyle.rawValue)"

        let url = imagePath.map { URL(fileURLWithPath: $0, isDirectory: false) }
        let baseKey = url.flatMap { LocalImageGenerator.imageStamp(at: $0) }
            ?? image.map { "mem-\(ObjectIdentifier($0))-\(revision)" }
        let request = "\(transitionKey)|\(isDark)|\(baseKey ?? "")"
        let blurredImage = rendered?.key == request ? rendered?.image : baseKey.flatMap {
            BlurredCoverBackdropCache.cached($0, style: blurStyle, isDark: isDark)
        }
        let wash = palette ?? url.flatMap { CoverColorPalette.memoryPalette(at: $0) }

        ZStack {
            if let blurred = blurredImage {
                Color.clear
                    .overlay {
                        Image(nsImage: blurred)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .scaleEffect(blurStyle == .uniform ? 1.16 : 1.0)
                            .opacity(effectiveOpacity)
                            .id(transitionKey)
                            .transition(.opacity)
                    }
            } else if let palette = wash {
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
            } else if let fallback = fallbackColors {
                // Living fallback wash while Meeting Detail is painting its cover (crossfades smoothly when PNG lands).
                ZStack {
                    LinearGradient(
                        colors: [
                            fallback.1.opacity(effectiveOpacity * (isDark ? 0.85 : 0.52)),
                            fallback.0.opacity(effectiveOpacity * (isDark ? 0.50 : 0.30)),
                            Color.clear,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    RadialGradient(
                        colors: [
                            fallback.1.opacity(effectiveOpacity * (isDark ? 0.48 : 0.28)),
                            Color.clear,
                        ],
                        center: UnitPoint(x: 0.24, y: 0.22),
                        startRadius: 10,
                        endRadius: 320
                    )
                }
                .id(transitionKey)
                .transition(.opacity)
            }

            // Scrim preserving chrome/text legibility across top nav bar + header.
            if blurredImage != nil || wash != nil || fallbackColors != nil {
                if blurStyle != .uniform {
                    // Dimmed progressive-blur veil: subtle top veil so traffic lights, nav tabs & action icons
                    // pop effortlessly, clean open middle crown, calm blend into window surface at bottom.
                    if isDark {
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 19/255, green: 19/255, blue: 21/255).opacity(0.46), location: 0.0),
                                .init(color: Color(red: 24/255, green: 24/255, blue: 27/255).opacity(0.20), location: 0.28),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.32), location: 0.68),
                                .init(color: Color(red: 34/255, green: 34/255, blue: 37/255).opacity(0.68), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        LinearGradient(
                            stops: [
                                .init(color: Color(red: 244/255, green: 241/255, blue: 233/255).opacity(0.56), location: 0.0),
                                .init(color: Color.white.opacity(0.28), location: 0.32),
                                .init(color: Color(red: 244/255, green: 241/255, blue: 233/255).opacity(0.52), location: 0.72),
                                .init(color: Color(red: 244/255, green: 241/255, blue: 233/255).opacity(0.76), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else if isDark {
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
        .task(id: request) {
            guard blurredImage == nil else { return }
            let source = image.map { CoverAsset(image: $0, palette: nil) }
            let style = blurStyle
            let result = await PageLoading.run { () -> CoverAsset? in
                guard !Task.isCancelled else { return nil }
                let output: NSImage?
                if let url {
                    output = BlurredCoverBackdropCache.blurredBackdrop(forFileAt: url, style: style, isDark: isDark)
                } else if let source, let baseKey {
                    output = BlurredCoverBackdropCache.blurredBackdrop(for: source.image, cacheKey: baseKey, style: style, isDark: isDark)
                } else { return nil }
                return output.map { CoverAsset(image: $0, palette: nil) }
            }
            guard !Task.isCancelled, let result else { return }
            withAnimation(.easeInOut(duration: crossfadeDuration)) { rendered = (request, result.image) }
        }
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
    var thirdFallbackColor: Color? = nil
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
    @Environment(\.controlActiveState) private var activeState

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        let crossfade = reduceMotion ? 0.2 : 0.75
        let dominantColor = palette?.dominant.swiftUIColor ?? fallbackColors.0
        let secondaryColor = palette?.accent.swiftUIColor ?? fallbackColors.1
        let accentColor = thirdFallbackColor ?? fallbackColors.1

        ZStack(alignment: .bottomTrailing) {
            // 1. Rich dark-grounded fallback gradient (or 20 Hz liquid-mesh painting animation while generating).
            if isGenerating && image == nil {
                TabVisibilityReader { isActiveTab, windowOnScreen in
                    let shouldAnimateFluid = WindowAnimationGate.shouldAnimate(
                        isActiveTab: isActiveTab,
                        isWindowOnScreen: windowOnScreen,
                        isWindowKey: activeState == .key,
                        reduceMotion: reduceMotion
                    )
                    if !shouldAnimateFluid {
                        ZStack {
                            LinearGradient(
                                colors: [fallbackColors.0, fallbackColors.1],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            RadialGradient(
                                colors: [accentColor.opacity(0.62), Color.clear],
                                center: UnitPoint(x: 0.72, y: 0.28),
                                startRadius: 2,
                                endRadius: size * 0.85
                            )
                        }
                    } else {
                        // Strictly mounted only while generating with no image, key window, active tab -> 0% idle CPU/GPU.
                        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !shouldAnimateFluid)) { context in
                            let t = context.date.timeIntervalSinceReferenceDate
                            // Slow organic Lissajous orbits with incommensurate ratios for continuous serene drift.
                            let x1 = 0.5 + 0.30 * sin(t * 0.29) * cos(t * 0.13 + 0.4)
                            let y1 = 0.5 + 0.28 * cos(t * 0.23 + 0.9)
                            let x2 = 0.5 + 0.32 * cos(t * 0.21 + 2.1)
                            let y2 = 0.5 + 0.30 * sin(t * 0.27 + 1.4)
                            let x3 = 0.5 + 0.26 * sin(t * 0.19 - 1.2)
                            let y3 = 0.5 + 0.26 * cos(t * 0.24 + 0.5)
                            let x4 = 0.5 + 0.22 * cos(t * 0.17 + 3.4)
                            let y4 = 0.5 + 0.24 * sin(t * 0.22 - 0.8)

                            // Subtle breathing luminance & organic scale modulation.
                            let breathe = 0.86 + 0.14 * (0.5 + 0.5 * sin(t * 0.48))
                            let glowScale = 0.94 + 0.10 * (0.5 + 0.5 * sin(t * 0.36 + 1.2))
                            let blurRadius = max(10, size * 0.24)

                            ZStack {
                                // Solid full-bleed deep ground behind the blurred fluid layer so edges never fade out.
                                LinearGradient(
                                    colors: [fallbackColors.0, fallbackColors.0.opacity(0.88), fallbackColors.1.opacity(0.55)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )

                                // Multi-layer diffused liquid color pools melting seamlessly inside the clipped sleeve.
                                ZStack {
                                    RadialGradient(
                                        colors: [fallbackColors.1.opacity(0.92 * breathe), fallbackColors.1.opacity(0.35), Color.clear],
                                        center: UnitPoint(x: x1, y: y1),
                                        startRadius: 0,
                                        endRadius: size * 0.88 * glowScale
                                    )
                                    RadialGradient(
                                        colors: [accentColor.opacity(0.86 * breathe), accentColor.opacity(0.30), Color.clear],
                                        center: UnitPoint(x: x2, y: y2),
                                        startRadius: 0,
                                        endRadius: size * 0.82
                                    )
                                    RadialGradient(
                                        colors: [dominantColor.opacity(0.74), Color.clear],
                                        center: UnitPoint(x: x3, y: y3),
                                        startRadius: 0,
                                        endRadius: size * 0.76
                                    )
                                    RadialGradient(
                                        colors: [Color.white.opacity(0.22 * breathe), accentColor.opacity(0.14), Color.clear],
                                        center: UnitPoint(x: x4, y: y4),
                                        startRadius: 0,
                                        endRadius: size * 0.58 * glowScale
                                    )
                                }
                                .scaleEffect(1.22)
                                .blur(radius: blurRadius)
                                .drawingGroup()
                            }
                        }
                    }
                }
            } else {
                ZStack {
                    LinearGradient(
                        colors: [fallbackColors.0, fallbackColors.1],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    if let thirdFallbackColor {
                        RadialGradient(
                            colors: [thirdFallbackColor.opacity(0.46), Color.clear],
                            center: UnitPoint(x: 0.78, y: 0.24),
                            startRadius: 1,
                            endRadius: size * 0.88
                        )
                    }
                }
            }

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

            // 4. Optional hover-to-regenerate button (Meeting Detail).
            if showHoverRegenerate && isHovered && !isGenerating, let onRegenerate {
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
        .animation(.easeInOut(duration: crossfade), value: image != nil)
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
    @State private var loadedThumbs: [URL: NSImage] = [:]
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
    var canRegenerate: Bool = false
    /// When `true` (Home, Ambient, Voice Vibes `768×384`), renders a sleek `2:1` landscape preview card (`276×138`) instead of a square.
    var isLandscape: Bool = false
    var onSelectVersion: ((CoverVersionEntry) -> Void)? = nil
    var onRegenerate: () -> Void = {}

    @Environment(\.colorScheme) private var scheme

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        let previewWidth: CGFloat = isLandscape ? 276 : 240
        let previewHeight: CGFloat = isLandscape ? 138 : 240
        let thumbWidth: CGFloat = isLandscape ? 40 : 34
        let thumbHeight: CGFloat = isLandscape ? 22 : 34
        let popoverWidth: CGFloat = isLandscape ? 304 : 268

        VStack(alignment: .leading, spacing: 10) {
            // Full-bleed artwork (276×138 2:1 landscape for Home/Ambient/Vibes, 240×240 square for Meetings)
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
                        .frame(width: previewWidth, height: previewHeight)
                        .clipped()
                }
            }
            .frame(width: previewWidth, height: previewHeight)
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
                        let thumbImg = LocalImageGenerator.memoryImage(at: thumbURL)
                        Button {
                            onSelectVersion?(entry)
                        } label: {
                            Group {
                                if let thumbImg = loadedThumbs[thumbURL] ?? thumbImg {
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
                            .frame(width: thumbWidth, height: thumbHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .opacity(isCur ? 1.0 : 0.72)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(isCur ? accentColor : Color.white.opacity(0.14), lineWidth: isCur ? 1.5 : 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .task(id: thumbURL) {
                            guard thumbImg == nil else { return }
                            let asset = await PageLoading.run { CoverAsset.load(thumbURL) }
                            if !Task.isCancelled { loadedThumbs[thumbURL] = asset?.image }
                        }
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
        .frame(width: popoverWidth)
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
    /// 10 curated dark-grounded 3-stop palettes matching the 10 Spotify-grounded aesthetics so adjacent
    /// uncached meetings display distinct rich moods (never identical flat blue squares).
    private static let curatedTriads: [(CoverColorPalette.RGBColor, CoverColorPalette.RGBColor, CoverColorPalette.RGBColor)] = [
        // 1. Obsidian Kintsugi (obsidian-gold)
        (.init(r: 0.08, g: 0.08, b: 0.10), .init(r: 0.30, g: 0.21, b: 0.12), .init(r: 0.78, g: 0.55, b: 0.23)),
        // 2. Solarized Heat Haze (ember-amber)
        (.init(r: 0.11, g: 0.06, b: 0.08), .init(r: 0.49, g: 0.18, b: 0.12), .init(r: 0.84, g: 0.48, b: 0.18)),
        // 3. Violet Cobalt (violet-cobalt)
        (.init(r: 0.08, g: 0.07, b: 0.16), .init(r: 0.31, g: 0.17, b: 0.53), .init(r: 0.17, g: 0.38, b: 0.78)),
        // 4. Nocturnal Sodium Glass (sodium-teal)
        (.init(r: 0.05, g: 0.11, b: 0.13), .init(r: 0.10, g: 0.29, b: 0.35), .init(r: 0.77, g: 0.51, b: 0.19)),
        // 5. Marsh Emerald (marsh-emerald)
        (.init(r: 0.05, g: 0.12, b: 0.10), .init(r: 0.11, g: 0.37, b: 0.29), .init(r: 0.31, g: 0.63, b: 0.49)),
        // 6. Lunar Eclipse Chrome (cyan-eclipse)
        (.init(r: 0.05, g: 0.09, b: 0.14), .init(r: 0.09, g: 0.32, b: 0.45), .init(r: 0.30, g: 0.66, b: 0.79)),
        // 7. Venetian Clay Darkroom (terracotta-sienna)
        (.init(r: 0.13, g: 0.07, b: 0.07), .init(r: 0.48, g: 0.20, b: 0.15), .init(r: 0.79, g: 0.46, b: 0.27)),
        // 8. Velvet Crimson Lacquer (oxblood-gold)
        (.init(r: 0.12, g: 0.04, b: 0.08), .init(r: 0.49, g: 0.11, b: 0.23), .init(r: 0.76, g: 0.51, b: 0.24)),
        // 9. Melodic Blue Tide (melodic-teal)
        (.init(r: 0.04, g: 0.09, b: 0.16), .init(r: 0.11, g: 0.31, b: 0.54), .init(r: 0.18, g: 0.58, b: 0.66)),
        // 10. Silver Halide Noir (silver-slate)
        (.init(r: 0.07, g: 0.09, b: 0.11), .init(r: 0.20, g: 0.25, b: 0.33), .init(r: 0.45, g: 0.52, b: 0.62)),
    ]

    /// Strong FNV-1a + splitmix64 avalanche hash so sequential or UUID meeting IDs disperse cleanly across all 10 palettes.
    static func paletteIndex(forId id: String, title: String = "") -> Int {
        let seedText = id.isEmpty ? title : id
        var h: UInt64 = 14_695_981_039_346_656_037
        for byte in seedText.utf8 {
            h ^= UInt64(byte)
            h &*= 1_099_511_628_211
        }
        // splitmix64 finalizer for strong bit avalanche across adjacent IDs
        h ^= h >> 30
        h &*= 0xbf58_476d_1ce4_e5b9
        h ^= h >> 27
        h &*= 0x94d0_49bb_1331_11eb
        h ^= h >> 31
        return Int(h % UInt64(curatedTriads.count))
    }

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

    /// Rich dark-grounded 3-stop palette for a meeting row/detail before its PNG is generated.
    static func triad(forMeetingTitle title: String, id: String, mood: String? = nil) -> (Color, Color, Color) {
        let idx = paletteIndex(forId: id, title: title)
        let t = curatedTriads[idx]
        return (t.0.swiftUIColor, t.1.swiftUIColor, t.2.swiftUIColor)
    }

    /// Deterministic rich dark 2-stop gradient colors for a meeting row with no cover PNG yet.
    static func colors(forMeetingTitle title: String, id: String, mood: String? = nil) -> (Color, Color) {
        let t = triad(forMeetingTitle: title, id: id, mood: mood)
        return (t.0, t.1)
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
    /// SwiftUI may ask on every hover/playhead change. Disk validation belongs to the detail task.
    static func memory(
        forMeetingId id: String, active: MeetingCoverActiveState, albumArtEnabled: Bool,
        previewCoverURL: URL?, diskCoverURL: URL?
    ) -> ResolvedMeetingCover {
        resolve(forMeetingId: id, active: active, albumArtEnabled: albumArtEnabled,
                previewCoverURL: previewCoverURL, diskCoverURL: diskCoverURL,
                loadImage: LocalImageGenerator.memoryImage, loadPalette: CoverColorPalette.memoryPalette,
                loadCaption: { _ in nil }, fileExists: { LocalImageGenerator.memoryImage(at: $0) != nil })
    }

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

// MARK: - Viewport-Aware Meetings List Scroll-to-Generate Queue

struct MeetingCoverPrefetchItem: Equatable, Sendable {
    let id: String
    let title: String
    let directoryPath: String
    let createdAt: String
    let durationSeconds: Double
    let speakerCount: Int
    let wordCount: Int
}

/// Lightweight visible-first (LIFO) background cover generator for `Home → Meetings` rows.
/// - Prioritizes rows currently in the viewport and drops off-screen queued rows on `.onDisappear`.
/// - Uses instant deterministic `CoverArtDirector.fallbackBrief` (10 Spotify-grounded aesthetics, zero LLM wait)
///   rendered on the warm `yap-mlx --serve-image` worker (~1.5 s per cover).
/// - Pauses cleanly during dictation/recording/meeting-finalization and resumes automatically when idle.
@MainActor
final class MeetingListCoverPrefetchQueue: ObservableObject {
    @Published private(set) var activeMeetingId: String? = nil
    @Published private(set) var coverRevisions: [String: Int] = [:]

    private var visibleOrder: [String] = []
    private var itemsById: [String: MeetingCoverPrefetchItem] = [:]
    private var currentlyVisibleIds: Set<String> = []
    private var completedIds: Set<String> = []
    private var workerTask: Task<Void, Never>? = nil
    private var retryTask: Task<Void, Never>? = nil

    private let isSystemIdle: () -> Bool
    private let coverExistsOnDisk: (MeetingCoverPrefetchItem) -> Bool
    private let renderCover: (MeetingCoverPrefetchItem) async throws -> Void
    private let busyRetryDelaySeconds: TimeInterval
    var extraBusyCheck: () -> Bool = { false }

    var queuedMeetingIds: [String] { visibleOrder }
    var isRunningWorker: Bool { workerTask != nil }

    init(
        isSystemIdle: @escaping () -> Bool = {
            !LocalImageGenerator.isRecordingOrDictating()
                && !LocalImageGenerator.isDictationHotkeyCurrentlyHeld
                && LocalImageGenerator.secondsSinceLastDictationHotkey() >= AmbientDayCoverEvolution.dictationHotkeyCooldownSeconds
        },
        // The row task already checked the file on a worker. A generated cover warms memory.
        coverExistsOnDisk: @escaping (MeetingCoverPrefetchItem) -> Bool = { item in
            LocalImageGenerator.memoryImage(at: LocalImageGenerator.meetingCoverURL(
                meetingDirectory: URL(fileURLWithPath: item.directoryPath, isDirectory: true))) != nil
        },
        renderCover: @escaping (MeetingCoverPrefetchItem) async throws -> Void = { item in
            try await MeetingListCoverPrefetchQueue.defaultRender(item)
        },
        busyRetryDelaySeconds: TimeInterval = 2.0
    ) {
        self.isSystemIdle = isSystemIdle
        self.coverExistsOnDisk = coverExistsOnDisk
        self.renderCover = renderCover
        self.busyRetryDelaySeconds = max(0.02, busyRetryDelaySeconds)
    }

    func rowAppeared(_ item: MeetingCoverPrefetchItem) {
        guard !item.id.hasPrefix("preview-"), !item.directoryPath.isEmpty else { return }
        currentlyVisibleIds.insert(item.id)
        guard activeMeetingId != item.id, !completedIds.contains(item.id) else { return }
        if coverExistsOnDisk(item) {
            completedIds.insert(item.id)
            return
        }
        visibleOrder.removeAll { $0 == item.id }
        visibleOrder.append(item.id)
        itemsById[item.id] = item
        pumpIfNeeded()
    }

    func rowDisappeared(id: String) {
        currentlyVisibleIds.remove(id)
        if activeMeetingId != id {
            visibleOrder.removeAll { $0 == id }
            itemsById.removeValue(forKey: id)
        }
        if visibleOrder.isEmpty {
            retryTask?.cancel()
            retryTask = nil
        }
    }

    /// Bumps the per-meeting cover revision so returning from Meeting Detail via `< Meetings`
    /// or finishing a background paint immediately crossfades the fresh `cover-v2.png` on that row.
    func markCoverUpdated(meetingId: String) {
        visibleOrder.removeAll { $0 == meetingId }
        itemsById.removeValue(forKey: meetingId)
        completedIds.insert(meetingId)
        coverRevisions[meetingId, default: 0] &+= 1
    }

    func pauseAndClearQueue() {
        visibleOrder.removeAll()
        itemsById.removeAll()
        currentlyVisibleIds.removeAll()
        retryTask?.cancel()
        retryTask = nil
    }

    func pumpIfNeeded() {
        guard workerTask == nil, !visibleOrder.isEmpty else { return }

        if !isSystemIdle() || extraBusyCheck() {
            scheduleDeferredRetry()
            return
        }

        retryTask?.cancel()
        retryTask = nil

        while let nextId = visibleOrder.popLast() {
            guard let item = itemsById.removeValue(forKey: nextId) else { continue }
            if coverExistsOnDisk(item) {
                completedIds.insert(item.id)
                coverRevisions[item.id, default: 0] &+= 1
                continue
            }

            activeMeetingId = item.id
            let renderFn = renderCover
            workerTask = Task { @MainActor [weak self] in
                do {
                    try await renderFn(item)
                    guard let self else { return }
                    self.completedIds.insert(item.id)
                    self.coverRevisions[item.id, default: 0] &+= 1
                    self.activeMeetingId = nil
                    self.workerTask = nil
                    self.pumpIfNeeded()
                } catch LocalImageGenerationError.busyRecording,
                        LocalImageGenerationError.resourceConstrained,
                        LocalImageGenerationError.cancelled,
                        is CancellationError {
                    guard let self else { return }
                    self.activeMeetingId = nil
                    self.workerTask = nil
                    if self.currentlyVisibleIds.contains(item.id), !self.coverExistsOnDisk(item) {
                        self.visibleOrder.removeAll { $0 == item.id }
                        self.visibleOrder.insert(item.id, at: 0)
                        self.itemsById[item.id] = item
                    }
                    if !self.visibleOrder.isEmpty {
                        self.scheduleDeferredRetry()
                    }
                } catch LocalImageGenerationError.modelNotDownloaded,
                        LocalImageGenerationError.binaryUnavailable {
                    guard let self else { return }
                    self.activeMeetingId = nil
                    self.workerTask = nil
                    self.pauseAndClearQueue()
                } catch {
                    guard let self else { return }
                    self.activeMeetingId = nil
                    self.workerTask = nil
                    self.pumpIfNeeded()
                }
            }
            return
        }
    }

    private func scheduleDeferredRetry() {
        guard retryTask == nil, !visibleOrder.isEmpty else { return }
        let delayNanos = UInt64(busyRetryDelaySeconds * 1_000_000_000.0)
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.pumpIfNeeded()
        }
    }

    nonisolated private static func defaultRender(_ item: MeetingCoverPrefetchItem) async throws {
        let dir = URL(fileURLWithPath: item.directoryPath, isDirectory: true)
        let coverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: dir)
        let iso = ISO8601DateFormatter()
        let created = iso.date(from: item.createdAt) ?? Date()
        let input = CoverArtInput(
            kind: .meeting,
            id: item.id,
            title: item.title,
            localTime: CoverArtInput.localTimeString(from: created),
            durationSeconds: item.durationSeconds,
            speakers: max(1, item.speakerCount),
            words: max(0, item.wordCount),
            mood: ["focused": 0.65, "calm": 0.35],
            topics: [item.title].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
            recent: RecentCoverHistory.shared.recent()
        )
        // Instant deterministic 10 Spotify-grounded aesthetics (zero 5s LLM wait per list row).
        let brief = CoverArtDirector.fallbackBrief(for: input)
        let seed = Flux2PromptSanitizer.stableSeed(
            from: ["meeting", LocalImageGenerator.coverCacheVersion, item.id, item.title]
        )
        _ = try await LocalImageGenerator.shared.generateCoverWithQA(
            brief: brief,
            destinationURL: coverURL,
            seed: seed,
            forceRegenerate: false,
            backgroundCover: true,
            recordHistory: true
        )
    }
}

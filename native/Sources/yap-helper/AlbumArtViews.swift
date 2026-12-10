import AppKit
import SwiftUI

// MARK: - Apple Music–Style Living Backdrop Wash

/// Reusable multi-stop radial + top atmospheric wash driven by a `CoverColorPalette`.
/// Crossfades smoothly (`0.35s easeInOut`) whenever the active cover palette changes.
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

// MARK: - Square 512×512 Album Art Views (FLUX.2-Klein-4B-4bit, Strictly Non-Human)

/// Reusable matte-dark square (`1:1`) album cover view that loads a cached PNG immediately or
/// generates one on-demand via `LocalImageGenerator` (`FLUX.2-Klein-4B-4bit`) when enabled and cached.
struct SquareAlbumArtCover: View {
    let destinationURL: URL
    let prompt: String
    let seed: UInt64
    let enabled: Bool
    var size: CGFloat = 68
    var cornerRadius: CGFloat = 10
    var allowAutoGenerate: Bool = true
    var allowRegenerateButton: Bool = false
    var onPaletteResolved: ((CoverColorPalette?) -> Void)? = nil

    @State private var image: NSImage?
    @State private var palette: CoverColorPalette?
    @State private var isGenerating = false
    @State private var isHovered = false
    @State private var generationRevision = 0

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let borderColor = palette?.hairlineColor(for: scheme)
            ?? (scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09))

        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.05))

            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
            } else if isGenerating {
                VStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(size < 52 ? 0.65 : 0.8)
                }
                .frame(width: size, height: size)
            } else {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: max(12, size * 0.24), weight: .light))
                    .foregroundStyle(.secondary.opacity(0.45))
                    .frame(width: size, height: size)
            }

            if allowRegenerateButton && image != nil && isHovered && !isGenerating && LocalImageGenerator.isCached {
                Button {
                    regenerate()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Color.black.opacity(0.68), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .padding(5)
                .help("Regenerate cover art")
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
                .animation(.easeInOut(duration: 0.35), value: palette)
        )
        .shadow(
            color: (palette?.dominant.swiftUIColor ?? Color.black).opacity(scheme == .dark ? 0.38 : 0.14),
            radius: 7,
            x: 0,
            y: 2
        )
        .onHover { isHovered = $0 }
        .task(id: "\(destinationURL.path):\(enabled):\(allowAutoGenerate):\(generationRevision)") {
            await loadOrGenerate(force: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalImageGenerator.modelStatusDidChangeNotification)) { _ in
            generationRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalImageGenerator.coverPaletteDidChangeNotification)) { note in
            if let path = note.object as? String, path == destinationURL.standardizedFileURL.path {
                generationRevision += 1
            }
        }
    }

    private func regenerate() {
        Task {
            await loadOrGenerate(force: true)
        }
    }

    @MainActor
    private func loadOrGenerate(force: Bool) async {
        if !force, let cached = LocalImageGenerator.loadCachedImage(at: destinationURL) {
            image = cached
            let resolved = CoverColorPalette.loadOrExtract(forImageAt: destinationURL)
            palette = resolved
            onPaletteResolved?(resolved)
            isGenerating = false
            return
        }
        guard enabled && allowAutoGenerate && LocalImageGenerator.isCached else {
            if !force {
                image = nil
                palette = nil
                onPaletteResolved?(nil)
            }
            isGenerating = false
            return
        }

        isGenerating = true
        defer { isGenerating = false }

        let chosenSeed = force ? UInt64.random(in: 1...UInt64(UInt32.max)) : seed
        do {
            let result = try await LocalImageGenerator.shared.generateOrLoadCached(
                prompt: prompt,
                destinationURL: destinationURL,
                seed: chosenSeed,
                forceRegenerate: force,
                backgroundCover: !force
            )
            if !Task.isCancelled, let nsImg = result.nsImage {
                image = nsImg
                let resolved = CoverColorPalette.loadOrExtract(forImageAt: destinationURL)
                    ?? CoverColorPalette.extract(fromPNGData: result.pngData)
                palette = resolved
                onPaletteResolved?(resolved)
            }
        } catch {
            // Silently fall back on resource pressure / recording busy; will retry on next appearance.
        }
    }
}

/// Editorial square album cover header card for Ambient Timeline days with Apple Music–style adaptive tinting.
struct AmbientDayAlbumHeaderCard: View {
    let dayTitle: String
    let subtitle: String
    let destinationURL: URL
    let prompt: String
    let seed: UInt64
    let enabled: Bool
    var onPaletteResolved: ((CoverColorPalette?) -> Void)? = nil

    @State private var palette: CoverColorPalette?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let accentColor = palette?.accentColor(for: scheme) ?? Color.secondary.opacity(0.75)
        let borderColor = palette?.hairlineColor(for: scheme)
            ?? (scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))

        HStack(spacing: 14) {
            SquareAlbumArtCover(
                destinationURL: destinationURL,
                prompt: prompt,
                seed: seed,
                enabled: enabled,
                size: 64,
                cornerRadius: 10,
                allowAutoGenerate: true,
                allowRegenerateButton: true,
                onPaletteResolved: { resolved in
                    palette = resolved
                    onPaletteResolved?(resolved)
                }
            )

            VStack(alignment: .leading, spacing: 3) {
                Text("DAY COVER")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(accentColor)

                Text(dayTitle)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            ZStack {
                shape.fill(scheme == .dark ? Color.white.opacity(0.035) : Color.black.opacity(0.025))
                CoverPaletteBackdropWash(palette: palette, cornerRadius: 13)
            }
        )
        .overlay(
            shape.strokeBorder(borderColor, lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.35), value: palette)
    }
}

/// Editorial square cover card for Voice DNA / Voice Vibes persona header with Apple Music–style adaptive tinting.
struct VibePersonaAlbumCard: View {
    let archetypeTitle: String
    let tagline: String
    let destinationURL: URL
    let prompt: String
    let seed: UInt64
    let enabled: Bool
    var onPaletteResolved: ((CoverColorPalette?) -> Void)? = nil

    @State private var palette: CoverColorPalette?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let accentColor = palette?.accentColor(for: scheme) ?? Color.secondary.opacity(0.75)
        let borderColor = palette?.hairlineColor(for: scheme)
            ?? (scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07))

        HStack(spacing: 14) {
            SquareAlbumArtCover(
                destinationURL: destinationURL,
                prompt: prompt,
                seed: seed,
                enabled: enabled,
                size: 72,
                cornerRadius: 11,
                allowAutoGenerate: true,
                allowRegenerateButton: true,
                onPaletteResolved: { resolved in
                    palette = resolved
                    onPaletteResolved?(resolved)
                }
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("VOICE DNA COVER")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(accentColor)

                Text(archetypeTitle)
                    .font(.system(size: 16, design: .serif))
                    .italic()
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(tagline)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            ZStack {
                shape.fill(scheme == .dark ? Color.white.opacity(0.035) : Color.black.opacity(0.025))
                CoverPaletteBackdropWash(palette: palette, cornerRadius: 14)
            }
        )
        .overlay(
            shape.strokeBorder(borderColor, lineWidth: 1)
        )
        .shadow(
            color: (palette?.accentColor(for: scheme) ?? Color.clear).opacity(scheme == .dark ? 0.14 : 0.08),
            radius: 14,
            x: 0,
            y: 4
        )
        .animation(.easeInOut(duration: 0.35), value: palette)
    }
}

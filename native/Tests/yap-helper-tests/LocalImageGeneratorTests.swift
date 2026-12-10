import AppKit
import CoreGraphics
import Foundation
import XCTest

@testable import yap_helper

final class LocalImageGeneratorTests: XCTestCase {
    // MARK: - Model Constants & Strict Non-Human Prompt Sanitizer

    func testModelConstantsUseFlux2Klein4BApache2() {
        XCTAssertEqual(LocalImageGenerator.repoID, "mlx-community/FLUX.2-Klein-4B-4bit")
        XCTAssertEqual(LocalImageGenerator.license, "Apache-2.0")
        XCTAssertEqual(LocalImageGenerator.defaultWidth, 512)
        XCTAssertEqual(LocalImageGenerator.defaultHeight, 512)
        XCTAssertEqual(LocalImageGenerator.defaultSteps, 2)
    }

    func testPromptSanitizerStripsHumanReferencesAndAppendsNonHumanSuffix() {
        let raw = "Portrait of a smiling founder and woman holding a phone, human hands and faces in a crowd"
        XCTAssertTrue(Flux2PromptSanitizer.containsHumanReference(raw))

        let sanitized = Flux2PromptSanitizer.sanitize(raw)
        let lower = sanitized.lowercased()
        let beforeSuffix = lower.components(separatedBy: "strictly uninhabited").first ?? lower

        for forbidden in ["portrait", "smiling", "founder", "woman", "holding", "human", "hands", "faces", "crowd"] {
            XCTAssertFalse(
                beforeSuffix.contains(forbidden),
                "Expected '\(forbidden)' to be sanitized out of: \(beforeSuffix)"
            )
        }
        XCTAssertTrue(lower.contains("strictly uninhabited still life"))
        XCTAssertTrue(lower.contains("no people"))
        XCTAssertTrue(lower.contains("no humans"))
        XCTAssertTrue(lower.contains("no faces"))
        XCTAssertTrue(lower.contains("no hands"))
    }

    func testPromptSanitizerPreservesUninhabitedArchitecturalScenes() {
        let raw = "Fluted travertine wall and brushed bronze shelf in warm morning sun, no people, no text"
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(raw))

        let sanitized = Flux2PromptSanitizer.sanitize(raw)
        XCTAssertTrue(sanitized.contains("Fluted travertine wall"))
        XCTAssertTrue(sanitized.contains("brushed bronze shelf"))
        XCTAssertTrue(sanitized.contains("strictly uninhabited still life"))
    }

    func testSurfacePromptBuildersAreStrictlyNonHumanAndDeterministic() {
        let ambient = Flux2PromptSanitizer.promptForAmbientDay(
            summary: "Swift MLX refactor and speaker architecture",
            topics: ["swift", "mlx"],
            mood: "calm"
        )
        let meeting = Flux2PromptSanitizer.promptForMeeting(
            title: "Q4 Roadmap Sync with CEO and Engineers",
            summary: "Team reviewed milestones",
            mood: "focused"
        )
        let vibe = Flux2PromptSanitizer.promptForVibePersona(
            title: "The Velvet Strategist",
            tagline: "Calm and measured",
            chillScore: 84,
            dominantMood: "calm"
        )
        let spoken = Flux2PromptSanitizer.promptForSpokenIdea("Misty basalt cliffs with a warm lighthouse beam")

        for prompt in [ambient, meeting, vibe, spoken] {
            XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(prompt), "Prompt leaked human ref: \(prompt)")
            XCTAssertTrue(prompt.lowercased().contains("no people"))
            XCTAssertTrue(prompt.lowercased().contains("no humans"))
        }

        let seedA = Flux2PromptSanitizer.stableSeed(from: ["meeting", "m-1", "Sync"])
        let seedB = Flux2PromptSanitizer.stableSeed(from: ["meeting", "m-1", "Sync"])
        let seedC = Flux2PromptSanitizer.stableSeed(from: ["meeting", "m-2", "Sync"])
        XCTAssertEqual(seedA, seedB)
        XCTAssertNotEqual(seedA, seedC)
        XCTAssertGreaterThan(seedA, 0)

        XCTAssertEqual(
            SpeakImageController.cleanSpokenPrompt("Generate an image of obsidian crystal prism"),
            "obsidian crystal prism"
        )
    }

    func testDirectoryCompletenessRejectsTruncatedSafetensors() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-flux2-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        XCTAssertFalse(LocalImageGenerator.isDirectoryComplete(tmp))

        for rel in LocalImageGenerator.requiredRelativeFiles {
            let fileURL = tmp.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Write tiny stub -> safetensors under 1 MB must be rejected.
            try Data("stub".utf8).write(to: fileURL)
        }
        XCTAssertFalse(LocalImageGenerator.isDirectoryComplete(tmp))
    }

    func testConfigDefaultsAndRoundTripForAlbumArtAndSpeakImageHotkey() throws {
        let cfg = Config()
        XCTAssertEqual(cfg.speakImageHotkey, "option+shift+i")
        XCTAssertTrue(cfg.ambientAlbumArtEnabled)
        XCTAssertTrue(cfg.meetingAlbumArtEnabled)
        XCTAssertTrue(cfg.vibeAlbumArtEnabled)

        var custom = cfg
        custom.speakImageHotkey = "command+shift+i"
        custom.ambientAlbumArtEnabled = false
        custom.meetingAlbumArtEnabled = true
        custom.vibeAlbumArtEnabled = false

        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(Config.self, from: encoded)
        XCTAssertEqual(decoded.speakImageHotkey, "command+shift+i")
        XCTAssertFalse(decoded.ambientAlbumArtEnabled)
        XCTAssertTrue(decoded.meetingAlbumArtEnabled)
        XCTAssertFalse(decoded.vibeAlbumArtEnabled)
    }

    // MARK: - Apple Music–Style CoverColorPalette Extraction & Contrast Clamping

    func testCoverColorPaletteExtractsSolidCopperImageAccurately() throws {
        // Warm brushed copper: #C86A38 -> (0.784, 0.416, 0.220)
        let copper = try XCTUnwrap(makeSolidCGImage(r: 200, g: 106, b: 56, width: 128, height: 128))

        let start = CFAbsoluteTimeGetCurrent()
        let palette = try XCTUnwrap(CoverColorPalette.extract(from: copper))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        XCTAssertLessThan(elapsedMs, 50.0, "Expected fast extraction; took \(elapsedMs) ms")
        XCTAssertEqual(palette.dominant.r, 200.0 / 255.0, accuracy: 0.03)
        XCTAssertEqual(palette.dominant.g, 106.0 / 255.0, accuracy: 0.03)
        XCTAssertEqual(palette.dominant.b, 56.0 / 255.0, accuracy: 0.03)
        XCTAssertTrue(palette.dominant.hex.hasPrefix("#"))
        XCTAssertEqual(palette.dominant.hex.count, 7)
    }

    func testCoverColorPaletteExtractsTwoToneSlateAndAmberSplit() throws {
        // 70% dark charcoal slate (#20242A) + 30% luminous warm amber (#F09A32)
        let twoTone = try XCTUnwrap(makeTwoToneCGImage(
            primary: (32, 36, 42),
            accent: (240, 154, 50),
            primaryFraction: 0.70,
            width: 128,
            height: 128
        ))

        let palette = try XCTUnwrap(CoverColorPalette.extract(from: twoTone))

        // Dominant should track the 70% dark slate field.
        XCTAssertEqual(palette.dominant.r, 32.0 / 255.0, accuracy: 0.05)
        XCTAssertEqual(palette.dominant.g, 36.0 / 255.0, accuracy: 0.05)
        XCTAssertEqual(palette.dominant.b, 42.0 / 255.0, accuracy: 0.05)

        // Accent should pick up the vibrant 30% amber strip (high red, medium green, low blue).
        XCTAssertGreaterThan(palette.accent.r, 0.80)
        XCTAssertGreaterThan(palette.accent.g, 0.48)
        XCTAssertLessThan(palette.accent.b, 0.30)

        // Secondary should also separate cleanly from dominant.
        XCTAssertGreaterThan(palette.secondary.distance(to: palette.dominant), 0.18)
    }

    func testCoverColorPaletteClampsWashOpacityAndEnforcesWCAGAccentContrast() throws {
        let extremeCases: [(String, UInt8, UInt8, UInt8)] = [
            ("pitch-black", 6, 6, 8),
            ("pure-white", 250, 250, 250),
            ("bright-yellow", 248, 236, 42),
            ("deep-navy", 14, 22, 64),
            ("vivid-copper", 204, 108, 54),
        ]

        for (label, r, g, b) in extremeCases {
            let img = try XCTUnwrap(makeSolidCGImage(r: r, g: g, b: b, width: 64, height: 64))
            let palette = try XCTUnwrap(CoverColorPalette.extract(from: img))

            // 1. Dark & light backdrop wash opacity bounds.
            let darkMinOp = palette.washOpacity(isDark: true, prominence: 0.0)
            let darkMaxOp = palette.washOpacity(isDark: true, prominence: 1.0)
            XCTAssertGreaterThanOrEqual(darkMinOp, 0.12 - 1e-6, label)
            XCTAssertLessThanOrEqual(darkMaxOp, 0.18 + 1e-6, label)

            let lightMinOp = palette.washOpacity(isDark: false, prominence: 0.0)
            let lightMaxOp = palette.washOpacity(isDark: false, prominence: 1.0)
            XCTAssertGreaterThanOrEqual(lightMinOp, 0.08 - 1e-6, label)
            XCTAssertLessThanOrEqual(lightMaxOp, 0.12 + 1e-6, label)

            // 2. WCAG AA contrast (>= 4.5:1) for accents on both dark & light surfaces.
            let darkAccent = palette.clampedAccentRGB(isDark: true)
            let darkContrast = darkAccent.contrastRatio(against: CoverColorPalette.darkCanvasReference)
            XCTAssertGreaterThanOrEqual(
                darkContrast, 4.5,
                "Dark accent contrast failed for \(label): \(darkAccent.hex) contrast=\(darkContrast)"
            )

            let lightAccent = palette.clampedAccentRGB(isDark: false)
            let lightContrast = lightAccent.contrastRatio(against: CoverColorPalette.lightCanvasReference)
            XCTAssertGreaterThanOrEqual(
                lightContrast, 4.5,
                "Light accent contrast failed for \(label): \(lightAccent.hex) contrast=\(lightContrast)"
            )
        }
    }

    func testCoverColorPalettePersistsSidecarBesideCoverPNG() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-palette-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coverURL = LocalImageGenerator.meetingCoverURL(meetingDirectory: dir)
        let sidecarURL = CoverColorPalette.sidecarURL(for: coverURL)
        XCTAssertEqual(sidecarURL.lastPathComponent, "cover-palette.json")

        let img = try XCTUnwrap(makeTwoToneCGImage(
            primary: (28, 34, 48),
            accent: (224, 134, 62),
            primaryFraction: 0.65,
            width: 64,
            height: 64
        ))
        let rep = NSBitmapImageRep(cgImage: img)
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: coverURL)

        let extracted = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: coverURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        // Invalidate memory cache and verify clean reload from `cover-palette.json`.
        CoverColorPalette.invalidateCache(forImageAt: coverURL)
        let reloaded = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: coverURL))
        XCTAssertEqual(extracted, reloaded)
    }

    // MARK: - Synthetic CGImage Helpers

    private func makeSolidCGImage(r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = 255
        }
        return makeRGBAImage(bytes: &bytes, width: width, height: height)
    }

    private func makeTwoToneCGImage(
        primary: (UInt8, UInt8, UInt8),
        accent: (UInt8, UInt8, UInt8),
        primaryFraction: Double,
        width: Int,
        height: Int
    ) -> CGImage? {
        let splitRow = Int(Double(height) * primaryFraction)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let color = y < splitRow ? primary : accent
            for x in 0..<width {
                let idx = (y * width + x) * 4
                bytes[idx] = color.0
                bytes[idx + 1] = color.1
                bytes[idx + 2] = color.2
                bytes[idx + 3] = 255
            }
        }
        return makeRGBAImage(bytes: &bytes, width: width, height: height)
    }

    private func makeRGBAImage(bytes: inout [UInt8], width: Int, height: Int) -> CGImage? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &bytes,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }
        return ctx.makeImage()
    }
}

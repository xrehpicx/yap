import AppKit
import CoreGraphics
import Foundation
import os
import SwiftUI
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
        let beforeSuffix = lower.components(separatedBy: "full-bleed edge-to-edge dark composition").first ?? lower

        for forbidden in ["portrait", "smiling", "founder", "woman", "holding", "human", "hands", "faces", "crowd"] {
            XCTAssertFalse(
                beforeSuffix.contains(forbidden),
                "Expected '\(forbidden)' to be sanitized out of: \(beforeSuffix)"
            )
        }
        XCTAssertTrue(lower.contains("full-bleed edge-to-edge dark composition, uninhabited, zero text"))
        XCTAssertTrue(lower.contains("no people"))
        XCTAssertTrue(lower.contains("no humans"))
        XCTAssertTrue(lower.contains("no faces"))
        XCTAssertTrue(lower.contains("no hands"))
        XCTAssertFalse(Flux2PromptSanitizer.containsBannedFramingTerm(sanitized))
    }

    func testPromptSanitizerPreservesUninhabitedArchitecturalScenes() {
        let raw = "Fluted travertine wall and brushed bronze shelf in warm morning sun, no people, no text"
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(raw))

        let sanitized = Flux2PromptSanitizer.sanitize(raw)
        XCTAssertTrue(sanitized.contains("Fluted travertine wall"))
        XCTAssertTrue(sanitized.contains("brushed bronze shelf"))
        XCTAssertTrue(sanitized.contains("full-bleed edge-to-edge dark composition, uninhabited, zero text"))
        XCTAssertFalse(Flux2PromptSanitizer.containsBannedFramingTerm(sanitized))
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
        XCTAssertEqual(coverURL.lastPathComponent, "cover-v2.png")
        let sidecarURL = CoverColorPalette.sidecarURL(for: coverURL)
        XCTAssertEqual(sidecarURL.lastPathComponent, "cover-v2-palette.json")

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

        // Invalidate memory cache and verify clean reload from `cover-v2-palette.json`.
        CoverColorPalette.invalidateCache(forImageAt: coverURL)
        let reloaded = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: coverURL))
        XCTAssertEqual(extracted, reloaded)
    }

    // MARK: - Fable 5.2 Art Director: LLM JSON Brief Parsing & Deterministic Non-Human Prompt Builder

    func testArtDirectorParsesLLMJSONStripsBannedTermsAndZeroHumanLeaks() throws {
        let input = CoverArtInput(
            kind: .meeting,
            id: "mtg-anya",
            title: "Feature Visibility for Anya Users",
            localTime: "08:39",
            durationSeconds: 18,
            speakers: 2,
            words: 41,
            mood: ["calm": 0.71, "focused": 0.22, "upbeat": 0.07],
            topics: ["feature visibility", "what users can see", "rollout"],
            recent: [
                RecentCoverMotif(motif: "tape-reels-haze", hue: 24),
                RecentCoverMotif(motif: "obsidian-circuitry", hue: 146),
            ]
        )

        // Intentionally inject thinking block, fences, banned framing words, beige palette entry, and a human word.
        let llmResponse = """
        <think>reasoning here</think>
        ```json
        {
          "change": "repaint",
          "subject": "stacked optical glass lenses on a street studio still life with a smiling founder",
          "light": "one low amber sunbeam crossing the frame in studio light",
          "palette": ["sapphire", "beige", "cyan", "white", "amber"],
          "texture": "crisp macro album cover vinyl cover",
          "line": "A short, clear look at what Anya users can see."
        }
        ```
        """

        let brief = try XCTUnwrap(CoverArtDirector.parseBrief(fromLLMResponse: llmResponse, input: input))
        XCTAssertEqual(brief.change, .repaint)
        XCTAssertEqual(brief.line, "A short, clear look at what Anya users can see.")
        XCTAssertFalse(brief.palette.contains { CoverArtDirector.isDisallowedNeutralColor($0) })
        XCTAssertEqual(brief.palette, ["sapphire", "cyan", "amber"])

        let prompt = brief.buildFluxPrompt()
        let lower = prompt.lowercased()
        let beforeSuffix = lower.components(separatedBy: "strictly uninhabited").first ?? lower

        for banned in ["album cover", "vinyl cover", "still life", "still-life", "studio", "street", "founder", "smiling", "beige"] {
            XCTAssertFalse(
                beforeSuffix.contains(banned),
                "Banned term '\(banned)' leaked into prompt: \(prompt)"
            )
        }
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(prompt))
        XCTAssertFalse(Flux2PromptSanitizer.containsBannedFramingTerm(prompt))
        XCTAssertTrue(lower.contains("fills the entire square frame edge to edge"))
        XCTAssertTrue(lower.contains("no people"))
        XCTAssertTrue(lower.contains("no text"))
    }

    func testArtDirectorDirectUsesInjectedCompleterAndFallsBackGracefully() async {
        let input = CoverArtInput(
            kind: .day,
            id: "day-2026-12-10",
            title: "Dec 10",
            localTime: "18:20",
            durationSeconds: 3600,
            speakers: 5,
            words: 1500,
            mood: ["playful": 0.65, "warm": 0.35],
            topics: ["cosplay pricing", "regional accents", "indiranagar plan"],
            recent: []
        )

        // 1. Valid LLM "keep" decision for Ambient day.
        let keepBrief = await CoverArtDirector.direct(input: input) { _ in
            """
            {"change":"keep","subject":"rain-streaked dark glass neon bokeh","light":"dusk magenta glow","palette":["magenta","cobalt","gold"],"texture":"35mm bokeh close-up","line":"Loud, warm, social afternoon."}
            """
        }
        XCTAssertEqual(keepBrief.change, .keep)
        XCTAssertEqual(keepBrief.line, "Loud, warm, social afternoon.")

        // 2. Unavailable LLM falls back cleanly to rich non-human dark brief.
        let fallback = await CoverArtDirector.direct(input: input) { _ in nil }
        XCTAssertEqual(fallback.change, .repaint)
        let fallbackPrompt = fallback.buildFluxPrompt()
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(fallbackPrompt))
        XCTAssertFalse(Flux2PromptSanitizer.containsBannedFramingTerm(fallbackPrompt))
    }

    // MARK: - 24×24 Visual QA Rejection Gate (< 2 ms)

    func testCoverImageQARejectsBadImagesAndAcceptsRichDarkFullBleedCovers() throws {
        // 1. White / pale image -> rejected (.tooPale + .nearWhite + .lowChroma + .nonFullBleedBorder)
        let white = try XCTUnwrap(makeSolidCGImage(r: 245, g: 245, b: 245, width: 64, height: 64))
        let whiteQA = CoverImageQA.evaluate(cgImage: white)
        XCTAssertFalse(whiteQA.passed)
        XCTAssertTrue(whiteQA.failures.contains(.tooPale))
        XCTAssertTrue(whiteQA.failures.contains(.nearWhite))

        // 2. Muddy beige cube image (hue ~35°, low sat, mid-high L) -> rejected (.muddyBeige)
        let beige = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let wave = Double((x + y) % 12) / 12.0
            let r = UInt8(168 + Int(wave * 35))
            let g = UInt8(152 + Int(wave * 32))
            let b = UInt8(130 + Int(wave * 26))
            return (r, g, b)
        })
        let beigeQA = CoverImageQA.evaluate(cgImage: beige)
        XCTAssertFalse(beigeQA.passed)
        XCTAssertTrue(beigeQA.failures.contains(.muddyBeige), "Expected muddyBeige, got \(beigeQA.failures)")

        // 3. Monochrome grey image -> rejected (.lowChroma)
        let grey = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let v = UInt8(35 + ((x * 7 + y * 5) % 80))
            return (v, v, v)
        })
        let greyQA = CoverImageQA.evaluate(cgImage: grey)
        XCTAssertFalse(greyQA.passed)
        XCTAssertTrue(greyQA.failures.contains(.lowChroma), "Expected lowChroma, got \(greyQA.failures)")

        // 4. Too dark (mean L < 0.06) -> rejected (.tooDark)
        let pitchBlack = try XCTUnwrap(makeSolidCGImage(r: 6, g: 8, b: 10, width: 64, height: 64))
        let darkQA = CoverImageQA.evaluate(cgImage: pitchBlack)
        XCTAssertFalse(darkQA.passed)
        XCTAssertTrue(darkQA.failures.contains(.tooDark), "Expected tooDark, got \(darkQA.failures)")

        // 5. Bordered / floating object (uniform pale/light outer 12% frame around vivid center) -> rejected (.nonFullBleedBorder)
        let bordered = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            if x < 10 || x >= 54 || y < 10 || y >= 54 {
                return (142, 138, 132) // Uniform pale frame ring on all 4 sides
            }
            return (UInt8(20 + (x * 3) % 180), UInt8(60 + (y * 2) % 90), UInt8(190))
        })
        let borderedQA = CoverImageQA.evaluate(cgImage: bordered)
        XCTAssertFalse(borderedQA.passed)
        XCTAssertGreaterThanOrEqual(borderedQA.uniformBorderSides, 3)
        XCTAssertTrue(borderedQA.failures.contains(.nonFullBleedBorder))

        // 6. Rich dark full-bleed cover (sapphire/cyan/amber textured light waves reaching all 4 edges) -> ACCEPTED!
        let richCover = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let fx = Double(x) / 63.0
            let fy = Double(y) / 63.0
            let wave = (sin(fx * 10.0 + fy * 4.0) * cos(fy * 9.0 - fx * 3.0) + 1.0) * 0.5
            let r = UInt8(min(255, max(0, Int((0.03 + wave * 0.44 * fx) * 255.0))))
            let g = UInt8(min(255, max(0, Int((0.05 + wave * 0.36) * 255.0))))
            let b = UInt8(min(255, max(0, Int((0.12 + wave * 0.48 * (1.0 - fx * 0.4)) * 255.0))))
            return (r, g, b)
        })
        let richQA = CoverImageQA.evaluate(cgImage: richCover)
        XCTAssertTrue(richQA.passed, "Rich dark full-bleed cover should pass QA; failures=\(richQA.failures), meanL=\(richQA.meanLightness), chroma=\(richQA.chromaticFraction), borderSides=\(richQA.uniformBorderSides)")

        // 7. Fallback gradient PNG must also pass QA!
        let fallbackPNG = try XCTUnwrap(CoverImageQA.renderFallbackGradientPNG(paletteNames: ["sapphire", "cyan", "amber"], width: 128, height: 128))
        let fallbackQA = try XCTUnwrap(CoverImageQA.evaluate(pngData: fallbackPNG))
        XCTAssertTrue(fallbackQA.passed, "Fallback gradient PNG must pass QA; failures=\(fallbackQA.failures)")
    }

    func testCoverImageQAAcceptsDarkVignetteAndRejectsLightFramedVinylBorder() throws {
        // 1. Dark atmospheric vignette (uniform obsidian-black outer 12% edges around luminous crimson/gold center)
        // MUST PASS QA without false nonFullBleedBorder rejection.
        let darkVignette = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let dx = (Double(x) - 31.5) / 31.5
            let dy = (Double(y) - 31.5) / 31.5
            let dist = sqrt(dx * dx + dy * dy)
            if x < 10 || x >= 54 || y < 10 || y >= 54 || dist > 0.82 {
                return (8, 9, 13) // Uniform obsidian edge on all 4 sides
            }
            let glow = max(0.0, 1.0 - dist * 1.15)
            let r = UInt8(min(255, Int(22 + glow * 198)))
            let g = UInt8(min(255, Int(10 + glow * 82)))
            let b = UInt8(min(255, Int(18 + glow * 54)))
            return (r, g, b)
        })
        let vignetteQA = CoverImageQA.evaluate(cgImage: darkVignette)
        XCTAssertGreaterThanOrEqual(vignetteQA.uniformBorderSides, 3, "Vignette intentionally has uniform dark edges")
        XCTAssertFalse(
            vignetteQA.failures.contains(.nonFullBleedBorder),
            "Dark atmospheric vignette must NOT fail nonFullBleedBorder; failures=\(vignetteQA.failures)"
        )
        XCTAssertTrue(vignetteQA.passed, "Dark atmospheric vignette should pass CoverImageQA; failures=\(vignetteQA.failures)")

        // 2. White Polaroid / pale vinyl-sleeve border around dark moody interior -> MUST FAIL nonFullBleedBorder.
        let whiteFramed = try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            if x < 10 || x >= 54 || y < 10 || y >= 54 {
                return (226, 224, 218) // Crisp pale Polaroid / vinyl-sleeve frame
            }
            let wave = (sin(Double(x) * 0.25) + 1.0) * 0.5
            return (UInt8(24 + wave * 60), UInt8(40 + wave * 90), UInt8(110 + wave * 100))
        })
        let framedQA = CoverImageQA.evaluate(cgImage: whiteFramed)
        XCTAssertFalse(framedQA.passed)
        XCTAssertTrue(framedQA.failures.contains(.nonFullBleedBorder), "White-framed vinyl sleeve must fail nonFullBleedBorder; failures=\(framedQA.failures)")
    }

    func testWarmImageWorkerProtocolIdleShutdownCrashRecoveryAndImmediateHotkeyKill() async throws {
        // 1. JSON-line protocol encode/decode verification.
        let ready = try XCTUnwrap(WarmImageWorkerProtocol.decodeReady(#"{"ready":true,"load_seconds":2.345}"#))
        XCTAssertTrue(ready.ready)
        XCTAssertEqual(ready.loadSeconds, 2.345, accuracy: 1e-6)

        let req = WarmImageWorkerProtocol.RenderRequest(
            prompt: "obsidian gold macro",
            output: "/tmp/test-cover.png",
            width: 512,
            height: 512,
            steps: 2,
            seed: 42
        )
        let encodedReq = try WarmImageWorkerProtocol.encodeLine(req)
        XCTAssertEqual(encodedReq.last, 0x0A)
        let decodedReq = try JSONDecoder().decode(WarmImageWorkerProtocol.RenderRequest.self, from: encodedReq)
        XCTAssertEqual(decodedReq, req)

        let okResp = try XCTUnwrap(WarmImageWorkerProtocol.decodeResponse(
            #"{"ok":true,"seconds":1.42,"peak_gb":3.81,"seed":42}"#
        ))
        XCTAssertTrue(okResp.ok)
        XCTAssertEqual(okResp.seconds ?? 0, 1.42, accuracy: 1e-6)
        XCTAssertEqual(okResp.peakGB ?? 0, 3.81, accuracy: 1e-6)

        let errResp = try XCTUnwrap(WarmImageWorkerProtocol.decodeResponse(
            #"{"ok":false,"error":"bad prompt"}"#
        ))
        XCTAssertFalse(errResp.ok)
        XCTAssertEqual(errResp.error, "bad prompt")

        // 2. Lifecycle: session reuse, automatic idle shutdown, crash restart once, and immediate hotkey termination.
        final class FakeWarmSession: WarmImageWorkerSessionProtocol, @unchecked Sendable {
            let modelPath: String
            private let lock = NSLock()
            private var running = true
            var renderCount = 0
            var gracefulShutdowns = 0
            var immediateTerminations = 0
            var crashOnNextRender = false

            init(modelPath: String) {
                self.modelPath = modelPath
            }

            var isRunning: Bool {
                lock.lock()
                defer { lock.unlock() }
                return running
            }

            func render(_ request: WarmImageWorkerProtocol.RenderRequest) async throws -> WarmImageWorkerProtocol.RenderResponse {
                lock.lock()
                if crashOnNextRender {
                    crashOnNextRender = false
                    running = false
                    lock.unlock()
                    throw WarmImageWorkerError.processExited(11, "simulated crash")
                }
                renderCount += 1
                lock.unlock()
                return WarmImageWorkerProtocol.RenderResponse(
                    ok: true,
                    seconds: 1.45,
                    peakGB: 3.75,
                    seed: request.seed,
                    sanitizedPrompt: request.prompt,
                    error: nil
                )
            }

            func shutdownGracefully() {
                lock.lock()
                if running {
                    running = false
                    gracefulShutdowns += 1
                }
                lock.unlock()
            }

            func terminateImmediately() {
                lock.lock()
                if running {
                    running = false
                    immediateTerminations += 1
                }
                lock.unlock()
            }
        }

        final class SessionRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var sessions: [FakeWarmSession] = []
            func append(_ s: FakeWarmSession) {
                lock.lock()
                sessions.append(s)
                lock.unlock()
            }
            var snapshot: [FakeWarmSession] {
                lock.lock()
                defer { lock.unlock() }
                return sessions
            }
        }

        let recorder = SessionRecorder()
        let manager = WarmImageWorkerManager(idleTimeoutSeconds: 0.12) { _, modelDir in
            let s = FakeWarmSession(modelPath: modelDir.standardizedFileURL.path)
            recorder.append(s)
            return s
        }

        let fakeBin = URL(fileURLWithPath: "/tmp/yap-mlx")
        let fakeModel = URL(fileURLWithPath: "/tmp/flux2-model", isDirectory: true)

        // Two back-to-back renders reuse the same warm worker.
        _ = try await manager.render(binary: fakeBin, modelDir: fakeModel, request: req)
        _ = try await manager.render(binary: fakeBin, modelDir: fakeModel, request: req)
        XCTAssertEqual(recorder.snapshot.count, 1)
        XCTAssertEqual(recorder.snapshot[0].renderCount, 2)
        XCTAssertTrue(manager.hasActiveSession)

        // Idle timeout automatically shuts down the warm worker -> 0 MB idle RAM.
        try await Task.sleep(nanoseconds: 240_000_000)
        XCTAssertFalse(manager.hasActiveSession)
        XCTAssertEqual(recorder.snapshot[0].gracefulShutdowns, 1)

        // Crash mid-render restarts once transparently and succeeds.
        _ = try await manager.render(binary: fakeBin, modelDir: fakeModel, request: req)
        XCTAssertEqual(recorder.snapshot.count, 2)
        recorder.snapshot[1].crashOnNextRender = true
        let recovered = try await manager.render(binary: fakeBin, modelDir: fakeModel, request: req)
        XCTAssertTrue(recovered.ok)
        XCTAssertEqual(recorder.snapshot.count, 3)
        XCTAssertEqual(recorder.snapshot[2].renderCount, 1)

        // Dictation hotkey kill immediately terminates the active warm worker synchronously.
        let didKill = manager.terminateImmediatelyNow()
        XCTAssertTrue(didKill)
        XCTAssertFalse(manager.hasActiveSession)
        XCTAssertEqual(recorder.snapshot[2].immediateTerminations, 1)
    }

    @MainActor
    func testMeetingsListCoverPrefetchQueueVisibleFirstDedupOffscreenCancelAndRevisionBump() async throws {
        var idle = false
        var renderedOrder: [String] = []
        var existingIds: Set<String> = ["already-cached"]

        let queue = MeetingListCoverPrefetchQueue(
            isSystemIdle: { idle },
            coverExistsOnDisk: { item in existingIds.contains(item.id) },
            renderCover: { item in
                renderedOrder.append(item.id)
                existingIds.insert(item.id)
                try await Task.sleep(nanoseconds: 15_000_000)
            },
            busyRetryDelaySeconds: 0.05
        )

        func makeItem(_ id: String) -> MeetingCoverPrefetchItem {
            MeetingCoverPrefetchItem(
                id: id,
                title: "Meeting \(id)",
                directoryPath: "/tmp/meetings/\(id)",
                createdAt: "2026-12-10T12:00:00Z",
                durationSeconds: 600,
                speakerCount: 2,
                wordCount: 400
            )
        }

        // Skips preview IDs and already-cached meetings.
        queue.rowAppeared(makeItem("preview-1"))
        queue.rowAppeared(makeItem("already-cached"))
        XCTAssertTrue(queue.queuedMeetingIds.isEmpty)

        // While busy (dictating), rows enqueue in visible-first LIFO order without starting.
        queue.rowAppeared(makeItem("A"))
        queue.rowAppeared(makeItem("B"))
        queue.rowAppeared(makeItem("C"))
        XCTAssertEqual(queue.queuedMeetingIds, ["A", "B", "C"])

        // Re-appearing deduplicates and promotes to most-recently-visible (top of stack).
        queue.rowAppeared(makeItem("A"))
        XCTAssertEqual(queue.queuedMeetingIds, ["B", "C", "A"])

        // Scrolling Row C off-screen drops it from the queue before it ever renders.
        queue.rowDisappeared(id: "C")
        XCTAssertEqual(queue.queuedMeetingIds, ["B", "A"])

        // Become idle -> queue paints A (LIFO visible-first), then B, never C.
        idle = true
        queue.pumpIfNeeded()

        for _ in 0..<40 {
            if renderedOrder.count == 2 && !queue.isRunningWorker { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(renderedOrder, ["A", "B"])
        XCTAssertEqual(queue.coverRevisions["A"], 1)
        XCTAssertEqual(queue.coverRevisions["B"], 1)
        XCTAssertNil(queue.coverRevisions["C"])

        // Regenerating inside Meeting Detail bumps the row's revision immediately for `< Meetings` return.
        queue.markCoverUpdated(meetingId: "A")
        XCTAssertEqual(queue.coverRevisions["A"], 2)
    }

    func testCoverFallbackGradientDispersesAdjacentMeetingsAcrossCuratedAesthetics() {
        let indices = (0..<12).map { CoverFallbackGradient.paletteIndex(forId: "mtg-\($0)") }
        XCTAssertGreaterThanOrEqual(
            Set(indices).count, 6,
            "Sequential meeting IDs should disperse across curated dark aesthetics; got \(indices)"
        )
        // Deterministic for identical ID.
        XCTAssertEqual(
            CoverFallbackGradient.paletteIndex(forId: "mtg-42"),
            CoverFallbackGradient.paletteIndex(forId: "mtg-42")
        )
    }

    // MARK: - >=40° Neighbour Hue Separation & Last-6 Motif Avoidance

    func testNeighbourHueSeparationAndLast6MotifAvoidance() {
        var recent: [RecentCoverMotif] = []
        var chosenMotifs: [String] = []
        var chosenHues: [Double] = []

        let titles = [
            "Feature Visibility for Anya Users",
            "Internal Demo Scripting Discussion",
            "Model Behavior and User Experience Improvements",
            "Desktop App Update & Meeting Notes",
            "Q4 Architecture Sync",
            "Design Review & Visual Polish",
            "Weekly Growth Metrics Check-in",
            "Voiceprint Security Deep Dive",
        ]

        for (i, title) in titles.enumerated() {
            let input = CoverArtInput(
                kind: .meeting,
                id: "mtg-\(i)",
                title: title,
                localTime: String(format: "%02d:15", (8 + i * 2) % 24),
                durationSeconds: Double(60 + i * 400),
                speakers: 2 + (i % 3),
                words: 100 + i * 500,
                mood: ["focused": 0.6, "calm": 0.4],
                topics: [title],
                recent: recent
            )
            let brief = CoverArtDirector.fallbackBrief(for: input)

            // Must not repeat any of the 6 most recent motifs.
            let lastSix = Set(recent.prefix(6).map(\.motif))
            XCTAssertFalse(lastSix.contains(brief.motifKey), "Row \(i) repeated recent motif '\(brief.motifKey)' in \(lastSix)")

            // Must differ by >= 40° from the 2 adjacent recent covers.
            for adj in recent.prefix(2) {
                let dist = CoverColorPalette.hueDistanceDegrees(brief.dominantHue, adj.hue)
                XCTAssertGreaterThanOrEqual(
                    dist, 40.0 - 1e-6,
                    "Row \(i) hue \(brief.dominantHue)° too close to adjacent hue \(adj.hue)° (dist=\(dist)°)"
                )
            }

            chosenMotifs.append(brief.motifKey)
            chosenHues.append(brief.dominantHue)
            recent.insert(RecentCoverMotif(motif: brief.motifKey, hue: brief.dominantHue), at: 0)
            if recent.count > 6 { recent = Array(recent.prefix(6)) }
        }

        // First 7 consecutive meetings must have 7 completely distinct motifs.
        XCTAssertEqual(Set(chosenMotifs.prefix(7)).count, 7)
    }

    func testSpeakerLaneColorAvoidsYapOrangeBy25Degrees() {
        // Cover whose dominant color is right on Yap orange (#FF5A1F, ~16°), with cyan secondary.
        let orangeCover = CoverColorPalette(
            dominant: .init(r: 1.0, g: 0.35, b: 0.12),
            secondary: .init(r: 0.12, g: 0.72, b: 0.86),
            accent: .init(r: 0.96, g: 0.42, b: 0.18)
        )
        let laneColor = orangeCover.speakerLaneColor(slot: 0, scheme: .dark)
        let ns = NSColor(laneColor).usingColorSpace(.sRGB)!
        let rgb = CoverColorPalette.RGBColor(r: Double(ns.redComponent), g: Double(ns.greenComponent), b: Double(ns.blueComponent))
        let hueDeg = rgb.hsl.h * 360.0
        XCTAssertGreaterThanOrEqual(
            CoverColorPalette.hueDistanceDegrees(hueDeg, CoverColorPalette.yapOrangeHueDegrees),
            25.0 - 0.5,
            "Other speaker's lane must rotate away from Yap orange; got hue \(hueDeg)°"
        )
    }

    func testMultiSpeakerLaneColorsSpreadCleanlyFromMagentaCoverAndAvoidYapOrange() throws {
        // Reproduce a purple/magenta/pink cover (dominant ~288°, secondary ~316°, accent ~328°)
        // plus extreme covers (all-orange, sapphire, monochrome) across both color schemes.
        let palettes: [(String, CoverColorPalette)] = [
            (
                "magenta-violet",
                CoverColorPalette(
                    dominant: CoverColorPalette.RGBColor.fromHSL(h: 288.0 / 360.0, s: 0.68, l: 0.44),
                    secondary: CoverColorPalette.RGBColor.fromHSL(h: 316.0 / 360.0, s: 0.72, l: 0.48),
                    accent: CoverColorPalette.RGBColor.fromHSL(h: 328.0 / 360.0, s: 0.78, l: 0.56)
                )
            ),
            (
                "all-orange",
                CoverColorPalette(
                    dominant: CoverColorPalette.RGBColor.fromHSL(h: 16.0 / 360.0, s: 0.85, l: 0.50),
                    secondary: CoverColorPalette.RGBColor.fromHSL(h: 22.0 / 360.0, s: 0.78, l: 0.46),
                    accent: CoverColorPalette.RGBColor.fromHSL(h: 10.0 / 360.0, s: 0.82, l: 0.54)
                )
            ),
            (
                "monochrome",
                CoverColorPalette(
                    dominant: .init(r: 0.18, g: 0.18, b: 0.19),
                    secondary: .init(r: 0.34, g: 0.34, b: 0.35),
                    accent: .init(r: 0.62, g: 0.62, b: 0.64)
                )
            ),
        ]

        for (name, palette) in palettes {
            for scheme in [ColorScheme.dark, ColorScheme.light] {
                var hues: [Double] = []
                for slot in 0..<4 {
                    let swiftColor = palette.speakerLaneColor(slot: slot, scheme: scheme)
                    let ns = try XCTUnwrap(NSColor(swiftColor).usingColorSpace(.sRGB))
                    let rgb = CoverColorPalette.RGBColor(
                        r: Double(ns.redComponent),
                        g: Double(ns.greenComponent),
                        b: Double(ns.blueComponent)
                    )
                    let hueDeg = rgb.hsl.h * 360.0
                    let distFromOrange = CoverColorPalette.hueDistanceDegrees(hueDeg, CoverColorPalette.yapOrangeHueDegrees)
                    XCTAssertGreaterThanOrEqual(
                        distFromOrange, 25.0,
                        "\(name) [\(scheme)] slot \(slot) hue \(hueDeg)° too close to Yap orange (dist=\(distFromOrange)°)"
                    )
                    hues.append(hueDeg)
                }

                for i in 0..<hues.count {
                    for j in (i + 1)..<hues.count {
                        let sep = CoverColorPalette.hueDistanceDegrees(hues[i], hues[j])
                        XCTAssertGreaterThanOrEqual(
                            sep, 40.0,
                            "\(name) [\(scheme)] slots \(i) (\(hues[i])°) and \(j) (\(hues[j])°) too close (sep=\(sep)°)"
                        )
                    }
                }
            }
        }
    }

    func testBlurredBackdropAndPaletteCachesIsolateSameFilenameAcrossMeetingsAndUpdates() throws {
        BlurredCoverBackdropCache.removeAll()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cover-cache-iso-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("meeting-A", isDirectory: true)
        let dirB = root.appendingPathComponent("meeting-B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let urlA = LocalImageGenerator.meetingCoverURL(meetingDirectory: dirA)
        let urlB = LocalImageGenerator.meetingCoverURL(meetingDirectory: dirB)
        XCTAssertEqual(urlA.lastPathComponent, "cover-v2.png")
        XCTAssertEqual(urlB.lastPathComponent, "cover-v2.png")

        func writeSolidPNG(r: UInt8, g: UInt8, b: UInt8, to url: URL, mtime: Date) throws {
            let cg = try XCTUnwrap(makeSolidCGImage(r: r, g: g, b: b, width: 64, height: 64))
            let rep = NSBitmapImageRep(cgImage: cg)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }

        let baseSec = ceil(Date().timeIntervalSince1970) + 1.0
        let t0 = Date(timeIntervalSince1970: baseSec + 0.100)
        // Meeting A: vivid crimson; Meeting B: vivid emerald-teal — identical filename and mtime!
        try writeSolidPNG(r: 220, g: 36, b: 84, to: urlA, mtime: t0)
        try writeSolidPNG(r: 24, g: 196, b: 142, to: urlB, mtime: t0)

        let keyA = BlurredCoverBackdropCache.cacheKey(forFileAt: urlA)
        let keyB = BlurredCoverBackdropCache.cacheKey(forFileAt: urlB)
        XCTAssertTrue(keyA.contains(urlA.standardizedFileURL.path))
        XCTAssertTrue(keyB.contains(urlB.standardizedFileURL.path))
        XCTAssertNotEqual(keyA, keyB)

        let backdropA = try XCTUnwrap(BlurredCoverBackdropCache.blurredBackdrop(forFileAt: urlA))
        let backdropB = try XCTUnwrap(BlurredCoverBackdropCache.blurredBackdrop(forFileAt: urlB))
        let palA = try XCTUnwrap(CoverColorPalette.extract(from: backdropA))
        let palB = try XCTUnwrap(CoverColorPalette.extract(from: backdropB))
        XCTAssertGreaterThan(palA.dominant.r, palA.dominant.g + 0.35, "Meeting A backdrop should stay crimson")
        XCTAssertGreaterThan(palB.dominant.g, palB.dominant.r + 0.35, "Meeting B backdrop should stay emerald")

        let diskPalA = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: urlA))
        let diskPalB = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: urlB))
        XCTAssertNotEqual(diskPalA.dominant.hex, diskPalB.dominant.hex)
        XCTAssertGreaterThan(diskPalA.dominant.r, diskPalA.dominant.g + 0.35)
        XCTAssertGreaterThan(diskPalB.dominant.g, diskPalB.dominant.r + 0.35)

        // Overwrite Meeting A in-place only 150ms later (same integer second!) with cobalt blue -> cache key & rendered backdrop must update!
        let t1 = Date(timeIntervalSince1970: baseSec + 0.250)
        XCTAssertEqual(Int(t0.timeIntervalSince1970), Int(t1.timeIntervalSince1970))
        try writeSolidPNG(r: 28, g: 82, b: 230, to: urlA, mtime: t1)
        let keyAUpdated = BlurredCoverBackdropCache.cacheKey(forFileAt: urlA)
        XCTAssertNotEqual(keyA, keyAUpdated, "Sub-second overwrite must produce a distinct cache key")

        let backdropAUpdated = try XCTUnwrap(BlurredCoverBackdropCache.blurredBackdrop(forFileAt: urlA))
        let palAUpdated = try XCTUnwrap(CoverColorPalette.extract(from: backdropAUpdated))
        XCTAssertGreaterThan(palAUpdated.dominant.b, palAUpdated.dominant.r + 0.35, "Overwritten Meeting A backdrop must update to cobalt")

        let diskPalAUpdated = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: urlA))
        XCTAssertGreaterThan(diskPalAUpdated.dominant.b, diskPalAUpdated.dominant.r + 0.35, "Overwritten Meeting A palette must update to cobalt")
    }

    func testMeetingCoverStateResolverNeverBleedsStaleMeetingCover() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cover-resolver-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("mtg-A", isDirectory: true)
        let dirB = root.appendingPathComponent("mtg-B", isDirectory: true)
        let dirC = root.appendingPathComponent("mtg-C", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let urlA = LocalImageGenerator.meetingCoverURL(meetingDirectory: dirA)
        let urlB = LocalImageGenerator.meetingCoverURL(meetingDirectory: dirB)
        let urlC = LocalImageGenerator.meetingCoverURL(meetingDirectory: dirC) // Intentionally missing on disk

        let cgA = try XCTUnwrap(makeSolidCGImage(r: 215, g: 45, b: 140, width: 64, height: 64))
        let pngA = try XCTUnwrap(NSBitmapImageRep(cgImage: cgA).representation(using: .png, properties: [:]))
        try pngA.write(to: urlA, options: .atomic)
        CoverImageMetadata.save(
            CoverImageMetadata(line: "Caption for Meeting A", motifKey: "m-a", dominantHue: 325, paletteNames: ["magenta"], updatedAt: Date(), version: 1),
            forImageAt: urlA
        )

        let cgB = try XCTUnwrap(makeSolidCGImage(r: 30, g: 165, b: 190, width: 64, height: 64))
        let pngB = try XCTUnwrap(NSBitmapImageRep(cgImage: cgB).representation(using: .png, properties: [:]))
        try pngB.write(to: urlB, options: .atomic)
        CoverImageMetadata.save(
            CoverImageMetadata(line: "Caption for Meeting B", motifKey: "m-b", dominantHue: 190, paletteNames: ["cyan"], updatedAt: Date(), version: 1),
            forImageAt: urlB
        )

        let imgA = try XCTUnwrap(LocalImageGenerator.loadCachedImage(at: urlA))
        let palA = try XCTUnwrap(CoverColorPalette.loadOrExtract(forImageAt: urlA))
        let staleActiveForA = MeetingCoverActiveState(
            meetingId: "mtg-A",
            image: imgA,
            path: urlA.standardizedFileURL.path,
            palette: palA,
            caption: "Caption for Meeting A"
        )

        // 1. Opening Meeting C (no cover-v2.png on disk) while stale active state still holds Meeting A:
        // MUST return nil across the board so Meeting C renders its own CoverFallbackGradient!
        let resolvedC = MeetingCoverStateResolver.resolve(
            forMeetingId: "mtg-C",
            active: staleActiveForA,
            albumArtEnabled: true,
            diskCoverURL: urlC
        )
        XCTAssertNil(resolvedC.image)
        XCTAssertNil(resolvedC.path)
        XCTAssertNil(resolvedC.palette)
        XCTAssertNil(resolvedC.caption)

        // 2. Opening Meeting B (has its own cover-v2.png on disk) while stale active state holds Meeting A:
        // MUST read strictly from Meeting B's disk cover, NEVER Meeting A's!
        let resolvedB = MeetingCoverStateResolver.resolve(
            forMeetingId: "mtg-B",
            active: staleActiveForA,
            albumArtEnabled: true,
            diskCoverURL: urlB
        )
        XCTAssertNotNil(resolvedB.image)
        XCTAssertEqual(resolvedB.path, urlB.standardizedFileURL.path)
        XCTAssertEqual(resolvedB.caption, "Caption for Meeting B")
        XCTAssertNotEqual(resolvedB.palette?.dominant.hex, palA.dominant.hex)
        XCTAssertGreaterThan(resolvedB.palette?.dominant.b ?? 0, (resolvedB.palette?.dominant.r ?? 1) + 0.35)

        // 3. Resolving Meeting A itself uses its matching active state.
        let resolvedA = MeetingCoverStateResolver.resolve(
            forMeetingId: "mtg-A",
            active: staleActiveForA,
            albumArtEnabled: true,
            diskCoverURL: urlA
        )
        XCTAssertEqual(resolvedA.path, urlA.standardizedFileURL.path)
        XCTAssertEqual(resolvedA.palette, palA)
        XCTAssertEqual(resolvedA.caption, "Caption for Meeting A")

        // 4. Disabled album art always resolves to nil even for matching meetingId.
        let disabledA = MeetingCoverStateResolver.resolve(
            forMeetingId: "mtg-A",
            active: staleActiveForA,
            albumArtEnabled: false,
            diskCoverURL: urlA
        )
        XCTAssertNil(disabledA.image)
        XCTAssertNil(disabledA.path)
        XCTAssertNil(disabledA.palette)
        XCTAssertNil(disabledA.caption)
    }

    // MARK: - Ambient Day Cover Evolution Debounce, Keep/Repaint, Midnight Freeze & Max 4 Versions

    func testAmbientDayCoverEvolutionDebounceAndLifecycle() {
        let baseNow = Date(timeIntervalSince1970: 1_765_380_000)
        var manifest = AmbientDayCoverManifest(dayKey: "2026-12-10")

        func makeCtx(
            now: Date = baseNow,
            isToday: Bool = true,
            momentCount: Int = 3,
            latestId: String? = "m-3",
            quietSpeech: TimeInterval = 120,
            speaking: Bool = false,
            quietHotkey: TimeInterval = 30,
            hotkeyHeld: Bool = false,
            recording: Bool = false,
            pendingSlices: Int = 0
        ) -> AmbientDayCoverEvolution.DebounceContext {
            AmbientDayCoverEvolution.DebounceContext(
                now: now,
                isToday: isToday,
                momentCount: momentCount,
                latestMomentId: latestId,
                secondsSinceLastSpeech: quietSpeech,
                isCurrentlySpeaking: speaking,
                secondsSinceLastDictationHotkey: quietHotkey,
                isDictationHotkeyHeld: hotkeyHeld,
                isRecordingOrDictating: recording,
                pendingSlicesCount: pendingSlices
            )
        }

        // 1. Speech quiet window < 90s -> deferred; >= 90s -> eligible.
        if case .deferredSpeechQuietWindow = AmbientDayCoverEvolution.evaluateDebounce(
            manifest: manifest, context: makeCtx(quietSpeech: 89)
        ) {} else {
            XCTFail("Expected deferredSpeechQuietWindow at 89s")
        }
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(manifest: manifest, context: makeCtx(quietSpeech: 90)),
            .eligible
        )

        // 2. Dictation hotkey cooldown < 10s or held -> deferred; >= 10s -> eligible.
        if case .deferredDictationCooldown = AmbientDayCoverEvolution.evaluateDebounce(
            manifest: manifest, context: makeCtx(quietHotkey: 5)
        ) {} else {
            XCTFail("Expected deferredDictationCooldown at 5s")
        }
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(manifest: manifest, context: makeCtx(hotkeyHeld: true)),
            .deferredDictationActive
        )

        // 3. pendingSlicesCount > 0 -> deferred.
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(manifest: manifest, context: makeCtx(pendingSlices: 2)),
            .deferredPendingSlices(2)
        )

        // 4. Record versions 1..5 -> caps at 4 and returns pruned version 1 filename.
        let sampleBrief = CoverArtBrief(
            change: .repaint,
            subject: "rain-covered glass neon bokeh",
            light: "dusk glow",
            palette: ["magenta", "cobalt", "gold"],
            texture: "close-up",
            line: "Warm evening.",
            motifKey: "wet-glass-bokeh",
            dominantHue: 322
        )
        for v in 1...5 {
            let entry = CoverVersionEntry(
                version: v,
                fileName: "day-2026-12-10-v2-v\(v).png",
                line: "Version \(v)",
                motifKey: "wet-glass-bokeh",
                dominantHue: 322,
                momentCount: v * 3,
                updatedAt: baseNow.addingTimeInterval(TimeInterval(v * 700))
            )
            let pruned = AmbientDayCoverEvolution.recordVersion(
                entry,
                brief: sampleBrief,
                momentCount: v * 3,
                latestMomentId: "m-\(v)",
                now: baseNow.addingTimeInterval(TimeInterval(v * 700)),
                in: &manifest
            )
            if v <= 4 {
                XCTAssertTrue(pruned.isEmpty)
            } else {
                XCTAssertEqual(pruned, ["day-2026-12-10-v2-v1.png"])
            }
        }
        XCTAssertEqual(manifest.versions.map(\.version), [2, 3, 4, 5])

        // 5. 10-minute (600s) run cooldown after last run.
        let lastRun = manifest.lastRunAt!
        if case .deferredRunCooldown = AmbientDayCoverEvolution.evaluateDebounce(
            manifest: manifest,
            context: makeCtx(now: lastRun.addingTimeInterval(599), momentCount: 16, latestId: "m-6")
        ) {} else {
            XCTFail("Expected deferredRunCooldown at 599s")
        }
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(
                manifest: manifest,
                context: makeCtx(now: lastRun.addingTimeInterval(600), momentCount: 16, latestId: "m-6")
            ),
            .eligible
        )

        // 6. Keep decision clears staleness without adding a new version.
        AmbientDayCoverEvolution.recordKeepDecision(
            momentCount: 16, latestMomentId: "m-6", now: lastRun.addingTimeInterval(600), in: &manifest
        )
        XCTAssertEqual(manifest.versions.count, 4)
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(
                manifest: manifest,
                context: makeCtx(now: lastRun.addingTimeInterval(1300), momentCount: 16, latestId: "m-6")
            ),
            .notStale
        )

        // 7. Midnight freeze locks past days permanently.
        AmbientDayCoverEvolution.freezeIfPastDay(&manifest, todayKey: "2026-12-11")
        XCTAssertTrue(manifest.isFrozen)
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(
                manifest: manifest,
                context: makeCtx(now: lastRun.addingTimeInterval(2000), isToday: true, momentCount: 20, latestId: "m-9")
            ),
            .frozenPastDay
        )
        XCTAssertEqual(
            AmbientDayCoverEvolution.evaluateDebounce(
                manifest: AmbientDayCoverManifest(dayKey: "2026-12-10"),
                context: makeCtx(isToday: false)
            ),
            .frozenPastDay
        )
    }

    func testCacheKeyVersionBumpIncludesV2AcrossAllSurfaces() {
        let dir = FileManager.default.temporaryDirectory
        // Meetings remain square 512×512 (`v2`), while crown/hero landscape covers use `v3` (`768×384`).
        XCTAssertTrue(LocalImageGenerator.meetingCoverURL(meetingDirectory: dir).lastPathComponent.contains("v2"))
        XCTAssertTrue(LocalImageGenerator.ambientDayCoverURL(dayKey: "2026-12-10", contentHash: "abc123").lastPathComponent.contains("v3"))
        XCTAssertTrue(LocalImageGenerator.vibeCoverURL(identifier: "self", contentHash: "abc123").lastPathComponent.contains("v3"))
        XCTAssertTrue(HomeDayCoverEvolution.manifestURL(dayKey: "2026-12-10").lastPathComponent.contains("v3"))
        XCTAssertTrue(AmbientDayCoverEvolution.manifestURL(dayKey: "2026-12-10").lastPathComponent.contains("v3"))
    }

    func testLandscapeCoverDimensionsV3FallbackAndProgressiveBlurBackdrop() throws {
        // 1. Verify exact 768×384 (2:1) landscape dimensions & v3 schema version.
        XCTAssertEqual(LocalImageGenerator.landscapeCoverWidth, 768)
        XCTAssertEqual(LocalImageGenerator.landscapeCoverHeight, 384)
        XCTAssertEqual(LocalImageGenerator.landscapeCoverWidth, LocalImageGenerator.landscapeCoverHeight * 2)
        XCTAssertEqual(LocalImageGenerator.landscapeCoverCacheVersion, "v3")

        // 2. Verify landscape prompts keep strict non-human framing and describe wide 2:1 landscape.
        let homePrompt = HomeDayCoverEvolution.buildPrompt(
            aesthetic: .thermalGlass,
            wordsToday: 1_500,
            lastHourWords: 220,
            hour: 15,
            isLandscape: true
        )
        XCTAssertTrue(homePrompt.lowercased().contains("2:1"))
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(homePrompt))

        let vibeBrief = CoverArtDirector.fallbackBrief(
            for: CoverArtInput(
                kind: .persona,
                id: "vibe-test",
                title: "Direct and Measured",
                localTime: "21:30",
                durationSeconds: 600,
                speakers: 1,
                words: 900,
                mood: ["calm": 1.0],
                topics: ["Direct and Measured"],
                recent: []
            )
        )
        let vibePrompt = vibeBrief.buildFluxPrompt(isLandscape: true)
        XCTAssertTrue(vibePrompt.lowercased().contains("2:1"))
        XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(vibePrompt))

        // 3. HomeDayCoverEvolution: v3 manifest preferred, v2 manifest readable as instant fallback.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-v3-fallback-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dayKey = "2026-12-11"
        let png512 = try XCTUnwrap(CoverImageQA.renderFallbackGradientPNG(paletteNames: ["cobalt", "amber"], width: 128, height: 128))
        let v2File = HomeDayCoverEvolution.versionImageURL(dayKey: dayKey, version: 1, versionTag: "v2", directory: tmpDir)
        try png512.write(to: v2File, options: .atomic)
        let v2Manifest = HomeDayCoverManifest(
            dayKey: dayKey,
            aesthetic: .thermalGlass,
            versions: [
                HomeDayCoverVersion(
                    version: 1, fileName: v2File.lastPathComponent, aesthetic: .thermalGlass,
                    wordsThen: 400, daypart: .morning, reason: "Legacy v2",
                    captionLine: "400 words today.", updatedAt: Date()
                ),
            ],
            activeVersion: 1
        )
        let v2ManifestURL = HomeDayCoverEvolution.manifestURL(dayKey: dayKey, versionTag: "v2", directory: tmpDir)
        try JSONEncoder().encode(v2Manifest).write(to: v2ManifestURL, options: .atomic)

        // With only v2 on disk, loadManifest & cachedCover return v2 immediately!
        XCTAssertEqual(HomeDayCoverEvolution.loadManifest(dayKey: dayKey, directory: tmpDir)?.currentEntry?.fileName, v2File.lastPathComponent)
        XCTAssertEqual(HomeDayCoverEvolution.cachedCover(forDayKey: dayKey, directory: tmpDir)?.url.lastPathComponent, v2File.lastPathComponent)

        // Once v3 is saved, v3 takes precedence cleanly.
        let pngLandscape = try XCTUnwrap(CoverImageQA.renderFallbackGradientPNG(paletteNames: ["sapphire", "cyan", "amber"], width: 768, height: 384))
        let v3File = HomeDayCoverEvolution.versionImageURL(dayKey: dayKey, version: 2, directory: tmpDir)
        try pngLandscape.write(to: v3File, options: .atomic)
        var v3Manifest = v2Manifest
        HomeDayCoverEvolution.recordVersion(
            version: 2, fileName: v3File.lastPathComponent, aesthetic: .obsidianContours,
            wordsToday: 1_200, hour: 14, reason: "v3 landscape", captionLine: "1,200 words today.",
            automatic: true, now: Date(), in: &v3Manifest
        )
        HomeDayCoverEvolution.saveManifest(v3Manifest, directory: tmpDir)
        XCTAssertEqual(HomeDayCoverEvolution.cachedCover(forDayKey: dayKey, directory: tmpDir)?.url.lastPathComponent, v3File.lastPathComponent)

        // 4. AmbientDayCoverEvolution: v2 instant fallback -> v3 upgrade precedence.
        let ambDir = tmpDir.appendingPathComponent("ambient", isDirectory: true)
        try FileManager.default.createDirectory(at: ambDir, withIntermediateDirectories: true)
        let ambV2ManifestURL = AmbientDayCoverEvolution.manifestURL(dayKey: dayKey, versionTag: "v2", directory: ambDir)
        let ambV2Entry = CoverVersionEntry(
            version: 1, fileName: "day-\(dayKey)-v2-v1.png", line: "Legacy v2 day.",
            motifKey: "melodic-blue-tide", dominantHue: 220, momentCount: 3, updatedAt: Date()
        )
        let ambV2Manifest = AmbientDayCoverManifest(dayKey: dayKey, lastMomentCount: 3, versions: [ambV2Entry], activeVersion: 1)
        try JSONEncoder().encode(ambV2Manifest).write(to: ambV2ManifestURL, options: .atomic)
        XCTAssertFalse(AmbientDayCoverEvolution.hasLandscapeV3Manifest(dayKey: dayKey, directory: ambDir))
        XCTAssertEqual(
            AmbientDayCoverEvolution.loadManifest(dayKey: dayKey, todayKey: dayKey, directory: ambDir).currentEntry?.fileName,
            "day-\(dayKey)-v2-v1.png"
        )

        // 5. Progressive-blur cached backdrops render cleanly in dark & light mode for Home & Crown.
        for style in [BackdropBlurStyle.progressiveHome, .progressiveCrown] {
            for isDark in [true, false] {
                let rendered = BlurredCoverBackdropCache.blurredBackdrop(forFileAt: v3File, style: style, isDark: isDark)
                XCTAssertNotNil(rendered, "Expected progressive backdrop for \(style.rawValue) isDark=\(isDark)")
                XCTAssertEqual(Int(rendered?.size.width ?? 0), 768)
                XCTAssertEqual(Int(rendered?.size.height ?? 0), 256)
            }
        }
    }

    // MARK: - Synthetic CGImage Helpers

    private func makeVariedFullBleedCGImage(
        width: Int,
        height: Int,
        pixel: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8)
    ) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pixel(x, y)
                let idx = (y * width + x) * 4
                bytes[idx] = r
                bytes[idx + 1] = g
                bytes[idx + 2] = b
                bytes[idx + 3] = 255
            }
        }
        return makeRGBAImage(bytes: &bytes, width: width, height: height)
    }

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

    // MARK: - Home B. Horizon 5 Curated Aesthetics & Evolution Lifecycle

    func testConfigDefaultsAndRoundTripForHomeCoverAesthetic() throws {
        let cfg = Config()
        XCTAssertEqual(cfg.homeCoverAesthetic, .thermalGlass)
        XCTAssertEqual(HomeCoverAesthetic.allCases.count, 5)
        XCTAssertEqual(HomeCoverAesthetic.thermalGlass.stepped(by: 1), .obsidianContours)
        XCTAssertEqual(HomeCoverAesthetic.thermalGlass.stepped(by: -1), .grooveLight)

        var custom = cfg
        custom.homeCoverAesthetic = .obsidianContours
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(Config.self, from: data)
        XCTAssertEqual(decoded.homeCoverAesthetic, .obsidianContours)
    }

    func testAllFiveHomeAestheticsBuildCleanNonHumanZeroBannedPromptsAcrossAllTiersAndDayparts() {
        let hours = [7, 13, 19, 23] // morning, afternoon, evening, night
        let wordCounts = [180, 1_450, 2_800, 5_100] // 4 density tiers
        let hourPaces = [40, 260, 720] // still, drifting, fast (never avg ms)
        let bannedWords = ["still life", "album cover", "vinyl cover", "studio", "street"]

        for aesthetic in HomeCoverAesthetic.allCases {
            for (idx, words) in wordCounts.enumerated() {
                let prompt = HomeDayCoverEvolution.buildPrompt(
                    aesthetic: aesthetic,
                    wordsToday: words,
                    lastHourWords: hourPaces[idx % hourPaces.count],
                    hour: hours[idx]
                )
                let lower = prompt.lowercased()
                let beforeSuffix = lower.components(separatedBy: "full-bleed edge-to-edge dark composition").first ?? lower
                XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(beforeSuffix), "Human leak in \(aesthetic): \(prompt)")
                for banned in bannedWords {
                    XCTAssertFalse(lower.contains(banned), "Banned word '\(banned)' in \(aesthetic): \(prompt)")
                }
                XCTAssertTrue(lower.contains("no people"))
                XCTAssertTrue(lower.contains("zero text"))
            }
        }
        // Obsidian Contours uses 3% chroma QA minimum; others use 8%.
        XCTAssertEqual(HomeCoverAesthetic.obsidianContours.qaMinimumChromaFraction, 0.03, accuracy: 0.0001)
        XCTAssertEqual(HomeCoverAesthetic.thermalGlass.qaMinimumChromaFraction, 0.08, accuracy: 0.0001)
    }

    func testCoverImageQAAllowsObsidianContoursThinLineImageAtThreePercentChroma() throws {
        // Textured dark obsidian terrain with thin luminous amber/cyan contour bands (~5.5% chromatic pixels)
        // reaching edge-to-edge (full-bleed): must FAIL the default 8% chroma gate and PASS Obsidian Contours's 3% gate.
        let w = 128, h = 128
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let ridgeWave = Int((sin(Double(x) * 0.09) * 14.0).rounded())
                let bandA = abs(((y + ridgeWave) % 44) - 22) <= 1
                if bandA {
                    bytes[idx] = 240     // crisp glowing copper/amber contour line
                    bytes[idx + 1] = 148
                    bytes[idx + 2] = 32
                } else {
                    // Subtle obsidian mineral texture reaching edges (so border is full-bleed, not flat uniform).
                    let grain = UInt8(((x * 13 + y * 29) % 24) + 12)
                    bytes[idx] = grain
                    bytes[idx + 1] = grain &+ 2
                    bytes[idx + 2] = grain &+ 6
                }
                bytes[idx + 3] = 255
            }
        }
        let img = try XCTUnwrap(makeRGBAImage(bytes: &bytes, width: w, height: h))

        let strictVerdict = CoverImageQA.evaluate(cgImage: img, minimumChromaFraction: CoverImageQA.defaultMinimumChromaFraction)
        XCTAssertFalse(strictVerdict.passed, "Thin-line image (~5.5% chroma) should fail default 8% chroma gate; verdict=\(strictVerdict)")

        let obsidianVerdict = CoverImageQA.evaluate(
            cgImage: img,
            minimumChromaFraction: HomeCoverAesthetic.obsidianContours.qaMinimumChromaFraction
        )
        XCTAssertTrue(obsidianVerdict.passed, "Obsidian Contours 3% chroma gate must accept thin-line dark contour art; verdict=\(obsidianVerdict)")
    }

    func testHomeDayCoverEvolutionMilestonesStaleLightRateLimitCapAndIdleGuards() {
        let cal = Calendar(identifier: .gregorian)
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 8, minute: 0))!
        let afternoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 15, minute: 0))!
        let evening = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 19, minute: 30))!
        let emptyManifest = HomeDayCoverManifest(dayKey: "2026-12-10")

        func ctx(
            now: Date = morning,
            hour: Int = 8,
            wordsToday: Int = 400,
            lastHourWords: Int = 200,
            sinceHotkey: TimeInterval = 20,
            hotkeyHeld: Bool = false,
            liveSpeech: Bool = false,
            meeting: Bool = false,
            pending: Int = 0
        ) -> HomeDayCoverEvolution.TriggerContext {
            HomeDayCoverEvolution.TriggerContext(
                now: now,
                hour: hour,
                wordsToday: wordsToday,
                lastHourWords: lastHourWords,
                secondsSinceLastDictationHotkey: sinceHotkey,
                isDictationHotkeyHeld: hotkeyHeld,
                isLiveSpeechActive: liveSpeech,
                isRecordingMeeting: meeting,
                pendingTranscriptions: pending
            )
        }

        // 1. Before 150 words: never triggers (clean v0.1.45 Home).
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(manifest: emptyManifest, context: ctx(wordsToday: 149)),
            .belowFirstMilestone
        )

        // 2. Idle guards block generation when hotkey held, <10s since hotkey, live speech, or meeting active.
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(manifest: emptyManifest, context: ctx(hotkeyHeld: true)),
            .deferredBusy
        )
        if case .deferredHotkeyCooldown = HomeDayCoverEvolution.evaluateTrigger(
            manifest: emptyManifest, context: ctx(sinceHotkey: 6)
        ) {} else { XCTFail("Expected deferredHotkeyCooldown within 10s hotkey idle window") }
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(manifest: emptyManifest, context: ctx(meeting: true)),
            .deferredBusy
        )

        // 3. At 150 words when idle -> first cover generates.
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(manifest: emptyManifest, context: ctx(wordsToday: 150)),
            .eligible(.passedMilestone(150))
        )

        // 4. Rate limit: 45-minute cooldown blocks rapid repaints even if 1,000-word milestone is hit.
        var m1 = emptyManifest
        HomeDayCoverEvolution.recordVersion(
            version: 1, fileName: "home-2026-12-10-v1.png", aesthetic: .thermalGlass,
            wordsToday: 180, hour: 8, reason: "Passed 150 words", captionLine: "v1",
            automatic: true, now: morning, in: &m1
        )

        if case .deferredRateLimit = HomeDayCoverEvolution.evaluateTrigger(
            manifest: m1, context: ctx(now: morning.addingTimeInterval(30 * 60), hour: 8, wordsToday: 1_200)
        ) {} else { XCTFail("Expected 45-minute rate limit deferral") }

        // 5. After 45 minutes + crossing 1,000 milestone -> generates passedMilestone(1000).
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(
                manifest: m1, context: ctx(now: morning.addingTimeInterval(46 * 60), hour: 9, wordsToday: 1_050)
            ),
            .eligible(.passedMilestone(1_000))
        )

        // 6. Stale light (>= 2 dayparts shifted: morning -> evening) + >= 300 new words (no new milestone crossed) -> triggers staleLight!
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(
                manifest: m1, context: ctx(now: evening, hour: 19, wordsToday: 520)
            ),
            .eligible(.staleLight(daypartsElapsed: 2, addedWords: 340))
        )

        // Only 1 daypart shifted (morning -> afternoon) without new milestone -> noNewTrigger.
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(
                manifest: m1, context: ctx(now: afternoon, hour: 15, wordsToday: 520)
            ),
            .noNewTrigger
        )

        // 7. Max 6/day cap enforced.
        var capped = emptyManifest
        capped.automaticRendersToday = 6
        XCTAssertEqual(
            HomeDayCoverEvolution.evaluateTrigger(
                manifest: capped, context: ctx(now: evening, hour: 19, wordsToday: 9_000)
            ),
            .dailyCapReached
        )

        // 8. Deterministic caption is non-empty and never waits for an LLM.
        let caption = HomeDayCoverEvolution.captionLine(
            wordsToday: 1_420, peakHour: 11, lastHourWords: 380, hour: 15
        )
        XCTAssertTrue(caption.contains("1,420 words"))
        XCTAssertTrue(caption.contains("11 AM"))
    }

    func testSpotifyTenAestheticsRouteAllFourteenVoiceArchetypesAndStayClean() {
        XCTAssertEqual(CoverArtDirector.SpotifyAesthetic.allCases.count, 10)
        XCTAssertEqual(CoverArtDirector.motifCatalog.count, 10)

        let archetypes: [(String, CoverArtDirector.SpotifyAesthetic)] = [
            ("Passionate Driver", .solarizedHeatHaze),
            ("Upbeat Catalyst", .solarizedHeatHaze),
            ("Deep Thinker", .silverHalideNoir),
            ("Crisp Minimalist", .silverHalideNoir),
            ("Rapid-Fire Builder", .liquidChromeCurrents),
            ("Rapid Directive", .liquidChromeCurrents),
            ("Socratic Explorer", .lunarEclipseChrome),
            ("Room Anchor", .obsidianKintsugi),
            ("Steady Strategist", .obsidianKintsugi),
            ("Quiet Closer", .nocturnalSodiumGlass),
            ("Night-Owl Architect", .nocturnalSodiumGlass),
            ("Deep Storyteller", .venetianClayDarkroom),
            ("Measured Narrator", .venetianClayDarkroom),
            ("Dawn Sprinter", .melodicBlueTide),
            ("Dynamic Communicator", .velvetCrimsonLacquer),
        ]

        let bannedWords = ["still life", "album cover", "vinyl cover", "studio", "street"]
        for (title, expected) in archetypes {
            XCTAssertEqual(CoverArtDirector.aestheticForVoiceArchetype(title), expected, "Archetype '\(title)' routing mismatch")
            let input = CoverArtInput(
                kind: .persona, id: title, title: title, localTime: "14:00",
                durationSeconds: 300, speakers: 1, words: 400, mood: ["focused": 0.7], topics: [title], recent: []
            )
            let brief = CoverArtDirector.fallbackBrief(for: input)
            XCTAssertEqual(brief.motifKey, expected.rawValue, "Fallback brief for '\(title)' should pick \(expected.rawValue)")
            let prompt = brief.buildFluxPrompt()
            let lower = prompt.lowercased()
            let beforeSuffix = lower.components(separatedBy: "full-bleed edge-to-edge dark composition").first ?? lower
            XCTAssertFalse(Flux2PromptSanitizer.containsHumanReference(beforeSuffix), "Human leak in '\(title)': \(prompt)")
            for banned in bannedWords {
                XCTAssertFalse(lower.contains(banned), "Banned word '\(banned)' in '\(title)': \(prompt)")
            }
        }
    }

    func testCoverImageQAAcceptsMoodyDarkHighHighlightAndRejectsPitchBlack() throws {
        // 1. Moody dark-ground cover with ~9% vivid gold/cyan highlight bands:
        //    meanL ~ 0.04 (< old 0.06 floor!), p95L >= 0.35 -> MUST PASS CoverImageQA!
        let moodyDark = try XCTUnwrap(makeVariedFullBleedCGImage(width: 96, height: 96) { x, y in
            // 9% bright luminous gold seams (x % 11 == 0) across deep pitch-black basalt (rgb 2,3,5).
            if x % 11 == 0 {
                return (245, 182, 34) // bright molten gold (L ≈ 0.55, chroma ≈ 0.83)
            }
            return (2, 3, 5)
        })
        let moodyQA = CoverImageQA.evaluate(cgImage: moodyDark)
        XCTAssertLessThan(moodyQA.meanLightness, 0.06, "Test image must sit below old 0.06 meanL threshold")
        XCTAssertGreaterThan(moodyQA.meanLightness, 0.022)
        XCTAssertGreaterThanOrEqual(moodyQA.p95Lightness, 0.30, "Moody dark cover should have strong p95 highlights")
        XCTAssertFalse(moodyQA.failures.contains(.tooDark), "Dark-ground high-highlight cover must NOT fail tooDark: \(moodyQA)")
        XCTAssertTrue(moodyQA.passed, "Moody dark high-highlight cover must pass QA; failures=\(moodyQA.failures), meanL=\(moodyQA.meanLightness), p95L=\(moodyQA.p95Lightness), chroma=\(moodyQA.chromaticFraction)")

        // 2. Dead pitch-black image (meanL ~ 0.01, p95L ~ 0.01) -> MUST FAIL .tooDark and isHardFatal!
        let deadBlack = try XCTUnwrap(makeSolidCGImage(r: 2, g: 3, b: 3, width: 64, height: 64))
        let deadQA = CoverImageQA.evaluate(cgImage: deadBlack)
        XCTAssertFalse(deadQA.passed)
        XCTAssertTrue(deadQA.failures.contains(.tooDark))
        XCTAssertLessThan(deadQA.meanLightness, 0.015)
        XCTAssertTrue(deadQA.isHardFatal)

        // 3. Uniform dim dark cover with no highlights (meanL ~ 0.035, p95L ~ 0.04) -> MUST FAIL .tooDark!
        let flatDim = try XCTUnwrap(makeSolidCGImage(r: 8, g: 9, b: 10, width: 64, height: 64))
        let flatDimQA = CoverImageQA.evaluate(cgImage: flatDim)
        XCTAssertFalse(flatDimQA.passed)
        XCTAssertTrue(flatDimQA.failures.contains(.tooDark))
        XCTAssertFalse(flatDimQA.isHardFatal, "meanL ~ 0.035 is soft-tooDark, not dead pitch-black")
    }

    func testGenerateCoverWithQACommitsBestRealFluxRenderOnSoftMissesAndFallsBackOnlyOnFatal() async throws {
        func pngData(from cgImage: CGImage) throws -> Data {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }

        let brief = CoverArtBrief(
            change: .repaint,
            subject: "fractured volcanic basalt inlaid with molten gold seams",
            light: "grazing amber spotlight",
            palette: ["molten gold", "sapphire", "obsidian"],
            texture: "macro 35mm film",
            line: "Fractured stone catching molten gold.",
            motifKey: CoverArtDirector.SpotifyAesthetic.obsidianKintsugi.rawValue,
            dominantHue: 46
        )

        // Build 3 soft-failing real FLUX renders (all miss QA, none are hard-fatal):
        // - Attempt 1: flat dim dark (fails both tooDark + lowChroma) -> 2 failures
        // - Attempt 2: moody textured monochrome slate (meanL ~ 0.14, fails ONLY lowChroma) -> 1 soft failure (BEST!)
        // - Attempt 3: muddy beige (fails muddyBeige + lowChroma) -> worse hard-aesthetic penalty
        let attempt1PNG = try pngData(from: try XCTUnwrap(makeSolidCGImage(r: 8, g: 9, b: 10, width: 64, height: 64)))
        let attempt2PNG = try pngData(from: try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let v = UInt8(22 + ((x * 7 + y * 5) % 42))
            return (v, v &+ 4, v &+ 12) // cool dark slate, low chroma, non-fatal, single soft failure
        }))
        let attempt3PNG = try pngData(from: try XCTUnwrap(makeVariedFullBleedCGImage(width: 64, height: 64) { x, y in
            let wave = Double((x + y) % 12) / 12.0
            return (UInt8(168 + Int(wave * 30)), UInt8(152 + Int(wave * 28)), UInt8(130 + Int(wave * 24)))
        }))
        let softAttempts = [attempt1PNG, attempt2PNG, attempt3PNG]

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cover-qa-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let softDest = tmpDir.appendingPathComponent("cover-v2.png")

        let counter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let softResult = try await LocalImageGenerator.shared.generateCoverWithQA(
            brief: brief,
            destinationURL: softDest,
            seed: 42,
            forceRegenerate: true,
            backgroundCover: false,
            recordHistory: false
        ) { prompt, outputURL, seed in
            let idx = counter.withLock { c -> Int in
                let cur = c
                c += 1
                return cur
            }
            let data = softAttempts[min(idx, softAttempts.count - 1)]
            return GeneratedImageResult(
                pngData: data,
                outputURL: outputURL,
                width: 64,
                height: 64,
                steps: 2,
                seed: seed,
                sanitizedPrompt: prompt,
                generationSeconds: 0.1,
                peakMemoryGB: 1.0
            )
        }

        // Must commit Attempt 2 (the best real FLUX PNG), NOT a fake fallback gradient!
        XCTAssertEqual(softResult.pngData, attempt2PNG, "generateCoverWithQA must commit best real FLUX PNG on soft QA misses")
        XCTAssertEqual(try Data(contentsOf: softDest), attempt2PNG)

        // Now test all-fatal renders (dead pitch-black meanL < 0.015 & washed-out white meanL > 0.65)
        // -> MUST fall back to renderFallbackGradientPNG!
        let deadBlackPNG = try pngData(from: try XCTUnwrap(makeSolidCGImage(r: 1, g: 1, b: 1, width: 64, height: 64)))
        let washedWhitePNG = try pngData(from: try XCTUnwrap(makeSolidCGImage(r: 245, g: 245, b: 245, width: 64, height: 64)))
        let fatalAttempts = [deadBlackPNG, washedWhitePNG, deadBlackPNG]
        let fatalDest = tmpDir.appendingPathComponent("cover-fatal-v2.png")
        let fatalCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        let fatalResult = try await LocalImageGenerator.shared.generateCoverWithQA(
            brief: brief,
            destinationURL: fatalDest,
            seed: 99,
            forceRegenerate: true,
            backgroundCover: false,
            recordHistory: false
        ) { prompt, outputURL, seed in
            let idx = fatalCounter.withLock { c -> Int in
                let cur = c
                c += 1
                return cur
            }
            let data = fatalAttempts[min(idx, fatalAttempts.count - 1)]
            return GeneratedImageResult(
                pngData: data,
                outputURL: outputURL,
                width: 64,
                height: 64,
                steps: 2,
                seed: seed,
                sanitizedPrompt: prompt,
                generationSeconds: 0.1,
                peakMemoryGB: 1.0
            )
        }

        XCTAssertNotEqual(fatalResult.pngData, deadBlackPNG)
        XCTAssertNotEqual(fatalResult.pngData, washedWhitePNG)
        let fallbackQA = try XCTUnwrap(CoverImageQA.evaluate(pngData: fatalResult.pngData))
        XCTAssertTrue(fallbackQA.passed, "Fallback gradient committed after all-fatal renders must pass CoverImageQA")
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

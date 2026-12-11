import AppKit
import CoreGraphics
import Foundation

// MARK: - Dynamic Content / Mood Art Director (Fable 5.2 Spec)

enum CoverArtKind: String, Codable, Sendable {
    case meeting
    case day
    case persona
}

struct RecentCoverMotif: Codable, Equatable, Sendable {
    let motif: String
    let hue: Double
}

struct CoverArtInput: Codable, Equatable, Sendable {
    let kind: CoverArtKind
    let id: String
    let title: String
    /// Local wall-clock time as `"HH:mm"`.
    let localTime: String
    let durationSeconds: Double
    let speakers: Int
    let words: Int
    /// Normalized mood breakdown (e.g. `["calm": 0.71, "focused": 0.22]`).
    let mood: [String: Double]
    /// 3–5 concise noun phrases distilled from summary / transcript.
    let topics: [String]
    /// Up to 6 most recent covers for motif and >=40° neighbour hue avoidance.
    let recent: [RecentCoverMotif]
    /// For ambient day covers: previous brief so the LLM can decide `keep` vs `repaint`
    /// and preserve the day's core motif while evolving palette/density/time-of-day.
    var previousBrief: CoverArtBrief? = nil

    var localHour: Int {
        let parts = localTime.split(separator: ":")
        if let first = parts.first, let h = Int(first), (0..<24).contains(h) {
            return h
        }
        return Calendar.current.component(.hour, from: Date())
    }

    static func localTimeString(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 12, comps.minute ?? 0)
    }
}

struct CoverArtBrief: Codable, Equatable, Sendable {
    enum ChangeDecision: String, Codable, Sendable {
        case keep
        case repaint
    }

    let change: ChangeDecision
    let subject: String
    let light: String
    let palette: [String]
    let texture: String
    let line: String
    let motifKey: String
    let dominantHue: Double

    /// Deterministic non-human FLUX.2-Klein prompt built from the structured brief.
    /// Bans `"album cover"`, `"vinyl cover"`, `"still life"`, `"studio"`, and `"street"`
    /// so FLUX.2-Klein always renders a full-bleed dark edge-to-edge photograph with zero humans.
    func buildFluxPrompt(correctiveClause: String? = nil, isLandscape: Bool = false) -> String {
        let cleanTexture = Flux2PromptSanitizer.stripBannedFraming(texture)
        let cleanSubject = Flux2PromptSanitizer.stripBannedFraming(subject)
        let cleanLight = Flux2PromptSanitizer.stripBannedFraming(light)
        let cleanPalette = palette
            .map { Flux2PromptSanitizer.stripBannedFraming($0) }
            .filter { !$0.isEmpty && !CoverArtDirector.isDisallowedNeutralColor($0) }
        let paletteJoined = cleanPalette.isEmpty
            ? "deep sapphire, cyan and warm amber"
            : Self.joinPalette(cleanPalette)
        let frameDesc = isLandscape ? "wide 2:1 panoramic landscape frame" : "square frame"

        var body =
            "\(cleanTexture.isEmpty ? "Extreme close-up macro" : cleanTexture) photograph of \(cleanSubject.isEmpty ? "overlapping sapphire glass lenses" : cleanSubject), "
            + "\(cleanLight.isEmpty ? "a single warm grazing beam in deep shadow" : cleanLight), "
            + "\(paletteJoined) on a dark ground, rich saturated colour, high detail. "
            + "The scene fills the entire \(frameDesc) edge to edge with no border, no frame, no vignette, no text, no lettering, no people."
        if let correctiveClause, !correctiveClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body += " \(correctiveClause.trimmingCharacters(in: .whitespacesAndNewlines))."
        }
        return Flux2PromptSanitizer.sanitize(body)
    }

    private static func joinPalette(_ colors: [String]) -> String {
        switch colors.count {
        case 0: return "deep sapphire and amber"
        case 1: return colors[0]
        case 2: return "\(colors[0]) and \(colors[1])"
        default: return colors.dropLast().joined(separator: ", ") + " and " + (colors.last ?? "")
        }
    }
}

/// Persistent sidecar metadata stored next to a generated cover PNG (`cover-v2-meta.json` or `<stem>-meta.json`).
struct CoverImageMetadata: Codable, Equatable, Sendable {
    let line: String
    let motifKey: String
    let dominantHue: Double
    let paletteNames: [String]
    let updatedAt: Date
    var version: Int = 1

    static func sidecarURL(for imageURL: URL) -> URL {
        let stem = imageURL.deletingPathExtension().lastPathComponent
        return imageURL.deletingLastPathComponent().appendingPathComponent("\(stem)-meta.json")
    }

    static func load(forImageAt imageURL: URL) -> CoverImageMetadata? {
        guard let data = try? Data(contentsOf: sidecarURL(for: imageURL)) else { return nil }
        return try? JSONDecoder().decode(CoverImageMetadata.self, from: data)
    }

    static func save(_ meta: CoverImageMetadata, forImageAt imageURL: URL) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? FileManager.default.createDirectory(
            at: imageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: sidecarURL(for: imageURL), options: .atomic)
    }
}

// MARK: - Recent Cover History (Last-6 Motif & >=40° Neighbour Hue Separation)

final class RecentCoverHistory: @unchecked Sendable {
    static let shared = RecentCoverHistory()
    static let maxTrackedMotifs = 6
    static let minimumAdjacentHueSeparationDegrees: Double = 40.0

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [RecentCoverMotif]

    init(fileURL: URL? = nil) {
        let resolved = fileURL ?? LocalImageGenerator.ambientCoversDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("recent-cover-motifs-v2.json")
        self.fileURL = resolved
        if let data = try? Data(contentsOf: resolved),
           let decoded = try? JSONDecoder().decode([RecentCoverMotif].self, from: data)
        {
            self.entries = Array(decoded.prefix(Self.maxTrackedMotifs))
        } else {
            self.entries = []
        }
    }

    func recent(limit: Int = RecentCoverHistory.maxTrackedMotifs) -> [RecentCoverMotif] {
        lock.lock()
        defer { lock.unlock() }
        return Array(entries.prefix(limit))
    }

    func record(motif: String, hue: Double) {
        let trimmed = motif.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        let normalizedHue = ((hue.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        lock.lock()
        entries.removeAll { $0.motif == trimmed }
        entries.insert(RecentCoverMotif(motif: trimmed, hue: normalizedHue), at: 0)
        if entries.count > Self.maxTrackedMotifs {
            entries = Array(entries.prefix(Self.maxTrackedMotifs))
        }
        let snapshot = entries
        lock.unlock()

        if let data = try? JSONEncoder().encode(snapshot) {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - CoverArtDirector (LLM JSON + 14-Motif Diverse Fallback)

enum CoverArtDirector {
    typealias Completer = @Sendable (_ messages: [[String: String]]) async -> String?

    /// Hue map for translating named art-direction palette hues into degrees `[0, 360)` and rich sRGB swatches.
    struct NamedHue: Sendable {
        let name: String
        let hue: Double
        let rgb: CoverColorPalette.RGBColor
    }

    static let namedHues: [NamedHue] = [
        NamedHue(name: "crimson", hue: 348, rgb: .init(r: 0.85, g: 0.14, b: 0.28)),
        NamedHue(name: "ruby", hue: 344, rgb: .init(r: 0.80, g: 0.11, b: 0.30)),
        NamedHue(name: "rose", hue: 336, rgb: .init(r: 0.88, g: 0.26, b: 0.48)),
        NamedHue(name: "magenta", hue: 322, rgb: .init(r: 0.90, g: 0.18, b: 0.62)),
        NamedHue(name: "fuchsia", hue: 312, rgb: .init(r: 0.84, g: 0.20, b: 0.72)),
        NamedHue(name: "plum", hue: 298, rgb: .init(r: 0.56, g: 0.16, b: 0.54)),
        NamedHue(name: "violet", hue: 276, rgb: .init(r: 0.52, g: 0.24, b: 0.86)),
        NamedHue(name: "amethyst", hue: 272, rgb: .init(r: 0.56, g: 0.28, b: 0.84)),
        NamedHue(name: "indigo", hue: 242, rgb: .init(r: 0.22, g: 0.24, b: 0.74)),
        NamedHue(name: "cobalt", hue: 222, rgb: .init(r: 0.14, g: 0.36, b: 0.86)),
        NamedHue(name: "sapphire", hue: 216, rgb: .init(r: 0.11, g: 0.34, b: 0.80)),
        NamedHue(name: "cerulean", hue: 204, rgb: .init(r: 0.12, g: 0.52, b: 0.86)),
        NamedHue(name: "cyan", hue: 190, rgb: .init(r: 0.14, g: 0.76, b: 0.88)),
        NamedHue(name: "turquoise", hue: 176, rgb: .init(r: 0.12, g: 0.74, b: 0.68)),
        NamedHue(name: "teal", hue: 174, rgb: .init(r: 0.08, g: 0.62, b: 0.58)),
        NamedHue(name: "jade", hue: 154, rgb: .init(r: 0.10, g: 0.72, b: 0.44)),
        NamedHue(name: "emerald", hue: 146, rgb: .init(r: 0.08, g: 0.68, b: 0.36)),
        NamedHue(name: "chartreuse", hue: 86, rgb: .init(r: 0.64, g: 0.78, b: 0.14)),
        NamedHue(name: "gold", hue: 46, rgb: .init(r: 0.92, g: 0.72, b: 0.20)),
        NamedHue(name: "marigold", hue: 42, rgb: .init(r: 0.94, g: 0.64, b: 0.14)),
        NamedHue(name: "saffron", hue: 40, rgb: .init(r: 0.93, g: 0.62, b: 0.16)),
        NamedHue(name: "amber", hue: 36, rgb: .init(r: 0.92, g: 0.54, b: 0.14)),
        NamedHue(name: "ochre", hue: 32, rgb: .init(r: 0.82, g: 0.48, b: 0.16)),
        NamedHue(name: "copper", hue: 24, rgb: .init(r: 0.84, g: 0.42, b: 0.18)),
        NamedHue(name: "brass", hue: 44, rgb: .init(r: 0.78, g: 0.62, b: 0.22)),
        NamedHue(name: "ember", hue: 16, rgb: .init(r: 0.90, g: 0.32, b: 0.14)),
        NamedHue(name: "vermilion", hue: 12, rgb: .init(r: 0.92, g: 0.28, b: 0.16)),
        NamedHue(name: "coral", hue: 8, rgb: .init(r: 0.94, g: 0.36, b: 0.30)),
        NamedHue(name: "scarlet", hue: 4, rgb: .init(r: 0.88, g: 0.18, b: 0.16)),
        NamedHue(name: "blue", hue: 218, rgb: .init(r: 0.16, g: 0.40, b: 0.86)),
        NamedHue(name: "green", hue: 145, rgb: .init(r: 0.10, g: 0.66, b: 0.36)),
        NamedHue(name: "red", hue: 356, rgb: .init(r: 0.86, g: 0.18, b: 0.22)),
        NamedHue(name: "orange", hue: 24, rgb: .init(r: 0.92, g: 0.46, b: 0.14)),
        NamedHue(name: "purple", hue: 278, rgb: .init(r: 0.56, g: 0.24, b: 0.82)),
        NamedHue(name: "pink", hue: 332, rgb: .init(r: 0.92, g: 0.30, b: 0.58)),
    ]

    /// Extra chromatic names Gemma uses that `namedHues` lacks. Kept out of `namedHues` so the
    /// hue-shift picker's choices (and its seeded selection) stay unchanged.
    static let extendedChromaticHues: [NamedHue] = [
        NamedHue(name: "oxblood", hue: 352, rgb: .init(r: 0.50, g: 0.08, b: 0.12)),
        NamedHue(name: "terracotta", hue: 14, rgb: .init(r: 0.80, g: 0.36, b: 0.24)),
        NamedHue(name: "sienna", hue: 18, rgb: .init(r: 0.66, g: 0.30, b: 0.14)),
        NamedHue(name: "yellow", hue: 52, rgb: .init(r: 0.96, g: 0.82, b: 0.18)),
    ]

    /// Neutral swatches recognized for rendering only (never offered as a hue shift).
    static let neutralSwatches: [NamedHue] = [
        NamedHue(name: "obsidian", hue: 250, rgb: .init(r: 0.07, g: 0.07, b: 0.10)),
        NamedHue(name: "charcoal", hue: 220, rgb: .init(r: 0.16, g: 0.17, b: 0.19)),
        NamedHue(name: "graphite", hue: 220, rgb: .init(r: 0.24, g: 0.25, b: 0.28)),
        NamedHue(name: "slate", hue: 215, rgb: .init(r: 0.30, g: 0.36, b: 0.44)),
        NamedHue(name: "silver", hue: 210, rgb: .init(r: 0.72, g: 0.74, b: 0.78)),
        NamedHue(name: "black", hue: 240, rgb: .init(r: 0.04, g: 0.04, b: 0.05)),
        NamedHue(name: "white", hue: 210, rgb: .init(r: 0.94, g: 0.94, b: 0.95)),
    ]

    /// Gemma sometimes fills `palette` with numbers (`"102.5"`, `"255.0"`). A usable entry has a
    /// letter-bearing word and is not just a number / channel triple.
    static func isUsablePaletteName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, trimmed.contains(where: \.isLetter) else { return false }
        let letters = trimmed.filter(\.isLetter).count
        let digits = trimmed.filter(\.isNumber).count
        return letters > digits
    }

    private static let disallowedNeutralColorWords: Set<String> = [
        "beige", "grey", "gray", "white", "ivory", "cream", "tan", "taupe",
        "sand", "ecru", "off-white", "eggshell", "linen", "chalk", "alabaster", "khaki",
    ]

    static func isDisallowedNeutralColor(_ token: String) -> Bool {
        let lower = token.lowercased()
        return disallowedNeutralColorWords.contains { lower.contains($0) }
    }

    static func hueDegrees(forColorName name: String) -> Double {
        let lower = name.lowercased()
        for entry in namedHues + extendedChromaticHues where lower.contains(entry.name) {
            return entry.hue
        }
        return 216.0
    }

    static func rgb(forColorName name: String) -> CoverColorPalette.RGBColor {
        let lower = name.lowercased()
        // Chromatic names win over neutrals ("obsidian gold" is gold on obsidian).
        for entry in namedHues + extendedChromaticHues + neutralSwatches where lower.contains(entry.name) {
            return entry.rgb
        }
        return CoverColorPalette.RGBColor(r: 0.14, g: 0.36, b: 0.84)
    }

    // MARK: - 10 Spotify-Grounded Non-Human Dark Aesthetic Systems (Fable 5.2)

    enum SpotifyAesthetic: String, CaseIterable, Codable, Sendable {
        case obsidianKintsugi = "obsidian-kintsugi"
        case solarizedHeatHaze = "solarized-heat-haze"
        case liquidChromeCurrents = "liquid-chrome-currents"
        case nocturnalSodiumGlass = "nocturnal-sodium-glass"
        case bioluminescentMarsh = "bioluminescent-marsh"
        case lunarEclipseChrome = "lunar-eclipse-chrome"
        case venetianClayDarkroom = "venetian-clay-darkroom"
        case velvetCrimsonLacquer = "velvet-crimson-lacquer"
        case melodicBlueTide = "melodic-blue-tide"
        case silverHalideNoir = "silver-halide-noir"

        var displayName: String {
            switch self {
            case .obsidianKintsugi: return "Obsidian Kintsugi"
            case .solarizedHeatHaze: return "Solarized Heat Haze"
            case .liquidChromeCurrents: return "Liquid Chrome Currents"
            case .nocturnalSodiumGlass: return "Nocturnal Sodium Glass"
            case .bioluminescentMarsh: return "Bioluminescent Marsh"
            case .lunarEclipseChrome: return "Lunar Eclipse Chrome"
            case .venetianClayDarkroom: return "Venetian Clay Darkroom"
            case .velvetCrimsonLacquer: return "Velvet Crimson Lacquer"
            case .melodicBlueTide: return "Melodic Blue Tide"
            case .silverHalideNoir: return "Silver-Halide Noir Monolith"
            }
        }

        /// Lower chroma floor for monochrome silver-halide photography.
        var qaMinimumChromaFraction: Double {
            self == .silverHalideNoir ? 0.02 : CoverImageQA.defaultMinimumChromaFraction
        }
    }

    struct MotifTemplate: Sendable {
        let aesthetic: SpotifyAesthetic
        var key: String { aesthetic.rawValue }
        let subject: String
        let denseSubject: String
        let palette: [String]
        let hue: Double
        let keywords: [String]
        let lineTemplate: String
    }

    /// All 10 Spotify-grounded dark aesthetics verified on FLUX.2-Klein-4B (512×512, 2 steps).
    static let motifCatalog: [MotifTemplate] = [
        MotifTemplate(
            aesthetic: .obsidianKintsugi,
            subject: "fractured matte black volcanic basalt and folded obsidian slabs inlaid with luminous brushed molten gold kintsugi seams, razor-sharp metallic specular highlights against deep pitch-black crevices",
            denseSubject: "densely fractured matte black volcanic basalt and layered obsidian monoliths veined with glowing brushed 24k molten gold seams across deep dark crevices",
            palette: ["molten gold", "champagne amber", "deep obsidian"],
            hue: 46,
            keywords: ["strategy", "board", "finance", "budget", "pricing", "revenue", "sales", "leadership", "executive", "quarterly", "billing", "high-stakes", "anchor", "steady strategist"],
            lineTemplate: "Fractured volcanic stone anchored by molten gold seams."
        ),
        MotifTemplate(
            aesthetic: .solarizedHeatHaze,
            subject: "abstract solarized scorching cadmium amber, burnt tangerine, and glowing golden heat haze sweeping diagonally across charred carbon-black shadows with painterly kinetic motion blur",
            denseSubject: "dense swirling waves of scorching cadmium amber, burnt vermilion and molten gold heat haze radiating across charred carbon-black shadows",
            palette: ["cadmium amber", "scorched vermilion", "solar gold"],
            hue: 24,
            keywords: ["launch", "sprint", "release", "kickoff", "brainstorm", "hackathon", "growth", "shipping", "momentum", "upbeat", "excited", "catalyst", "passionate driver"],
            lineTemplate: "Scorching cadmium heat haze moving through dark carbon."
        ),
        MotifTemplate(
            aesthetic: .liquidChromeCurrents,
            subject: "a mirror-polished liquid mercury sphere parting sculpted black and deep ultraviolet plum ripple ridges, glowing magenta and molten amber refraction along the curved metallic wake",
            denseSubject: "dense sculpted black and deep ultraviolet plum op-art wave ridges parted by mirror-polished liquid chrome with vivid magenta and amber refraction",
            palette: ["deep ultraviolet", "iridescent magenta", "refracted amber"],
            hue: 282,
            keywords: ["engineering", "architecture", "mlx", "ai", "agent", "llm", "performance", "api", "debug", "swift", "code", "system", "model", "backend", "build", "rapid-fire", "rapid directive"],
            lineTemplate: "Mirror-polished mercury parting deep ultraviolet currents."
        ),
        MotifTemplate(
            aesthetic: .nocturnalSodiumGlass,
            subject: "rain-beaded dark smoked glass at midnight, glistening water droplets in sharp focus over deeply blurred warm sodium-amber and cool steel-blue light bokeh trails with lush 35mm anamorphic halation",
            denseSubject: "heavily rain-streaked dark smoked glass packed with layered warm sodium-tungsten and cool steel-blue anamorphic bokeh trails at midnight",
            palette: ["steel blue", "sodium amber", "midnight slate"],
            hue: 208,
            keywords: ["late-night", "evening", "rain", "quiet", "reflective", "check-in", "sensitive", "cosplay", "social", "night-owl", "quiet closer", "wind-down", "midnight"],
            lineTemplate: "Midnight rain beads catching sodium amber and steel blue."
        ),
        MotifTemplate(
            aesthetic: .bioluminescentMarsh,
            subject: "wet dark emerald fern fronds and wild marsh reeds emerging from deep petrol-teal mist, illuminated by a soft submerged golden ochre bioluminescent glow with glistening dewdrops",
            denseSubject: "a dense canopy of wet dark emerald fern fronds and nocturnal reeds glowing with submerged golden firefly-ochre bioluminescence in deep petrol-teal mist",
            palette: ["emerald moss", "petrol teal", "firefly ochre"],
            hue: 162,
            keywords: ["creative", "ideation", "mentorship", "coaching", "offsite", "culture", "walk", "nature", "outdoors", "restorative", "curious", "community", "hiring", "onboarding"],
            lineTemplate: "Submerged ochre glow filtering through wet nocturnal fronds."
        ),
        MotifTemplate(
            aesthetic: .lunarEclipseChrome,
            subject: "a towering cratered dark slate-cobalt moon surface partially eclipsed in pitch-black space, rim-lit by a thin electric ice-cyan crescent corona and faint deep crimson horizon mist below",
            denseSubject: "a sweeping cratered dark cobalt lunar horizon partially eclipsed in deep vacuum with bright electric ice-cyan corona arcs and deep oxblood mist",
            palette: ["ice cyan", "lunar cobalt", "oxblood crimson"],
            hue: 190,
            keywords: ["roadmap", "vision", "research", "future", "explore", "visibility", "eval", "experiment", "benchmark", "socratic", "product strategy", "planning"],
            lineTemplate: "Electric ice-cyan crescent light over cratered dark cobalt."
        ),
        MotifTemplate(
            aesthetic: .venetianClayDarkroom,
            subject: "weathered oxidized Venetian terracotta plaster and fluted burnt-sienna travertine ridges sliced by a single narrow diagonal shaft of warm low-angle golden light against deep espresso-umber shadows",
            denseSubject: "deeply fluted weathered Venetian terracotta plaster and carved burnt-sienna mineral louvers raked by low golden light and velvety espresso shadows",
            palette: ["oxidized terracotta", "burnt sienna", "low-sun ochre"],
            hue: 14,
            keywords: ["1:1", "retro", "retrospective", "customer", "interview", "story", "storyteller", "notes", "update", "doc", "docs", "coffee", "warm", "measured narrator"],
            lineTemplate: "Low golden light raking across oxidized Venetian clay."
        ),
        MotifTemplate(
            aesthetic: .velvetCrimsonLacquer,
            subject: "deep oxblood-crimson lacquered ceramic sculptural waves inlaid with thin brushed antique brass ridges, rich jewel-toned carmine highlights emerging from pitch-black velvet shadow",
            denseSubject: "layered deep oxblood-crimson lacquered ceramic ribbons and gleaming brushed antique brass ridges glowing out of velvety black chiaroscuro",
            palette: ["imperial crimson", "deep carmine", "antique brass"],
            hue: 348,
            keywords: ["design", "brand", "critique", "prototype", "demo", "pitch", "script", "rehearse", "debate", "bold", "intense", "dynamic communicator", "ux", "ui"],
            lineTemplate: "Jewel-toned carmine lacquer catching antique brass highlights."
        ),
        MotifTemplate(
            aesthetic: .melodicBlueTide,
            subject: "overhead atmospheric twilight dark slate-teal ocean ripples meeting a solitary weathered cedar timber jetty plank painted in muted mineral tones at a clean diagonal angle with soft dusk shimmer",
            denseSubject: "expansive overhead twilight slate-ocean water ripples meeting dark basalt breakwater geometry with luminous dusk specular shimmer",
            palette: ["slate ocean", "twilight blue", "weathered cedar"],
            hue: 228,
            keywords: ["standup", "morning", "sync", "calm", "plan", "steady", "gentle", "dawn", "dawn sprinter", "coastal", "transition", "water"],
            lineTemplate: "Twilight slate-ocean ripples along a clean diagonal horizon."
        ),
        MotifTemplate(
            aesthetic: .silverHalideNoir,
            subject: "fractured black smoked-mirror crystal shards and fluted dark graphite stone bathed in a single slender sliver of cool silver-white moonlight, velvety carbon-black shadows and fine 35mm Tri-X grain",
            denseSubject: "dense fractured black smoked-mirror crystal shards and monolithic ribbed graphite columns carved by razor-thin cool silver moonlight in Tri-X monochrome",
            palette: ["moonlight silver", "graphite slate", "cool cobalt"],
            hue: 256,
            keywords: ["security", "postmortem", "incident", "infra", "infrastructure", "audit", "database", "deep thinker", "crisp minimalist", "minimal", "solo", "hardware", "coreml"],
            lineTemplate: "A solitary sliver of moonlight on fractured smoked crystal."
        ),
    ]

    /// Direct Voice Vibes archetype → Spotify aesthetic routing (all 14 archetypes from `aesthetics_10.md`).
    static func aestheticForVoiceArchetype(_ title: String) -> SpotifyAesthetic? {
        let lower = title.lowercased()
        switch true {
        case lower.contains("passionate driver"), lower.contains("upbeat catalyst"):
            return .solarizedHeatHaze
        case lower.contains("deep thinker"), lower.contains("crisp minimalist"):
            return .silverHalideNoir
        case lower.contains("rapid-fire builder"), lower.contains("rapid directive"):
            return .liquidChromeCurrents
        case lower.contains("socratic explorer"):
            return .lunarEclipseChrome
        case lower.contains("room anchor"), lower.contains("steady strategist"):
            return .obsidianKintsugi
        case lower.contains("quiet closer"), lower.contains("night-owl architect"):
            return .nocturnalSodiumGlass
        case lower.contains("deep storyteller"), lower.contains("measured narrator"):
            return .venetianClayDarkroom
        case lower.contains("dawn sprinter"):
            return .melodicBlueTide
        case lower.contains("dynamic communicator"):
            return .velvetCrimsonLacquer
        default:
            return nil
        }
    }

    // MARK: - LLM Art Direction Prompting

    static func messages(for input: CoverArtInput) -> [[String: String]] {
        let aestheticRoster = SpotifyAesthetic.allCases.map(\.displayName).joined(separator: ", ")
        let system = """
        You are Yap's visual art director. Given metadata about a meeting, day, or voice persona, return ONLY one compact JSON object describing a dark, full-bleed, strictly non-human tactile 35mm/macro artwork grounded in one of Yap's 10 signature dark aesthetics:
        [\(aestheticRoster)].

        Schema:
        {
          "change": "repaint",
          "aesthetic": "one of the 10 aesthetic names above",
          "subject": "one concrete inanimate material, optical object, or light phenomenon drawn by metaphor from the topics and chosen aesthetic",
          "light": "low-key directional lighting matching local_time (05-09 dawn + warm ray, 09-12 crisp caustics, 12-17 narrow diagonal afternoon beam, 17-20 dusk halation & gold, 20-24 tungsten & neon on black, 00-05 single beam in haze)",
          "palette": ["2 or 3 vivid jewel-toned hues on a dark ground, NEVER beige, grey, white, tan, or cream"],
          "texture": "tactile analog 35mm film / macro photographic treatment matching mood",
          "line": "one short poetic editorial sentence (<=14 words) about the content for the cover popover"
        }

        Strict rules:
        - ZERO humans, people, faces, hands, silhouettes, figures, crowds, pedestrians, or performers.
        - NEVER use the words: "album cover", "vinyl cover", "still life", "studio", "street", "market", "room with furniture", "stage with performers", "beige", "grey", "white".
        - Choose an aesthetic and subject different from all items in "recent" and a primary palette hue at least 40 degrees away from the two most recent hues in "recent".
        - For kind=="day" when previous_brief is provided: return "change": "keep" if the day's overall subject, palette, and mood have not meaningfully shifted; return "change": "repaint" (preserving the same core motif family while evolving density/light/palette) when the day has shifted.
        - Output ONLY raw valid JSON. No markdown fences, no commentary.
        """

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let userPayload: String
        if let data = try? encoder.encode(input), let str = String(data: data, encoding: .utf8) {
            userPayload = str
        } else {
            userPayload = "{\"kind\":\"\(input.kind.rawValue)\",\"title\":\"\(input.title)\"}"
        }

        return [
            ["role": "system", "content": system],
            ["role": "user", "content": userPayload],
        ]
    }

    /// Asks the local LLM for a structured JSON brief; falls back cleanly to our 14-motif
    /// diverse art director whenever the LLM is unavailable or returns invalid output.
    static func direct(
        input: CoverArtInput,
        completer: Completer? = nil,
        allowColdStart: Bool = false
    ) async -> CoverArtBrief {
        let runCompletion: Completer = completer ?? { msgs in
            await SpeechRewriter.shared.completeArtDirection(
                messages: msgs,
                maxTokens: 220,
                temperature: 0.45,
                timeoutSeconds: 5.0,
                allowColdStart: allowColdStart
            )
        }

        if let raw = await runCompletion(messages(for: input)),
           let parsed = parseBrief(fromLLMResponse: raw, input: input)
        {
            return parsed
        }
        return fallbackBrief(for: input)
    }

    /// Parses and validates the LLM JSON brief, enforcing banned-word stripping, non-beige palette,
    /// and >=40° neighbour hue separation.
    static func parseBrief(fromLLMResponse raw: String, input: CoverArtInput) -> CoverArtBrief? {
        // Strip optional <think>...</think> blocks and markdown code fences.
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thinkEnd = cleaned.range(of: "</think>", options: .caseInsensitive) {
            cleaned = String(cleaned[thinkEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let firstBrace = cleaned.firstIndex(of: "{"),
              let lastBrace = cleaned.lastIndex(of: "}"),
              firstBrace < lastBrace
        else { return nil }

        let jsonSlice = String(cleaned[firstBrace...lastBrace])
        guard let data = jsonSlice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let changeStr = (obj["change"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "repaint"
        let change: CoverArtBrief.ChangeDecision = (input.kind == .day && changeStr == "keep") ? .keep : .repaint

        guard let rawSubject = obj["subject"] as? String else { return nil }
        let subject = Flux2PromptSanitizer.stripBannedFraming(rawSubject)
        guard subject.count >= 4 else { return nil }

        let rawLight = (obj["light"] as? String) ?? lightingForHour(input.localHour)
        let light = Flux2PromptSanitizer.stripBannedFraming(rawLight)

        let rawTexture = (obj["texture"] as? String) ?? textureForMood(input.mood)
        let texture = Flux2PromptSanitizer.stripBannedFraming(rawTexture)

        let rawAesthetic = (obj["aesthetic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matchedAesthetic = SpotifyAesthetic.allCases.first { aesthetic in
            let lower = rawAesthetic.lowercased()
            return !lower.isEmpty && (lower == aesthetic.rawValue.lowercased() || lower == aesthetic.displayName.lowercased())
        }

        // Non-string entries (`102.5`) and numeric strings (`"255.0"`) are not colors.
        let rawPalette = ((obj["palette"] as? [Any]) ?? []).compactMap { $0 as? String }
        var palette = rawPalette
            .map { Flux2PromptSanitizer.stripBannedFraming($0) }
            .filter { !$0.isEmpty && isUsablePaletteName($0) && !isDisallowedNeutralColor($0) }
        if palette.isEmpty, let matchedAesthetic,
           let template = motifCatalog.first(where: { $0.aesthetic == matchedAesthetic })
        {
            palette = template.palette
        }
        guard !palette.isEmpty else { return nil }

        let rawLine = (obj["line"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let line = rawLine.isEmpty ? fallbackLine(for: input) : rawLine

        // Enforce >=40° hue separation from the 2 adjacent recent covers.
        var dominantHue = hueDegrees(forColorName: palette[0])
        let adjacentHues = Array(input.recent.prefix(2)).map(\.hue)
        if !adjacentHues.isEmpty && !meetsHueSeparation(dominantHue, from: adjacentHues) {
            if let shifted = pickSeparatedHueName(avoiding: adjacentHues, seedKey: input.id + subject) {
                palette[0] = shifted.name
                dominantHue = shifted.hue
            }
        }

        let motifKey = matchedAesthetic?.rawValue ?? canonicalMotifKey(from: subject)
        return CoverArtBrief(
            change: change,
            subject: subject,
            light: light.isEmpty ? lightingForHour(input.localHour) : light,
            palette: Array(palette.prefix(3)),
            texture: texture.isEmpty ? textureForMood(input.mood) : texture,
            line: line,
            motifKey: motifKey,
            dominantHue: dominantHue
        )
    }

    /// Rich deterministic fallback when the local LLM isn't warm/available:
    /// selects across 10 Spotify-grounded dark aesthetics while avoiding the last 6 motifs
    /// and guaranteeing >=40° adjacent hue separation.
    static func fallbackBrief(for input: CoverArtInput) -> CoverArtBrief {
        let recentMotifs = Set(input.recent.prefix(RecentCoverHistory.maxTrackedMotifs).map { $0.motif.lowercased() })
        let adjacentHues = Array(input.recent.prefix(2)).map(\.hue)

        // For Ambient Day evolution: if a previous brief exists, check if the day shifted meaningfully.
        // Hold the day's core motif so one day stays recognizable as one record while light/density evolve.
        if input.kind == .day, let prev = input.previousBrief {
            let newLight = lightingForHour(input.localHour)
            let newTexture = textureForMood(input.mood)
            let shifted = (newLight != prev.light) || (newTexture != prev.texture) || (input.topics.count >= 3)
            let chosenTemplate = motifCatalog.first(where: { $0.key == prev.motifKey })
            let isDense = input.durationSeconds > 1800 || input.words > 3000 || input.topics.count >= 4
            let updatedSubject = chosenTemplate.map { isDense ? $0.denseSubject : $0.subject } ?? prev.subject
            return CoverArtBrief(
                change: shifted ? .repaint : .keep,
                subject: updatedSubject,
                light: newLight,
                palette: prev.palette,
                texture: newTexture,
                line: fallbackLine(for: input),
                motifKey: prev.motifKey,
                dominantHue: prev.dominantHue
            )
        }

        let context = ([input.title] + input.topics + Array(input.mood.keys))
            .joined(separator: " ")
            .lowercased()
        let seedHash = Flux2PromptSanitizer.stableSeed(from: [input.kind.rawValue, input.id, input.title])
        let preferredPersonaAesthetic = input.kind == .persona ? aestheticForVoiceArchetype(input.title) : nil

        func score(_ template: MotifTemplate, idx: Int) -> Double {
            var s = 0.0
            if preferredPersonaAesthetic == template.aesthetic {
                s += 50.0
            }
            // Time-of-day affinity for Ambient Day covers (per Spotify 10-aesthetic routing matrix).
            if input.kind == .day {
                let h = input.localHour
                if (5..<10).contains(h) && template.aesthetic == .melodicBlueTide { s += 8.0 }
                if (12..<17).contains(h) && template.aesthetic == .venetianClayDarkroom { s += 8.0 }
                if (17..<22).contains(h) && template.aesthetic == .nocturnalSodiumGlass { s += 8.0 }
                if (h >= 22 || h < 5) && template.aesthetic == .lunarEclipseChrome { s += 8.0 }
            }
            for kw in template.keywords where context.contains(kw) {
                s += 10.0
            }
            // Deterministic tie-breaker so distinct titles with zero keyword hits spread across all 10 aesthetics.
            let tieHash = Flux2PromptSanitizer.stableSeed(from: [input.id, template.key, "\(idx)"])
            s += Double(tieHash % 997) / 1000.0
            return s
        }

        let indexed = motifCatalog.enumerated().map { (idx: $0.offset, template: $0.element, score: score($0.element, idx: $0.offset)) }

        // 1. Prefer candidates that satisfy BOTH last-6 motif avoidance AND >=40° adjacent hue separation.
        let strictPool = indexed.filter { entry in
            !recentMotifs.contains(entry.template.key)
                && meetsHueSeparation(entry.template.hue, from: adjacentHues)
        }
        // 2. Next prefer >=40° hue separation.
        let huePool = indexed.filter { meetsHueSeparation($0.template.hue, from: adjacentHues) }
        // 3. Fallback: pick maximum hue distance from adjacent covers.
        let chosen: MotifTemplate
        if let best = strictPool.max(by: { $0.score < $1.score }) {
            chosen = best.template
        } else if let best = huePool.max(by: { $0.score < $1.score }) {
            chosen = best.template
        } else if let farthest = indexed.max(by: {
            minHueDistance($0.template.hue, from: adjacentHues) < minHueDistance($1.template.hue, from: adjacentHues)
        }) {
            chosen = farthest.template
        } else {
            chosen = motifCatalog[Int(seedHash % UInt64(motifCatalog.count))]
        }

        let isDense = input.durationSeconds > 1800 || input.words > 3000
        let isSparse = (input.durationSeconds > 0 && input.durationSeconds < 120)
            || (input.words > 0 && input.words < 100)
        let subject: String
        if isDense {
            subject = chosen.denseSubject
        } else if isSparse {
            subject = "a single focal study of \(chosen.subject)"
        } else {
            subject = chosen.subject
        }

        let light = lightingForHour(input.localHour)
        let texture = textureForMood(input.mood)
        let line = fallbackLine(for: input, templateLine: chosen.lineTemplate)

        return CoverArtBrief(
            change: .repaint,
            subject: subject,
            light: light,
            palette: chosen.palette,
            texture: texture,
            line: line,
            motifKey: chosen.key,
            dominantHue: chosen.hue
        )
    }

    static func meetsHueSeparation(
        _ hue: Double,
        from others: [Double],
        minimumDegrees: Double = RecentCoverHistory.minimumAdjacentHueSeparationDegrees
    ) -> Bool {
        others.allSatisfy { CoverColorPalette.hueDistanceDegrees(hue, $0) >= minimumDegrees }
    }

    private static func minHueDistance(_ hue: Double, from others: [Double]) -> Double {
        others.map { CoverColorPalette.hueDistanceDegrees(hue, $0) }.min() ?? 180.0
    }

    private static func pickSeparatedHueName(avoiding others: [Double], seedKey: String) -> NamedHue? {
        let distinctChoices = namedHues.filter { meetsHueSeparation($0.hue, from: others) }
        guard !distinctChoices.isEmpty else {
            return namedHues.max { minHueDistance($0.hue, from: others) < minHueDistance($1.hue, from: others) }
        }
        let hash = Flux2PromptSanitizer.stableSeed(from: [seedKey, "hue-shift"])
        return distinctChoices[Int(hash % UInt64(distinctChoices.count))]
    }

    static func lightingForHour(_ hour: Int) -> String {
        switch hour {
        case 5..<9:
            return "one low warm amber dawn ray crossing cool midnight-blue shadow"
        case 9..<12:
            return "clear morning daylight casting sharp bright caustic arcs"
        case 12..<17:
            return "one narrow shaft of hard afternoon sun with crisp diagonal shadow edges"
        case 17..<20:
            return "glowing dusk neon and warm gold highlights across deep navy shadow"
        case 20..<24:
            return "warm tungsten glow and vivid neon reflections against deep black shadows"
        default:
            return "a single grazing tungsten spotlight beam cutting diagonally through thick dark haze"
        }
    }

    static func textureForMood(_ mood: [String: Double]) -> String {
        let top = mood.max(by: { $0.value < $1.value })?.key.lowercased() ?? "calm"
        switch top {
        case let m where m.contains("playful") || m.contains("social") || m.contains("happy") || m.contains("upbeat") || m.contains("excited"):
            return "Close-up luminous bokeh, cinematic 35mm film grain"
        case let m where m.contains("intense") || m.contains("angry") || m.contains("urgent") || m.contains("heated"):
            return "Moody high-contrast chiaroscuro"
        case let m where m.contains("focus") || m.contains("sharp") || m.contains("directive"):
            return "Extreme crisp macro with one razor-sharp focal plane"
        case let m where m.contains("analytic") || m.contains("reflective") || m.contains("sad"):
            return "Detailed macro with fine branching structure and shallow depth of field"
        default:
            return "Serene long-exposure close-up"
        }
    }

    private static func canonicalMotifKey(from subject: String) -> String {
        let words = subject.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 4 && !["with", "from", "into", "across", "through", "dark", "deep", "warm", "light", "glow", "glowing"].contains($0) }
        return words.prefix(2).joined(separator: "-")
    }

    private static func fallbackLine(for input: CoverArtInput, templateLine: String? = nil) -> String {
        let cleanTopics = input.topics
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let topMood = input.mood.max(by: { $0.value < $1.value })?.key.lowercased()
        switch input.kind {
        case .day:
            if cleanTopics.count >= 2 {
                let list = cleanTopics.prefix(3).joined(separator: ", ")
                let moodSuffix = topMood.map { " \($0.capitalized) energy." } ?? ""
                return "\(list).\(moodSuffix)"
            }
            return templateLine ?? "A quiet record of today’s conversations."
        case .meeting:
            if !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let moodLabel = topMood ?? "focused"
                return "\(input.title) — \(moodLabel) session."
            }
            return templateLine ?? "A focused conversation rendered in light."
        case .persona:
            if !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(input.title) — \(topMood ?? "composed") cadence in dark glass."
            }
            return templateLine ?? "Your voice cadence in light and shadow."
        }
    }
}

// MARK: - 24×24 Automated Visual QA Rejection Gate (< 2 ms)

/// Runs on the 24×24 downsample before any generated cover is displayed or cached.
/// Rejects pale/white, too-dark, muddy beige, monochrome grey, and non-full-bleed bordered images.
enum CoverImageQA {
    enum Failure: String, Equatable, Sendable {
        case tooPale
        case nearWhite
        case tooDark
        case muddyBeige
        case lowChroma
        case nonFullBleedBorder
    }

    struct Result: Equatable, Sendable {
        let passed: Bool
        let failures: [Failure]
        let meanLightness: Double
        let p95Lightness: Double
        let nearWhiteFraction: Double
        let beigeFraction: Double
        let chromaticFraction: Double
        let uniformBorderSides: Int

        /// Hard fatal lightness bounds (completely dead black or washed-out white) where a render
        /// is unusable and must fall back to the dark gradient tile.
        var isHardFatal: Bool {
            meanLightness < 0.015 || meanLightness > 0.65
        }

        /// Lower penalty = better real FLUX render when selecting the best attempt across retries.
        /// Prefers fewest QA failures, strongly avoids pale/white/beige/bordered frames, and breaks
        /// ties by closeness to ideal dark-cover lightness (~0.18) and highlight presence (`p95Lightness`).
        var candidatePenalty: Double {
            var penalty = Double(failures.count) * 100.0
            for failure in failures {
                switch failure {
                case .tooPale, .nearWhite:
                    penalty += 60.0
                case .muddyBeige, .nonFullBleedBorder:
                    penalty += 50.0
                case .tooDark, .lowChroma:
                    penalty += 15.0
                }
            }
            penalty += abs(meanLightness - 0.18) * 10.0
            penalty -= min(0.50, p95Lightness) * 2.0
            return penalty
        }
    }

    static let sampleDimension = 24
    static let defaultMinimumChromaFraction: Double = 0.08
    /// Thin luminous contour motifs (`Obsidian Contours`) legitimately measure 4–6% chromatic pixels.
    static let thinLineMinimumChromaFraction: Double = 0.03

    static func evaluate(
        cgImage: CGImage,
        minimumChromaFraction: Double = CoverImageQA.defaultMinimumChromaFraction
    ) -> Result {
        let dim = sampleDimension
        var pixels = [UInt8](repeating: 0, count: dim * dim * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: dim,
                  height: dim,
                  bitsPerComponent: 8,
                  bytesPerRow: dim * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else {
            return Result(
                passed: false, failures: [.tooDark],
                meanLightness: 0, p95Lightness: 0, nearWhiteFraction: 0, beigeFraction: 0, chromaticFraction: 0, uniformBorderSides: 4
            )
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        let total = dim * dim
        var lightnessGrid = [Double](repeating: 0, count: total)
        var sumL = 0.0
        var nearWhiteCount = 0
        var beigeCount = 0
        var chromaticCount = 0

        for idx in 0..<total {
            let base = idx * 4
            let r = Double(pixels[base]) / 255.0
            let g = Double(pixels[base + 1]) / 255.0
            let b = Double(pixels[base + 2]) / 255.0

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let chroma = maxC - minC
            let l = (maxC + minC) * 0.5
            lightnessGrid[idx] = l
            sumL += l

            if l > 0.85 && chroma < 0.10 {
                nearWhiteCount += 1
            }
            if chroma >= 0.18 {
                chromaticCount += 1
            }

            let rgb = CoverColorPalette.RGBColor(r: r, g: g, b: b)
            let (h, s, hslL) = rgb.hsl
            let hueDeg = h * 360.0
            if hueDeg >= 15.0 && hueDeg <= 55.0 && s < 0.35 && hslL >= 0.35 && hslL <= 0.85 {
                beigeCount += 1
            }
        }

        let meanL = sumL / Double(total)
        let sortedL = lightnessGrid.sorted()
        let p95Index = min(total - 1, max(0, Int((Double(total - 1) * 0.95).rounded())))
        let p95L = sortedL[p95Index]
        let nearWhiteFrac = Double(nearWhiteCount) / Double(total)
        let beigeFrac = Double(beigeCount) / Double(total)
        let chromaticFrac = Double(chromaticCount) / Double(total)

        // Outer 12% ring: 3 pixels on each of the 4 sides of a 24×24 grid.
        let band = max(1, Int((Double(dim) * 0.12).rounded()))
        let topSide = (0..<band).flatMap { y in (0..<dim).map { x in lightnessGrid[y * dim + x] } }
        let bottomSide = ((dim - band)..<dim).flatMap { y in (0..<dim).map { x in lightnessGrid[y * dim + x] } }
        let leftSide = (0..<dim).flatMap { y in (0..<band).map { x in lightnessGrid[y * dim + x] } }
        let rightSide = (0..<dim).flatMap { y in ((dim - band)..<dim).map { x in lightnessGrid[y * dim + x] } }

        let uniformSides = [topSide, bottomSide, leftSide, rightSide].reduce(0) { count, side in
            count + (isSideUniform(side) ? 1 : 0)
        }

        // Compute outer-ring vs inner-center lightness so dark atmospheric vignettes
        // (black/obsidian/navy edges around a luminous center) are NEVER falsely rejected,
        // while white Polaroid / pale vinyl-sleeve borders ARE caught cleanly.
        var outerSumL = 0.0
        var outerCount = 0
        var innerSumL = 0.0
        var innerCount = 0
        for y in 0..<dim {
            let isOuterY = (y < band || y >= dim - band)
            for x in 0..<dim {
                let isOuter = isOuterY || (x < band || x >= dim - band)
                let l = lightnessGrid[y * dim + x]
                if isOuter {
                    outerSumL += l
                    outerCount += 1
                } else {
                    innerSumL += l
                    innerCount += 1
                }
            }
        }
        let outerMeanL = outerCount > 0 ? (outerSumL / Double(outerCount)) : 0.0
        let innerMeanL = innerCount > 0 ? (innerSumL / Double(innerCount)) : meanL
        let hasLightFramedBorder = uniformSides >= 3 && (outerMeanL > 0.30 || (outerMeanL - innerMeanL) > 0.14)

        var failures: [Failure] = []
        if meanL > 0.40 { failures.append(.tooPale) }
        if nearWhiteFrac > 0.03 { failures.append(.nearWhite) }
        if meanL < 0.022 || (meanL < 0.045 && p95L < 0.20) { failures.append(.tooDark) }
        if beigeFrac > 0.25 { failures.append(.muddyBeige) }
        if chromaticFrac < minimumChromaFraction { failures.append(.lowChroma) }
        if hasLightFramedBorder { failures.append(.nonFullBleedBorder) }

        return Result(
            passed: failures.isEmpty,
            failures: failures,
            meanLightness: meanL,
            p95Lightness: p95L,
            nearWhiteFraction: nearWhiteFrac,
            beigeFraction: beigeFrac,
            chromaticFraction: chromaticFrac,
            uniformBorderSides: uniformSides
        )
    }

    static func evaluate(
        pngData: Data,
        minimumChromaFraction: Double = CoverImageQA.defaultMinimumChromaFraction
    ) -> Result? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let cgImage = CGImage(
                  pngDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            if let nsImg = NSImage(data: pngData) {
                var rect = CGRect(origin: .zero, size: nsImg.size)
                if let cg = nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                    return evaluate(cgImage: cg, minimumChromaFraction: minimumChromaFraction)
                }
            }
            return nil
        }
        return evaluate(cgImage: cgImage, minimumChromaFraction: minimumChromaFraction)
    }

    private static func isSideUniform(_ values: [Double]) -> Bool {
        guard !values.isEmpty else { return true }
        let mean = values.reduce(0, +) / Double(values.count)
        let withinBand = values.filter { abs($0 - mean) < 0.04 }.count
        return Double(withinBand) / Double(values.count) >= 0.85
    }

    static func correctiveClause(for failures: [Failure]) -> String {
        var parts: [String] = []
        if failures.contains(.tooPale) || failures.contains(.nearWhite) {
            parts.append("deep dark obsidian shadows, zero white or pale background")
        }
        if failures.contains(.tooDark) {
            parts.append("bright luminous jewel-tone highlights clearly visible against dark shadows")
        }
        if failures.contains(.muddyBeige) || failures.contains(.lowChroma) {
            parts.append("vivid saturated jewel-tone hues, never beige, grey, or muted neutral")
        }
        if failures.contains(.nonFullBleedBorder) {
            parts.append("extreme edge-to-edge full-bleed close-up filling all four corners with rich layered light and texture")
        }
        return parts.joined(separator: ", ")
    }

    /// Renders a lush dark two-stop diagonal gradient + off-center glow PNG from a brief's palette
    /// when all QA retries fail, so a pale beige-cube image is NEVER shown to the user.
    static func renderFallbackGradientPNG(paletteNames: [String], width: Int = 512, height: Int = 512) -> Data? {
        let primaryRGB = CoverArtDirector.rgb(forColorName: paletteNames.first ?? "sapphire")
        let secondaryRGB = CoverArtDirector.rgb(forColorName: paletteNames.dropFirst().first ?? "cyan")
        let accentRGB = CoverArtDirector.rgb(forColorName: paletteNames.last ?? "amber")

        // Ensure dark, saturated, full-bleed stops that naturally pass CoverImageQA.
        let pHSL = primaryRGB.hsl
        let sHSL = secondaryRGB.hsl
        let aHSL = accentRGB.hsl

        let deepStart = CoverColorPalette.RGBColor.fromHSL(h: pHSL.h, s: max(0.65, pHSL.s), l: 0.14)
        let richMid = CoverColorPalette.RGBColor.fromHSL(h: sHSL.h, s: max(0.70, sHSL.s), l: 0.28)
        let brightGlow = CoverColorPalette.RGBColor.fromHSL(h: aHSL.h, s: max(0.75, aHSL.s), l: 0.46)

        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }

        let c1 = CGColor(colorSpace: cs, components: [deepStart.r, deepStart.g, deepStart.b, 1.0])!
        let c2 = CGColor(colorSpace: cs, components: [richMid.r, richMid.g, richMid.b, 1.0])!
        if let grad = CGGradient(colorsSpace: cs, colors: [c1, c2] as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: CGFloat(width), y: CGFloat(height)),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        let glowStart = CGColor(colorSpace: cs, components: [brightGlow.r, brightGlow.g, brightGlow.b, 0.72])!
        let glowEnd = CGColor(colorSpace: cs, components: [brightGlow.r, brightGlow.g, brightGlow.b, 0.0])!
        if let rad = CGGradient(colorsSpace: cs, colors: [glowStart, glowEnd] as CFArray, locations: [0.0, 1.0]) {
            let center = CGPoint(x: CGFloat(width) * 0.68, y: CGFloat(height) * 0.62)
            ctx.drawRadialGradient(
                rad,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: CGFloat(width) * 0.75,
                options: [.drawsAfterEndLocation]
            )
        }

        guard let cgImg = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImg)
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - Ambient Dynamic Day Cover Evolution (Today Only, Debounced, Max 4 Versions, Midnight Freeze)

struct CoverVersionEntry: Codable, Equatable, Identifiable, Sendable {
    var id: Int { version }
    let version: Int
    let fileName: String
    let line: String
    let motifKey: String
    let dominantHue: Double
    let momentCount: Int
    let updatedAt: Date
}

struct AmbientDayCoverManifest: Codable, Equatable, Sendable {
    let dayKey: String
    var lastMomentCount: Int = 0
    var lastLatestMomentId: String? = nil
    var lastRunAt: Date? = nil
    var isFrozen: Bool = false
    var versions: [CoverVersionEntry] = []
    var activeVersion: Int? = nil
    var lastBrief: CoverArtBrief? = nil

    var currentEntry: CoverVersionEntry? {
        if let active = activeVersion, let match = versions.first(where: { $0.version == active }) {
            return match
        }
        return versions.last
    }
}

enum AmbientDayCoverEvolution {
    /// Quiet window after ambient speech before a repaint can start.
    static let quietSpeechSeconds: TimeInterval = 90.0
    /// Cooldown after dictation hotkey activity so hotkey → paste stays at 0 ms added.
    static let dictationHotkeyCooldownSeconds: TimeInterval = 10.0
    /// Minimum spacing between automatic day-cover repaints.
    static let minRunIntervalSeconds: TimeInterval = 600.0
    /// Maximum stored PNG versions per Ambient day.
    static let maxVersionsPerDay = 4

    struct DebounceContext: Sendable {
        let now: Date
        let isToday: Bool
        let momentCount: Int
        let latestMomentId: String?
        let secondsSinceLastSpeech: TimeInterval
        let isCurrentlySpeaking: Bool
        let secondsSinceLastDictationHotkey: TimeInterval
        let isDictationHotkeyHeld: Bool
        let isRecordingOrDictating: Bool
        let pendingSlicesCount: Int
    }

    enum Decision: Equatable, Sendable {
        case eligible
        case frozenPastDay
        case noMoments
        case notStale
        case deferredSpeechActive
        case deferredSpeechQuietWindow(remaining: TimeInterval)
        case deferredDictationActive
        case deferredDictationCooldown(remaining: TimeInterval)
        case deferredPendingSlices(Int)
        case deferredRunCooldown(remaining: TimeInterval)
    }

    static func evaluateDebounce(manifest: AmbientDayCoverManifest, context: DebounceContext) -> Decision {
        guard context.isToday && !manifest.isFrozen else {
            return .frozenPastDay
        }
        guard context.momentCount > 0 else {
            return .noMoments
        }
        let isStale = manifest.versions.isEmpty
            || manifest.lastMomentCount != context.momentCount
            || manifest.lastLatestMomentId != context.latestMomentId
        guard isStale else {
            return .notStale
        }
        if context.isRecordingOrDictating || context.isDictationHotkeyHeld {
            return .deferredDictationActive
        }
        if context.secondsSinceLastDictationHotkey < dictationHotkeyCooldownSeconds {
            return .deferredDictationCooldown(remaining: dictationHotkeyCooldownSeconds - context.secondsSinceLastDictationHotkey)
        }
        if context.isCurrentlySpeaking {
            return .deferredSpeechActive
        }
        if context.secondsSinceLastSpeech < quietSpeechSeconds {
            return .deferredSpeechQuietWindow(remaining: quietSpeechSeconds - context.secondsSinceLastSpeech)
        }
        if context.pendingSlicesCount > 0 {
            return .deferredPendingSlices(context.pendingSlicesCount)
        }
        if let lastRun = manifest.lastRunAt {
            let elapsed = context.now.timeIntervalSince(lastRun)
            if elapsed < minRunIntervalSeconds {
                return .deferredRunCooldown(remaining: minRunIntervalSeconds - elapsed)
            }
        }
        return .eligible
    }

    /// Freezes a manifest when its `dayKey` is before `todayKey` (local midnight freeze).
    static func freezeIfPastDay(_ manifest: inout AmbientDayCoverManifest, todayKey: String) {
        if manifest.dayKey < todayKey {
            manifest.isFrozen = true
        }
    }

    /// Appends a newly validated version, caps history to the last 4 versions, and returns
    /// any pruned PNG file names so the caller can remove stale files from disk.
    @discardableResult
    static func recordVersion(
        _ entry: CoverVersionEntry,
        brief: CoverArtBrief,
        momentCount: Int,
        latestMomentId: String?,
        now: Date,
        in manifest: inout AmbientDayCoverManifest
    ) -> [String] {
        manifest.versions.append(entry)
        manifest.activeVersion = entry.version
        manifest.lastMomentCount = momentCount
        manifest.lastLatestMomentId = latestMomentId
        manifest.lastRunAt = now
        manifest.lastBrief = brief

        var pruned: [String] = []
        while manifest.versions.count > maxVersionsPerDay {
            let dropped = manifest.versions.removeFirst()
            pruned.append(dropped.fileName)
        }
        return pruned
    }

    /// Records a `"keep"` decision from the LLM art director without regenerating the PNG.
    static func recordKeepDecision(
        momentCount: Int,
        latestMomentId: String?,
        now: Date,
        in manifest: inout AmbientDayCoverManifest
    ) {
        manifest.lastMomentCount = momentCount
        manifest.lastLatestMomentId = latestMomentId
        manifest.lastRunAt = now
    }

    // MARK: - Disk Manifest Helpers (v3 landscape primary, v2 square instant fallback)

    static func manifestURL(
        dayKey: String,
        versionTag: String = LocalImageGenerator.landscapeCoverCacheVersion,
        directory: URL = LocalImageGenerator.ambientCoversDirectory
    ) -> URL {
        directory.appendingPathComponent("day-\(dayKey)-\(versionTag)-manifest.json")
    }

    static func versionImageURL(
        dayKey: String,
        version: Int,
        versionTag: String = LocalImageGenerator.landscapeCoverCacheVersion,
        directory: URL = LocalImageGenerator.ambientCoversDirectory
    ) -> URL {
        directory.appendingPathComponent("day-\(dayKey)-\(versionTag)-v\(version).png")
    }

    static func hasLandscapeV3Manifest(
        dayKey: String,
        directory: URL = LocalImageGenerator.ambientCoversDirectory
    ) -> Bool {
        FileManager.default.fileExists(
            atPath: manifestURL(dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory).path
        )
    }

    static func loadManifest(dayKey: String, todayKey: String, directory: URL = LocalImageGenerator.ambientCoversDirectory) -> AmbientDayCoverManifest {
        let v3URL = manifestURL(dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
        let v2URL = manifestURL(dayKey: dayKey, versionTag: LocalImageGenerator.coverCacheVersion, directory: directory)
        var manifest: AmbientDayCoverManifest
        if let data = try? Data(contentsOf: v3URL),
           let decoded = try? JSONDecoder().decode(AmbientDayCoverManifest.self, from: data)
        {
            manifest = decoded
        } else if let data = try? Data(contentsOf: v2URL),
                  let decoded = try? JSONDecoder().decode(AmbientDayCoverManifest.self, from: data)
        {
            manifest = decoded
        } else {
            manifest = AmbientDayCoverManifest(dayKey: dayKey)
        }
        freezeIfPastDay(&manifest, todayKey: todayKey)
        return manifest
    }

    static func saveManifest(_ manifest: AmbientDayCoverManifest, directory: URL = LocalImageGenerator.ambientCoversDirectory) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = manifestURL(dayKey: manifest.dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
        if let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

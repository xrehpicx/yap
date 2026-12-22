import Foundation

// Cover art rendered here for an iPhone. The iPhone sends a mood, a palette and a motif, never a
// prompt: the prompt is written here, from the words in `PhoneSyncCoverWords` and no others, and
// always goes through `Flux2PromptSanitizer`.

enum PhoneSyncCoverKind: String, Codable, CaseIterable, Sendable {
    case meetingCover, dayCover
}

/// `POST /v1/compute/cover-art` body.
struct PhoneSyncCoverArtRequest: Decodable, Sendable {
    var requestId: String?
    var kind: PhoneSyncCoverKind
    var mood: String?
    var paletteHint: String?
    /// A thing without anybody in it: "folded copper ribbons".
    var abstractMotif: String?
    var seed: UInt64
}

/// What the renderer is given.
struct PhoneSyncCoverRender: Equatable, Sendable {
    var kind: PhoneSyncCoverKind
    /// Already sanitized.
    var prompt: String
    var seed: UInt64
}

struct PhoneSyncCoverArtResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var kind: PhoneSyncCoverKind
    var pngBase64: String
    var width: Int
    var height: Int
    var seed: UInt64
    /// Always false. A cover is kept in Yap and never in Apple Photos, on either side.
    var savedToPhotos = false
    var elapsedMs: Int
}

enum PhoneSyncCoverArt {
    static let maxPNGBytes = 6 * 1024 * 1024
    static let maxPixelsPerSide = 2_048
    static let maxCueCharacters = 80
    static let defaultMotif = "overlapping sapphire glass lens elements"
    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The words of `raw` that are in `allowed`, or nil when none of `needed` is among them. Only
    /// words of this file ever come out, so a word nobody thought of, in any language, is left
    /// out and not passed on. Anything but ASCII letters, spaces and hyphens drops the whole cue.
    static func cue(_ raw: String?, from allowed: Set<String>, needing needed: Set<String>) -> String? {
        guard let raw, raw.count <= maxCueCharacters,
              raw.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0 == " " || $0 == "-") })
        else { return nil }
        var kept: [String] = []
        var joining: String?
        var isUsable = false
        for word in raw.lowercased().split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init) {
            if PhoneSyncCoverWords.joining.contains(word) {
                joining = word
            } else if allowed.contains(word) {
                // "glass and wives" is "glass": what joined it to a word that went goes too.
                if let joining, !kept.isEmpty { kept.append(joining) }
                joining = nil
                kept.append(word)
                isUsable = isUsable || needed.contains(word)
            }
        }
        return isUsable ? kept.joined(separator: " ") : nil
    }

    static func mood(_ raw: String?) -> String? {
        cue(raw, from: PhoneSyncCoverWords.moods, needing: PhoneSyncCoverWords.moods)
    }

    static func palette(_ raw: String?) -> String? {
        cue(raw, from: PhoneSyncCoverWords.colours.union(PhoneSyncCoverWords.shades), needing: PhoneSyncCoverWords.colours)
    }

    /// Something to photograph, and how it looks. A colour alone is not a thing.
    static func motif(_ raw: String?) -> String? {
        cue(raw, from: PhoneSyncCoverWords.motif, needing: PhoneSyncCoverWords.things)
    }

    /// The prompt for a cover. Whatever was asked for, what comes back has been through the
    /// sanitizer and has nobody in it.
    static func prompt(for request: PhoneSyncCoverArtRequest) -> String {
        let mood = mood(request.mood) ?? "calm"
        let texture = CoverArtDirector.textureForMood([mood: 1])
        let palette = palette(request.paletteHint) ?? "deep sapphire, cyan and warm amber"
        let light = request.kind == .dayCover ? "one long low ray of daylight" : "a single warm grazing beam in deep shadow"
        let motif = motif(request.abstractMotif) ?? defaultMotif
        let prompt = Flux2PromptSanitizer.sanitize(
            "\(texture) photograph of \(motif), \(light), \(mood) mood, \(palette) on a dark ground, "
                + "rich saturated colour, high detail")
        return Flux2PromptSanitizer.containsHumanReference(prompt) ? Flux2PromptSanitizer.sanitize("") : prompt
    }

    /// The width and height of a PNG this Mac may send, or nil: the signature, a header that
    /// comes first and makes sense, and no more bytes than allowed.
    static func pngSize(_ data: Data) -> (width: Int, height: Int)? {
        guard data.count > 33, data.count <= maxPNGBytes else { return nil }
        let head = [UInt8](data.prefix(24))
        guard Array(head[0..<8]) == pngMagic, head[12..<16].elementsEqual("IHDR".utf8) else { return nil }
        func number(_ at: Int) -> Int { head[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        let width = number(16), height = number(20)
        guard (1...maxPixelsPerSide).contains(width), (1...maxPixelsPerSide).contains(height) else { return nil }
        return (width, height)
    }
}

/// Every word of an iPhone's that may reach FLUX: things, materials, places, light, colours and
/// moods. Nothing here is a person, a job, a relation, a part of a body, something worn, or a thing
/// that is usually made in somebody's likeness, which is why there is no "sculpture" or "star".
enum PhoneSyncCoverWords {
    static let joining = words("and in of on over through under with")

    static let moods = words("""
        analytic analytical angry bold bright calm contemplative cozy dramatic dreamy energetic excited festive \
        focused gentle happy heated hopeful intense joyful lively melancholy mysterious neutral nostalgic peaceful \
        pensive playful quiet reflective sad serene sharp somber surprised tense upbeat urgent warm
        """)

    static let colours = words("""
        amber amethyst aqua azure blue bronze burgundy cobalt copper coral crimson cyan emerald gold golden green \
        indigo jade lime magenta midnight mint navy orange oxblood pink purple red ruby rust sapphire scarlet sienna \
        teal terracotta topaz turquoise violet yellow
        """)

    static let shades = words("bright burnt cool dark deep electric muted rich soft vivid warm")

    /// How a thing looks.
    static let qualities = words("""
        abstract ancient braided broken brushed coiled cracked crystalline curling curved distant drifting dry empty \
        faceted floating flowing foggy folded fractured frozen geometric glowing hollow interlocking iridescent \
        layered liquid luminous metallic misty molten moonlit overlapping polished rippled rippling rough rusted \
        scattered shattered smooth snowy stacked stormy sunlit suspended swirling tall tangled textured thick thin \
        tiny translucent transparent twisted vast weathered wet woven
        """).union(shades)

    static let things: Set<String> = {
        let one = words("""
            antenna arch bark basalt boulder branch brick bridge bubble cable candle canyon cave cedar chain circle \
            circuit cliff cloud coast coil column comet compass cone corridor cosmos crystal cube current curve \
            cylinder desert dome doorway droplet dune dusk edge ember envelope facade facet feather fern fibre field \
            filament fire flame flower forest fossil fractal fragment galaxy garden gear gem glacier granite grid hill \
            horizon hourglass iceberg island lagoon lake lamp lantern lattice layer leaf lens lighthouse line magnet \
            maple meadow metal microscope mineral moon mosaic mountain nebula oak ocean opal orbit pattern pearl \
            pebble petal pigment pillar pine pinecone pipe planet polygon porcelain prism pyramid reef ribbon ridge \
            ripple river rock roof root satellite sea seed shadow shape shard shell shore sky spark sphere \
            spiral spring staircase stone storm stream stripe sun surface telescope texture thread tide tile tower \
            tree tunnel valley vase vault wall wave window wire
            """)
        let same = words("""
            ash aurora branches brass bronze ceramic chrome clay concrete copper coral dawn dust eclipse fabric fog \
            foliage frost geometry glass gold grass haze helix ice ink iron lace lacquer leaves lenses light lightning \
            liquid marble mist moonlight moss neon obsidian oil paint paper parchment pottery quartz rain resin sapphire \
            satin silk silver slate smoke snow starlight steel sunlight sunrise sunset timber titanium twilight velvet \
            water waterfall wax wood yarn
            """)
        return one.union(one.map { $0 + "s" }).union(same)
    }()

    static let motif = things.union(qualities).union(colours)

    private static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

extension PhoneSyncParityHandler {
    /// One cover is rendered at a time, for all iPhones together. It does not take the compute
    /// slot: a render is many seconds of GPU, and a dictation offloaded meanwhile must not hear
    /// `busy` for it. The renderer itself gives way to a dictation on this Mac.
    func coverArt(_ request: PhoneSyncCoverArtRequest) async throws -> PhoneSyncCoverArtResponse {
        let started = Date()
        guard beginCover() else { throw PhoneSyncParityFailure.busy }
        defer { endCover() }
        guard !(await host.isDictating()) else { throw PhoneSyncParityFailure.busy }
        let png = try await host.renderCover(
            PhoneSyncCoverRender(kind: request.kind, prompt: PhoneSyncCoverArt.prompt(for: request), seed: request.seed))
        guard let size = PhoneSyncCoverArt.pngSize(png) else { throw PhoneSyncParityFailure.unavailable }
        return PhoneSyncCoverArtResponse(
            requestId: PhoneSyncParityText.id(request.requestId), kind: request.kind,
            pngBase64: png.base64EncodedString(), width: size.width, height: size.height, seed: request.seed,
            elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started))
    }
}

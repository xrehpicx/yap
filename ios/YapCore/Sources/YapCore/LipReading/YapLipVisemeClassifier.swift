import Foundation

// What a mouth looks like when it speaks. Many sounds look the same: "pat", "bat" and "mat"
// cannot be told apart by eye. A viseme is one such family. Lips are read as a run of them,
// and a sentence is found by how its spelling would look, or by how the user once said it.

/// The twelve families of sounds that can be told apart on the lips.
public enum YapLipViseme: Int, CaseIterable, Codable, Sendable {
    /// P, B, M: the lips shut.
    case bilabial
    /// F, V: the lower lip under the teeth.
    case labiodental
    /// TH: the tongue between the teeth.
    case dental
    /// T, D, N, L
    case alveolar
    /// S, Z
    case sibilant
    /// SH, CH, J, ZH
    case postalveolar
    /// K, G, NG
    case velar
    /// W, OO, OH
    case rounded
    /// AA, AE, AH as in "hot", "cat"
    case open
    /// EE, IH, EH, Y
    case spread
    /// The short vowel of "the", ER and R
    case central
    /// At rest
    case neutral

    /// The mouth at the height of the sound.
    var shape: [Double] {
        func sides(_ left: YapLipFeature, _ right: YapLipFeature, _ value: Double) -> [(YapLipFeature, Double)] {
            [(left, value), (right, value)]
        }
        let press = { sides(.mouthPressLeft, .mouthPressRight, $0) }
        let smile = { sides(.mouthSmileLeft, .mouthSmileRight, $0) }
        let stretch = { sides(.mouthStretchLeft, .mouthStretchRight, $0) }
        let parts: [(YapLipFeature, Double)]
        switch self {
        case .bilabial:
            parts = [(.jawOpen, 0.05), (.mouthClose, 0.3), (.mouthRollLower, 0.32), (.mouthRollUpper, 0.32)] + press(0.45)
        case .labiodental:
            parts = [(.jawOpen, 0.09), (.mouthRollLower, 0.6), (.mouthShrugUpper, 0.28)] + stretch(0.12)
        case .dental:
            parts = [(.jawOpen, 0.17), (.tongueOut, 0.4)] + stretch(0.15)
        case .alveolar:
            parts = [(.jawOpen, 0.2), (.mouthShrugUpper, 0.1)] + stretch(0.12)
        case .sibilant:
            parts = [(.jawOpen, 0.06), (.jawForward, 0.08)] + stretch(0.34) + smile(0.16)
        case .postalveolar:
            parts = [(.jawOpen, 0.14), (.jawForward, 0.14), (.mouthFunnel, 0.6), (.mouthPucker, 0.18)]
        case .velar:
            parts = [(.jawOpen, 0.3)] + stretch(0.04)
        case .rounded:
            parts = [(.jawOpen, 0.16), (.mouthFunnel, 0.28), (.mouthPucker, 0.7)]
        case .open:
            parts = [(.jawOpen, 0.68)] + stretch(0.12)
        case .spread:
            parts = [(.jawOpen, 0.2)] + smile(0.42) + stretch(0.34)
        case .central:
            parts = [(.jawOpen, 0.4), (.mouthFunnel, 0.16)]
        case .neutral:
            parts = []
        }
        return YapLipFeatureVector(Dictionary(parts, uniquingKeysWith: { $1 })).values
    }
}

/// One viseme of a phrase, and for how long it is held.
public struct YapLipVisemeSegment: Equatable, Sendable {
    public var viseme: YapLipViseme
    public var duration: TimeInterval

    public init(_ viseme: YapLipViseme, _ duration: TimeInterval) {
        self.viseme = viseme
        self.duration = duration
    }
}

// MARK: - From Spelling to Lips

/// Turns any English phrase into the visemes it is said with: a short list of words that are
/// not said as they are spelled, and spelling rules for all the others.
public enum YapLipLexicon {
    static let vowelSeconds: TimeInterval = 0.12
    static let consonantSeconds: TimeInterval = 0.075

    /// The visemes of `phrase`, one after the other, with neighbours of a kind run together.
    /// Words are too: nobody stops between them.
    public static func visemes(for phrase: String) -> [YapLipVisemeSegment] {
        var result: [YapLipVisemeSegment] = []
        for phoneme in words(in: phrase).flatMap(phonemes(for:)) {
            for segment in segments(for: phoneme) {
                if let last = result.last, last.viseme == segment.viseme {
                    // "Good dog": one D, held a little longer.
                    result[result.count - 1].duration += segment.duration * 0.4
                } else {
                    result.append(segment)
                }
            }
        }
        return result
    }

    /// Lower-case words, with numbers written out: "5pm" is "five", "pm".
    static func words(in phrase: String) -> [String] {
        let speller = NumberFormatter()
        speller.locale = Locale(identifier: "en_US")
        speller.numberStyle = .spellOut
        var words: [String] = []
        var word = ""
        func finish() {
            if let number = Int(word), let spelled = speller.string(from: NSNumber(value: number)) {
                words += spelled.split(whereSeparator: { !$0.isLetter }).map(String.init)
            } else if word.contains(where: \.isLetter) {
                words.append(word)
            }
            word = ""
        }
        let plain = phrase.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
        for character in plain.replacingOccurrences(of: "’", with: "'") {
            let isDigit = character.isASCII && character.isNumber
            guard isDigit || (character.isASCII && character.isLetter) || character == "'" else {
                finish()
                continue
            }
            if let last = word.last, last != "'", character != "'", (last.isNumber) != isDigit { finish() }
            word.append(character)
        }
        finish()
        return words
    }

    /// ARPAbet, without stress.
    static func phonemes(for word: String) -> [String] {
        if let known = exceptions[word] { return known }
        let letters = word.filter { $0 != "'" }
        if let known = exceptions[letters] { return known }
        // "pm", "tv": no vowel to say it with, so it is spelled out.
        if letters.count <= 4, !letters.contains(where: { "aeiouy".contains($0) }) {
            return letters.flatMap { letterNames[$0] ?? [] }
        }
        // "calls", "minutes": a known word with an ending.
        if letters.count > 3, letters.hasSuffix("s"), let stem = exceptions[String(letters.dropLast())] {
            return stem + ["Z"]
        }
        return spelled(Array(letters))
    }

    // MARK: Spelling rules

    private static let rules: [(String, [String])] = [
        ("eigh", ["EY"]), ("ough", ["AO"]), ("augh", ["AO"]), ("tion", ["SH", "AH", "N"]), ("sion", ["ZH", "AH", "N"]),
        ("tch", ["CH"]), ("igh", ["AY"]), ("dge", ["JH"]), ("sch", ["S", "K"]), ("ear", ["IY", "R"]), ("eer", ["IY", "R"]),
        ("air", ["EH", "R"]), ("oor", ["AO", "R"]), ("our", ["AW", "ER"]), ("ing", ["IH", "NG"]),
        ("ch", ["CH"]), ("sh", ["SH"]), ("th", ["TH"]), ("ph", ["F"]), ("wh", ["W"]), ("ck", ["K"]), ("ng", ["NG"]),
        ("qu", ["K", "W"]), ("gh", []), ("ee", ["IY"]), ("ea", ["IY"]), ("ai", ["EY"]), ("ay", ["EY"]), ("oa", ["OW"]),
        ("oo", ["UW"]), ("ou", ["AW"]), ("ow", ["OW"]), ("oi", ["OY"]), ("oy", ["OY"]), ("au", ["AO"]), ("aw", ["AO"]),
        ("ew", ["UW"]), ("ue", ["UW"]), ("ie", ["IY"]), ("ei", ["IY"]), ("ey", ["IY"]), ("ar", ["AA", "R"]),
        ("er", ["ER"]), ("ir", ["ER"]), ("or", ["AO", "R"]), ("ur", ["ER"])
    ]
    private static let single: [Character: [String]] = [
        "a": ["AE"], "b": ["B"], "c": ["K"], "d": ["D"], "e": ["EH"], "f": ["F"], "g": ["G"], "h": ["HH"], "i": ["IH"],
        "j": ["JH"], "k": ["K"], "l": ["L"], "m": ["M"], "n": ["N"], "o": ["AA"], "p": ["P"], "q": ["K"], "r": ["R"],
        "s": ["S"], "t": ["T"], "u": ["AH"], "v": ["V"], "w": ["W"], "x": ["K", "S"], "y": ["IY"], "z": ["Z"]
    ]
    private static let long: [Character: String] = ["a": "EY", "e": "IY", "i": "AY", "o": "OW", "u": "UW", "y": "AY"]
    private static let letterNames: [Character: [String]] = [
        "b": ["B", "IY"], "c": ["S", "IY"], "d": ["D", "IY"], "f": ["EH", "F"], "g": ["JH", "IY"], "h": ["EY", "CH"],
        "j": ["JH", "EY"], "k": ["K", "EY"], "l": ["EH", "L"], "m": ["EH", "M"], "n": ["EH", "N"], "p": ["P", "IY"],
        "q": ["K", "Y", "UW"], "r": ["AA", "R"], "s": ["EH", "S"], "t": ["T", "IY"], "v": ["V", "IY"],
        "w": ["D", "AH", "B", "AH", "L", "Y", "UW"], "x": ["EH", "K", "S"], "z": ["Z", "IY"]
    ]

    private static func spelled(_ letters: [Character]) -> [String] {
        var result: [String] = []
        var index = 0
        func isVowel(_ at: Int) -> Bool { letters.indices.contains(at) && "aeiouy".contains(letters[at]) }
        while index < letters.count {
            let letter = letters[index]
            let rest = String(letters[index...])
            if index == 0, ["kn", "wr", "gn", "ps"].contains(where: rest.hasPrefix) {
                index += 1
                continue
            }
            // "hopped": twice the letter, once the sound.
            if index > 0, letters[index - 1] == letter, !isVowel(index) {
                index += 1
                continue
            }
            if let rule = rules.first(where: { rest.hasPrefix($0.0) }) {
                result += rule.1
                index += rule.0.count
                continue
            }
            let isLast = index == letters.count - 1
            if letter == "e", isLast, result.count > 1 { break }
            if letter == "y", index == 0 {
                result.append("Y")
            } else if letter == "y", isLast, letters.count <= 3 {
                result.append("AY")
            } else if let name = long[letter], letter != "y" || !isLast, !isVowel(index + 1),
                      index + 2 == letters.count - 1, letters[index + 2] == "e", !"xw".contains(letters[index + 1]) {
                // "late", "time": the E at the end is silent and makes this one long.
                result.append(name)
            } else if isLast, letter == "o" {
                result.append("OW")
            } else if letter == "c", index + 1 < letters.count, "eiy".contains(letters[index + 1]) {
                result.append("S")
            } else if letter == "g", index + 1 < letters.count, "eiy".contains(letters[index + 1]), index > 0 {
                result.append("JH")
            } else {
                result += single[letter] ?? []
            }
            index += 1
        }
        return result
    }

    // MARK: Sounds on the lips

    static func segments(for phoneme: String) -> [YapLipVisemeSegment] {
        let v = vowelSeconds, c = consonantSeconds
        switch phoneme {
        case "P", "B", "M": return [.init(.bilabial, c)]
        case "F", "V": return [.init(.labiodental, c)]
        case "TH", "DH": return [.init(.dental, c)]
        case "T", "D", "N", "L": return [.init(.alveolar, c)]
        case "S", "Z": return [.init(.sibilant, c)]
        case "SH", "ZH", "CH", "JH": return [.init(.postalveolar, c * 1.2)]
        case "K", "G", "NG": return [.init(.velar, c)]
        case "W": return [.init(.rounded, c)]
        case "Y": return [.init(.spread, c)]
        case "R": return [.init(.central, c)]
        case "UW", "UH", "OW", "AO": return [.init(.rounded, v)]
        case "AA", "AE": return [.init(.open, v)]
        case "IY", "IH", "EH", "EY": return [.init(.spread, v)]
        case "AH", "ER": return [.init(.central, v)]
        // Two in one: the mouth moves from the first to the second.
        case "AY": return [.init(.open, v * 0.8), .init(.spread, v * 0.5)]
        case "AW": return [.init(.open, v * 0.8), .init(.rounded, v * 0.5)]
        case "OY": return [.init(.rounded, v * 0.7), .init(.spread, v * 0.6)]
        // HH is a breath: the lips are already on the vowel after it.
        default: return []
        }
    }

    /// Common words the rules get wrong.
    private static let exceptions: [String: [String]] = {
        let table = """
        a AH|about AH B AW T|again AH G EH N|agree AH G R IY|all AO L|almost AO L M OW S T|already AO L R EH D IY|\
        am AE M|and AH N D|any EH N IY|are AA R|away AH W EY|back B AE K|be B IY|because B IH K AH Z|been B IH N|\
        before B IH F AO R|both B OW TH|busy B IH Z IY|buy B AY|by B AY|call K AO L|calling K AO L IH NG|can K AE N|\
        cant K AE N T|coffee K AO F IY|come K AH M|coming K AH M IH NG|could K UH D|dinner D IH N ER|do D UW|does D AH Z|\
        done D AH N|dont D OW N T|down D AW N|driving D R AY V IH NG|early ER L IY|eight EY T|email IY M EY L|every EH V R IY|\
        everyone EH V R IY W AH N|eyes AY Z|few F Y UW|finished F IH N IH SH T|five F AY V|for F AO R|four F AO R|friend F R EH N D|\
        from F R AH M|give G IH V|go G OW|going G OW IH NG|good G UH D|great G R EY T|has HH AE Z|have HH AE V|having HH AE V IH NG|\
        he HH IY|hear HH IY R|hello HH EH L OW|help HH EH L P|here HH IY R|hi HH AY|hold HH OW L D|home HH OW M|how HH AW|\
        i AY|id AY D|idea AY D IY AH|ill AY L|im AY M|is IH Z|it IH T|its IH T S|ive AY V|just JH AH S T|know N OW|later L EY T ER|\
        leaving L IY V IH NG|let L EH T|library L AY B R EH R IY|listen L IH S AH N|little L IH T AH L|live L IH V|look L UH K|\
        looking L UH K IH NG|love L AH V|making M EY K IH NG|many M EH N IY|maybe M EY B IY|me M IY|meeting M IY T IH NG|\
        message M EH S IH JH|minute M IH N AH T|moment M OW M AH N T|money M AH N IY|morning M AO R N IH NG|move M UW V|my M AY|\
        necessary N EH S AH S EH R IY|need N IY D|no N OW|nobody N OW B AA D IY|not N AA T|now N AW|of AH V|office AO F IH S|\
        oh OW|ok OW K EY|okay OW K EY|on AA N|one W AH N|only OW N L IY|open OW P AH N|or AO R|other AH DH ER|over OW V ER|\
        people P IY P AH L|perfect P ER F IH K T|phone F OW N|please P L IY Z|pretty P R IH T IY|put P UH T|question K W EH S CH AH N|\
        quiet K W AY AH T|quick K W IH K|read R IY D|ready R EH D IY|really R IY L IY|right R AY T|running R AH N IH NG|said S EH D|\
        say S EY|says S EH Z|see S IY|she SH IY|should SH UH D|some S AH M|someone S AH M W AH N|something S AH M TH IH NG|\
        soon S UW N|sorry S AA R IY|sound S AW N D|speak S P IY K|start S T AA R T|sure SH UH R|take T EY K|taxi T AE K S IY|\
        talk T AO K|talking T AO K IH NG|text T EH K S T|thank TH AE NG K|thanks TH AE NG K S|that DH AE T|thats DH AE T S|the DH AH|\
        their DH EH R|them DH EH M|then DH EH N|there DH EH R|theyre DH EH R|these DH IY Z|they DH EY|thing TH IH NG|think TH IH NG K|\
        this DH IH S|those DH OW Z|three TH R IY|through TH R UW|to T UW|today T UH D EY|together T AH G EH DH ER|tomorrow T AH M AA R OW|\
        tonight T AH N AY T|too T UW|two T UW|very V EH R IY|vegetables V EH JH T AH B AH L Z|wait W EY T|walk W AO K|want W AA N T|\
        was W AH Z|watch W AA CH|water W AO T ER|we W IY|well W EH L|were W ER|what W AH T|whats W AH T S|where W EH R|who HH UW|\
        whole HH OW L|will W IH L|with W IH TH|wont W OW N T|work W ER K|working W ER K IH NG|would W UH D|yeah Y AE|yes Y EH S|\
        you Y UW|your Y AO R|youre Y AO R|yours Y AO R Z|zero Z IY R OW
        """
        var result: [String: [String]] = [:]
        for entry in table.split(separator: "|") {
            let parts = entry.split(whereSeparator: \.isWhitespace).map(String.init)
            if let word = parts.first { result[word] = Array(parts.dropFirst()) }
        }
        return result
    }()
}

// MARK: - The Phrases

/// The sentences that can be read. Lips alone do not say enough to spell with, so what is
/// read is always one of these, one of the user's own, or one they recorded.
public enum YapLipPhraseBank {
    public static let builtIn = [
        // Quick replies
        "Yes please", "No thanks", "Sounds good", "Sounds good, see you then", "Thank you so much", "You're welcome",
        "I agree", "I don't think so", "Maybe later", "That works for me", "Let me check", "I'm not sure", "Good idea",
        "Of course", "No problem", "I'm sorry", "Congratulations", "Good morning", "Good night", "I love you",
        // On the way
        "On my way", "I'm almost there", "Running a few minutes late", "Give me five minutes", "I just left",
        "I'm outside", "Where are you", "What time works for you", "Pick me up at the station", "I'm on the train",
        "Save me a seat", "Wait for me", "I'll be home soon", "Have a safe trip",
        // Meetings
        "I am in a meeting", "Can we talk after this", "Call me later", "I'll call you back", "I can't talk right now",
        "Can you send me the file", "Let's move on", "Can you repeat that", "I have a question",
        "Let's schedule a follow up", "I'll send it today", "Please mute your microphone", "Can you hear me",
        "The meeting is running over", "Let's take a break",
        // Quiet rooms
        "Please be quiet", "Can you help me", "I need some water", "I'm at the library", "The baby is sleeping",
        "I'm at the doctor", "Text me instead", "Is this seat taken", "What did they say", "Turn it down please",
        "Let's get out of here", "I'm hungry", "Do you want coffee"
    ]

    static let maximumWords = 12
    static let maximumCharacters = 80
    static let maximumOwn = 60

    /// The built-in phrases and the user's own, each once. Whole messages are left out: past
    /// a dozen words nobody says a line the same way twice.
    public static func phrases(own: [String] = []) -> [String] {
        var seen = Set(builtIn.map(key))
        var result = builtIn
        for text in own where result.count < builtIn.count + maximumOwn {
            let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isReadable(phrase), seen.insert(key(phrase)).inserted else { continue }
            result.append(phrase)
        }
        return result
    }

    /// Short enough to match, and English enough to know the look of.
    public static func isReadable(_ phrase: String) -> Bool {
        guard phrase.count <= maximumCharacters, !phrase.contains(where: \.isNewline) else { return false }
        let words = YapLipLexicon.words(in: phrase)
        return !words.isEmpty && words.count <= maximumWords && YapLipLexicon.visemes(for: phrase).count >= 3
    }

    /// The same words are the same phrase, whatever the case and the commas.
    static func key(_ phrase: String) -> String {
        YapLipLexicon.words(in: phrase).joined(separator: " ").replacingOccurrences(of: "'", with: "")
    }
}

// MARK: - Classifying

/// Says how much each frame looks like each viseme.
public struct YapLipVisemeClassifier: Equatable, Sendable {
    public let engine: YapLipEngineKind
    /// One mouth per viseme. The usual ones, until calibrating has shown the user's.
    private(set) var shapes: [[Double]]
    private let weights: [Double]

    /// How far a mouth may be from a shape and still be taken for it.
    private static let tolerance = 0.2
    /// How much of the frame before stays in each frame. A mouth does not jump.
    private static let smoothing = 0.35

    public init(engine: YapLipEngineKind) {
        self.engine = engine
        shapes = YapLipViseme.allCases.map(\.shape)
        weights = YapLipFeature.weights(for: engine)
    }

    /// Twelve shares that add up to 1, in `YapLipViseme`'s order.
    public func distribution(of features: YapLipFeatureVector) -> [Double] {
        distribution(ofValues: features.values)
    }

    func distribution(ofValues values: [Double]) -> [Double] {
        let distances = shapes.map { shape in
            var sum = 0.0
            for index in values.indices {
                let difference = values[index] - shape[index]
                sum += weights[index] * difference * difference
            }
            return sum
        }
        // Against the nearest, so that a mouth far from all of them still adds up to 1.
        let nearest = distances.min() ?? 0
        let shares = distances.map { exp(-($0 - nearest) / (2 * Self.tolerance * Self.tolerance)) }
        let total = shares.reduce(0, +)
        return shares.map { $0 / total }
    }

    /// One distribution per frame, smoothed over time.
    public func distributions(of frames: [YapLipFeatureFrame]) -> [[Double]] {
        distributions(ofValues: frames.map(\.features.values))
    }

    func distributions(ofValues rows: [[Double]]) -> [[Double]] {
        let raw = rows.map(distribution(ofValues:))
        guard raw.count > 2 else { return raw }
        // Both ways, so that smoothing does not push the mouth later than it was.
        func pass(_ rows: [[Double]]) -> [[Double]] {
            var result = rows
            for index in rows.indices.dropFirst() {
                for viseme in rows[index].indices {
                    result[index][viseme] =
                        Self.smoothing * result[index - 1][viseme] + (1 - Self.smoothing) * rows[index][viseme]
                }
            }
            return result
        }
        return Array(pass(Array(pass(raw).reversed())).reversed())
    }

    /// The likeliest viseme of a frame.
    public func viseme(of features: YapLipFeatureVector) -> YapLipViseme {
        Self.likeliest(distribution(of: features))
    }

    static func likeliest(_ distribution: [Double]) -> YapLipViseme {
        let best = distribution.indices.max { distribution[$0] < distribution[$1] } ?? YapLipViseme.neutral.rawValue
        return YapLipViseme(rawValue: best) ?? .neutral
    }

    /// How a phrase would look, worked out from its spelling: `rate` rows a second, starting
    /// and ending with the mouth at rest.
    func trajectory(for phrase: String, rate: Double = 60) -> (rows: [[Double]], visemes: [YapLipViseme], duration: TimeInterval) {
        let rest = YapLipVisemeSegment(.neutral, 0.1)
        let segments = [rest] + YapLipLexicon.visemes(for: phrase) + [rest]
        let labels = segments.flatMap { segment in
            Array(repeating: segment.viseme, count: max(Int((segment.duration * rate).rounded()), 1))
        }
        // The lips are on their way to the next sound before this one is over.
        let reach = max(Int(0.05 * rate), 1)
        let kernel = (-reach * 2...reach * 2).map { exp(-0.5 * pow(Double($0) / Double(reach), 2)) }
        let rows = labels.indices.map { index -> [Double] in
            var row = [Double](repeating: 0, count: YapLipFeature.count)
            var total = 0.0
            for (offset, weight) in zip(-reach * 2...reach * 2, kernel) {
                let shape = shapes[labels[min(max(index + offset, 0), labels.count - 1)].rawValue]
                total += weight
                for feature in row.indices { row[feature] += weight * shape[feature] }
            }
            return row.map { $0 / total }
        }
        return (rows, labels, Double(labels.count) / rate)
    }

    /// This classifier with its shapes moved towards the user's, by how far theirs were from
    /// what was expected while they calibrated. A viseme seen only for a moment is moved only a
    /// little.
    func adapted(by habits: [YapLipViseme: (sum: [Double], count: Double)]) -> YapLipVisemeClassifier {
        var result = self
        /// It takes this many frames to be believed by half.
        let doubt = 12.0
        for (viseme, seen) in habits where viseme != .neutral {
            result.shapes[viseme.rawValue] = zip(shapes[viseme.rawValue], seen.sum).map {
                min(max($0 + $1 / (doubt + seen.count), 0), 1)
            }
        }
        return result
    }
}

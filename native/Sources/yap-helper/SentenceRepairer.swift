import CoreML
import Foundation

/// Fast (~2 ms on Apple Silicon) cross-encoder Core ML classifier (`YapRepair-22M`) that detects
/// uncued sentence-level self-corrections where a speaker abandons a short first sentence and
/// immediately restates/refines it without saying "scratch that" (e.g.
/// "Can you run auto update? Can you create an auto-update thing..." -> drops S1 atomically).
///
/// Zero overhead on single-sentence dictations: only runs when a paragraph contains an adjacent
/// candidate pair `(S1, S2)` with `2 <= words(S1) <= 10` and `words(S2) >= words(S1)`.
final class SentenceRepairer: @unchecked Sendable {
    static var bundledDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("yap-repair-22m-coreml", isDirectory: true)
    }
    static let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/yap-repair-22m-coreml", isDirectory: true)

    static let shared = SentenceRepairer()

    private let lock = NSLock()
    private var model: MLModel?
    private var vocab: [String: Int32] = [:]
    private var clsID: Int32 = 101
    private var sepID: Int32 = 102
    private var unkID: Int32 = 100
    private var loaded = false
    private var loadFailed = false

    private let maxLength = 128
    /// High-precision threshold so legitimate two-step instructions are never dropped.
    var dropProbThreshold: Float = 0.85

    private static let emphaticOpeners: Set<String> = [
        "wait", "really", "seriously", "no", "yes", "yeah", "hey", "oh", "wow", "please", "never", "stop", "hold",
    ]
    private static let additiveOrContrastWords: Set<String> = [
        "also", "too", "instead", "either", "separately", "plus", "next", "then",
        "and", "or", "but", "so", "second", "third", "finally",
    ]

    var isAvailable: Bool {
        activeDirectory != nil
    }

    private static func hasValidModel(in dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("YapRepair.mlmodelc").path)
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent("vocab.txt").path)
    }

    private var activeDirectory: URL? {
        if let bundled = Self.bundledDirectory, Self.hasValidModel(in: bundled) {
            return bundled
        }
        if Self.hasValidModel(in: Self.cacheDirectory) {
            return Self.cacheDirectory
        }
        return nil
    }

    /// Loads the model and runs one throwaway prediction, so the first real take does not pay
    /// for Core ML's first-prediction setup.
    func warmUp() {
        autoreleasepool {
            if ensureLoaded() { _ = repair("Open the settings tab. Open the history tab.") }
        }
    }

    /// Evaluates candidate consecutive sentence pairs within each paragraph and atomically drops
    /// uncued false-start sentences when `P(drop) >= dropProbThreshold`.
    func repair(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, ensureLoaded(), let model else { return text }

        if trimmed.contains("\n") {
            return trimmed
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    let s = String(line)
                    return s.trimmingCharacters(in: .whitespaces).isEmpty ? s : repairParagraph(s, model: model)
                }
                .joined(separator: "\n")
        }
        return repairParagraph(trimmed, model: model)
    }

    private func repairParagraph(_ paragraph: String, model: MLModel) -> String {
        var current = paragraph
        // Loop up to 4 passes so 3-attempt uncued chains (A -> B -> C) collapse cleanly to C.
        for _ in 0..<4 {
            let sentences = splitSentences(current)
            guard sentences.count >= 2 else { break }

            var drop = [Bool](repeating: false, count: sentences.count)
            for i in 0..<(sentences.count - 1) {
                let s1 = sentences[i]
                let s2 = sentences[i + 1]
                guard isCandidatePair(s1, s2) else { continue }
                let prob = predictDropProbability(s1: s1, s2: s2, model: model)
                if prob >= dropProbThreshold {
                    drop[i] = true
                }
            }

            guard drop.contains(true) else { break }
            var kept: [String] = []
            kept.reserveCapacity(sentences.count)
            for (idx, s) in sentences.enumerated() where !drop[idx] {
                kept.append(s)
            }
            guard !kept.isEmpty else { break }
            current = kept.joined(separator: " ")
        }
        return current
    }

    private func splitSentences(_ text: String) -> [String] {
        var result: [String] = []
        var start = text.startIndex
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ".!?".contains(ch) {
                var end = text.index(after: i)
                while end < text.endIndex && "\"')]".contains(text[end]) {
                    end = text.index(after: end)
                }
                if end == text.endIndex || text[end].isWhitespace {
                    let seg = text[start..<end].trimmingCharacters(in: .whitespaces)
                    if !seg.isEmpty { result.append(seg) }
                    while end < text.endIndex && text[end].isWhitespace {
                        end = text.index(after: end)
                    }
                    start = end
                    i = end
                    continue
                }
            }
            i = text.index(after: i)
        }
        if start < text.endIndex {
            let tail = text[start..<text.endIndex].trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty { result.append(tail) }
        }
        return result
    }

    private func isCandidatePair(_ s1: String, _ s2: String) -> Bool {
        let w1 = words(in: s1)
        let w2 = words(in: s2)
        guard (2...10).contains(w1.count), w2.count >= w1.count, w2.count <= 60 else { return false }
        if w1.count <= 2, let first = w1.first, Self.emphaticOpeners.contains(first) { return false }
        // Guard against explicit multi-step additive/contrastive markers in S2.
        if let first2 = w2.first, Self.additiveOrContrastWords.contains(first2) { return false }
        if w2.prefix(4).contains(where: { ["also", "then", "next", "separately"].contains($0) }) { return false }
        if let last2 = w2.last, ["too", "instead", "either"].contains(last2) { return false }
        if w2.count >= 2 && w2.suffix(2) == ["as", "well"] { return false }
        // Guard against dropping an overview/summary sentence followed by an elaboration/enumeration
        // ("I have been to Scotland twice. I have been to Edinburgh once, and I have been to Glasgow once.").
        let summaryQuantifiers: Set<String> = ["twice", "both", "several", "multiple", "many", "few", "two", "three", "four", "five"]
        let elaborationMarkers: Set<String> = ["once", "first", "second", "one", "another", "other"]
        if w1.contains(where: { summaryQuantifiers.contains($0) }),
            w2.contains("and") || w2.contains(where: { elaborationMarkers.contains($0) })
        {
            return false
        }
        // Guard against dropping a sentence that introduces a unique number or non-initial proper noun
        // missing from S2 unless S1 and S2 share an opening prefix (genuine slot repair).
        let raw1 = s1.split(whereSeparator: { $0.isWhitespace }).map { String($0).trimmingCharacters(in: .punctuationCharacters) }
        let w2Set = Set(w2)
        let sharesOpeningPrefix = w1.count >= 2 && w2.count >= 2 && w1[0] == w2[0] && w1[1] == w2[1]
        if !sharesOpeningPrefix {
            for (idx, tok) in raw1.enumerated() where !tok.isEmpty {
                let low = tok.lowercased().replacingOccurrences(of: "’", with: "'")
                let isPronounI = low == "i" || low.hasPrefix("i'")
                let isMidProper = idx > 0 && tok.first?.isUppercase == true && tok.count >= 3 && !isPronounI
                let hasDigit = tok.contains(where: \.isNumber)
                if (isMidProper || hasDigit) && !w2Set.contains(low) {
                    return false
                }
            }
        }
        return true
    }

    private func words(in s: String) -> [String] {
        s.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
    }

    private func predictDropProbability(s1: String, s2: String, model: MLModel) -> Float {
        let t1 = tokenize(s1)
        let t2 = tokenize(s2)
        // [CLS] t1 [SEP] t2 [SEP], budgeted to maxLength
        let maxPair = maxLength - 3
        let budget1 = min(t1.count, max(8, maxPair / 3))
        let slice1 = Array(t1.prefix(budget1))
        let slice2 = Array(t2.prefix(max(1, maxPair - slice1.count)))

        let inputIDs: [Int32] = [clsID] + slice1 + [sepID] + slice2 + [sepID]
        let tokenTypeIDs: [Int32] = [Int32](repeating: 0, count: 1 + slice1.count + 1)
            + [Int32](repeating: 1, count: slice2.count + 1)
        let seqLen = inputIDs.count
        guard seqLen >= 4, seqLen <= maxLength else { return 0 }

        return autoreleasepool {
            guard
                let idsArr = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                let maskArr = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                let ttiArr = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                let posArr = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32)
            else { return 0 }

            let idsPtr = idsArr.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            let maskPtr = maskArr.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            let ttiPtr = ttiArr.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            let posPtr = posArr.dataPointer.bindMemory(to: Int32.self, capacity: seqLen)
            for i in 0..<seqLen {
                idsPtr[i] = inputIDs[i]
                maskPtr[i] = 1
                ttiPtr[i] = tokenTypeIDs[i]
                posPtr[i] = Int32(i)
            }

            guard
                let provider = try? MLDictionaryFeatureProvider(dictionary: [
                    "input_ids": MLFeatureValue(multiArray: idsArr),
                    "attention_mask": MLFeatureValue(multiArray: maskArr),
                    "token_type_ids": MLFeatureValue(multiArray: ttiArr),
                    "position_ids": MLFeatureValue(multiArray: posArr),
                ]),
                let out = try? model.prediction(from: provider),
                let logits = out.featureValue(for: "logits")?.multiArrayValue,
                logits.count >= 2
            else { return 0 }

            let l0 = scalarValue(in: logits, at: 0)
            let l1 = scalarValue(in: logits, at: 1)
            let m = max(l0, l1)
            let e0 = exp(l0 - m)
            let e1 = exp(l1 - m)
            return e1 / (e0 + e1)
        }
    }

    private func scalarValue(in array: MLMultiArray, at index: Int) -> Float {
        switch array.dataType {
        case .float16:
            return Float(array.dataPointer.bindMemory(to: Float16.self, capacity: index + 1)[index])
        case .float32:
            return array.dataPointer.bindMemory(to: Float.self, capacity: index + 1)[index]
        default:
            return array[index].floatValue
        }
    }

    // MARK: - Loading & BERT Uncased WordPiece Tokenizer

    private func ensureLoaded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if loaded && model != nil { return true }
        if loadFailed { return false }

        guard let dir = activeDirectory else { return false }
        let modelURL = dir.appendingPathComponent("YapRepair.mlmodelc")
        let vocabURL = dir.appendingPathComponent("vocab.txt")
        guard let vocabText = try? String(contentsOf: vocabURL, encoding: .utf8) else {
            loadFailed = true
            return false
        }

        var map: [String: Int32] = [:]
        map.reserveCapacity(32_000)
        for (idx, line) in vocabText.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let tok = String(line).trimmingCharacters(in: .newlines)
            if !tok.isEmpty { map[tok] = Int32(idx) }
        }
        guard !map.isEmpty else {
            loadFailed = true
            return false
        }

        let cfg = MLModelConfiguration()
        // Runs in <1 ms on Apple Silicon CPU/AMX with zero ANE contention against streaming ASR.
        #if arch(arm64)
        cfg.computeUnits = .cpuOnly
        #else
        cfg.computeUnits = .cpuAndNeuralEngine
        #endif
        guard let loadedModel = try? MLModel(contentsOf: modelURL, configuration: cfg) else {
            loadFailed = true
            Log.info("SentenceRepairer: failed to load YapRepair.mlmodelc; disabling for this session")
            return false
        }

        vocab = map
        clsID = map["[CLS]"] ?? 101
        sepID = map["[SEP]"] ?? 102
        unkID = map["[UNK]"] ?? 100
        model = loadedModel
        loaded = true
        Log.info("Loaded YapRepair-22M Core ML model (\(vocab.count) vocab) from \(dir.lastPathComponent)")
        return true
    }

    private func tokenize(_ text: String) -> [Int32] {
        // Basic uncased BERT tokenization: lowercase, split punctuation into standalone tokens, then WordPiece.
        var basic: [String] = []
        var cur = ""
        for ch in text.lowercased() {
            if ch.isWhitespace {
                if !cur.isEmpty { basic.append(cur); cur = "" }
            } else if ch.isPunctuation || ch.isSymbol {
                if !cur.isEmpty { basic.append(cur); cur = "" }
                basic.append(String(ch))
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { basic.append(cur) }

        var out: [Int32] = []
        for token in basic {
            out.append(contentsOf: wordPiece(token))
        }
        return out
    }

    private func wordPiece(_ token: String) -> [Int32] {
        if let id = vocab[token] { return [id] }
        let chars = Array(token)
        guard chars.count <= 60 else { return [unkID] }
        var pieces: [Int32] = []
        var start = 0
        while start < chars.count {
            var end = chars.count
            var matched: Int32?
            while start < end {
                let slice = String(chars[start..<end])
                let candidate = start == 0 ? slice : "##" + slice
                if let id = vocab[candidate] {
                    matched = id
                    break
                }
                end -= 1
            }
            if let id = matched {
                pieces.append(id)
                start = end
            } else {
                return [unkID]
            }
        }
        return pieces
    }
}

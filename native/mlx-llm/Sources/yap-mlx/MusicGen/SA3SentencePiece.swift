import Foundation
import MLX
import YapMLXCore

/// MLX bridge helpers for `SA3SentencePieceTokenizer` (the pure-Swift protobuf reader and BPE
/// encoder live in `YapMLXCore` so `swift test` can unit-test them without Metal).
extension SA3SentencePieceTokenizer {
    /// Parses T5Gemma's embedded `TOKENIZER_MODEL` uint8 tensor directly into a tokenizer.
    static func fromEmbeddedTensor(_ tensor: MLXArray) throws -> SA3SentencePieceTokenizer {
        do {
            let bytes = tensor.asType(.uint8).asArray(UInt8.self)
            let model = try SA3SentencePieceModel(data: Data(bytes))
            return SA3SentencePieceTokenizer(model: model)
        } catch {
            throw SA3Error.tokenizerLoadFailed("\(error)")
        }
    }

    /// Tokenizes a prompt into padded/truncated `(ids: [1, maxLen] Int32, mask: [1, maxLen] Int32)`.
    func tokenizeToMLX(_ prompt: String, maxLen: Int = T5GemmaDims.maxPromptTokens) -> (ids: MLXArray, mask: MLXArray) {
        let raw = encodeAsIds(prompt)
        let toks = raw.prefix(maxLen).map { Int32($0) }
        var ids = [Int32](repeating: T5GemmaDims.padTokenId, count: maxLen)
        var mask = [Int32](repeating: 0, count: maxLen)
        for (i, token) in toks.enumerated() {
            ids[i] = token
            mask[i] = 1
        }
        return (MLXArray(ids, [1, maxLen]), MLXArray(mask, [1, maxLen]))
    }
}

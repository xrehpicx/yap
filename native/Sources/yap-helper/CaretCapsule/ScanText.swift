import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Reads lines of text out of a camera frame, on this Mac.
enum ScanText {
    struct Found: Equatable, Sendable {
        var text: String
        var confidence: Float
        /// Vision's own coordinates: 0 to 1, from the bottom left.
        var box: CGRect
    }

    static let maxLines = 40
    private static let minimumConfidence: Float = 0.4

    static func recognize(_ frame: CVPixelBuffer) throws -> [String] {
        try recognize(VNImageRequestHandler(cvPixelBuffer: frame, options: [:]))
    }

    static func recognize(_ image: CGImage) throws -> [String] {
        try recognize(VNImageRequestHandler(cgImage: image, options: [:]))
    }

    private static func recognize(_ handler: VNImageRequestHandler) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try handler.perform([request])
        return lines((request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map {
                Found(text: $0.string, confidence: $0.confidence, box: observation.boundingBox)
            }
        })
    }

    /// What was read, from the top of the page down and left to right within a row. Guesses and
    /// stray marks are left out.
    static func lines(_ found: [Found]) -> [String] {
        let read = found.compactMap { item -> Found? in
            let text = item.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard item.confidence >= minimumConfidence, text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return Found(text: text, confidence: item.confidence, box: item.box)
        }
        var rows: [[Found]] = []
        for item in read.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let first = rows.last?.first,
               abs(first.box.midY - item.box.midY) < min(first.box.height, item.box.height) / 2 {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return Array(rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }.map(\.text).prefix(maxLines))
    }
}

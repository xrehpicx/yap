import CryptoKit
import Foundation

// This file and `YapPlaceResolver.swift` are the only ones in Trace that may know a position, and
// only in a local: `YapTraceExtensionLeakTests` looks for the words everywhere else. The Mac has
// this same file.

/// What a place is recognised by: which square of about 150 metres it is in, and the eight around
/// that, each written only as an HMAC under a key that never leaves this device's Keychain.
///
/// Without the key a token says nothing. With both, somebody could try every square there is, so
/// this keeps a copied file from saying where anyone lives. It is no defence against whoever has
/// the unlocked device in their hands.
public enum YapPlaceAnchor {
    /// How many tokens a place has: its own square first.
    public static let count = 9

    /// Nil for what is not a position.
    public static func tokens(latitude: Double, longitude: Double, key: SymmetricKey) -> [String]? {
        guard let cells = cells(latitude: latitude, longitude: longitude) else { return nil }
        return cells.map { cell in
            HMAC<SHA256>.authenticationCode(for: Data("yap.trace.cell.v1/\(cell)".utf8), using: key)
                .prefix(16).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// The place `tokens` are at. The one named in this very square comes before one next to it.
    public static func match(_ tokens: [String], in anchors: [String: [String]]) -> String? {
        guard let here = tokens.first else { return nil }
        let near = anchors.filter { $0.value.contains(here) }.sorted { $0.key < $1.key }
        return (near.first { $0.value.first == here } ?? near.first)?.key
    }

    /// The geohash of seven characters, and its neighbours'.
    static func cells(latitude: Double, longitude: Double) -> [String]? {
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        let columns = 1 << 18, rows = 1 << 17
        let column = min(columns - 1, Int((longitude + 180) / 360 * Double(columns)))
        let row = min(rows - 1, Int((latitude + 90) / 180 * Double(rows)))
        var cells: [String] = []
        for (x, y) in [(0, 0), (-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)] {
            // Around the world to the east and west. There is nothing beyond the poles.
            cells.append(geohash(column: (column + x + columns) % columns, row: min(rows - 1, max(0, row + y))))
        }
        return cells
    }

    private static let alphabet = Array("0123456789bcdefghjkmnpqrstuvwxyz")

    private static func geohash(column: Int, row: Int) -> String {
        var bits = 0
        // 35 bits, east-west first.
        for place in 0..<35 {
            let isColumn = place % 2 == 0
            let bit = isColumn ? (column >> (17 - place / 2)) & 1 : (row >> (16 - place / 2)) & 1
            bits = bits << 1 | bit
        }
        return String((0..<7).map { alphabet[(bits >> (30 - $0 * 5)) & 31] })
    }
}

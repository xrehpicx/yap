import CoreImage
import Foundation
import XCTest
@testable import YapCore

/// Film recipes, the lines of a shape and Natural: the reader of `.cube` files against whatever a file
/// can be, the arithmetic, and, in the app's sources, what Privacy Lock and the page's edge do to them.
final class YapCameraOpticsTests: XCTestCase {

    // MARK: - Reading a Table

    /// A table that changes nothing, `side` colours a side.
    private static func cube(_ side: Int, header: String = "", line: String = "\n", row: (Double) -> String = { String(format: "%.6f", $0) }) -> Data {
        var text = header + "LUT_3D_SIZE \(side)" + line
        text.reserveCapacity(side * side * side * 28)
        let numbers = (0..<side).map { row(Double($0) / Double(side - 1)) }
        for blue in numbers { for green in numbers { for red in numbers { text += red + " " + green + " " + blue + line } } }
        return Data(text.utf8)
    }

    private func assertPlain(_ table: YapCubeLUT, side: Int, line: UInt = #line) {
        XCTAssertEqual(table.side, side, line: line)
        XCTAssertEqual(table.values.count, side * side * side * 3, line: line)
        var worst: Float = 0
        for index in 0..<(side * side * side) {
            for (channel, place) in [index % side, index / side % side, index / side / side].enumerated() {
                worst = max(worst, abs(table.values[index * 3 + channel] - Float(place) / Float(side - 1)))
            }
        }
        XCTAssertLessThan(worst, 1e-5, line: line)
    }

    private func assertRefused(_ data: Data, _ failure: YapCubeLUTParser.Failure? = nil, _ message: String = "", line: UInt = #line) {
        XCTAssertThrowsError(try YapCubeLUTParser.parse(data), message, line: line) { error in
            XCTAssertTrue(error is YapCubeLUTParser.Failure, message, line: line)
            if let failure { XCTAssertEqual(error as? YapCubeLUTParser.Failure, failure, message, line: line) }
        }
    }

    private static let two = "LUT_3D_SIZE 2\n" + (0..<8).map { "\($0 & 1) \($0 >> 1 & 1) \($0 >> 2 & 1)\n" }.joined()

    func testATableIsReadRedFirst() throws {
        assertPlain(try YapCubeLUTParser.parse(Data(Self.two.utf8)), side: 2)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(17)), side: 17)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(33)), side: 33)
    }

    func testALargeTableIsKeptSmall() throws {
        let file = Self.cube(65)
        XCTAssertGreaterThan(file.count, 7_000_000, "more than four megabytes, as real ones are")
        XCTAssertLessThan(file.count, YapCubeLUTParser.maxBytes)
        let started = Date()
        let table = try YapCubeLUTParser.parse(file)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "in a debug build, on a busy Mac")
        assertPlain(table, side: 33)
        XCTAssertEqual(table.stored.count, 12 + 33 * 33 * 33 * 12)
        XCTAssertLessThan(table.stored.count, 440_000)
        XCTAssertEqual(table.stored.count, YapCubeLUT.maxStoredBytes)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(48)), side: 33)
    }

    func testResamplingKeepsTheColoursThatAreInBoth() throws {
        // Every second colour of 65 is one of 33.
        var values: [Float] = []
        for index in 0..<(65 * 65 * 65 * 3) { values.append(Float(index * 7_919 % 1_000) / 999) }
        let large = try XCTUnwrap(YapCubeLUT(side: 65, values: values)), small = large.resampled(to: 33)
        for (red, green, blue) in [(0, 0, 0), (32, 32, 32), (5, 17, 29), (32, 0, 9)] {
            let from = (red * 2 + green * 2 * 65 + blue * 2 * 65 * 65) * 3, to = (red + green * 33 + blue * 33 * 33) * 3
            for channel in 0..<3 { XCTAssertEqual(small.values[to + channel], large.values[from + channel], accuracy: 1e-5) }
        }
        XCTAssertEqual(small.resampled(to: 33), small)
    }

    func testTheWaysTheSameTableIsWritten() throws {
        let bom = Data([0xEF, 0xBB, 0xBF])
        let header = "# made by hand\n\nTITLE \"Evening nan 1D\"\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1.0 1.0 1.0\nLUT_3D_INPUT_RANGE 0.0 1.0\n"
        assertPlain(try YapCubeLUTParser.parse(Self.cube(9, header: header)), side: 9)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(9, line: "\r\n")), side: 9)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(9, line: "\r")), side: 9)
        assertPlain(try YapCubeLUTParser.parse(bom + Self.cube(9, header: header, line: "\r\n")), side: 9)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(9, line: "  \t\n\n") ), side: 9)
        assertPlain(try YapCubeLUTParser.parse(Self.cube(9, row: { String(format: "\t+%.7e ", $0) })), side: 9)
        assertPlain(try YapCubeLUTParser.parse(Data(Self.two.dropLast().utf8)), side: 2)
        // Past the ends is held to them: many tables go a little over.
        let over = Self.two.replacingOccurrences(of: "\n1 1 1", with: "\n1.02 1e3 1.").replacingOccurrences(of: "\n0 0 0", with: "\n-0.01 -.5 0")
        assertPlain(try YapCubeLUTParser.parse(Data(over.utf8)), side: 2)
        // A slice does not begin at nothing.
        let slice = (Data("junk".utf8) + Data(Self.two.utf8)).dropFirst(4)
        assertPlain(try YapCubeLUTParser.parse(slice), side: 2)
    }

    func testWhatIsNoNumberIsRefused() {
        for number in ["nan", "NaN", "inf", "-inf", "infinity", "0x1p3", "0x1", "0,5", "1e", "1e+", "e5", ".", "-", "+-1", "1.2.3", "1e999", "1_0", "0.5f", "--1", "1e5.0", "٣"] {
            for place in ["\(number) 0 0", "0 \(number) 0", "0 0 \(number)"] {
                assertRefused(Data(Self.two.replacingOccurrences(of: "\n0 0 0\n", with: "\n\(place)\n").utf8), nil, place)
            }
        }
        assertRefused(Data(Self.two.replacingOccurrences(of: "\n0 0 0\n", with: "\n0 nan 0\n").utf8), .badNumber)
        assertRefused(Data(Self.two.replacingOccurrences(of: "\n0 0 0\n", with: "\n0 0,5 0\n").utf8), .badNumber)
    }

    func testWhatIsNoTextIsRefused() {
        for byte: UInt8 in [0x00, 0x01, 0x07, 0x0B, 0x1B, 0x7F, 0x80, 0xC3, 0xFF] {
            for start in ["# note ", "TITLE \"", ""] {
                assertRefused(Data(start.utf8) + [byte] + Data("\n\(Self.two)".utf8), .notText, "\(byte) after \(start)")
            }
            assertRefused(Data(Self.two.utf8) + [byte], .notText)
        }
        assertRefused(Data(Self.two.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }), .notText, "UTF-16")
    }

    func testTheHeaderSaysOneSizeAndNothingUnknown() {
        let rows = Self.two.replacingOccurrences(of: "LUT_3D_SIZE 2\n", with: "")
        for size in ["", "0", "1", "66", "129", "-2", "2.0", "2 2", "99999999999999999999", "two", "2x"] {
            assertRefused(Data("LUT_3D_SIZE \(size)\n\(rows)".utf8), .badSize, size)
        }
        assertRefused(Data(rows.utf8), .badSize, "none")
        assertRefused(Data("# nothing in it\n".utf8), .badSize)
        assertRefused(Data((rows + "LUT_3D_SIZE 2\n").utf8), .badSize, "after the colours")
        assertRefused(Data("LUT_3D_SIZE 2\n\(Self.two)".utf8), .badSize, "twice")
        assertRefused(Data((Self.two + "LUT_3D_SIZE 2\n").utf8), .badSize, "twice, at the end")
        assertRefused(Data("LUT_1D_SIZE 2\n0 0 0\n1 1 1\n".utf8), .oneDimensional)
        assertRefused(Data("LUT_1D_SIZE 2\n\(Self.two)".utf8), .oneDimensional)
        for keyword in ["LUT_4D_SIZE 2", "lut_3d_size 2", "INCLUDE /etc/passwd", "TITLES x", "LUT_3D_SIZE\u{7F}2"] {
            assertRefused(Data("\(keyword)\n\(Self.two)".utf8), nil, keyword)
        }
        assertRefused(Data("DOMAIN_MAX 4 4 4\n\(Self.two)".utf8), .unsupportedDomain)
        assertRefused(Data("DOMAIN_MIN -1 0 0\n\(Self.two)".utf8), .unsupportedDomain)
        assertRefused(Data("DOMAIN_MIN 0 0\n\(Self.two)".utf8), .wrongCount)
        assertRefused(Data("LUT_3D_INPUT_RANGE 0 1023\n\(Self.two)".utf8), .unsupportedDomain)
    }

    func testAsManyColoursAsTheSizeSays() {
        assertRefused(Data(), .empty)
        assertRefused(Data((Self.two + "1 1 1\n").utf8), .wrongCount, "one more")
        assertRefused(Data(Self.two.replacingOccurrences(of: "1 1 1\n", with: "").utf8), .wrongCount, "one less")
        assertRefused(Data(Self.two.replacingOccurrences(of: "1 1 1\n", with: "1 1\n1\n").utf8), .wrongCount, "two in a row")
        assertRefused(Data(Self.two.replacingOccurrences(of: "1 1 1\n", with: "1 1 1 1\n").utf8), .wrongCount, "four in a row")
        assertRefused(Data("LUT_3D_SIZE 65\n0 0 0\n".utf8), .wrongCount)
    }

    func testNothingTooLargeIsReadThrough() {
        let started = Date()
        assertRefused(Data(repeating: 0x20, count: YapCubeLUTParser.maxBytes + 1), .tooLarge)
        assertRefused(Data("# ".utf8) + Data(repeating: 0x61, count: YapCubeLUTParser.maxBytes - 2), .rowTooLong)
        assertRefused(Data("LUT_3D_SIZE 2\n0.".utf8) + Data(repeating: 0x31, count: 1_000_000), .rowTooLong)
        XCTAssertNoThrow(try YapCubeLUTParser.parse(Data(("#" + String(repeating: "a", count: 255) + "\n" + Self.two).utf8)))
        assertRefused(Data(("#" + String(repeating: "a", count: 256) + "\n" + Self.two).utf8), .rowTooLong)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        // As large as it may be, and nothing in it.
        assertRefused(Data(repeating: 0x0A, count: YapCubeLUTParser.maxBytes), .badSize)
    }

    /// Files that were cut off, and files with bytes changed: a table that holds together, or refused.
    func testDamagedFilesAreRefusedOrWholeAndInTime() {
        struct Dice: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ (state >> 29)
            }
        }
        var dice = Dice(state: 0xCA_3E5A)
        let file = Self.cube(5, header: "TITLE \"x\"\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n")
        let started = Date()
        func check(_ data: Data) {
            guard let table = try? YapCubeLUTParser.parse(data) else { return }
            XCTAssertEqual(table.values.count, table.side * table.side * table.side * 3)
            XCTAssertTrue(table.values.allSatisfy { (0...1).contains($0) })
        }
        for count in 0..<file.count {
            // All of it but the last digits or the last line's end is a whole table still.
            if count < file.count - 9 { assertRefused(file.prefix(count)) } else { check(file.prefix(count)) }
        }
        for _ in 0..<2_000 {
            var bytes = [UInt8](file)
            for _ in 0..<Int.random(in: 1...4, using: &dice) {
                bytes[Int.random(in: 0..<bytes.count, using: &dice)] = Bool.random(using: &dice)
                    ? UInt8.random(in: 0...255, using: &dice) : Array("0123456789.-+eEnaifx,# \n\r".utf8).randomElement(using: &dice)!
            }
            check(Data(bytes))
        }
        for _ in 0..<300 { check(Data((0..<Int.random(in: 1...400, using: &dice)).map { _ in UInt8.random(in: 0...255, using: &dice) })) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
    }

    func testYapsOwnFileComesBackAsItWas() throws {
        let table = try YapCubeLUTParser.parse(Self.cube(17))
        let stored = table.stored
        XCTAssertEqual(YapCubeLUT(stored: stored), table)
        XCTAssertEqual(YapCubeLUT(stored: (Data([1, 2, 3]) + stored).dropFirst(3)), table)
        XCTAssertNil(YapCubeLUT(stored: Data()))
        XCTAssertNil(YapCubeLUT(stored: stored.dropLast()))
        XCTAssertNil(YapCubeLUT(stored: stored + [0]))
        XCTAssertNil(YapCubeLUT(stored: Data("YAPCUBE2".utf8) + stored.dropFirst(8)))
        for side: UInt32 in [0, 1, 34, 65, .max] {
            var other = stored
            withUnsafeBytes(of: side.littleEndian) { other.replaceSubrange(8..<12, with: $0) }
            XCTAssertNil(YapCubeLUT(stored: other), "\(side)")
        }
        var odd = stored
        withUnsafeBytes(of: Float.nan.bitPattern.littleEndian) { odd.replaceSubrange(12..<16, with: $0) }
        XCTAssertNil(YapCubeLUT(stored: odd))
        XCTAssertNil(YapCubeLUT(side: 2, values: [Float](repeating: 0, count: 23)))
    }

    // MARK: - A Recipe

    private func recipe(name: String = "Evening", strength: Double = 1, grain: Double = 0, warmth: Double = 0, contrast: Double = 0) throws -> YapFilmRecipe {
        try XCTUnwrap(YapFilmRecipe(
            name: name, cubeFileName: YapFilmRecipe.cubeFileName(for: UUID()), strength: strength, grain: grain, warmth: warmth, contrast: contrast))
    }

    func testOnlyAFileYapNamedIsARecipesTable() {
        let id = UUID().uuidString
        XCTAssertTrue(YapFilmRecipe.isCubeFileName("\(id).yapcube"))
        for name in [
            "", "\(id)", "\(id).cube", "\(id.lowercased()).yapcube", "../\(id).yapcube", "/\(id).yapcube", "\(id).yapcube/", "\(id).yapcube\n",
            "\n\(id).yapcube", "\(id).yapcube.yapcube", "\(id)/../x.yapcube", "\(id)%2F.yapcube", "\(id).yapcube\0", " \(id).yapcube", "recipes.json"
        ] {
            XCTAssertFalse(YapFilmRecipe.isCubeFileName(name), name)
            XCTAssertNil(YapFilmRecipe(name: "x", cubeFileName: name), name)
        }
    }

    func testANameHasNothingInItThatCannotBeSeen() {
        XCTAssertEqual(YapFilmRecipe.cleaned("Kodachrome 64"), "Kodachrome 64")
        XCTAssertEqual(YapFilmRecipe.cleaned("  a\n\tb\u{0}c\u{85}d  "), "a b c d")
        XCTAssertEqual(YapFilmRecipe.cleaned("a\u{202E}gpj.\u{2066}b\u{2069}\u{200F}\u{061C}\u{200B}\u{FEFF}c"), "agpj.bc")
        for empty in ["", "   ", "\u{202E}\u{0}\n"] { XCTAssertEqual(YapFilmRecipe.cleaned(empty), "Film") }
        XCTAssertEqual(YapFilmRecipe.cleaned(String(repeating: "x", count: 5_000)).count, YapFilmRecipe.maxNameLength)
        let marks = YapFilmRecipe.cleaned("a" + String(repeating: "\u{0301}", count: 5_000))
        XCTAssertLessThanOrEqual(marks.unicodeScalars.count, YapFilmRecipe.maxNameLength)
        XCTAssertEqual(YapFilmRecipe.cleaned("Été 日本"), "Été 日本")
    }

    func testWhatIsOnDiskIsHeldToItsBounds() throws {
        let kept = try recipe(strength: 0.6, grain: 0.3, warmth: -0.2, contrast: 0.1)
        XCTAssertEqual(try JSONDecoder().decode(YapFilmRecipe.self, from: JSONEncoder().encode(kept)), kept)
        func decode(_ change: (inout [String: Any]) -> Void) throws -> YapFilmRecipe {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any])
            change(&json)
            return try JSONDecoder().decode(YapFilmRecipe.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let far = try decode { $0["strength"] = 9; $0["grain"] = -4; $0["warmth"] = 1e300; $0["contrast"] = "much"; $0["name"] = "a\u{202E}b" }
        XCTAssertEqual([far.strength, far.grain, far.warmth, far.contrast], [1, 0, 1, 0])
        XCTAssertEqual(far.name, "ab")
        XCTAssertThrowsError(try decode { $0["cubeFileName"] = "../../Documents/x.yapcube" })
        XCTAssertThrowsError(try decode { $0["id"] = "x" })
        var changed = kept
        changed.strength = 3
        changed.grain = .nan
        changed.warmth = -.infinity
        XCTAssertEqual([changed.strength, changed.grain, changed.warmth], [1, 0, 0])
    }

    private func numbers(_ grade: YapFilmGrade) -> [Float] {
        grade.table.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func testStrengthGoesFromThePhotoToTheTable() throws {
        // Every colour turned to its opposite.
        var opposite: [Float] = []
        for index in 0..<8 { for bit in 0..<3 { opposite.append((index >> bit) & 1 == 0 ? 1 : 0) } }
        let film = try XCTUnwrap(YapCubeLUT(side: 2, values: opposite))
        func first(_ strength: Double) throws -> [Float] { Array(numbers(try recipe(strength: strength).grade(film)).prefix(4)) }
        XCTAssertEqual(try first(0), [0, 0, 0, 1])
        XCTAssertEqual(try first(0.25), [0.25, 0.25, 0.25, 1])
        XCTAssertEqual(try first(1), [1, 1, 1, 1])
        XCTAssertEqual(numbers(try recipe().grade(film)).count, 8 * 4)
        XCTAssertEqual(try recipe(grain: 0.4).grade(film).grain, 0.4)
    }

    func testWarmthAndContrastLeaveBlackAndWhiteAlone() throws {
        let plain = try YapCubeLUTParser.parse(Self.cube(33)), middle = (16 + 16 * 33 + 16 * 33 * 33) * 4
        for (warmth, contrast) in [(1.0, 1.0), (-1, -1), (1, -1), (0, 1)] {
            let table = numbers(try recipe(warmth: warmth, contrast: contrast).grade(plain))
            XCTAssertEqual(Array(table.prefix(4)), [0, 0, 0, 1])
            XCTAssertEqual(Array(table.suffix(4)), [1, 1, 1, 1])
            XCTAssertTrue(table.allSatisfy { (0...1).contains($0) })
            if warmth != 0 { XCTAssertEqual(table[middle] > table[middle + 2], warmth > 0) }
            // Along the greys nothing turns round.
            var greys: [Float] = []
            for index in 0..<33 { greys.append(table[index * (1 + 33 + 33 * 33) * 4 + 1]) }
            XCTAssertEqual(greys, greys.sorted())
        }
        for (index, value) in numbers(try recipe().grade(plain)).enumerated() where index % 4 != 3 {
            XCTAssertEqual(value, plain.values[index / 4 * 3 + index % 4], accuracy: 1e-6)
        }
    }

    func testNothingThatIsThereToBeReadGetsARecipe() {
        XCTAssertFalse(YapFilmRecipe.isBypassed(kind: .ambientPhoto, hasPage: false))
        XCTAssertTrue(YapFilmRecipe.isBypassed(kind: .ambientPhoto, hasPage: true))
        XCTAssertTrue(YapFilmRecipe.isBypassed(kind: .whiteboard, hasPage: false), "what a meeting's photos are")
        XCTAssertTrue(YapFilmRecipe.isBypassed(kind: .slide, hasPage: false))
    }

    // MARK: - Grain and the Megabyte

    /// As `YapFilmDeveloper` draws it, at its most, over a picture that is full of detail already.
    func testTheMostGrainThereIsFitsInTheMegabyteWithoutMakingThePhotoSofter() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false])
        for (width, height) in [(1_600, 1_200), (1_600, 1_600)] {
            let whole = CGRect(x: 0, y: 0, width: width, height: height)
            let light = try XCTUnwrap(CIFilter(name: "CISmoothLinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: whole.width, y: whole.height),
                "inputColor0": CIColor(red: 0.16, green: 0.24, blue: 0.42), "inputColor1": CIColor(red: 0.9, green: 0.72, blue: 0.5)
            ])?.outputImage)
            let leaves = try XCTUnwrap(CIFilter(name: "CIRandomGenerator")?.outputImage)
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.6]).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 2.2])
            let picture = leaves.applyingFilter("CIOverlayBlendMode", parameters: [kCIInputBackgroundImageKey: light]).cropped(to: whole)
            func bytes(_ image: CIImage) throws -> Int {
                let drawn = try XCTUnwrap(context.createCGImage(image, from: whole, format: .RGBA8, colorSpace: space))
                XCTAssertEqual([drawn.width, drawn.height], [width, height])
                return try XCTUnwrap(YapVisualImageProcessor.jpegData(drawn, quality: 0.70)).count
            }
            let plain = try bytes(picture), grained = try bytes(Self.grain(YapFilmGrain.maxAmount, over: picture))
            print("grain \(width)x\(height): \(plain) → \(grained) bytes at 0.70")
            XCTAssertGreaterThan(grained, plain + 50_000, "it can be seen")
            XCTAssertLessThan(grained, YapVisualImageProcessor.maxBytes * 9 / 10, "with room for a photo with more in it")
        }
    }

    private static func grain(_ amount: Double, over picture: CIImage) -> CIImage {
        let noise = CIVector(x: 0, y: 0, z: 0, w: amount), middle = 0.5 - amount / 2
        return CIFilter(name: "CIRandomGenerator")!.outputImage!
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": noise, "inputGVector": noise, "inputBVector": noise, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: middle, y: middle, z: middle, w: 1)
            ])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: YapFilmGrain.radius])
            .applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: picture])
            .cropped(to: picture.extent)
    }

    func testGrainMakesAPictureNeitherLighterNorDarker() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false])
        let whole = CGRect(x: 0, y: 0, width: 400, height: 400)
        for light in [0.2, 0.5, 0.8] {
            let grey = CIImage(color: CIColor(red: light, green: light, blue: light)).cropped(to: whole)
            let average = try XCTUnwrap(CIFilter(name: "CIAreaAverage", parameters: [
                kCIInputImageKey: Self.grain(YapFilmGrain.maxAmount, over: grey), kCIInputExtentKey: CIVector(cgRect: whole)
            ])?.outputImage)
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: space)
            XCTAssertEqual(Double(pixel[0]) / 255, light, accuracy: 0.015)
        }
    }

    /// The tests above are only worth something while the app draws the grain the same way.
    func testTheDeveloperDrawsTheGrainThatWasMeasured() throws {
        let developer = try code("Yap/Services/YapFilmDeveloper.swift")
        assertInOrder([
            "CIRandomGenerator", "CIColorMatrix", "CIGaussianBlur", "YapFilmGrain.radius", "CISoftLightBlendMode"
        ], in: developer)
        XCTAssertTrue(developer.contains("YapFilmGrain.maxAmount"))
        XCTAssertTrue(developer.contains(".workingColorSpace"))
        XCTAssertTrue(developer.contains("YapVisualImageProcessor.maxLongEdge"), "at the size that is kept")
        for file in ["Yap/Services/YapLookRenderer.swift", "YapCore/Sources/YapCore/Look/YapDayLook.swift"] {
            for word in ["YapFilm", "grain:"] { XCTAssertFalse(try code(file).contains(word), "\(word) in \(file)") }
        }
    }

    // MARK: - Shapes

    /// An iPhone 17 held upright, and the 12 MP photo of its main camera.
    private let upright = YapFramelineViewport(width: 402, height: 874, isLandscape: false)

    func testThePhotoAsItIsHasNoLinesAndLosesNothing() {
        XCTAssertNil(YapCameraAspectRatio.native.frame(in: upright))
        XCTAssertNil(YapCameraAspectRatio.native.crop(photoWidth: 3_024, photoHeight: 4_032, viewport: upright))
        XCTAssertEqual(YapCameraAspectRatio.allCases.map(\.label), ["4:3", "3:2", "16:9", "1:1", "65:24"])
    }

    func testTheShapeIsTheLargestInsideWhatTheScreenShows() throws {
        // Of 4032 by 3024, the viewfinder's picture has 4032 by 2268, and the screen 4032 by 1854.5.
        let visible = 4_032.0 * 402 / 874
        let square = try XCTUnwrap(YapCameraAspectRatio.square.crop(photoWidth: 3_024, photoHeight: 4_032, viewport: upright))
        XCTAssertEqual(square.width, visible, accuracy: 1)
        XCTAssertEqual(square.height, square.width)
        let wide = try XCTUnwrap(YapCameraAspectRatio.wide.crop(photoWidth: 3_024, photoHeight: 4_032, viewport: upright))
        XCTAssertEqual(wide.width, visible, accuracy: 1)
        XCTAssertEqual(wide.height, visible * 16 / 9, accuracy: 1)
        // All of the long side, and less than the screen's short one.
        let panorama = try XCTUnwrap(YapCameraAspectRatio.panorama.crop(photoWidth: 3_024, photoHeight: 4_032, viewport: upright))
        XCTAssertEqual(panorama.height, 4_032)
        XCTAssertEqual(panorama.width, 4_032 * 24.0 / 65, accuracy: 1)
    }

    /// What is inside the lines is what is cut out, for every shape, screen and photo.
    func testTheLinesAndThePhotoShowTheSame() throws {
        for screen in [(402.0, 874.0), (375, 667), (440, 956), (1_024, 1_366), (600, 600), (500, 1_300)] {
            for isLandscape in [false, true] {
                let viewport = YapFramelineViewport(
                    width: isLandscape ? screen.1 : screen.0, height: isLandscape ? screen.0 : screen.1, isLandscape: isLandscape)
                for photo in [(4_032, 3_024), (3_840, 2_160), (1_600, 1_200), (3_024, 3_024)] {
                    for isTurned in [false, true] {
                        // Turned: rotation is locked and the iPhone lies on its side. The photo is upright all the same.
                        let lies = isLandscape != isTurned
                        let (width, height) = lies ? (photo.0, photo.1) : (photo.1, photo.0)
                        for ratio in YapCameraAspectRatio.allCases where ratio != .native {
                            let frame = try XCTUnwrap(ratio.frame(in: viewport))
                            let crop = try XCTUnwrap(ratio.crop(photoWidth: width, photoHeight: height, viewport: viewport))
                            let what = "\(ratio) of \(width)x\(height) on \(viewport)"
                            XCTAssertGreaterThanOrEqual(crop.x, 0, what)
                            XCTAssertGreaterThanOrEqual(crop.y, 0, what)
                            XCTAssertLessThanOrEqual(crop.x + crop.width, Double(width), what)
                            XCTAssertLessThanOrEqual(crop.y + crop.height, Double(height), what)
                            XCTAssertEqual(crop.x, (Double(width) - crop.width) / 2, accuracy: 1, what)
                            XCTAssertEqual(crop.y, (Double(height) - crop.height) / 2, accuracy: 1, what)
                            XCTAssertLessThanOrEqual(frame.width, viewport.width + 1e-9, what)
                            XCTAssertLessThanOrEqual(frame.height, viewport.height + 1e-9, what)
                            let long = max(crop.width, crop.height), short = min(crop.width, crop.height)
                            XCTAssertEqual(long / short, ratio.value, accuracy: ratio.value / short, what)
                            guard photo.0 != photo.1 else { continue }
                            // One point of the screen is as many of the photo's pixels in the frame as it is in the picture.
                            let screenLong = isLandscape ? viewport.width : viewport.height, screenShort = isLandscape ? viewport.height : viewport.width
                            let points = max(screenLong, screenShort * viewport.pictureAspect)
                            let pixels = min(Double(photo.0), Double(photo.1) * viewport.pictureAspect)
                            XCTAssertEqual(long, max(frame.width, frame.height) * pixels / points, accuracy: 1.01, what)
                        }
                    }
                }
            }
        }
    }

    func testAScreenThatIsNotThereCutsNothing() {
        for viewport in [
            YapFramelineViewport(width: 0, height: 874, isLandscape: false), YapFramelineViewport(width: .nan, height: 1, isLandscape: false),
            YapFramelineViewport(width: 402, height: 874, isLandscape: false, pictureAspect: 0)
        ] {
            XCTAssertNil(YapCameraAspectRatio.square.frame(in: viewport))
            XCTAssertNil(YapCameraAspectRatio.square.crop(photoWidth: 4_032, photoHeight: 3_024, viewport: viewport))
        }
        XCTAssertNil(YapCameraAspectRatio.square.crop(photoWidth: 0, photoHeight: 3_024, viewport: upright))
    }

    // MARK: - Natural

    private func conditions(
        formats: [UInt32] = [7, 9], rawZoom: Double = 1, scaleAndCrop: Double = 1, isZooming: Bool = false,
        freeBytes: UInt64 = 1 << 30, photoLongEdge: Int = 4_032
    ) -> YapNaturalOpticsConditions {
        YapNaturalOpticsConditions(
            bayerFormats: formats, rawZoom: rawZoom, scaleAndCrop: scaleAndCrop, isZooming: isZooming, freeBytes: freeBytes, photoLongEdge: photoLongEdge)
    }

    func testTheSensorsOwnPictureIsAskedForOnlyWhenEverythingAllowsIt() {
        XCTAssertEqual(YapNaturalOpticsPlan.plan(isOn: true, conditions()), .sensor(format: 7))
        XCTAssertEqual(YapNaturalOpticsPlan.plan(isOn: true, conditions(freeBytes: YapNaturalOpticsPlan.minimumFreeBytes)), .sensor(format: 7))
        for (why, other) in [
            ("no format", conditions(formats: [])), ("1× of a camera with an ultra-wide", conditions(rawZoom: 2)),
            ("nearly", conditions(rawZoom: 1.000_1)), ("no number", conditions(rawZoom: .nan)), ("cropped", conditions(scaleAndCrop: 1.5)),
            ("on its way", conditions(isZooming: true)), ("little memory", conditions(freeBytes: YapNaturalOpticsPlan.minimumFreeBytes - 1)),
            ("48 MP", conditions(photoLongEdge: 8_064)), ("unknown size", conditions(photoLongEdge: 0))
        ] {
            XCTAssertEqual(YapNaturalOpticsPlan.plan(isOn: true, other), .processed, why)
        }
        XCTAssertEqual(YapNaturalOpticsPlan.plan(isOn: false, conditions()), .standard)
        XCTAssertFalse(YapNaturalOpticsPlan.standard.isNatural)
        XCTAssertTrue(YapNaturalOpticsPlan.processed.isNatural)
        XCTAssertEqual(YapNaturalOpticsPlan.Develop.boostAmount, 0)
        XCTAssertLessThanOrEqual(YapNaturalOpticsPlan.Develop.sharpnessAmount, 0.2)
    }

    func testNaturalIsRestrainedAndNeverCalledRAW() throws {
        let table = numbers(YapNaturalOpticsPlan.grade)
        XCTAssertEqual(table.count, 33 * 33 * 33 * 4)
        XCTAssertEqual(Array(table.prefix(4)), [0, 0, 0, 1])
        for value in table.suffix(4) { XCTAssertEqual(value, 1, accuracy: 1e-5) }
        var most: Float = 0
        for index in 0..<(33 * 33 * 33) {
            for (channel, place) in [index % 33, index / 33 % 33, index / 33 / 33].enumerated() {
                most = max(most, abs(table[index * 4 + channel] - Float(place) / 32))
            }
        }
        XCTAssertLessThan(most, 0.08)
        XCTAssertEqual(YapNaturalOpticsPlan.label, "Natural")
        for file in Self.appFiles {
            let shown = try code(file).components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
                // The type of a DNG, as iOS calls it.
                .filter { $0 != "com.adobe.raw-image" }
            XCTAssertFalse(shown.contains { $0.localizedCaseInsensitiveContains("raw") }, file)
        }
    }

    // MARK: - Privacy Lock

    func testNamesAndNewFilesNeedTheSavedLockToBeOff() throws {
        let suite = "yap-optics-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            saved.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        XCTAssertFalse(YapFilmRecipeAccess.isOpen(store), "nothing saved says nothing")
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertTrue(YapFilmRecipeAccess.isOpen(store))
        // By another process, which this one has heard nothing of.
        let other = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        XCTAssertTrue(other.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertFalse(YapFilmRecipeAccess.isOpen(store))
        XCTAssertTrue(other.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertTrue(YapFilmRecipeAccess.isOpen(store))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty)
        for file in files { try Data("{ not settings".utf8).write(to: file) }
        XCTAssertFalse(YapFilmRecipeAccess.isOpen(store), "settings that cannot be read are locked")

        let recipes = [try recipe(name: "Secret")]
        XCTAssertEqual(YapFilmRecipeAccess.shown(recipes, isOpen: true), recipes)
        XCTAssertEqual(YapFilmRecipeAccess.shown(recipes, isOpen: false), [])
    }

    func testTheAppHidesAndRefusesRecipesUnderTheLock() throws {
        let store = try code("Yap/Services/YapFilmRecipeStore.swift")
        // Asked before the file is read, and again before anything of it is kept.
        let bringIn = try block("func bringIn(_ url: URL) async -> Outcome {", in: store)
        assertInOrder(["guard isOpen() else { return .locked }", "Self.read(url)", "guard isOpen() else { return .locked }", "keep("], in: bringIn)
        XCTAssertTrue(store.contains("YapFilmRecipeAccess.isOpen(.shared)"))
        XCTAssertTrue(try block("var shown: [YapFilmRecipe] {", in: store).contains("YapFilmRecipeAccess.shown(recipes, isOpen: isOpen())"))
        XCTAssertTrue(store.contains("private var recipes: [YapFilmRecipe]") || store.contains("private(set) var recipes") == false, "names go through `shown`")
        for change in ["func remove(_ id: UUID) {", "func change(_ recipe: YapFilmRecipe) {"] {
            XCTAssertTrue(try block(change, in: store).contains("guard isOpen()"), change)
        }

        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(try block(".onChange(of: isPrivacyLocked, initial: true) { _, locked in", in: camera).contains("if locked { craft.close() }"))
        assertInOrder(["!isLockedNow() else { return }", "craft.isShowingRecipes = true"], in: try block("private func openRecipes() {", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "craft.isShowingRecipes = true").count - 1, 1)
        XCTAssertTrue(try block("private var isViewfinderClear: Bool {", in: camera).contains("!craft.isShowingRecipes"))
        let views = try code("Yap/Views/YapFilmRecipeViews.swift")
        assertInOrder(["if isPrivacyLocked || !store.isOpen() {", "Hidden by Privacy Lock", "} else {", "list"], in: views)
        assertInOrder([".onChange(of: isPrivacyLocked)", "isImporting = false"], in: views)
        // A touch that is refused also takes what is shown away.
        assertInOrder(["!store.isOpen()", "refreshPrivacyLock()", "return false"], in: try block("private func isOpenNow() -> Bool {", in: views))
        assertInOrder(["Button(\"Delete\"", "guard isOpenNow() else { return }", "store.remove(recipe.id)"], in: views)
        assertInOrder(
            ["await store.bringIn(url)", "guard isOpenNow() else { return }", "problem = outcome.message"],
            in: try block("private func bringIn(_ picked: Result<URL, Error>) {", in: views))
        for asks in ["private func startImport() {", "private func bringIn(_ picked: Result<URL, Error>) {", "private func saveDraft() {", "private func row("] {
            XCTAssertTrue(try block(asks, in: views).contains("isOpenNow()"), asks)
        }
    }

    func testTheLockTakesTheRecipeOutOfTheViewfinderAndOutOfMemory() throws {
        let craft = try code("Yap/Services/YapCameraCraft.swift")
        let close = try block("    func close() {", in: craft)
        for part in ["loading?.cancel()", "stage = nil", "YapFilmRecipeStore.forgetDrawn()"] { XCTAssertTrue(close.contains(part), part) }
        XCTAssertTrue(try block("    deinit {", in: craft).contains("YapFilmRecipeStore.forgetDrawn()"), "a closed camera leaves nothing for the lock to find")
        // Before the table is read, and again before it is shown.
        assertInOrder(
            ["guard let recipe, store.isOpen() else {", "YapFilmRecipeStore.forgetDrawn()", "return", "YapFilmRecipeStore.grade(recipe)", "guard !Task.isCancelled", "store.isOpen() ?", "stage = next"],
            in: try block("    func refreshStage() {", in: craft))
        XCTAssertEqual(craft.components(separatedBy: "YapFilmRecipeStore.grade(").count - 1, 1)

        let store = try code("Yap/Services/YapFilmRecipeStore.swift")
        assertInOrder(
            ["lock.withLock {", "guard isOpen() else { return nil }", "return last.grade", "let read = load()", "guard isOpen() else { return nil }", "table = read.map"],
            in: try block("func grade(_ recipe: YapFilmRecipe, isOpen: () -> Bool,", in: store))
        XCTAssertTrue(try block("func forget() {", in: store).contains("(table, last) = (nil, nil)"))

        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        assertInOrder(
            ["let stage = craft.stage, !isPrivacyLocked, craft.store.isOpen() else { return nil }", "return stage"],
            in: try block("private var viewfinderStage: YapFilmStage? {", in: camera))
        // Whatever starts the camera again brings the recipe back, and the lock going off does.
        assertInOrder(
            ["isLockedNow()", "guard !isHeldByPrivacyLock else { return }", "craft.refreshStage()", "camera.start()"],
            in: try block("private func startCamera() {", in: camera))
        XCTAssertTrue(try block("private func reopenAfterPrivacyLock() {", in: camera).contains("startCamera()"))
        XCTAssertTrue(try block(".onChange(of: camera.lockRefusals) {", in: camera).contains("craft.close()"))
        // The button neither opens anything nor says that something is on.
        assertInOrder(
            ["let isOn = !isPrivacyLocked && craft.state(", "guard !isLockedNow() else { return }", "craft.isOpen.toggle()", ".disabled(isPrivacyLocked)"],
            in: try block("private var craftButton: some View {", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "craft.isOpen.toggle()").count - 1, 1)
    }

    func testAPhotoTheLockCameOnOverIsNotDeveloped() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        assertInOrder(
            ["darkroom.async {", "guard YapSharedStore.shared.isPrivacyLockConfirmedOff() else {", "hand(over: nil)", "return", "YapFilmDeveloper.develop("],
            in: try block("private func develop(", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "YapFilmDeveloper.develop(").count - 1, 1)
        // One that will not come leaves nothing for the next.
        assertInOrder(
            ["takenID = nil", "taken = (nil, nil)", "order = nil", "guard let completion else { return }"],
            in: try block("private func failPendingPhoto() {", in: camera))
    }

    func testNeitherANameNorAFileIsLogged() throws {
        for file in Self.appFiles {
            for line in try code(file).components(separatedBy: .newlines) where line.contains("yapLog(") || line.contains("print(") || line.contains("NSLog") {
                XCTAssertTrue(line.contains("yapLog("), line)
                for word in ["name", "url", "path", "recipe.", "error", "Name"] { XCTAssertFalse(line.contains(word), line) }
            }
        }
    }

    // MARK: - How It Is Wired

    private static let appFiles = [
        "Yap/Services/YapCameraCraft.swift", "Yap/Services/YapViewfinderRenderer.swift", "Yap/Services/YapFilmDeveloper.swift",
        "Yap/Services/YapFilmRecipeStore.swift", "Yap/Views/YapFilmRecipeViews.swift", "Yap/Views/YapFramelineMatte.swift"
    ]

    func testTheArithmeticIsFoundationAndTheDrawingIsTheAppsAlone() throws {
        let folder = ios.appendingPathComponent("YapCore/Sources/YapCore/Optics")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 4)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let imports = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("import ") && !$0.hasPrefix("//") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
            for loads in ["canImport", "dlopen", "NSClassFromString"] { XCTAssertFalse(text.contains(loads), file.lastPathComponent) }
        }
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        for file in Self.appFiles {
            let name = (file as NSString).lastPathComponent
            // The lines are the locked camera's as well.
            let targets = name == "YapFramelineMatte.swift" ? 2 : 1
            XCTAssertEqual(project.components(separatedBy: "/* \(name) in Sources */").count - 1, targets * 2, name)
        }
        for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "Shared"] {
            let sources = try XCTUnwrap(FileManager.default.enumerator(at: ios.appendingPathComponent(target), includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(sources.isEmpty, target)
            for file in sources {
                let text = try String(contentsOf: file, encoding: .utf8)
                for name in ["YapFilm", "YapCubeLUT", "YapNaturalOptics", "YapViewfinderRenderer"] {
                    XCTAssertFalse(text.contains(name), "\(name) in \(file.lastPathComponent)")
                }
            }
        }
    }

    func testTheShutterSettlesTheCraftBetweenTheLookAndTheCamera() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let shoot = try block("private func shoot() {", in: camera)
        assertInOrder([
            "let look = visual.lookAtShutter()", "camera.craft = craft.atShutter(", "camera.exposureLength = assist.exposure", "camera.capturePhoto {"
        ], in: shoot)
        // Only a photo from the shutter is developed: not a page, a photo of Scan's, an import or a clip.
        XCTAssertEqual(camera.components(separatedBy: "craft.atShutter(").count - 1, 1)
        for file in ["Yap/Services/YapVisualCaptureService.swift", "Yap/Services/YapLibraryImporter.swift", "Yap/Services/YapClipRecorder.swift", "Yap/Views/YapScanSurfaceView.swift"] {
            XCTAssertFalse(try code(file).contains("YapFilm"), file)
        }
        XCTAssertTrue(try block("func atShutter(", in: code("Yap/Services/YapCameraCraft.swift")).contains("YapFilmRecipe.isBypassed("))
        // The settings of a photo that is taken as ever are what they were.
        let settings = try block("private func photoSettings(", in: camera)
        assertInOrder(["YapNaturalOpticsPlan.plan(", "case .standard:", ".balanced", "case .processed:", ".speed", "case .sensor(let format):", ".speed"], in: settings)
    }

    func testTheRenderedPictureIsThereOnlyWhileItIsNeeded() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let finder = try block("private var viewfinder: some View {", in: camera)
        // The picture is under the day's look, and the lines are not.
        assertInOrder([
            "YapCameraPreview(", ".overlay { craftPicture }", ".modifier(YapViewfinderLook(look: viewfinderLook))", ".overlay { framelines }"
        ], in: finder)
        XCTAssertTrue(try block("private var craftPicture: some View {", in: camera).contains("if let stage = viewfinderStage {"))
        let stage = try block("private var viewfinderStage: YapFilmStage? {", in: camera)
        for part in ["!camera.isRecording", "camera.pageOutline == nil"] { XCTAssertTrue(stage.contains(part), part) }
        XCTAssertTrue(try block("private var framelines: some View {", in: camera).contains("!camera.isRecording, camera.pageOutline == nil"))
        XCTAssertTrue(try block("    func stop() {", in: camera).contains("frames.removeAll()"))
        let renderer = try code("Yap/Services/YapViewfinderRenderer.swift")
        XCTAssertFalse(renderer.contains("static let shared"))
        XCTAssertTrue(try block("static func dismantleUIView(", in: renderer).contains("tearDown()"))
        // The right way up, and as large as what it is drawn into.
        let draw = try block("private func draw(_ picture: CIImage", in: renderer)
        assertInOrder(
            ["drawable.texture.width", "CIRenderDestination(mtlTexture: drawable.texture", "destination.isFlipped = true", "destination.colorSpace = space",
             "context.startTask(", "buffer.present(drawable)"], in: draw)
        XCTAssertFalse(renderer.contains("context.render("))
        // The layer's size is the main thread's.
        XCTAssertFalse(draw.contains("drawableSize"))
        XCTAssertEqual(renderer.components(separatedBy: "drawableSize = ").count - 1, 1)
        assertInOrder(["DispatchQueue.main.async", "layer.drawableSize = size", "renderer?.place("], in: try block("    func settle() {", in: renderer))
        // Frames lie as the sensor does, with whichever camera is connected.
        assertInOrder(
            ["defer { leaveFramesAsTheyLie() }", "guard !session.outputs.contains(output)"],
            in: try block("func attach(to session: AVCaptureSession) {", in: camera))
        XCTAssertTrue(try block("private func leaveFramesAsTheyLie() {", in: camera).contains("connection.videoRotationAngle = 0"))
        let tap = try code("Yap/Services/YapCameraFrameTap.swift")
        XCTAssertTrue(tap.contains("func listen(_ key: String, _ listener: Listener?)"))
    }

    // MARK: - Camera Studio: Built-in Film Stocks, Push/Pull, Halation, Rebates, Kits, EV & Quick-Snap

    func testBuiltInFilmStocksGenerateDistinctValid3DLUTs() throws {
        let stocks = YapBuiltInFilmStock.all
        XCTAssertEqual(stocks.count, 9)
        XCTAssertEqual(Set(stocks.map(\.id)).count, stocks.count, "Unique stock UUIDs")
        XCTAssertEqual(Set(stocks.map(\.code)).count, stocks.count, "Unique emulsion codes")
        XCTAssertEqual(Set(stocks.map(\.name)).count, stocks.count, "Unique display names")

        var midSignatures: [String: (Float, Float, Float)] = [:]
        for stock in stocks {
            let lut = stock.lut(side: 9)
            XCTAssertEqual(lut.side, 9)
            XCTAssertEqual(lut.values.count, 9 * 9 * 9 * 3)
            XCTAssertTrue(lut.values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, stock.name)
            // Sample a saturated midtone input (r=0.75, g=0.5, b=0.25 -> indices 6, 4, 2)
            let idx = (6 + 4 * 9 + 2 * 81) * 3
            let rgb = (lut.values[idx], lut.values[idx + 1], lut.values[idx + 2])
            midSignatures[stock.code] = rgb
            if stock.isMonochrome {
                XCTAssertEqual(rgb.0, rgb.1, accuracy: 0.04, "\(stock.name) monochrome channel parity")
                XCTAssertEqual(rgb.1, rgb.2, accuracy: 0.04, "\(stock.name) monochrome channel parity")
            }
        }
        // CineStill 800T ships with pronounced halation; Portra 400 is warmer than Superia 400.
        let cinestill = try XCTUnwrap(stocks.first { $0.code == "800T" })
        XCTAssertGreaterThan(cinestill.defaultHalation, 0.5)
        let portra = try XCTUnwrap(midSignatures["P400"])
        let superia = try XCTUnwrap(midSignatures["S400"])
        XCTAssertGreaterThan(portra.0 - portra.2, superia.0 - superia.2, "Portra should skew warmer than Superia")
    }

    func testPushPullHalationAndBackwardCompatDecoding() throws {
        // Legacy JSON without halation/pushPull still decodes cleanly with 0 defaults.
        let id = UUID()
        let legacyJSON = """
        {"id":"\(id.uuidString)","name":"Legacy","cubeFileName":"\(YapFilmRecipe.cubeFileName(for: id))","strength":0.8,"grain":0.2,"warmth":0.1,"contrast":-0.1}
        """
        let decoded = try JSONDecoder().decode(YapFilmRecipe.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.halation, 0)
        XCTAssertEqual(decoded.pushPull, 0)

        // Bounds clamping on halation & pushPull.
        let stock = YapBuiltInFilmStock.all[0]
        var recipe = stock.makeRecipe(halation: 9.0, pushPull: 12.0)
        XCTAssertEqual(recipe.halation, 1.0)
        XCTAssertEqual(recipe.pushPull, 3.0)
        recipe.pushPull = -9.0
        XCTAssertEqual(recipe.pushPull, -2.0)

        // Pushing +2 EV brightens mid-gray; pulling -2 EV darkens mid-gray.
        let lut = stock.lut(side: 9)
        let neutralGrade = stock.makeRecipe(pushPull: 0).grade(lut)
        let pushedGrade = stock.makeRecipe(pushPull: 2.0).grade(lut)
        let pulledGrade = stock.makeRecipe(pushPull: -2.0).grade(lut)
        func midRed(_ grade: YapFilmGrade) -> Float {
            let offset = (4 + 4 * 9 + 4 * 81) * 4 * MemoryLayout<Float>.size
            return grade.table.withUnsafeBytes { $0.load(fromByteOffset: offset, as: Float.self) }
        }
        XCTAssertGreaterThan(midRed(pushedGrade), midRed(neutralGrade))
        XCTAssertLessThan(midRed(pulledGrade), midRed(neutralGrade))
    }

    func testCameraKitsRebatesEVPolicyAndQuickSnapPrivacyLock() throws {
        XCTAssertGreaterThanOrEqual(YapCameraKit.all.count, 5)
        XCTAssertEqual(Set(YapCameraKit.all.map(\.id)).count, YapCameraKit.all.count)
        for kit in YapCameraKit.all {
            if let stockID = kit.stockID {
                XCTAssertNotNil(YapBuiltInFilmStock.stock(id: stockID), kit.name)
            }
        }

        // Quartz date stamp formatting
        var comps = DateComponents(year: 2026, month: 12, day: 26)
        let cal = Calendar(identifier: .gregorian)
        let date = try XCTUnwrap(cal.date(from: comps))
        XCTAssertEqual(YapFilmRebateStyle.quartzDateString(date, calendar: cal), "'26 12 26")
        comps = DateComponents(year: 2027, month: 1, day: 5)
        XCTAssertEqual(YapFilmRebateStyle.quartzDateString(try XCTUnwrap(cal.date(from: comps)), calendar: cal), "'27 01 05")

        // EV compensation math: dragging up (negative translation) brightens, clamps to [-2, +2].
        XCTAssertEqual(YapExposureCompensationPolicy.adjusted(from: 0, verticalTranslation: -85), 1.0, accuracy: 1e-6)
        XCTAssertEqual(YapExposureCompensationPolicy.adjusted(from: 0, verticalTranslation: 85), -1.0, accuracy: 1e-6)
        XCTAssertEqual(YapExposureCompensationPolicy.adjusted(from: 1.5, verticalTranslation: -400), 2.0, accuracy: 1e-6)
        XCTAssertEqual(YapExposureCompensationPolicy.adjusted(from: -1.5, verticalTranslation: 400), -2.0, accuracy: 1e-6)
        XCTAssertEqual(YapExposureCompensationPolicy.label(for: 0), "0.0 EV")
        XCTAssertEqual(YapExposureCompensationPolicy.label(for: 0.7), "+0.7 EV")
        XCTAssertEqual(YapExposureCompensationPolicy.label(for: -1.3), "-1.3 EV")

        // Quick-Snap share button & histogram fail closed under Privacy Lock.
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let quick = try block("private func quickShare(_ moment: YapVisualMoment) {", in: camera)
        XCTAssertTrue(quick.contains("guard !isLockedNow()"))
        XCTAssertTrue(quick.contains("!now.isLocked"))
        XCTAssertTrue(camera.contains("quickSharer.dismiss()"))
        XCTAssertTrue(camera.contains("histogram.purge()"))
        XCTAssertTrue(camera.contains("\"camera_quick_snap_button\""))
    }

    // MARK: - Helpers

    private var ios: URL {
        (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the line that closes it, by its indentation.
    private func block(_ opening: String, in code: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        let lineStart = code[..<start.lowerBound].lastIndex(of: "\n").map(code.index(after:)) ?? code.startIndex
        let indent = code[lineStart...].prefix { $0 == " " }
        let end = try XCTUnwrap(code.range(of: "\n\(indent)}", range: start.upperBound..<code.endIndex), opening)
        return String(code[start.lowerBound..<end.upperBound])
    }

    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                XCTFail("\(part) is missing, or comes too early", line: line)
                return
            }
            from = found.upperBound
        }
    }
}

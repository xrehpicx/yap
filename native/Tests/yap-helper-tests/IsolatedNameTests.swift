import XCTest
@testable import yap_helper

final class IsolatedNameTests: XCTestCase {
    func testConfiguredAppNameUsesWholeTakeAndRetry() throws {
        let app = try MakimaTrigger(phrase: "helium", action: .app, value: "Helium").hook(id: "browser")
        let names = IsolatedName(vocabulary: [], commands: [app])
        for (original, retry, expected) in [
            ("Ilium", "Ilium", "Helium"),
            ("Илим.", "Helium", "Helium."),
            ("Илим.", "Илим.", "Helium."),
            ("Или он", "Helium.", "Helium"),
            ("Или он", "Или он.", nil),
            ("Илим.", "William", nil),
            ("Илим.", "", nil),
            ("Илим.", "Helium browser", nil)
        ] {
            let name = try XCTUnwrap(names.candidate(for: original))
            XCTAssertEqual(names.confirmed(name, original: original, retry: retry), expected)
        }
        for other in ["Ilium bone", "William", "I like Helium", "Или", "Илим и Байкал", "Привет", "Ilium.org"] {
            XCTAssertNil(names.candidate(for: other), other)
        }
        // The ASR correction must never be treated as a voice command alias.
        let rules = MakimaTrigger.rules([app])
        XCTAssertNil(MakimaMatcher.match("Илим.", rules: rules))
        XCTAssertNil(MakimaMatcher.match("Ilium", rules: rules))
    }

    func testUnconfiguredConflictingOrUnrelatedNamesStayUnchanged() throws {
        let shortcut = try MakimaTrigger(phrase: "helium", action: .shortcut, value: "Helium").hook(id: "shortcut")
        let otherApp = try MakimaTrigger(phrase: "browser", action: .app, value: "Helium").hook(id: "browser")
        XCTAssertNil(IsolatedName(vocabulary: [], commands: [shortcut, otherApp]).candidate(for: "Ilium"))
        XCTAssertNil(IsolatedName(vocabulary: [], commands: []).candidate(for: "Илим."))
        let names = IsolatedName(vocabulary: ["Helium", "Ilium"], commands: [])
        XCTAssertNil(names.candidate(for: "Ilium"))
        XCTAssertNil(names.confirmed("Helium", original: "Илим", retry: "Ilium."))
        let custom = IsolatedName(vocabulary: ["Sonata"], commands: [])
        XCTAssertEqual(custom.candidate(for: "Соната"), "Sonata")
        XCTAssertEqual(custom.confirmed("Sonata", original: "Соната", retry: "Sonata."), "Sonata")
        XCTAssertNil(custom.confirmed("Sonata", original: "Соната", retry: "Соната"))
    }

    func testRetryKeepsOnsetAndEverythingAfterIt() throws {
        XCTAssertNil(IsolatedName.retryAudio([Float](repeating: 0, count: 16000)))
        let lead = [Float](repeating: 0, count: 4000)
        let words: [Float] = [0.2, 0.1] + lead + [-0.5]
        let audio = try XCTUnwrap(IsolatedName.retryAudio(lead + words))
        XCTAssertEqual(Array(audio.dropFirst(1000).dropLast(3000)), words)
    }
}

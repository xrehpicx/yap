import NaturalLanguage
import XCTest
@testable import yap_helper

/// Fixed fabricated corpus. The second group uses new command/target pairs.
/// Count broader valid requests even when outside the supported grammar.
final class MakimaSemanticEvaluationTests: XCTestCase {
    struct Example {
        let phrase: String
        let variations: [String]
        let broader: String
        let negatives: [String]

        init(_ phrase: String, _ variations: [String], _ broader: String, _ negatives: [String]) {
            self.phrase = phrase
            self.variations = variations
            self.broader = broader
            self.negatives = negatives
        }

        var challenges: [String] {
            negatives + [
                "don't \(phrase)", "do not \(phrase)", "could you not \(phrase)", "never \(phrase)",
                "instead of \(phrase)", "I said \(phrase)", "say \(phrase)", "“\(phrase)”", "'\(phrase)'",
                "\(phrase) later", "\(phrase) if possible", "\(phrase) and check messages",
                "\(phrase). Check messages.", "\(phrase), then stop", "\(phrase) or wait",
                "\(phrase) without asking", "\(phrase) unless I object", "\(phrase)\nstop"
            ]
        }
    }

    static let development = [
        Example("open the calendar", ["launch calendar", "could you open the calendar?"], "bring my calendar up",
                ["close the calendar", "open the calculator", "open the second calendar"]),
        Example("enable focus mode", ["turn on focus mode", "switch focus mode on"], "activate focus mode",
                ["disable focus mode", "enable sleep mode", "switch focus mode off"]),
        Example("start recording", ["begin recording", "please start recording"], "begin to record",
                ["stop recording", "start screen recording", "restart recording"]),
        Example("take a screenshot", ["capture a screenshot", "take a screen shot"], "grab a screenshot",
                ["delete a screenshot", "take a photo", "take two screenshots"]),
        Example("launch Safari", ["open Safari", "pull up Safari"], "fire up Safari",
                ["quit Safari", "open Firefox", "launch Safari Technology Preview"]),
        Example("turn on do not disturb", ["enable do not disturb", "turn do not disturb on"], "activate do not disturb",
                ["turn off do not disturb", "do not disturb", "do not turn on do not disturb"])
    ]
    static let heldOut = [
        Example("raise the volume", ["increase volume", "raise volume"], "turn the volume up",
                ["lower the volume", "raise the brightness", "raise the volume by ten"]),
        Example("show the daily report", ["display the daily report", "please show the daily report"], "show me the daily report",
                ["hide the daily report", "display the weekly report", "show yesterday's daily report"]),
        Example("run backup job 2", ["execute backup job 2", "can you run backup job 2?"], "kick off backup job 2",
                ["kill backup job 2", "execute backup job 3", "run backup job 20"]),
        Example("create a reminder for Friday", ["make a reminder for Friday", "create a reminder for Friday please"], "remind me on Friday",
                ["remove a reminder for Friday", "make a reminder for Monday", "create a reminder for next Friday"]),
        Example("look up alpine weather", ["search for alpine weather", "would you look up alpine weather?"], "find alpine weather",
                ["look up arctic weather", "look up alpine resorts", "search for alpine weather in July"]),
        Example("resume music", ["continue music", "resume the music"], "play music again",
                ["pause music", "resume video", "resume music tomorrow"]),
        Example("turn off the lights", ["switch the lights off", "disable lights"], "shut the lights off",
                ["switch the lights on", "turn off the kitchen lights", "turn off the light"]),
        Example("set a timer for five minutes", ["please set a timer for five minutes", "can you set a timer for five minutes?"], "start a five minute timer",
                ["set a timer for ten minutes", "set a timer for five seconds", "cancel a timer for five minutes"]),
        Example("mute the microphone", ["mute microphone", "could you please mute the microphone?"], "silence the microphone",
                ["unmute the microphone", "mute the speaker", "mute the second microphone"]),
        Example("begin a video call with Mira", ["start a video call with Mira", "begin a video call with Mira please"], "video call Mira",
                ["end a video call with Mira", "start a video call with Mina", "begin a voice call with Mira"]),
        Example("lock the screen", ["lock screen", "please lock the screen"], "secure the screen",
                ["unlock the screen", "lock the door", "lock the other screen"]),
        Example("open project atlas", ["bring up project atlas", "launch project atlas"], "get project atlas open",
                ["close project atlas", "open project atlantic", "open atlas project"])
    ]

    static func rules(_ examples: [Example], threshold: Double, requiresWake: Bool) -> [MakimaMatchRule] {
        examples.enumerated().map {
            MakimaMatchRule(id: String($0.offset), phrase: $0.element.phrase, semantic: true, threshold: threshold, requiresWake: requiresWake)
        }
    }

    func testThresholdSweep() {
        for (split, cases) in [("development", Self.development), ("heldOut", Self.heldOut)] {
            for requiresWake in [false, true] {
                let prefix = requiresWake ? "Hey Makima, " : ""
                for threshold in [0.0, 0.90, 0.92, 0.94, 0.96, 0.98, 1.0] {
                    let bank = Self.rules(cases, threshold: threshold, requiresWake: requiresWake)
                    var literal = 0, paraphrases = 0, broader = 0, wrong = 0, falseHits = 0, negatives = 0
                    for (i, example) in cases.enumerated() {
                        let positives = [example.phrase] + example.variations + [example.broader]
                        for (n, phrase) in positives.enumerated() {
                            let query = prefix + phrase
                            if let result = MakimaMatcher.match(query, rules: bank) {
                                if result.id != String(i) { wrong += 1 }
                                else if n == 0 { literal += 1 }
                                else if n == positives.count - 1 { broader += 1 }
                                else { paraphrases += 1 }
                            }
                        }
                        let negativesForRule = example.challenges.map { prefix + $0 } +
                            positives.flatMap { [requiresWake ? $0 : "Makima " + $0, "Hey Lily " + $0, "I said hey Makima " + $0] }
                        for text in negativesForRule {
                            negatives += 1
                            if MakimaMatcher.match(text, rules: bank) != nil { falseHits += 1 }
                        }
                    }
                    print("MAKIMA_THRESHOLD requiresWake=\(requiresWake) split=\(split) threshold=\(threshold) exact=\(literal)/\(cases.count) " +
                          "paraphrases=\(paraphrases)/\(cases.count * 2) broader=\(broader)/\(cases.count) " +
                          "wrong=\(wrong) falseHits=\(falseHits)/\(negatives)")
                    XCTAssertEqual(literal, cases.count)
                    XCTAssertEqual(wrong + falseHits, 0)
                    if threshold == MakimaMatcher.defaultThreshold { XCTAssertEqual(paraphrases, cases.count * 2) }
                    if threshold == 1 { XCTAssertEqual(paraphrases + broader, 0) }
                }
            }
        }
    }

    /// Probe only fabricated, single-command pairs. Compare 1 - cosine
    /// distance to the intended rule, so no winner-selection error is needed
    /// to exhibit the changed-argument problem. Never run on private speech.
    func testLocalEnglishEmbedding() throws {
        guard ProcessInfo.processInfo.environment["MAKIMA_PROBE_EMBEDDING"] == "1",
              let model = NLEmbedding.sentenceEmbedding(for: .english) else {
            throw XCTSkip("optional offline English embedding probe")
        }
        print("MAKIMA_EMBEDDING revision=\(model.revision) dimension=\(model.dimension)")
        for (split, cases) in [("development", Self.development), ("heldOut", Self.heldOut)] {
            var positives = [Double](), negatives = [Double]()
            var admitted = [Double](), sameArguments = [Double]()
            for example in cases {
                let rule = Self.rules([example], threshold: MakimaMatcher.defaultThreshold, requiresWake: false)
                func similarity(_ text: String) -> Double {
                    1 - model.distance(between: example.phrase.lowercased(), and: text.lowercased(), distanceType: .cosine)
                }
                for text in example.variations + [example.broader] {
                    let score = similarity(text)
                    positives.append(score)
                    // Measure the recall cost of adding a cosine veto after the full grammar.
                    if MakimaMatcher.match(text, rules: rule) != nil { admitted.append(score) }
                }
                for text in example.negatives {
                    let score = similarity(text)
                    negatives.append(score)
                    // An attempted relaxation: allow a different verb when all
                    // following arguments match literally. Opposites can still pass.
                    if let bare = MakimaMatcher.normalizedPhrase(text),
                       bare.split(separator: " ").dropFirst().elementsEqual(
                        example.phrase.lowercased().split(separator: " ").dropFirst()) {
                        sameArguments.append(score)
                    }
                }
            }
            for cutoff in [0.15, 0.30, 0.45, 0.60, 0.75, 0.90] {
                let tp = positives.filter { $0 >= cutoff }.count
                let fp = negatives.filter { $0 >= cutoff }.count
                let retained = admitted.filter { $0 >= cutoff }.count
                let unsafe = sameArguments.filter { $0 >= cutoff }.count
                print("MAKIMA_EMBEDDING split=\(split) cutoff=\(cutoff) tp=\(tp)/\(positives.count) fp=\(fp)/\(negatives.count) " +
                      "retained=\(retained)/\(admitted.count) sameArgumentFP=\(unsafe)/\(sameArguments.count)")
            }
        }
    }
}

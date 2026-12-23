import Accelerate
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

// MARK: - Formatting cost breakdown

enum LabFormat {
    /// `lab format --stdin [--rules-only]`: one JSON string per line in, its formatted text as one JSON
    /// string per line out. No LLM runs, and nothing is logged or stored. For `scripts/mine-preai-from-polish.py`,
    /// which sends no line over 192 KiB.
    static func lines(rulesOnly: Bool) throws {
        while let line = try boundedLine(from: stdin) {
            let said = try JSONDecoder().decode(String.self, from: line)
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var text = said
            Task.detached {
                text = await Dictation.finalizeDetailed(
                    from: said, format: true, localPolish: false, useFDT: !rulesOnly, screen: nil
                ).text
                done.signal()
            }
            done.wait()
            print(String(decoding: try JSONEncoder().encode(text), as: UTF8.self))
            fflush(stdout)
        }
    }

    static let maxLineBytes = 256 * 1024

    enum InputError: Error { case lineTooLong(limit: Int), unreadable }

    /// The next line without its newline, or nil at the end. Stops reading at `limit` bytes and throws, so an
    /// endless line is never held in memory. `readLine()` has no such limit.
    static func boundedLine(from file: UnsafeMutablePointer<FILE>, limit: Int = maxLineBytes) throws -> Data? {
        var line = Data()
        while true {
            let byte = getc(file)
            if byte == EOF {
                if ferror(file) != 0 { throw InputError.unreadable }
                return line.isEmpty ? nil : line
            }
            if byte == 0x0A { return line }
            guard line.count < limit else { throw InputError.lineTooLong(limit: limit) }
            line.append(UInt8(truncatingIfNeeded: byte))
        }
    }

    static func run(_ args: [String]) throws {
        if args.contains("--stdin") { return try lines(rulesOnly: args.contains("--rules-only")) }
        let manifest = value(of: "--manifest", in: args) ?? "/tmp/yap-lab/manifest.json"
        let data = try Data(contentsOf: URL(fileURLWithPath: manifest))
        let rows = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        let t0 = CFAbsoluteTimeGetCurrent()
        DisfluencyCleaner.shared.warmUp()
        Vocabulary.warmUp()
        Log.info("format warm-up \(Lab.ms(t0)) ms")
        var tot: [String: [Double]] = [:]
        for _ in 0..<3 {
            for row in rows {
                // Use an un-formatted, lower-cased variant of the reference as "raw ASR" text.
                let raw = (row["ref"] as! String)
                var t = CFAbsoluteTimeGetCurrent()
                var text = Formatter.format(raw)
                tot["rules", default: []].append(Lab.ms(t))
                t = CFAbsoluteTimeGetCurrent()
                text = DisfluencyCleaner.shared.clean(text)
                text = Formatter.tidy(text)
                tot["fdt65m", default: []].append(Lab.ms(t))
                t = CFAbsoluteTimeGetCurrent()
                text = SentenceRepairer.shared.repair(text)
                text = Formatter.tidy(text)
                tot["repair22m", default: []].append(Lab.ms(t))
                t = CFAbsoluteTimeGetCurrent()
                _ = Dictation.text(from: raw, format: true, screen: nil)
                tot["total", default: []].append(Lab.ms(t))
            }
        }
        for (k, v) in tot.sorted(by: { $0.key < $1.key }) {
            let s = v.sorted()
            print(k, "median", s[s.count / 2], "p90", s[Int(Double(s.count) * 0.9)], "max", s.last!)
        }
    }
}

// MARK: - Live typing feasibility

enum LabLiveType {
    /// Streams each clip (as fast as possible) and simulates "type the formatted partial as you speak".
    /// Reports how many characters would need fixing at key-up and how much flicker happened mid-take.
    static func run(_ args: [String]) throws {
        let manifest = value(of: "--manifest", in: args) ?? "/tmp/yap-lab/manifest.json"
        let clips = try Lab.loadManifest(manifest, limit: value(of: "--limit", in: args).map { Int($0)! })
        let mode = value(of: "--mode", in: args) ?? "raw-hold1"
        DisfluencyCleaner.shared.warmUp()
        let eng = try LabStream(shape: .init(left: 70, chunk: 7, right: 7))
        for clip in clips {
            eng.reset()
            var typed = ""  // what is in the target app
            var midBackspaces = 0
            var midTyped = 0
            var i = 0
            while i < clip.samples.count {
                let n = min(5120, clip.samples.count - i)
                eng.append(Array(clip.samples[i..<(i + n)]))
                try eng.process()
                i += n
                let committed = eng.text.trimmingCharacters(in: .whitespaces)
                var target: String
                switch mode {
                case "formatted":
                    // Type the fully formatted partial (formatter may rewrite earlier text → backspaces).
                    target = Lab.format(committed)
                    // strip final punctuation the formatter adds to an unfinished sentence
                    while let l = target.last, ".?!".contains(l) { target.removeLast() }
                default:
                    // Type committed raw words, holding back the last word (it may get punctuation).
                    var words = committed.split(separator: " ")
                    if !words.isEmpty { words.removeLast() }
                    target = words.joined(separator: " ")
                }
                let common = commonPrefix(typed, target)
                midBackspaces += typed.count - common
                midTyped += target.count - common
                typed = target
            }
            let final = Lab.format(try eng.finish())
            let common = commonPrefix(typed, final)
            let row: [String: Any] = [
                "id": clip.id, "chars": final.count, "typedBeforeKeyUp": typed.count,
                "keyUpBackspaces": typed.count - common, "keyUpType": final.count - common,
                "midBackspaces": midBackspaces, "midTyped": midTyped,
            ]
            let line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            FileHandle.standardOutput.write(line + Data("\n".utf8))
        }
    }

    static func commonPrefix(_ a: String, _ b: String) -> Int {
        var n = 0
        for (x, y) in zip(a, b) {
            if x != y { break }
            n += 1
        }
        return n
    }
}

// MARK: - Insertion

enum LabPaste {
    static func run(_ args: [String]) {
        print("AX trusted:", AXIsProcessTrusted())
        let n = Int(value(of: "--runs", in: args) ?? "15")!
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)

        // 1) Component costs (no target needed).
        var focusMs: [Double] = [], pbMs: [Double] = [], postMs: [Double] = [], snapMs: [Double] = []
        for _ in 0..<n {
            var t = CFAbsoluteTimeGetCurrent()
            _ = Inserter.focus()
            focusMs.append(Lab.ms(t))
            t = CFAbsoluteTimeGetCurrent()
            _ = Inserter.captureFocusSnapshot()
            snapMs.append(Lab.ms(t))
            t = CFAbsoluteTimeGetCurrent()
            pb.clearContents()
            pb.setString("yap lab paste probe", forType: .string)
            pbMs.append(Lab.ms(t))
            t = CFAbsoluteTimeGetCurrent()
            let src = CGEventSource(stateID: .hidSystemState)
            // Post a harmless key (F19 down/up) to time the event post itself.
            for d in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_F19), keyDown: d)?.post(tap: .cghidEventTap) }
            postMs.append(Lab.ms(t))
        }
        func p(_ name: String, _ v: [Double]) { let s = v.sorted(); print(name, "median", s[s.count / 2], "max", s.last!) }
        p("AX focus()", focusMs)
        p("captureFocusSnapshot", snapMs)
        p("pasteboard write", pbMs)
        p("CGEvent post x2", postMs)

        guard AXIsProcessTrusted(), args.contains("--textedit") else {
            if let saved { pb.clearContents(); pb.setString(saved, forType: .string) }
            return
        }
        // 2) Round trip into TextEdit: time until the text is actually in the document.
        let script = """
            tell application "TextEdit"
              activate
              make new document
            end tell
            """
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        usleep(800_000)
        let sys = AXUIElementCreateSystemWide()
        func focused() -> AXUIElement? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v) == .success else { return nil }
            return (v as! AXUIElement)
        }
        func valueOf(_ e: AXUIElement) -> String {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
            return v as? String ?? ""
        }
        guard let el = focused() else { print("no focused element"); return }
        let text = "The quick brown fox jumped over the lazy dog while we measured paste latency on Apple silicon."
        func waitFor(_ marker: String, _ t0: CFAbsoluteTime) -> Double {
            while CFAbsoluteTimeGetCurrent() - t0 < 2 {
                if valueOf(el).contains(marker) { return Lab.ms(t0) }
                usleep(100)
            }
            return -1
        }
        var cmdV: [Double] = [], axSet: [Double] = [], typing: [Double] = []
        for k in 0..<n {
            // Cmd+V (current Yap path, minus the AX focus query)
            let m1 = " \(text) [v\(k)]"
            var t = CFAbsoluteTimeGetCurrent()
            pb.clearContents(); pb.setString(m1, forType: .string)
            let src = CGEventSource(stateID: .hidSystemState)
            for d in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: d)!
                e.flags = .maskCommand
                e.post(tap: .cghidEventTap)
            }
            cmdV.append(waitFor("[v\(k)]", t))
            // AX direct insert (replace selection)
            let m2 = " \(text) [a\(k)]"
            t = CFAbsoluteTimeGetCurrent()
            AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, m2 as CFString)
            axSet.append(waitFor("[a\(k)]", t))
            // Unicode typing via CGEvent (20 UTF-16 units per event)
            let m3 = Array(" \(text) [t\(k)]".utf16)
            t = CFAbsoluteTimeGetCurrent()
            var idx = 0
            while idx < m3.count {
                let slice = Array(m3[idx..<min(idx + 20, m3.count)])
                for d in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: d)!
                    slice.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: $0.baseAddress) }
                    e.post(tap: .cghidEventTap)
                }
                idx += 20
            }
            typing.append(waitFor("[t\(k)]", t))
            usleep(50_000)
        }
        p("TextEdit Cmd+V → visible in AXValue", cmdV)
        p("TextEdit AX setSelectedText → visible", axSet)
        p("TextEdit CGEvent unicode typing → visible", typing)
        if let saved { pb.clearContents(); pb.setString(saved, forType: .string) }
    }
}

// MARK: - Audio front-end

import AVFoundation
import CoreAudio

enum LabAudio {
    static func run(_ args: [String]) {
        // 1) Resampler cost per 1024-frame 48 kHz tap buffer: AVAudioConverter (current) vs vDSP 3:1 FIR decimation.
        let n = 1024
        var x = [Float](repeating: 0, count: n * 200)
        for i in x.indices { x[i] = sinf(Float(i) * 0.05) * 0.3 }
        let rs = StreamingResampler()
        var t = CFAbsoluteTimeGetCurrent()
        var produced = 0
        for b in 0..<200 { produced += rs.process(Array(x[(b * n)..<((b + 1) * n)]), sampleRate: 48000).count }
        let avMs = Lab.ms(t) / 200
        // 3:1 decimation with a 48-tap windowed-sinc low-pass (cutoff ~7.2 kHz), keeping history across blocks.
        let taps = 48
        var h = [Float](repeating: 0, count: taps)
        for i in 0..<taps {
            let m = Float(i) - Float(taps - 1) / 2
            let fc: Float = 7200 / 48000
            let sinc = m == 0 ? 2 * fc : sinf(2 * .pi * fc * m) / (.pi * m)
            let w = 0.42 - 0.5 * cosf(2 * .pi * Float(i) / Float(taps - 1)) + 0.08 * cosf(4 * .pi * Float(i) / Float(taps - 1))
            h[i] = sinc * w
        }
        var hist = [Float](repeating: 0, count: taps - 1)
        var out = [Float](repeating: 0, count: n / 3 + 1)
        t = CFAbsoluteTimeGetCurrent()
        var phase = 0
        for b in 0..<200 {
            let buf = hist + Array(x[(b * n)..<((b + 1) * n)])
            let start = phase
            let count = (buf.count - taps + 1 - start + 2) / 3
            buf.withUnsafeBufferPointer { bp in
                vDSP_desamp(bp.baseAddress! + start, 3, h, &out, vDSP_Length(count), vDSP_Length(taps))
            }
            phase = start + count * 3 - (buf.count - taps + 1)
            hist = Array(buf.suffix(taps - 1))
        }
        let vdspMs = Lab.ms(t) / 200
        print(String(format: "resample 1024@48k→16k  AVAudioConverter %.4f ms/buffer   vDSP_desamp FIR48 %.4f ms/buffer (produced %d)", avMs, vdspMs, produced))

        // 2) Input device pipeline latency (from Core Audio properties, no capture needed).
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        func u32(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeInput) -> UInt32 {
            var v: UInt32 = 0
            var s = UInt32(4)
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(dev, &a, 0, nil, &s, &v)
            return v
        }
        var rate: Float64 = 0
        var rs2 = UInt32(8)
        var ra = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(dev, &ra, 0, nil, &rs2, &rate)
        var range = AudioValueRange()
        var rsz = UInt32(MemoryLayout<AudioValueRange>.size)
        var rr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSizeRange, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(dev, &rr, 0, nil, &rsz, &range)
        let lat = u32(kAudioDevicePropertyLatency), safety = u32(kAudioDevicePropertySafetyOffset)
        let buf = u32(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal)
        print("input device \(dev) @ \(rate) Hz: latency \(lat) fr, safety \(safety) fr, IO buffer \(buf) fr (allowed \(range.mMinimum)…\(range.mMaximum))")
        let msPer = 1000 / rate
        print(String(format: "  → HW+safety+IO ≈ %.1f ms; + AVAudioEngine 1024-frame tap ≈ %.1f ms worst-case; with 64-frame IO + 64 tap ≈ %.1f ms",
                     Double(lat + safety + buf) * msPer, Double(lat + safety + buf + 1024) * msPer, Double(lat + safety + 64 + 64) * msPer))
    }
}

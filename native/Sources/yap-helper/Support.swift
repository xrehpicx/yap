import Foundation
import ServiceManagement

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static let config = home.appendingPathComponent(".config/yap/config.json")
    static let support = home.appendingPathComponent("Library/Application Support/yap", isDirectory: true)
    static let state = support.appendingPathComponent("state.json")
    static let history = support.appendingPathComponent("history.jsonl")
    static let log = home.appendingPathComponent("Library/Logs/yap/yap.log")

    static func ensureDirectories() {
        for url in [support, log.deletingLastPathComponent(), config.deletingLastPathComponent()] {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled: return "Enabled"
        case .requiresApproval: return "Needs approval in System Settings"
        case .notRegistered, .notFound: return "Off"
        @unknown default: return "Unknown"
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Error? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            Log.info("login item \(enabled ? "enable" : "disable") failed: \(error.localizedDescription)")
            return error
        }
    }
}

enum SystemChecks {
    /// Reads macOS Keyboard → "Press 🌐 key to": 0 = Do Nothing, 1 = Change Input Source, 2 = Emoji, 3 = Dictation.
    static var fnKeyUsageType: Int {
        guard let suite = UserDefaults(suiteName: "com.apple.HIToolbox"),
              let raw = suite.object(forKey: "AppleFnUsageType")
        else { return 0 }
        if let value = raw as? Int { return value }
        if let value = raw as? NSNumber { return value.intValue }
        return 0
    }

    static var isFnKeyFree: Bool { fnKeyUsageType == 0 }
}

enum Log {
    private static let queue = DispatchQueue(label: "yap.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// When true, lines are appended to `Paths.log` as well as stderr.
    static var writesToFile = false

    static func info(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            FileHandle.standardError.write(Data(line.utf8))
            guard writesToFile else { return }
            if let handle = try? FileHandle(forWritingTo: Paths.log) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: Paths.log)
            }
        }
    }
}

struct Config: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case hold, toggle

        var label: String {
            switch self {
            case .hold: return "Hold to talk"
            case .toggle: return "Press to toggle"
            }
        }
    }

    enum Paste: String, Codable, CaseIterable {
        case auto, always, clipboard

        var label: String {
            switch self {
            case .auto: return "Auto (paste into text fields, copy otherwise)"
            case .always: return "Always paste"
            case .clipboard: return "Clipboard only"
            }
        }
    }

    /// How many hotkeys can start a dictation, the main one included.
    static let maxHotkeys = 5

    /// The main hotkey, the one menus and hints name.
    var hotkey = "fn"
    /// More hotkeys that also start a dictation, up to `maxHotkeys - 1` of them.
    var extraHotkeys: [String] = []
    /// Off from the menu bar switch or `yap off`: no hotkey, no screen reading, microphone released.
    var paused = false
    var mode = Mode.hold
    var model = ModelID.fluidPro.rawValue
    var paste = Paste.auto
    var format = true
    var restoreClipboard = true
    var trailingSpace = true
    var sounds = true
    var hud = true
    var history = true
    /// Bundle identifiers of apps where Yap presses Return after pasting; "*" means every app.
    var sendApps: [String] = []
    /// Read the words on screen and listen for them, so names and jargon come out right.
    var screenContext = true
    /// Watch briefly after pasting and automatically learn spelling fixes you make.
    var learnFromEdits = true
    /// Check GitHub Releases in the background and notify when a newer version is available.
    var checkForUpdates = true
    /// Automatically download, verify, install, and relaunch when a newer release is found.
    var autoUpdate = false
    /// Words to always listen for, in addition to those on screen.
    var vocabulary: [String] = []
    /// Log extra detail, including the words picked from the screen. Off by default.
    var debug = false
    var replacements: [String: String] = [:]

    init() {}

    // Every key is optional on disk so a partial config file still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? hotkey
        extraHotkeys = try c.decodeIfPresent([String].self, forKey: .extraHotkeys) ?? extraHotkeys
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? paused
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? mode
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? model
        paste = try c.decodeIfPresent(Paste.self, forKey: .paste) ?? paste
        format = try c.decodeIfPresent(Bool.self, forKey: .format) ?? format
        restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? restoreClipboard
        trailingSpace = try c.decodeIfPresent(Bool.self, forKey: .trailingSpace) ?? trailingSpace
        sounds = try c.decodeIfPresent(Bool.self, forKey: .sounds) ?? sounds
        hud = try c.decodeIfPresent(Bool.self, forKey: .hud) ?? hud
        history = try c.decodeIfPresent(Bool.self, forKey: .history) ?? history
        sendApps = try c.decodeIfPresent([String].self, forKey: .sendApps) ?? sendApps
        screenContext = try c.decodeIfPresent(Bool.self, forKey: .screenContext) ?? screenContext
        learnFromEdits = try c.decodeIfPresent(Bool.self, forKey: .learnFromEdits) ?? learnFromEdits
        checkForUpdates = try c.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? checkForUpdates
        autoUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? autoUpdate
        vocabulary = try c.decodeIfPresent([String].self, forKey: .vocabulary) ?? vocabulary
        debug = try c.decodeIfPresent(Bool.self, forKey: .debug) ?? debug
        replacements = try c.decodeIfPresent([String: String].self, forKey: .replacements) ?? replacements
    }

    var usesVocabulary: Bool { screenContext || !vocabulary.isEmpty }

    /// Every hotkey, the main one first. Setting it makes the first one the main hotkey and drops
    /// repeats, however they are spelled; an empty list falls back to fn.
    var hotkeys: [String] {
        get { [hotkey] + extraHotkeys }
        set {
            var unique: [String] = []
            for hotkey in newValue where !unique.contains(where: { HotkeySpec.same($0, hotkey) }) {
                unique.append(hotkey)
            }
            hotkey = unique.first ?? "fn"
            extraHotkeys = Array(unique.dropFirst().prefix(Self.maxHotkeys - 1))
        }
    }

    func sendsReturn(in bundleID: String?) -> Bool {
        sendApps.contains("*") || bundleID.map(sendApps.contains) == true
    }

    /// Updates one key in the config file, keeping everything else as the user wrote it.
    static func persist(_ key: String, _ value: Any) {
        Paths.ensureDirectories()
        let existing = (try? Data(contentsOf: Paths.config)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        var object = existing as? [String: Any] ?? [:]
        object[key] = value
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        else { return }
        data.append(0x0A)
        try? data.write(to: Paths.config, options: .atomic)
    }

    /// Writes the entire config atomically to `Paths.config`.
    func save(to url: URL = Paths.config) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard var data = try? encoder.encode(self) else { return }
        data.append(0x0A)
        try? data.write(to: url, options: .atomic)
    }

    static func load(from url: URL = Paths.config) -> Config {
        guard let data = try? Data(contentsOf: url) else { return Config() }
        do {
            return try JSONDecoder().decode(Config.self, from: data)
        } catch {
            Log.info("config: could not parse \(url.path) (\(error.localizedDescription)); using defaults")
            return Config()
        }
    }
}

/// Snapshot of the daemon that the `yap` CLI reads for `status` and `doctor`.
struct DaemonState: Codable, Equatable {
    var pid = ProcessInfo.processInfo.processIdentifier
    var phase = "starting"
    var model = ""
    var modelReady = false
    /// The main hotkey.
    var hotkey = ""
    /// Every hotkey Yap is listening for, the main one first.
    var hotkeys: [String] = []
    var hotkeyActive = false
    var paused = false
    var accessibility = false
    var microphone = "unknown"
    var error: String?

    func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: Paths.state, options: .atomic)
    }
}

struct HistoryEntry: Codable, Identifiable, Equatable {
    let at: String
    let text: String
    let raw: String?
    let audioSeconds: Double?
    let transcribeMs: Double?
    let delivery: String

    var id: String { "\(at)-\(text.prefix(24))" }

    var date: Date? {
        Self.dateParser.date(from: at)
    }

    /// Shared, since making a formatter costs far more than using one.
    private static let dateParser = ISO8601DateFormatter()
}

enum History {
    /// The most recent dictations, newest first.
    static func recent(_ limit: Int, from url: URL = Paths.history) -> [String] {
        entries(limit: limit, from: url).map(\.text)
    }

    /// Structured history entries, newest first.
    static func entries(limit: Int? = nil, from url: URL = Paths.history) -> [HistoryEntry] {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = contents.split(separator: "\n")
        let slice = limit.map { lines.suffix($0) } ?? lines[...]
        let decoder = JSONDecoder()
        return slice.reversed().compactMap { line in
            try? decoder.decode(HistoryEntry.self, from: Data(line.utf8))
        }
    }

    static func clear(at url: URL = Paths.history) {
        try? FileManager.default.removeItem(at: url)
    }

    /// `raw` is the model's output, recorded only when formatting changed it.
    static func append(
        text: String, raw: String?, audioSeconds: Double, transcribeMs: Double, delivery: String,
        to url: URL = Paths.history
    ) {
        var entry: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "text": text,
            "audioSeconds": (audioSeconds * 100).rounded() / 100,
            "transcribeMs": transcribeMs.rounded(),
            "delivery": delivery,
        ]
        if let raw, raw != text { entry["raw"] = raw }
        guard var data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url)
        }
    }
}

import AVFoundation

/// macOS's own synthesizer with the user's Personal Voice, as Yap uses it. Tests bring their own.
protocol PersonalVoiceSynthesizer: AnyObject {
    /// Never asks the user anything.
    var authorization: PersonalVoiceAuthorization { get }
    /// The user's voice, or nil when there is none. May take a moment; any thread.
    func voiceIdentifier() -> String?
    /// Speaks to the speakers. `ended` is called once, on the main thread, however it ends.
    func speak(_ text: String, voice: String, ended: @escaping () -> Void)
    func stop()
}

enum PersonalVoiceAuthorization: Equatable {
    case notDetermined, denied, unsupported, authorized
}

/// Reads text back in the user's own voice, when they switched that on and allowed it, and only
/// for text they asked to hear by hand.
///
/// It only ever plays. The voice is in no buffer, file, export or sync of Yap's, and nothing that
/// speaks for itself (MAKIMA, hooks, agents) can reach it. When it may not speak it says why, and
/// neither puts another voice in its place nor steps in for one. Main thread.
final class PersonalVoiceReader {
    enum Call: Equatable { case none, active, unknown }

    enum Refusal: Equatable {
        case notAllowed, noVoice, onCall, callUnknown, nothingToRead, locked

        var message: (title: String, detail: String?) {
            switch self {
            case .notAllowed: return ("Personal Voice isn’t allowed yet", "Settings → Read Aloud & MAKIMA")
            case .noVoice: return ("No Personal Voice on this Mac", "Make one in System Settings → Accessibility")
            case .onCall: return ("Not during a call", "Personal Voice stays silent")
            case .callUnknown: return ("Personal Voice stays silent", "Yap can’t tell if you’re on a call")
            case .nothingToRead: return ("Nothing to read", nil)
            case .locked: return ("Personal Voice stays silent", "Privacy Lock, the Ambient Vault or this Mac is locked")
            }
        }
    }

    static let checkInterval: TimeInterval = 1

    var isEnabled = false {
        didSet { if !isEnabled { stop() } }
    }
    /// Asked for with every text. Nil, as it is until the app says otherwise, keeps it silent, and
    /// one that is taken back meanwhile ends the reading.
    var pass: () -> MacPrivacyPass? = { nil }
    var onRefusal: (Refusal) -> Void = { _ in }
    /// True from before the first sound to after the last. See `MacSystemActions.setReadBackActive`.
    var onActive: (Bool) -> Void = { _ in }

    private let synthesizer: any PersonalVoiceSynthesizer
    private let call: @Sendable () -> Call
    private let queue = DispatchQueue(label: "yap.personal-voice", qos: .userInitiated)
    /// Counts readings, so that what an earlier one was waiting for is not taken for this one's.
    private var reading = 0
    private var isStarting = false
    private(set) var isSpeaking = false {
        didSet { if isSpeaking != oldValue { onActive(isSpeaking) } }
    }
    private var watch: Timer?

    init(synthesizer: any PersonalVoiceSynthesizer = SystemPersonalVoice(), call: @escaping @Sendable () -> Call = PersonalVoiceReader.currentCall) {
        self.synthesizer = synthesizer
        self.call = call
    }

    /// False when it is switched off, and this is not its to read. True when it reads the text, or
    /// said why it does not.
    @discardableResult
    func read(_ text: String) -> Bool {
        guard isEnabled else { return false }
        stop()
        guard let pass = pass() else {
            onRefusal(.locked)
            return true
        }
        guard synthesizer.authorization == .authorized else {
            onRefusal(.notAllowed)
            return true
        }
        let clean = SpeechFormatter.clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            onRefusal(.nothingToRead)
            return true
        }
        isStarting = true
        let reading = reading, call = call, synthesizer = synthesizer
        queue.async { [weak self] in
            // Both ask other parts of macOS, and can take a while.
            let voice = synthesizer.voiceIdentifier(), now = call()
            DispatchQueue.main.async { self?.start(clean, reading: reading, pass: pass, voice: voice, call: now) }
        }
        return true
    }

    private func start(_ text: String, reading: Int, pass: MacPrivacyPass, voice: String?, call: Call) {
        guard reading == self.reading, isStarting else { return }
        isStarting = false
        guard isEnabled, synthesizer.authorization == .authorized else { return onRefusal(.notAllowed) }
        guard let voice else { return onRefusal(.noVoice) }
        if let refusal = Self.refusal(for: call) { return onRefusal(refusal) }
        // Last, and asked again: finding the voice took a moment.
        guard pass.isValid else { return onRefusal(.locked) }
        isSpeaking = true
        synthesizer.speak(text, voice: voice) { [weak self] in
            guard let self, reading == self.reading else { return }
            self.finish()
        }
        // A lock stops it at once (`MacSystemPack.privacyClosed`). This is for one nobody told of.
        let watch = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            guard pass.isValid else {
                self?.stop()
                return
            }
            self?.checkCall()
        }
        RunLoop.main.add(watch, forMode: .common)
        self.watch = watch
    }

    static func refusal(for call: Call) -> Refusal? {
        switch call {
        case .none: return nil
        case .active: return .onCall
        case .unknown: return .callUnknown
        }
    }

    /// A call that begins while it is speaking ends it.
    func checkCall() {
        let reading = reading, call = call
        queue.async { [weak self] in
            let now = call()
            DispatchQueue.main.async {
                guard let self, reading == self.reading, self.isSpeaking, let refusal = Self.refusal(for: now) else { return }
                self.stop()
                self.onRefusal(refusal)
            }
        }
    }

    /// True when there was something to stop.
    @discardableResult
    func stop() -> Bool {
        let wasBusy = isStarting || isSpeaking
        let wasSpeaking = isSpeaking
        reading &+= 1
        isStarting = false
        if wasSpeaking { synthesizer.stop() }
        finish()
        return wasBusy
    }

    private func finish() {
        watch?.invalidate()
        watch = nil
        isSpeaking = false
    }

    /// Stricter than `CallAudioGuard` is with a click: on headphones too, the user's own voice does
    /// not talk over their call, and when macOS cannot say who has the microphone it stays silent.
    /// `microphoneUsers` is nil also when only one of them could not be told.
    static func call(allowsSound: Bool, microphoneUsers: [CallAudioGuard.MicrophoneUser]?, ownPID: pid_t = getpid()) -> Call {
        guard allowsSound else { return .active }
        guard let microphoneUsers else { return .unknown }
        let isOnCall = microphoneUsers.contains {
            CallAudioGuard.mayBeOnACall($0, ownPID: ownPID, ownBundleIDs: CallAudioGuard.ownBundleIDs)
        }
        return isOnCall ? .active : .none
    }

    @Sendable static func currentCall() -> Call {
        call(allowsSound: CallAudioGuard.allowsSoundNow(), microphoneUsers: CallAudioGuard.identifiedMicrophoneUsers())
    }
}

/// `AVSpeechSynthesizer`, kept to `speak`: Yap never asks it for the audio itself.
final class SystemPersonalVoice: NSObject, PersonalVoiceSynthesizer, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        return synthesizer
    }()
    private var ended: (utterance: AVSpeechUtterance, tell: () -> Void)?

    var authorization: PersonalVoiceAuthorization { Self.read(AVSpeechSynthesizer.personalVoiceAuthorizationStatus) }

    private static func read(_ status: AVSpeechSynthesizer.PersonalVoiceAuthorizationStatus) -> PersonalVoiceAuthorization {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .unsupported: return .unsupported
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    /// Shows macOS's question. Only for the button in Settings.
    static func askForPermission(_ answered: @escaping (PersonalVoiceAuthorization) -> Void) {
        AVSpeechSynthesizer.requestPersonalVoiceAuthorization { status in
            DispatchQueue.main.async { answered(read(status)) }
        }
    }

    func voiceIdentifier() -> String? {
        AVSpeechSynthesisVoice.speechVoices().first { $0.voiceTraits.contains(.isPersonalVoice) }?.identifier
    }

    func speak(_ text: String, voice: String, ended: @escaping () -> Void) {
        // An utterance without a voice would be read in the system's.
        guard let voice = AVSpeechSynthesisVoice(identifier: voice), voice.voiceTraits.contains(.isPersonalVoice) else { return ended() }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        self.ended = (utterance, ended)
        synthesizer.speak(utterance)
    }

    func stop() {
        ended = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func finished(_ utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [self] in
            guard let ended, ended.utterance === utterance else { return }
            self.ended = nil
            ended.tell()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finished(utterance) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finished(utterance) }
}

import AVFoundation
import Combine
import Foundation
import YapCore

/// Which microphone Yap is listening through, which others there are, and moving to one of them
/// while something is being recorded.
///
/// Moving is a change of the audio session's input and nothing else. `YapSpeechService` answers
/// the new route as it answers AirPods being put in: a new engine on it, into the same recording.
///
/// The audio session can keep whoever asks it something waiting, so it is only asked on a queue
/// of its own. Nothing here is logged but the kind of microphone.
@MainActor
final class YapLiveMicRoute: ObservableObject {
    static let shared = YapLiveMicRoute()

    /// The one in use. `nil` while no microphone is open.
    @Published private(set) var current: YapLiveMicInput?
    @Published private(set) var inputs: [YapLiveMicInput] = []
    /// The one picked in Yap's own list; `nil` when iOS chooses.
    @Published private(set) var pickedID: String?
    /// iOS would not move to the one that was picked last.
    @Published private(set) var wasRefused = false

    private let queue = DispatchQueue(label: "com.yap-dictate.ios.live-mic", qos: .userInitiated)
    private var observer: NSObjectProtocol?

    /// The pick, where the audio engine's queue can read it as it sets the session up.
    private nonisolated static let pick = Pick()

    private final class Pick: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?

        var id: String? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Reads the route again. Cheap to ask for: a view does so when it appears.
    func refresh() {
        queue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            let current = session.currentRoute.inputs.first.map(YapLiveMicInput.init(port:))
            let inputs = YapLiveMicInput.ordered((session.availableInputs ?? []).map(YapLiveMicInput.init(port:)))
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.current != current { self.current = current }
                if self.inputs != inputs { self.inputs = inputs }
            }
        }
    }

    /// Moves to `input`, or with `nil` leaves the choice to iOS. It holds until Yap is closed,
    /// and for as long as that microphone is there.
    func select(_ input: YapLiveMicInput?) {
        pickedID = input?.id
        wasRefused = false
        Self.pick.id = input?.id
        yapLog(.audio, "mic.picked", ["kind": input?.kind.rawValue ?? "automatic"])
        queue.async { [weak self] in
            let isDone = Self.move(AVAudioSession.sharedInstance(), to: input?.id)
            Task { @MainActor [weak self] in
                guard let self, self.pickedID == input?.id else { return }
                self.wasRefused = !isDone
                self.refresh()
            }
        }
    }

    /// iOS's own picker is about to be shown, and what is chosen there is to stay chosen.
    func leaveChoiceToSystemPicker() {
        guard pickedID != nil else { return }
        pickedID = nil
        Self.pick.id = nil
    }

    /// Called as the audio session is set up, on the audio engine's queue. Does nothing unless
    /// something was picked in Yap's own list: iOS keeps what was chosen in its picker by itself.
    nonisolated static func applyPick(to session: AVAudioSession) {
        guard let id = pick.id else { return }
        move(session, to: id)
    }

    @discardableResult
    private nonisolated static func move(_ session: AVAudioSession, to id: String?) -> Bool {
        do {
            guard let id else {
                try session.setPreferredInput(nil)
                return true
            }
            guard let port = session.availableInputs?.first(where: { $0.uid == id }) else { return false }
            if session.preferredInput?.uid != id {
                try session.setPreferredInput(port)
            }
            return true
        } catch {
            yapLog(.audio, "mic.pick_refused", ["code": YapDiagnosticLog.code(for: error)])
            return false
        }
    }
}

private extension YapLiveMicInput {
    init(port: AVAudioSessionPortDescription) {
        self.init(id: port.uid, name: port.portName, portType: port.portType.rawValue)
    }
}

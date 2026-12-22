import AVFoundation
import UIKit
import YapCore

/// Plays the sounds Yap makes as it starts and stops listening.
///
/// A recording's audio session is never touched from here: a sound goes out through it as it
/// is, wherever it is routed. `YapSoundRoute` says when there is a session to play through. The
/// only one ever set up here is `.ambient`, for a preview in Settings while nothing else is
/// going on.
@MainActor
final class YapSoundEffects {
    static let shared = YapSoundEffects()

    /// The sounds of the pack in use, each made the first time it is played.
    private var players: [YapSoundCue: AVAudioPlayer] = [:]
    private var pack = YapSoundPack.default
    /// When the sound being played is over, on the system's uptime clock.
    private var endsAt: TimeInterval = 0

    private init() {
        let center = NotificationCenter.default
        // Players do not survive a reset of the media services, and are quickly made again.
        for name in [UIApplication.didReceiveMemoryWarningNotification, AVAudioSession.mediaServicesWereResetNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.players.removeAll() }
            }
        }
    }

    /// How much longer a sound is playing. The microphone engine is let go of after it: the
    /// audio session goes with the engine, and would cut the sound off.
    var remaining: TimeInterval {
        max(0, endsAt - ProcessInfo.processInfo.systemUptime)
    }

    /// Returns whether the sound is playing.
    @discardableResult
    func play(_ cue: YapSoundCue, in pack: YapSoundPack, through route: YapSoundRoute) -> Bool {
        switch route {
        case .none:
            return false
        case .activeSession:
            break
        case .ambientSession:
            let session = AVAudioSession.sharedInstance()
            if session.category != .ambient {
                do {
                    try session.setCategory(.ambient)
                } catch {
                    // Whatever the session is set to now could stop other apps' audio.
                    yapLog(.audio, "sound.session_refused", ["code": YapDiagnosticLog.code(for: error)])
                    return false
                }
            }
        }
        guard let player = player(for: cue, in: pack) else { return false }
        // One that is still playing starts over.
        player.currentTime = 0
        guard player.play() else { return false }
        endsAt = ProcessInfo.processInfo.systemUptime + player.duration + 0.05
        return true
    }

    private func player(for cue: YapSoundCue, in pack: YapSoundPack) -> AVAudioPlayer? {
        if pack != self.pack {
            players.removeAll()
            self.pack = pack
        }
        if let player = players[cue] { return player }
        do {
            let player = try AVAudioPlayer(data: pack.wav(for: cue), fileTypeHint: AVFileType.wav.rawValue)
            players[cue] = player
            return player
        } catch {
            yapLog(.audio, "sound.unplayable", ["code": YapDiagnosticLog.code(for: error)])
            return nil
        }
    }
}

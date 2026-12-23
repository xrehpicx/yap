import Combine
import Foundation
import YapCore

/// The microphone's level for the hardware decks: the bars of a screen, the marks round a
/// platter, and the lamps of the hour ring.
///
/// It reads the level five times a second while Ambient Listening or a meeting is taking
/// audio in, and only then. A meeting already reads the level for its own waveform
/// (`YapAppModel.meterMeetingLevel`) and hands each reading on to here; with Ambient
/// Listening alone, this asks the microphone itself. Reading the level takes it
/// (`takeAmbientLevel`), so only one of the two ever asks.
///
/// Decks are told about a new level only while one of them is on screen (`watch`), so the
/// rest of the app is not redrawn five times a second for a meter nobody is looking at.
/// The hour ring is kept up either way: its lamps are the whole hour, not what happened
/// while the tab was open.
@MainActor
final class YapDeckMeter: ObservableObject {
    static let shared = YapDeckMeter()

    /// The level right now, 0 to 1. Zero while nothing is being taken in.
    private(set) var level: Double = 0
    /// The last minute or so, oldest first.
    private(set) var history = YapDeckLevelHistory(capacity: 120)
    /// What was heard in each part of this hour.
    private(set) var hour = YapDeckHourRing(lamps: 90)
    /// What was heard in each part of the meeting being recorded, by how far into it.
    private(set) var meeting = YapDeckHourRing(lamps: 90)
    /// Goes up with every reading, for views that only need to know that there is one.
    private(set) var tick = 0

    private weak var app: YapAppModel?
    private var timer: Timer?
    private var subscriptions = Set<AnyCancellable>()
    private var watchers = 0
    #if targetEnvironment(simulator)
    private var simulatedTicks = 0
    #endif

    static let interval: TimeInterval = 0.2

    /// Called once by the app model.
    func attach(to app: YapAppModel) {
        self.app = app
        subscriptions.removeAll()
        app.$isAmbientListening
            .combineLatest(app.$activeMeeting.map { $0?.id })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] listening, meeting in
                self?.captureChanged(isListening: listening, meeting: meeting)
            }
            .store(in: &subscriptions)
    }

    /// A deck is on screen and wants to hear of every reading. Balanced by `unwatch`.
    func watch() {
        watchers += 1
    }

    func unwatch() {
        watchers = max(0, watchers - 1)
    }

    private var meetingID: UUID?

    private func captureChanged(isListening: Bool, meeting: UUID?) {
        if meeting != meetingID {
            meetingID = meeting
            self.meeting.reset()
        }
        if isListening || meeting != nil {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.read()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
            level = 0
            history.reset()
            publish()
        }
    }

    /// A meeting's own meter read the level: it is this meter's reading too.
    func noteMeetingLevel(_ level: Double, elapsed: TimeInterval) {
        meetingLevel = level
        meeting.record(level: level, at: Date(timeIntervalSince1970: elapsed))
    }

    private var meetingLevel: Double?

    private func read() {
        guard let app else { return }
        let reading: Double
        if app.activeMeeting != nil {
            // The meeting's meter has the microphone's level, and reads zero while it is
            // paused. Taken once: a reading that is not renewed is silence.
            reading = app.isMeetingPaused ? 0 : (meetingLevel ?? 0)
            meetingLevel = nil
        } else if app.isAmbientPaused {
            reading = 0
        } else {
            #if targetEnvironment(simulator)
            // No microphone here: a level that moves like the scripted conversation.
            simulatedTicks += 1
            let phase = Double(simulatedTicks)
            reading = 0.12 + 0.6 * abs(sin(phase * 0.55) * cos(phase * 0.21))
            #else
            reading = app.speechService.takeAmbientLevel()
            #endif
        }
        level = reading
        history.push(reading)
        hour.record(level: reading, at: Date())
        publish()
    }

    private func publish() {
        tick &+= 1
        guard watchers > 0 else { return }
        objectWillChange.send()
    }
}

import AVFoundation
import CallKit
import EventKit
import SwiftUI
import YapCore

/// Two minutes before a meeting: who is coming, what is still open with them and what it was
/// about last time, as `YapPreMeetingWhisperBriefEngine` puts it. On the screen for whoever holds
/// the iPhone, and said only into headphones and only when asked.
///
/// The calendar is read only once "Brief Me" was tapped, on this iPhone, and nothing of it is
/// kept but which meetings have been briefed (no title and no name).
@MainActor
final class YapWhisperBriefModel: ObservableObject {
    private static let ledgerKey = "yap.whisper-brief.ledger"

    @Published private(set) var brief: YapWhisperBrief?
    @Published private(set) var isSpeaking = false
    @Published private(set) var canSpeak = false
    @Published private(set) var access = EKEventStore.authorizationStatus(for: .event)

    private let events = EKEventStore()
    private let calls = CXCallObserver()
    private let voice = AVSpeechSynthesizer()
    private var claim: YapAudioSessionClaims.Claim?
    private var watch: Task<Void, Never>?
    private var engine: YapPreMeetingWhisperBriefEngine

    init() {
        let ledger = UserDefaults.standard.data(forKey: Self.ledgerKey)
            .flatMap { try? JSONDecoder().decode(YapWhisperBriefLedger.self, from: $0) }
        engine = YapPreMeetingWhisperBriefEngine(ledger: ledger ?? YapWhisperBriefLedger())
        YapAudiblePlayback.shared.register(self) { [weak self] in
            self.map { $0.isSpeaking || $0.voice.isSpeaking } ?? false
        }
    }

    func askForCalendar(_ app: YapAppModel, _ library: YapEditorialLibraryModel) {
        Task {
            _ = try? await events.requestFullAccessToEvents()
            access = EKEventStore.authorizationStatus(for: .event)
            refresh(app, library)
        }
    }

    /// Looks again. With the lock on, nothing is read and what was there is gone.
    func refresh(_ app: YapAppModel, _ library: YapEditorialLibraryModel) {
        guard app.pureYapGate.isOpen else {
            stop(app)
            brief = nil
            return
        }
        guard access == .fullAccess, !isSpeaking else { return }
        let now = Date()
        let real = context(app)
        // On the screen nobody else hears it: only the locks count, and not the headphones.
        var onScreen = real
        (onScreen.route, onScreen.isCallActive, onScreen.isDictationActive) = (.airPods, false, false)
        guard case .speak(let next) = engine.preview(
            events: upcoming(now), history: history(app, library), context: onScreen, now: now
        ) else {
            brief = nil
            return
        }
        brief = next
        canSpeak = YapPreMeetingWhisperBriefEngine.refusal(for: real) == nil
    }

    func dismiss(_ app: YapAppModel) {
        let now = Date()
        for event in upcoming(now) where event.id == brief?.eventID { engine.dismiss(event, now: now) }
        keepLedger()
        stop(app)
        brief = nil
    }

    func speak(_ app: YapAppModel, _ library: YapEditorialLibraryModel) {
        let now = Date()
        guard !isSpeaking, case .speak(let next) = engine.nextBrief(
            events: upcoming(now), history: history(app, library), context: context(app), now: now
        ) else {
            refresh(app, library)
            return
        }
        keepLedger()
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { _ in }
        self.claim = claim
        let session = AVAudioSession.sharedInstance()
        guard !mustWait, (try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])) != nil,
              (try? session.setActive(true)) != nil,
              YapPreMeetingWhisperBriefEngine.refusal(for: context(app)) == nil else {
            stop(app)
            return
        }
        brief = next
        isSpeaking = true
        voice.speak(AVSpeechUtterance(string: next.text))
        watch = Task { [weak self] in
            let end = Date().addingTimeInterval(next.maxDurationSeconds)
            while let self, !Task.isCancelled, Date() < end, self.voice.isSpeaking,
                  YapPreMeetingWhisperBriefEngine.refusal(for: self.context(app)) == nil {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled else { return }
            self?.stop(app)
            self?.brief = nil
        }
    }

    func stop(_ app: YapAppModel) {
        watch?.cancel()
        voice.stopSpeaking(at: .immediate)
        isSpeaking = false
        guard let claim else { return }
        self.claim = nil
        app.speechService.releaseAudioSession(claim)
    }

    private func keepLedger() {
        UserDefaults.standard.set(try? JSONEncoder().encode(engine.ledger), forKey: Self.ledgerKey)
    }

    /// Said only when it is tapped, so a Focus that is on is the user's own to talk over.
    private func context(_ app: YapAppModel) -> YapWhisperBriefContext {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return YapWhisperBriefContext(
            route: YapAudioOutputRoute(ports: outputs.map(\.portType.rawValue), names: outputs.map(\.portName)),
            gate: app.pureYapGate, isCallActive: calls.calls.contains { !$0.hasEnded },
            // Ambient as well: to be heard, the brief would have to take the audio session from it.
            isDictationActive: YapVisualCaptureService.shared.isMicrophoneInUse, focusAllowsBrief: true
        )
    }

    private func history(_ app: YapAppModel, _ library: YapEditorialLibraryModel) -> [YapWhisperPriorMeeting] {
        let done = Set(app.meetingAnnotations.completedActions)
        return YapWhisperPriorMeeting.history(from: library.entries, isDone: done.contains)
    }

    private func upcoming(_ now: Date) -> [YapCalendarEventSnapshot] {
        let reach = now.addingTimeInterval(YapPreMeetingWhisperBriefEngine.leadTime)
        return events.events(matching: events.predicateForEvents(withStart: now, end: reach, calendars: nil))
            .filter { $0.status != .canceled }
            .map { event in
                YapCalendarEventSnapshot(
                    id: event.eventIdentifier ?? "", title: event.title ?? "", startDate: event.startDate, endDate: event.endDate,
                    attendeeNames: (event.attendees ?? []).filter { !$0.isCurrentUser }.compactMap(\.name), isAllDay: event.isAllDay
                )
            }
    }
}

struct YapWhisperBriefCard: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @StateObject private var whisper = YapWhisperBriefModel()
    @AppStorage("yap.whisper-brief.offer-dismissed") private var isOfferDismissed = false

    var body: some View {
        Group {
            // Under the lock there is no card, and nothing says that there could be one.
            if model.settings.privacyLockEnabled {
                EmptyView()
            } else if let brief = whisper.brief {
                card(brief)
            } else if whisper.access == .notDetermined, !isOfferDismissed {
                offer
            }
        }
        .task {
            while !Task.isCancelled {
                whisper.refresh(model, library)
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onChange(of: model.settings.privacyLockEnabled) { _, _ in whisper.refresh(model, library) }
        .onDisappear { whisper.stop(model) }
    }

    private func card(_ brief: YapWhisperBrief) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(brief.text)
                .font(.yap(15, relativeTo: .subheadline))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("whisper_brief_text")
            HStack(spacing: 10) {
                if whisper.isSpeaking {
                    Button("Stop") { whisper.stop(model) }
                        .buttonStyle(YapMatteButtonStyle())
                } else {
                    Button("Whisper It") { whisper.speak(model, library) }
                        .buttonStyle(YapMatteButtonStyle())
                        .disabled(!whisper.canSpeak)
                        .accessibilityHint(whisper.canSpeak ? "" : "Connect headphones to hear it")
                        .accessibilityIdentifier("whisper_brief_speak")
                }
                Button("Dismiss") { whisper.dismiss(model) }
                    .buttonStyle(YapQuietActionStyle(emphasized: false))
                    .accessibilityIdentifier("whisper_brief_dismiss")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapEditorialPalette.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("whisper_brief_card")
    }

    private var offer: some View {
        HStack(spacing: 10) {
            Text("A short brief before each meeting in your calendar?")
                .font(.yap(13, relativeTo: .footnote))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Brief Me") { whisper.askForCalendar(model, library) }
                .buttonStyle(YapQuietActionStyle(emphasized: true))
            Button {
                isOfferDismissed = true
            } label: {
                Image(systemName: "xmark").font(.footnote).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not Now")
        }
        .padding(.top, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("whisper_brief_offer")
    }
}

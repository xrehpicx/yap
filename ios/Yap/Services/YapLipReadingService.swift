import AVFoundation
import Combine
import os
import SwiftUI
import UIKit
import YapCore

// Silent Lip-Reading (Beta): mouth a sentence at the front camera without a sound, and tap the
// one that was meant.
//
// Yap app target only. Yap Keyboard may not use the camera, so it opens Yap with
// `yap://lip-read?source=keyboard` and finds the sentence where it finds a dictation when the
// user comes back (`YapSharedStore.stageLipReadText`).

// MARK: - The Live Numbers

/// What changes many times a second, apart from the rest: the page is not drawn again for it.
@MainActor
final class YapLipLiveReadout: ObservableObject {
    @Published fileprivate(set) var snapshot = YapLipPipeline.Snapshot()

    var arkitMetrics: YapLipEngineMetrics? { snapshot.metrics[.arkitTrueDepth] }
    var visionMetrics: YapLipEngineMetrics? { snapshot.metrics[.visionVisual] }
}

/// Between the camera's queues and the main thread: keeps count, finds the lines, and passes
/// on a picture of it all some twenty times a second.
final class YapLipPipeline: @unchecked Sendable {
    struct Snapshot: Sendable {
        var metrics: [YapLipEngineKind: YapLipEngineMetrics] = [:]
        var contours: [YapLipEngineKind: [[YapLipPoint]]] = [:]
        var aspect = 0.75
        /// How open the mouth is, 0 to 1.
        var energy = 0.0
        var hasFace = false
        var isInLine = false
        var gaze: YapGlanceRay?
    }

    enum Event: Sendable {
        case snapshot(Snapshot)
        /// A line, as each engine saw it between the same two moments.
        case line([YapLipEngineKind: YapLipUtterance])
        case nothingSaid
    }

    private struct State {
        var snapshot = Snapshot()
        var endpointers: [YapLipEngineKind: YapLipEndpointer] = [:]
        var buffers: [YapLipEngineKind: YapLipFrameBuffer] = [:]
        var publishedAt: TimeInterval = 0
    }

    private static let publishInterval: TimeInterval = 0.05

    /// Whose word it is when a line starts and ends. Both engines are then asked about the
    /// same stretch of time, or it would not be a comparison.
    private let lead: YapLipEngineKind
    private let state: OSAllocatedUnfairLock<State>
    private let handler: @Sendable (Event) -> Void

    init(engines: [YapLipEngineKind], isAutomatic: Bool, handler: @escaping @Sendable (Event) -> Void) {
        lead = engines.first ?? .visionVisual
        self.handler = handler
        var state = State()
        for engine in engines {
            state.snapshot.metrics[engine] = YapLipEngineMetrics(engine: engine)
            state.endpointers[engine] = YapLipEndpointer(engine: engine, isAutomatic: engine == engines.first && isAutomatic)
            state.buffers[engine] = YapLipFrameBuffer()
        }
        self.state = OSAllocatedUnfairLock(uncheckedState: state)
    }

    func observe(_ observation: YapLipObservation) {
        let engine = observation.engine
        let events = state.withLock { state -> [Event] in
            var events: [Event] = []
            state.snapshot.contours[engine] = observation.contours
            state.snapshot.aspect = observation.aspect
            if engine == lead {
                state.snapshot.hasFace = observation.frame != nil
                state.snapshot.energy = observation.frame?.energy ?? 0
                state.snapshot.gaze = observation.gaze
            }
            if let taken = observation.frame, var endpointer = state.endpointers[engine] {
                let (frame, event) = endpointer.ingest(taken)
                state.endpointers[engine] = endpointer
                state.buffers[engine]?.append(frame)
                state.snapshot.metrics[engine]?.record(frame)
                if engine == lead {
                    state.snapshot.isInLine = endpointer.isInLine
                    switch event {
                    case .ended(let line): events.append(.line(Self.lines(line, lead: lead, state)))
                    case .discarded: events.append(.nothingSaid)
                    case .started, nil: break
                    }
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - state.publishedAt >= Self.publishInterval || !events.isEmpty {
                state.publishedAt = now
                events.insert(.snapshot(state.snapshot), at: 0)
            }
            return events
        }
        events.forEach(handler)
    }

    func dropped(_ engine: YapLipEngineKind, _ count: Int) {
        state.withLock { $0.snapshot.metrics[engine]?.recordDrop(count) }
    }

    func setAutomatic(_ isAutomatic: Bool) {
        state.withLock {
            $0.endpointers[lead]?.isAutomatic = isAutomatic
            $0.endpointers[lead]?.reset()
            $0.snapshot.isInLine = false
        }
    }

    /// The button went down.
    func begin() {
        state.withLock {
            $0.endpointers[lead]?.begin()
            $0.snapshot.isInLine = true
        }
    }

    /// The button was let go.
    func finish() {
        let event = state.withLock { state -> Event in
            state.snapshot.isInLine = false
            guard let line = state.endpointers[lead]?.finish() else { return .nothingSaid }
            return .line(Self.lines(line, lead: lead, state))
        }
        handler(event)
    }

    /// Files what was read, and says how the engines stand.
    func recordDecoding(_ found: [YapLipEngineKind: [YapLipCandidate]]) -> [YapLipEngineKind: YapLipEngineMetrics] {
        let snapshot = state.withLock { state -> Snapshot in
            for (engine, candidates) in found { state.snapshot.metrics[engine]?.recordDecoding(candidates) }
            return state.snapshot
        }
        handler(.snapshot(snapshot))
        return snapshot.metrics
    }

    private static func lines(
        _ line: YapLipUtterance, lead: YapLipEngineKind, _ state: State
    ) -> [YapLipEngineKind: YapLipUtterance] {
        var lines = [lead: line]
        for (engine, buffer) in state.buffers where engine != lead {
            lines[engine] = YapLipUtterance(
                frames: buffer.frames(from: line.start, to: line.end), start: line.start, end: line.end
            )
        }
        return lines
    }
}

// MARK: - The Service

@MainActor
final class YapLipReadingService: ObservableObject {
    static let shared = YapLipReadingService()

    enum Status: Equatable {
        case idle
        case starting
        case running
        /// The camera was refused in Settings.
        case cameraDenied
        /// Privacy Lock is on. The camera is off, and nothing is read.
        case locked
        case failed(String)
    }

    /// Calibrating: which line is next, and what came of the last one.
    struct Calibration: Equatable {
        var prompts: [String]
        var index = 0
        var note: String?

        var prompt: String? { prompts.indices.contains(index) ? prompts[index] : nil }
        var isDone: Bool { index >= prompts.count }
        var progress: Double { prompts.isEmpty ? 1 : Double(index) / Double(prompts.count) }
    }

    /// The lip-reading screen is up. Set by its button, by the keyboard's link, and by closing it.
    @Published var isPresented = false {
        didSet { if !isPresented, oldValue { closed() } }
    }
    @Published private(set) var kind: YapLipEngineKind
    /// Lines start and end by themselves. Off, with the button held.
    @Published private(set) var isAutomatic = true
    @Published private(set) var plan = YapLipEnginePlan(engines: [], isDemo: false, notice: nil)
    @Published private(set) var status: Status = .idle
    @Published private(set) var candidates: [YapLipCandidate] = [] {
        didSet {
            candidatesChangedAt = Date()
            guard candidates.isEmpty else { return }
            sentence = nil
            readings = []
        }
    }
    /// Lip Sync Taps: the letters tapped for this line.
    @Published private(set) var taps = YapLipSyncTaps()
    /// Glance Repair: the likeliest sentence, word by word. `nil` while that is off.
    @Published private(set) var sentence: YapGlanceSentence?
    let glance = YapGlanceTracker()
    /// All that the line may have been, for as many letters as are tapped.
    private var readings: [YapLipCandidate] = []
    private var homophenes: YapLipHomophenes?
    private var isLoadingHomophenes = false
    private var candidatesChangedAt = Date.distantPast
    @Published private(set) var verdict: YapLipBenchmarkVerdict?
    /// What came of the last line, when it was no sentence.
    @Published private(set) var note: String?
    @Published private(set) var toast: String?
    /// A sentence was chosen, and the keyboard is waiting for it in the app the user came from.
    @Published private(set) var showsWayBack = false
    /// What the made-up mouth is saying.
    @Published private(set) var demoPhrase: String?
    @Published private(set) var calibration: Calibration?
    @Published private(set) var calibrationSummary = YapLipCalibrationStore.Summary()
    @Published private(set) var preview: YapLipPreviewFeed?
    let live = YapLipLiveReadout()

    private weak var app: YapAppModel?
    private var requestID: UUID?
    private var isFromKeyboard = false
    private var source: YapLipSource?
    private var pipeline: YapLipPipeline?
    private var decoders: Task<[YapLipEngineKind: YapLipDecoder], Never>?
    /// Goes up with every start and stop: what an earlier camera still has to say is dropped.
    private var generation = 0
    /// Goes up with every line: an answer that comes after the next line began is dropped.
    private var lineNumber = 0
    /// "Try the Demo", for someone who does not give Yap the camera.
    private var wantsDemo = false
    private var privacyObservation: AnyCancellable?
    private var toastTask: Task<Void, Never>?
    private let demoScript = YapLipDemoScript()

    private static let kindKey = "yap.lipReading.engine"

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.kindKey).flatMap(YapLipEngineKind.init(rawValue:))
        kind = saved ?? .dualBenchmark
    }

    // MARK: Opening and Closing

    /// Shows the lip-reading screen.
    ///
    /// - Parameter link: what Yap Keyboard asked for, when it was the keyboard.
    func open(in app: YapAppModel, link: YapLipReadLink.Request? = nil) {
        self.app = app
        isFromKeyboard = link?.isFromKeyboard ?? false
        requestID = link?.requestID
        showsWayBack = false
        yapLog(.app, "lip.open", ["keyboard": isFromKeyboard, "truedepth": YapLipTrueDepthSource.isSupported])
        privacyObservation = app.$settings.map(\.privacyLockEnabled).removeDuplicates().dropFirst().sink { [weak self] isLocked in
            // In the turn the lock goes on in. The setting itself changes after this.
            if isLocked { self?.lock() }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.privacyLockChanged() } }
        }
        guard !isPresented else { return }

        // Only one thing can cover the app at a time.
        let isCovered = YapVisualCaptureService.shared.isCameraPresented || app.isShowingCatchUpSheet || app.quickDictate != nil
        YapVisualCaptureService.shared.isCameraPresented = false
        app.isShowingCatchUpSheet = false
        if app.quickDictate != nil { app.dismissQuickDictate() }
        guard isCovered else {
            isPresented = true
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            self.isPresented = true
        }
    }

    private func closed() {
        stop()
        calibration = nil
        candidates = []
        taps.clear()
        verdict = nil
        note = nil
        toast = nil
        showsWayBack = false
        wantsDemo = false
        requestID = nil
        decoders?.cancel()
        decoders = nil
        privacyObservation = nil
        // The demo's calibration was nobody's.
        try? Self.demoStore.clearAll()
    }

    /// Privacy Lock is on: the camera, and with it the eyes, is off before this returns. What was read
    /// is gone, and what is still being read goes nowhere.
    private func lock() {
        stop()
        calibration = nil
        demoScript.prompt = nil
        candidates = []
        taps.clear()
        verdict = nil
        note = nil
        // They know the user's own lines.
        decoders?.cancel()
        decoders = nil
        calibrationSummary = YapLipCalibrationStore.Summary()
        status = .locked
    }

    private func privacyLockChanged() {
        guard isPresented else { return }
        if isPrivacyLocked { return lock() }
        guard status == .locked else { return }
        status = .idle
        // Otherwise the page starts it when Yap is back.
        if UIApplication.shared.applicationState != .background { start() }
    }

    // MARK: Running

    func select(_ kind: YapLipEngineKind) {
        guard kind != self.kind else { return }
        self.kind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.kindKey)
        restart()
    }

    func setAutomatic(_ isAutomatic: Bool) {
        self.isAutomatic = isAutomatic
        pipeline?.setAutomatic(isAutomatic)
        demoScript.isHeld = !isAutomatic
    }

    func start() {
        guard status != .running, status != .starting else { return }
        guard !isPrivacyLocked else { return lock() }
        let hasCamera = !wantsDemo && YapLipCameraSource.camera != nil
        // Both engines learn from the same line while calibrating, whichever is being used.
        plan = YapLipEnginePlan.resolve(
            requested: calibration == nil ? kind : .dualBenchmark,
            supportsTrueDepth: YapLipTrueDepthSource.isSupported, hasCamera: hasCamera
        )
        if calibration != nil { plan.notice = nil }
        status = .starting
        generation += 1
        refreshCalibration()
        guard hasCamera else {
            run(generation)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run(generation)
        case .notDetermined:
            let asked = generation
            Task { @MainActor in
                let isGranted = await AVCaptureDevice.requestAccess(for: .video)
                guard self.generation == asked else { return }
                if isGranted { self.run(asked) } else { self.status = .cameraDenied }
            }
        default:
            status = .cameraDenied
        }
    }

    func stop() {
        generation += 1
        lineNumber += 1
        source?.stop()
        source = nil
        pipeline = nil
        preview = nil
        demoPhrase = nil
        status = .idle
        live.snapshot = YapLipPipeline.Snapshot()
        glance.forget()
    }

    private func restart() {
        candidates = []
        taps.clear()
        verdict = nil
        note = nil
        guard status != .idle else { return }
        stop()
        start()
    }

    func startDemo() {
        wantsDemo = true
        stop()
        start()
    }

    private func run(_ started: Int) {
        // It may have gone on while iOS asked for the camera.
        guard !isPrivacyLocked else { return lock() }
        let pipeline = YapLipPipeline(engines: plan.engines, isAutomatic: isAutomatic) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == started else { return }
                    self.receive(event)
                }
            }
        }
        let events = YapLipSourceEvents(
            observed: { pipeline.observe($0) },
            dropped: { pipeline.dropped($0, $1) },
            failed: { [weak self] message in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.generation == started else { return }
                        self.stop()
                        self.status = .failed(message)
                    }
                }
            }
        )
        let source: YapLipSource
        if plan.isDemo {
            demoScript.isHeld = !isAutomatic
            demoScript.prompt = calibration?.prompt
            demoScript.onPhrase = { [weak self] phrase in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.generation == started else { return }
                        self.demoPhrase = phrase
                    }
                }
            }
            source = YapLipDemoSource(engines: plan.engines, events: events) { [demoScript] in demoScript.next() }
        } else if plan.engines.contains(.arkitTrueDepth) {
            source = YapLipTrueDepthSource(
                comparesWithVision: plan.engines.contains(.visionVisual), followsGaze: repairsByGlance, events: events
            )
        } else {
            source = YapLipCameraSource(events: events)
        }
        self.pipeline = pipeline
        self.source = source
        preview = source.preview
        source.start()
        status = .running
        if repairsByGlance { loadHomophenes() }
        yapLog(.app, "lip.start", ["engines": plan.engines.map(\.rawValue).joined(separator: "+"), "demo": plan.isDemo])
    }

    // MARK: Reading

    func beginLine() {
        guard status == .running else { return }
        note = nil
        demoScript.speakNow()
        pipeline?.begin()
    }

    func finishLine() {
        pipeline?.finish()
    }

    private func receive(_ event: YapLipPipeline.Event) {
        switch event {
        case .snapshot(let snapshot):
            if snapshot.isInLine, !live.snapshot.isInLine { taps.lineBegan(at: ProcessInfo.processInfo.systemUptime) }
            live.snapshot = snapshot
            if let sentence { glance.look(snapshot.gaze, words: sentence.words.count) }
        case .nothingSaid:
            // By itself, a twitch is nothing to talk about. With the button held it is.
            if !isAutomatic { say(nothing: "No movement seen. Hold the button while you mouth the line.") }
        case .line(let lines):
            if calibration != nil {
                record(lines)
            } else {
                decode(lines)
            }
        }
    }

    private func say(nothing message: String) {
        if calibration != nil { calibration?.note = message } else { note = message }
    }

    private func decode(_ lines: [YapLipEngineKind: YapLipUtterance]) {
        guard !isPrivacyLocked else { return lock() }
        lineNumber += 1
        let number = lineNumber, engines = plan.engines
        // Letters leave out what the lips alone thought likeliest.
        let limit = takesTaps ? Int.max : 3
        guard let decoders, let pipeline else { return }
        Task { @MainActor in
            let ready = await decoders.value
            let found = await Task.detached(priority: .userInitiated) {
                var found: [YapLipEngineKind: [YapLipCandidate]] = [:]
                for engine in engines {
                    guard let frames = lines[engine]?.frames, let decoder = ready[engine] else { continue }
                    let visemes = engine == .visionVisual ? YapLipVisualModel.shared.visemes(of: frames) : nil
                    found[engine] = decoder.decode(frames, visemes: visemes, limit: limit)
                }
                return found
            }.value
            guard self.lineNumber == number else { return }
            guard !self.isPrivacyLocked else { return self.lock() }
            let metrics = pipeline.recordDecoding(found)
            if engines.count == 2 {
                self.show(YapLipDecoder.merge(found[engines[0]] ?? [], found[engines[1]] ?? [], limit: limit))
                self.verdict = metrics[.arkitTrueDepth].flatMap { arkit in
                    metrics[.visionVisual].flatMap { YapLipBenchmarkVerdict.compare(arkit, $0) }
                }
            } else {
                self.show(engines.first.flatMap { found[$0] } ?? [])
                self.verdict = nil
            }
            self.note = self.candidates.isEmpty ? "Couldn’t read that. Face the camera and mouth it a little larger." : nil
            if !self.candidates.isEmpty { YapHaptics.light() }
            // How sure and how fast. Never what was said.
            yapLog(.app, "lip.read", [
                "found": self.candidates.count, "personal": self.candidates.first?.matchedPersonalTemplate,
                "confidence": self.candidates.first.map { Int($0.confidence * 100) }, "demo": self.plan.isDemo
            ])
        }
    }

    private func show(_ readings: [YapLipCandidate]) {
        candidates = takesTaps ? YapLipSyncTaps.constrain(readings, to: taps.initials) : Array(readings.prefix(3))
        self.readings = readings
        glance.forget()
        sentence = repairsByGlance
            ? candidates.first.map { YapGlanceSentence($0, others: Array(candidates.dropFirst()), homophenes: homophenes) } : nil
    }

    // MARK: Lip Sync Taps and Glance Repair

    private var silent: YapSilentTypingConfig { app?.keyboardPreferences.customization.silent ?? .default }
    /// The strip of letters is shown. Not while calibrating, where the line is known.
    var takesTaps: Bool { runs(.lipTaps) }
    var repairsByGlance: Bool { runs(.glance) }

    private func runs(_ sensor: YapSilentFeature) -> Bool {
        guard calibration == nil, let app, !app.settings.privacyLockEnabled, silent.isOn(sensor) else { return false }
        return silent.runs(sensor, isPrivacyLockConfirmedOff: app.store.isPrivacyLockConfirmedOff())
    }

    func tap(_ letter: Character) { changeTaps { $0.tap(letter, at: ProcessInfo.processInfo.systemUptime) } }
    func deleteTap() { changeTaps { $0.delete() } }

    private func changeTaps(_ change: (inout YapLipSyncTaps) -> Void) {
        guard takesTaps else { return }
        change(&taps)
        // A line that was read already is gone over again. One still being mouthed is read with them.
        if !readings.isEmpty, !live.snapshot.isInLine { show(readings) }
    }

    /// Changes the word that is looked at, or the one a finger is put on.
    func changeWord(_ index: Int? = nil) {
        guard repairsByGlance, let index = index ?? glance.word, sentence?.cycle(index) == true else { return }
        YapHaptics.light()
    }

    func insertSentence() {
        guard var candidate = candidates.first, let sentence else { return }
        candidate.text = sentence.text
        insert(candidate)
    }

    /// What looks the same on the lips takes a moment to find out.
    private func loadHomophenes() {
        guard homophenes == nil, !isLoadingHomophenes else { return }
        isLoadingHomophenes = true
        Task { @MainActor in
            homophenes = await Task.detached(priority: .utility) { YapLipHomophenes.english() }.value
            isLoadingHomophenes = false
        }
    }

    // MARK: Inserting

    /// Leaves the sentence for Yap Keyboard, as a finished dictation is left, and on the
    /// clipboard for everywhere else.
    func insert(_ candidate: YapLipCandidate) {
        // Another line was read in the moment before the finger came down: what it lands on is
        // not what the user saw.
        guard let app, Date().timeIntervalSince(candidatesChangedAt) > 0.35 else { return }
        // Neither the clipboard nor the App Group is given a word under the lock.
        guard !isPrivacyLocked else { return lock() }
        UIPasteboard.general.string = candidate.text
        let session = app.store.stageLipReadText(
            candidate.text, requestID: requestID, isDictating: app.isDictating || app.isPolishingDictation
        )
        if let session { app.keyboardSession = session }
        YapHaptics.success()
        showsWayBack = isFromKeyboard && session != nil
        show(session == nil ? "Copied" : "Copied & Ready for Keyboard")
        yapLog(.app, "lip.insert", ["keyboard": isFromKeyboard, "staged": session != nil])
    }

    private func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // MARK: Calibrating

    /// The demo records in a folder of its own: a made-up mouth is no calibration.
    private static let demoStore = YapLipCalibrationStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent("yap-lip-demo")
    ) { false }

    private var calibrationStore: YapLipCalibrationStore? {
        plan.isDemo ? Self.demoStore : app.map { YapLipCalibrationStore(store: $0.store) }
    }

    /// By Yap and by what is saved. On, too, when what is saved cannot be read.
    var isPrivacyLocked: Bool {
        guard let app else { return true }
        return app.settings.privacyLockEnabled || app.store.isPrivacyLockOnOrUnknown
    }

    /// - Parameter phrases: the ten prompts, or a line of the user's own.
    func startCalibration(phrases: [String] = YapLipCalibrationStore.prompts) {
        guard !isPrivacyLocked else { return }
        calibration = Calibration(prompts: phrases)
        restart()
        if status == .idle { start() }
    }

    func skipPrompt() {
        advance(note: nil)
    }

    func endCalibration() {
        guard calibration != nil else { return }
        calibration = nil
        demoScript.prompt = nil
        restart()
    }

    /// "Reset Calibration": everything recorded is erased.
    func resetCalibration() {
        lineNumber += 1
        candidates = []
        do {
            try calibrationStore?.clearAll()
            YapHaptics.success()
            show("Calibration Erased")
        } catch {
            show("Couldn’t erase it. Try again.")
        }
        if calibration != nil { calibration = Calibration(prompts: YapLipCalibrationStore.prompts) }
        demoScript.prompt = calibration?.prompt
        refreshCalibration()
    }

    private func record(_ lines: [YapLipEngineKind: YapLipUtterance]) {
        guard let prompt = calibration?.prompt, let store = calibrationStore else { return }
        let templates = plan.engines.compactMap { engine in
            lines[engine].flatMap { YapLipPersonalTemplate(phrase: prompt, engine: engine, utterance: $0) }
        }
        guard !templates.isEmpty else {
            calibration?.note = "That didn’t match the line. Once more?"
            return
        }
        do {
            try store.add(templates)
            YapHaptics.light()
            advance(note: "Got it")
        } catch {
            calibration?.note = "Couldn’t save that. Try again."
        }
    }

    private func advance(note: String?) {
        guard var next = calibration, !next.isDone else { return }
        next.index += 1
        next.note = note
        calibration = next
        demoScript.prompt = next.prompt
        if next.isDone {
            YapHaptics.success()
            refreshCalibration()
        }
    }

    /// Reads what there is, and works out how every sentence looks with it.
    private func refreshCalibration() {
        guard let app, let store = calibrationStore else { return }
        // The user's own words and calibrated templates are theirs to hide.
        let isLocked = isPrivacyLocked
        let own = isLocked ? [] : app.settings.activeSnippets.map(\.expansion) + app.history.prefix(60).map(\.formattedText)
        let engines = plan.engines
        decoders?.cancel()
        decoders = Task.detached(priority: .userInitiated) {
            let phrases = YapLipPhraseBank.phrases(own: own), personal = isLocked ? [] : store.templates()
            return Dictionary(uniqueKeysWithValues: engines.map {
                ($0, YapLipDecoder(engine: $0, phrases: phrases, personal: personal))
            })
        }
        calibrationSummary = store.summary()
    }
}

/// What the made-up mouth says next. Asked on its queue, told on the main thread.
final class YapLipDemoScript: @unchecked Sendable {
    private struct State {
        var isHeld = false
        var isAsked = false
        var prompt: String?
        var place = 0
        var onPhrase: (@Sendable (String) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let lines = [
        "Give me five minutes", "On my way", "Can you hear me", "I am in a meeting", "Sounds good, see you then",
        "Call me later", "Running a few minutes late", "Yes please"
    ]

    /// It waits for the button.
    var isHeld: Bool {
        get { state.withLock { $0.isHeld } }
        set { state.withLock { $0.isHeld = newValue } }
    }
    /// The line to say while calibrating.
    var prompt: String? {
        get { state.withLock { $0.prompt } }
        set { state.withLock { $0.prompt = newValue } }
    }
    var onPhrase: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onPhrase } }
        set { state.withLock { $0.onPhrase = newValue } }
    }

    func speakNow() { state.withLock { $0.isAsked = true } }

    func next() -> String? {
        let (phrase, tell) = state.withLock { state -> (String?, (@Sendable (String) -> Void)?) in
            guard !state.isHeld || state.isAsked else { return (nil, nil) }
            state.isAsked = false
            if let prompt = state.prompt { return (prompt, state.onPhrase) }
            defer { state.place += 1 }
            return (Self.lines[state.place % Self.lines.count], state.onPhrase)
        }
        if let phrase { tell?(phrase) }
        return phrase
    }
}

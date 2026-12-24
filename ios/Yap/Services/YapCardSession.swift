import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCards
import YapCore

// Making a card (`YapDayCards`) on this iPhone, and handing it over. Everything here is asked twice:
// Privacy Lock is read again from the saved settings before a photo is read, after it was, before
// anything is written, and before it is handed to anybody. A card is in memory while its page is open, and a
// file only while the share sheet is up.

/// Leave to make a card. Two answers of `isValid` with nothing in between mean that the lock was not on in
/// between either: turning it on and off again is another generation.
struct YapCardPass: Sendable {
    private let store: YapSharedStore
    private let generation: UInt64

    /// `nil` under Privacy Lock, and when there is no telling.
    init?(_ store: YapSharedStore) {
        guard !store.loadPrivacyLockEnabled(), let generation = store.confirmedUnlockedGeneration else { return nil }
        self.store = store
        self.generation = generation
    }

    /// Read afresh, from any thread.
    var isValid: Bool { !store.loadPrivacyLockEnabled() && store.confirmedUnlockedGeneration == generation }

    /// The photo or the first frame of a clip, in its look, and never one behind a lock.
    func picture(of moment: YapVisualMoment, in look: YapLookRecipe?, maxPixel: Int = YapVisualImageProcessor.maxLongEdge) -> CGImage? {
        guard isValid, !moment.isLocked, let data = store.visualMomentImageData(for: moment),
              let photo = YapVisualImageProcessor.decode(data, maxPixel: maxPixel) else { return nil }
        let drawn = YapLookRenderer.image(photo, in: look)
        return isValid ? drawn : nil
    }
}

/// A picture on its way between threads. Nobody draws into it.
struct YapCardPicture: @unchecked Sendable {
    let image: CGImage
}

/// What a page that makes cards has in common: the lock, the files, and the three ways out.
@MainActor
class YapCardSession: ObservableObject {
    /// It is over: the lock came on, or what the card was of is gone. The page goes, with nothing on it.
    @Published private(set) var isOver = false
    @Published private(set) var isBusy = false
    @Published private(set) var notice: String?

    let visual = YapVisualCaptureService.shared
    let pass: YapCardPass?
    weak var presenter: UIViewController?
    private let sharer = YapMomentSharer()
    private var work: Task<Void, Never>?
    private var lock: AnyCancellable?

    init() {
        pass = YapVisualCaptureService.shared.isLockedNow() ? nil : YapCardPass(YapVisualCaptureService.shared.store)
        isOver = pass == nil
        lock = visual.$isPrivacyLocked.filter { $0 }.sink { [weak self] _ in self?.end() }
    }

    deinit { work?.cancel() }

    /// Asked of the saved settings and of the app, each time.
    var mayGoOn: Bool {
        guard !isOver, pass?.isValid == true, !visual.isLockedNow(), isStillThere else {
            end()
            return false
        }
        return true
    }

    /// Whether what the card is made of may still be on it.
    var isStillThere: Bool { true }
    /// Drops every picture and word.
    func letGo() {}
    /// The finished card as files, at print size. Off the main thread.
    func files(as kind: YapStagedMoment.CardKind) -> (@Sendable () -> [Data])? { nil }
    var fileName: String { "Card" }

    /// The lock came on, what it was made of is gone, or the page was closed.
    final func end() {
        guard !isOver else { return }
        isOver = true
        work?.cancel()
        isBusy = false
        notice = nil
        letGo()
        sharer.dismiss()
    }

    // MARK: Ways out

    func share(as kind: YapStagedMoment.CardKind = .png) {
        let name = fileName
        make(kind) { session, data in
            let copies = await Task.detached(priority: .userInitiated) {
                data.enumerated().compactMap { place, one in
                    YapStagedMoment(card: one, name: data.count > 1 ? "\(name)-\(place + 1)" : name, as: kind)
                }
            }.value
            guard !Task.isCancelled, session.mayGoOn, copies.count == data.count else { return copies.forEach { $0.remove() } }
            session.sharer.share(cards: copies, from: session.presenter)
        }
    }

    /// Onto this iPhone's clipboard and no other device's.
    func copy() {
        make(.png) { session, data in
            UIPasteboard.general.setItems(data.map { [UTType.png.identifier: $0] }, options: [.localOnly: true])
            YapHaptics.light()
            session.say("Copied")
        }
    }

    func saveToPhotos() {
        make(.png) { session, data in
            var outcome = YapPhotosSaveOutcome.failed
            for one in data {
                // The lock can have come on while the front of a postcard was being saved.
                guard !Task.isCancelled, session.mayGoOn else { return }
                outcome = await session.visual.saveToPhotos(card: one)
                guard outcome == .saved else { break }
            }
            guard session.mayGoOn else { return }
            switch outcome {
            case .saved:
                YapHaptics.success()
                session.say("Saved to Photos")
            case .noPermission:
                YapHaptics.warning()
                session.say("Photos access is off")
            case .refusedByPrivacyLock, .failed:
                YapHaptics.warning()
                session.say("Couldn’t save")
            }
        }
    }

    private func make(
        _ kind: YapStagedMoment.CardKind, then: @escaping @MainActor (_ session: YapCardSession, _ data: [Data]) async -> Void
    ) {
        guard !isBusy, mayGoOn, let files = files(as: kind) else { return }
        isBusy = true
        work = Task { [weak self] in
            let data = await Task.detached(priority: .userInitiated) { files() }.value
            guard let self, !Task.isCancelled else { return }
            defer { self.isBusy = false }
            guard self.mayGoOn else { return }
            guard !data.isEmpty else {
                YapHaptics.warning()
                return self.say("That couldn’t be made")
            }
            await then(self, data)
        }
    }

    func say(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.notice == text { self?.notice = nil }
        }
    }
}

// MARK: - Glimpse and Postcard

enum YapPhotoCardKind: String, CaseIterable, Identifiable, Sendable {
    case glimpse, postcard

    var id: String { rawValue }
    var title: String { self == .glimpse ? "Glimpse" : "Postcard" }
}

@MainActor
final class YapPhotoCardSession: YapCardSession {
    @Published var kind: YapPhotoCardKind { didSet { if kind != oldValue { redraw() } } }
    @Published var words: String { didSet { if words != oldValue { redraw(after: 0.2) } } }
    @Published var place: String { didSet { if place != oldValue { redraw(after: 0.2) } } }
    /// One, or a postcard's front and back.
    @Published private(set) var faces: [UIImage] = []
    @Published private(set) var isFailed = false

    /// Where it was, when Trace knows, for the button that fills it in.
    private(set) var knownPlace: String?
    /// What was being said, for the user to put one line of it on the card.
    private(set) var lines: [YapCardWords]
    private let moment: YapVisualMoment
    private let look: YapLookRecipe?
    /// The quote that was picked, for as long as it is what is in the field.
    private var picked: YapCardWords?
    private var photo: YapCardPicture?
    private var drawing: Task<Void, Never>?
    private var gone: AnyCancellable?

    init(_ moment: YapVisualMoment, kind: YapPhotoCardKind, app: YapAppModel) {
        self.moment = moment
        self.kind = kind
        look = moment.drawnLook(YapLookSwitches.shared.rules)
        let isLocked = YapVisualCaptureService.shared.isLockedNow() || moment.isLocked
        words = isLocked ? "" : YapCardWords.clean(moment.caption) ?? ""
        let day = app.library.ambient.dayKey(ofItem: YapAmbientTimelineItem.visual(moment).id)
        let known = isLocked ? nil : day.flatMap { YapCardPlace(at: moment.capturedAt, events: app.library.ambient.traceEvents(on: $0)) }
        knownPlace = known?.label
        place = known?.isOnByDefault == true ? known?.label ?? "" : ""
        lines = isLocked ? [] : app.library.ambient.cardQuotes(around: moment, turns: app.turns, settledBefore: app.settledBefore)
        super.init()
        // Without leave from the start there is nothing to end, and nothing to keep.
        guard !isOver else {
            letGo()
            return
        }
        gone = visual.$moments.dropFirst().sink { [weak self] _ in
            Task { @MainActor in _ = self?.mayGoOn }
        }
        redraw()
    }

    deinit { drawing?.cancel() }

    /// Deleted, locked, or with other blocks on it meanwhile: this card is not to be shown any more.
    override var isStillThere: Bool {
        guard let now = visual.moment(moment.id) else { return false }
        return !now.isLocked && now.imageFilename == moment.imageFilename && now.redaction == moment.redaction
    }

    override func letGo() {
        drawing?.cancel()
        faces = []
        photo = nil
        picked = nil
        words = ""
        place = ""
        lines = []
        knownPlace = nil
    }

    func pick(_ line: YapCardWords) {
        picked = line
        words = line.text
        redraw()
    }

    private var card: YapPhotoCard {
        let quote = picked.flatMap { $0.text == words ? $0 : nil }
        return YapPhotoCard(date: YapCardDate(moment.capturedAt, hasTime: true), place: place, words: quote ?? YapCardWords(caption: words))
    }

    private func redraw(after wait: Double = 0) {
        drawing?.cancel()
        guard !isOver, let pass else { return }
        let card = card, kind = kind, moment = moment, look = look, known = photo
        drawing = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            let made = await Task.detached(priority: .userInitiated) { () -> (YapCardPicture, [YapCardPicture])? in
                guard let photo = known?.image ?? pass.picture(of: moment, in: look) else { return nil }
                return (YapCardPicture(image: photo), Self.draw(card, kind, photo, .preview).map(YapCardPicture.init(image:)))
            }.value
            guard let self, !Task.isCancelled, self.mayGoOn else { return }
            self.isFailed = made == nil || made?.1.isEmpty == true
            self.photo = made?.0
            self.faces = made?.1.map { UIImage(cgImage: $0.image) } ?? []
        }
    }

    private nonisolated static func draw(
        _ card: YapPhotoCard, _ kind: YapPhotoCardKind, _ photo: CGImage, _ scale: YapCardRenderer.Scale
    ) -> [CGImage] {
        switch kind {
        case .glimpse: return [YapCardRenderer.glimpse(card, photo: photo, scale: scale)].compactMap { $0 }
        case .postcard: return YapCardRenderer.Side.allCases.compactMap { YapCardRenderer.postcard(card, photo: photo, side: $0, scale: scale) }
        }
    }

    override func files(as _: YapStagedMoment.CardKind) -> (@Sendable () -> [Data])? {
        guard let photo, let pass else { return nil }
        let card = card, kind = kind
        return {
            guard pass.isValid else { return [] }
            let files = Self.draw(card, kind, photo.image, .print).compactMap(YapCardRenderer.png)
            return pass.isValid ? files : []
        }
    }

    override var fileName: String {
        (kind == .glimpse ? YapCardFile.glimpse : .postcard).name(day: YapCardDate(moment.capturedAt, hasTime: false).day)
    }
}

// MARK: - Day Sheet

@MainActor
final class YapDaySheetSession: YapCardSession {
    @Published private(set) var page: UIImage?
    @Published private(set) var isFailed = false
    @Published private(set) var hasWords = false
    @Published var showsWords = true { didSet { if showsWords != oldValue { redraw() } } }

    private let day: String
    private weak var app: YapAppModel?
    private var source: YapDayCardSource?
    private var sheet: YapDaySheet?
    private var photos: [YapCardPicture] = []
    private var drawing: Task<Void, Never>?
    private var changes: AnyCancellable?

    init(day: String, app: YapAppModel) {
        self.day = day
        self.app = app
        super.init()
        // What is forgotten while the page is open goes off it, and so does what somebody in Ghost Mode
        // had taken back.
        changes = app.library.$ambient.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.sourceChanged() }
        }
        source = isOver ? nil : current()
        redraw()
    }

    deinit { drawing?.cancel() }

    private func current() -> YapDayCardSource? { app?.library.ambient.cardSource(on: day, settledBefore: app?.settledBefore) }

    private func sourceChanged() {
        guard !isOver, mayGoOn else { return }
        let next = current()
        guard next != source else { return }
        source = next
        redraw()
    }

    override var isStillThere: Bool { source.map { !$0.isEmpty } ?? false }

    override func letGo() {
        drawing?.cancel()
        page = nil
        sheet = nil
        photos = []
        source = nil
    }

    private func redraw() {
        drawing?.cancel()
        // Nothing older than what the page is of now is shared.
        sheet = nil
        guard mayGoOn, let pass, let source else { return }
        hasWords = source.hasWords
        let rules = YapLookSwitches.shared.rules, showsWords = showsWords
        drawing = Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) { () -> (YapDaySheet, [YapCardPicture], YapCardPicture)? in
                var photos: [YapCardPicture] = []
                for moment in source.picked {
                    guard !Task.isCancelled, pass.isValid else { return nil }
                    // One that cannot be read is left out, and the day still has its page.
                    if let picture = pass.picture(of: moment, in: moment.drawnLook(rules), maxPixel: 1_200) { photos.append(YapCardPicture(image: picture)) }
                }
                let day = YapVibesDates.date(fromDayKey: source.day, calendar: .current) ?? Date()
                let chord = YapDayChord(samples: photos.map { YapCardRenderer.samples($0.image) }, events: source.events, on: day)
                guard let sheet = source.sheet(chord: chord, hasQuote: showsWords),
                      let page = YapCardRenderer.daySheet(sheet, photos: photos.map(\.image), scale: .preview) else { return nil }
                return (sheet, photos, YapCardPicture(image: page))
            }.value
            guard let self, !Task.isCancelled, self.mayGoOn else { return }
            self.isFailed = made == nil
            self.sheet = made?.0
            self.photos = made?.1 ?? []
            self.page = made.map { UIImage(cgImage: $0.2.image) }
        }
    }

    override func files(as kind: YapStagedMoment.CardKind) -> (@Sendable () -> [Data])? {
        // A last look at the day: a turn that was taken back a second ago is on the page still.
        if current() != source { sourceChanged() }
        guard let sheet, let pass else {
            if !isOver { say("The day just changed. Try again.") }
            return nil
        }
        let photos = photos
        return {
            guard pass.isValid else { return [] }
            let pictures = photos.map(\.image)
            let data = kind == .pdf
                ? YapCardRenderer.daySheetPDF(sheet, photos: pictures)
                : YapCardRenderer.daySheet(sheet, photos: pictures).flatMap(YapCardRenderer.png)
            return pass.isValid ? [data].compactMap { $0 } : []
        }
    }

    override var fileName: String { YapCardFile.daySheet.name(day: day) }
}

// MARK: - Day Chord

/// The chord of the day that is shown in Ambient. It keeps a few pixels of each photo, in memory, and drops
/// them with the lock.
@MainActor
final class YapDayChordModel: ObservableObject {
    @Published private(set) var chord: YapDayChord?
    /// The day `chord` is of, or will be as soon as it is worked out.
    @Published private(set) var day = ""

    private struct Wanted: Equatable {
        var day: String
        var keys: [String]
        var events: [YapDayChord.Event]
    }

    private let visual = YapVisualCaptureService.shared
    private var wanted: Wanted?
    private var samples: [String: [UInt8]] = [:]
    private var work: Task<Void, Never>?
    private var lock: AnyCancellable?
    private var changes: AnyCancellable?

    init() {
        lock = visual.$isPrivacyLocked.filter { $0 }.sink { [weak self] _ in self?.letGo() }
    }

    deinit { work?.cancel() }

    /// Follows the day that is picked in the timeline. While Yap is listening that one changes all the time.
    func follow(_ app: YapAppModel) {
        guard changes == nil else { return }
        changes = app.library.$ambient
            .combineLatest(app.$settings.map(\.showsDayChord).removeDuplicates(), YapLookSwitches.shared.$rules)
            .throttle(for: .milliseconds(400), scheduler: RunLoop.main, latest: true)
            .sink { [weak self, weak app] timeline, isOn, rules in
                guard let app else { return }
                let key = timeline.selectedDay ?? YapVibesDates.dayKey(for: Date(), calendar: .current)
                self?.show(isOn ? timeline.cardSource(on: key, settledBefore: app.settledBefore) : nil, rules: rules)
            }
    }

    private func letGo() {
        work?.cancel()
        wanted = nil
        samples = [:]
        if chord != nil { chord = nil }
        if !day.isEmpty { day = "" }
    }

    private func show(_ source: YapDayCardSource?, rules: YapLookRules) {
        guard let source, !source.isEmpty, !visual.isLockedNow(), let pass = YapCardPass(visual.store) else { return letGo() }
        let photos = source.picked.map { ($0, $0.drawnLook(rules)) }
        let keys = photos.map { "\($0.0.imageFilename)|\($0.1?.drawingKey ?? "")" }
        let next = Wanted(day: source.day, keys: keys, events: source.events)
        guard next != wanted else { return }
        if next.day != day {
            chord = nil
            day = next.day
        }
        wanted = next
        work?.cancel()
        let known = samples
        work = Task { [weak self] in
            let made = await Task.detached(priority: .utility) { () -> ([String: [UInt8]], YapDayChord?) in
                var found: [String: [UInt8]] = [:]
                for (key, photo) in zip(keys, photos) {
                    guard !Task.isCancelled, pass.isValid else { return ([:], nil) }
                    // From a thumbnail: the colours are the same, and a day of nine photos takes no time.
                    found[key] = known[key] ?? pass.picture(of: photo.0, in: photo.1, maxPixel: 160).map { YapCardRenderer.samples($0) }
                }
                let date = YapVibesDates.date(fromDayKey: next.day, calendar: .current) ?? Date()
                return (found, YapDayChord(samples: keys.compactMap { found[$0] }, events: next.events, on: date))
            }.value
            guard let self, !Task.isCancelled, self.wanted == next else { return }
            guard pass.isValid, !self.visual.isLockedNow() else { return self.letGo() }
            self.samples = made.0
            self.chord = made.1
        }
    }
}

extension YapAppModel {
    /// What was said after this may still be taken back, for somebody in Ghost Mode who is near. `nil` when
    /// nobody could be noticed.
    var settledBefore: Date? {
        ghost.isWatching || isGhostPaused ? Date().addingTimeInterval(-YapGhostQuarantine.settleTime) : nil
    }
}

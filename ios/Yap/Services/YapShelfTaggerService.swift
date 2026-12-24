import Combine
import Foundation
import NaturalLanguage
import UIKit
import YapCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Shelf Tags: reads each Ambient moment, meeting and note once with Apple's on-device model and
/// files it under a few words. What is kept of an answer is `YapShelfTags`'s to say.
///
/// In the app, and only while it is on the screen: iOS holds the model back in the background, and
/// no extension has room for it. A dictation, a recording and a question to the tape all go first.
/// Under Privacy Lock nothing is read, and every tag there is goes, on disk as well.
@MainActor
final class YapShelfTaggerService: ObservableObject {
    static let shared = YapShelfTaggerService()

    @Published private(set) var shelf = YapTagShelf()

    private weak var app: YapAppModel?
    private var store: YapShelfTagStore?
    private var documents: [YapShelfDocument] = []
    private var isLocked = true
    private var work: Task<Void, Never>?
    /// Which `work` is the one that counts.
    private var round = 0
    private var subscriptions = Set<AnyCancellable>()

    /// A moment may still be going on for as long as the next turn would join it.
    private static let settledAfter: TimeInterval = YapLocalVibesBuilder.sessionGap
    private static let perRound = 24

    func attach(to app: YapAppModel) {
        self.app = app
        subscriptions.removeAll()
        let shared = app.store
        let directory = URL.applicationSupportDirectory.appendingPathComponent("Shelf", isDirectory: true)
        let store = YapShelfTagStore(directory: directory) { !shared.isPrivacyLockConfirmedOff() }
        self.store = store

        app.$settings.map(\.privacyLockEnabled).removeDuplicates()
            .sink { [weak self] in self?.setLocked($0) }
            .store(in: &subscriptions)
        // Covers and pages change these many times a minute, and none of that is new words.
        Publishers.CombineLatest3(app.library.$entries, app.library.$ambient.map(\.days), app.notes.$notes)
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] entries, days, notes in self?.take(entries, days, notes) }
            .store(in: &subscriptions)
        // One that gets a lock of its own loses its tags now, and not two seconds from now.
        app.library.$entries.map { $0.filter(\.isLocked).map(\.id) }.removeDuplicates()
            .sink { [weak self] in self?.withdraw(meetings: Set($0)) }
            .store(in: &subscriptions)
        // Whatever was waited for is over.
        Publishers.Merge3(
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).map { _ in () },
            app.$activeMeeting.map { $0 == nil }.removeDuplicates().filter { $0 }.map { _ in () },
            app.$isDictating.removeDuplicates().filter { !$0 }.map { _ in () }
        )
        .debounce(for: .seconds(3), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.read() }
        .store(in: &subscriptions)
    }

    private func setLocked(_ locked: Bool) {
        isLocked = locked
        guard locked else {
            shelf = store?.load() ?? YapTagShelf()
            return
        }
        round += 1
        work?.cancel()
        work = nil
        documents = []
        shelf = YapTagShelf()
        store?.erase()
    }

    private func take(_ entries: [YapMeetingLibraryEntry], _ days: [YapAmbientDay], _ notes: [YapNote]) {
        // The settings are asked as well: these were on their way for two seconds.
        guard !isLocked, let app, app.store.isPrivacyLockConfirmedOff() else { return }
        let settled = Date().addingTimeInterval(-Self.settledAfter)
        let episodes = days.flatMap(\.items).compactMap { item -> YapAmbientEpisode? in
            if case .episode(let episode) = item { return episode }
            return nil
        }
        documents = episodes.filter { $0.end < settled }.compactMap(YapShelfDocument.init(episode:))
            + entries.compactMap(YapShelfDocument.init(meeting:)) + notes.compactMap(YapShelfDocument.init(note:))
        // What was deleted takes its tags with it.
        var next = shelf
        next.retain(Set(episodes.map(\.id)), of: .moment)
        next.retainMeetings(among: entries)
        // Notes are not read before somebody has opened them, which is not the same as there being none.
        if !app.notes.isSealed { next.retain(Set(notes.map { YapShelfDocument.noteID($0.id) }), of: .note) }
        file(next)
        read()
    }

    private func withdraw(meetings locked: Set<String>) {
        documents.removeAll { $0.kind == .meeting && locked.contains($0.id) }
        var next = shelf
        next.forget(locked)
        file(next)
    }

    private func file(_ next: YapTagShelf) {
        guard !isLocked, next != shelf else { return }
        shelf = next
        store?.save(next)
    }

    /// Privacy Lock is on, or something else needs the model or the processor more. Asked right before
    /// the model is given anything.
    private var mustWait: Bool {
        guard let app, !isLocked else { return true }
        return UIApplication.shared.applicationState != .active || app.isDictating || app.activeMeeting != nil
            || YapAskTheTapeService.shared.conversation.phase == .asking
            || ProcessInfo.processInfo.isLowPowerModeEnabled
            || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            // The saved lock, read again now: it may have been turned on outside the app.
            || !app.store.isPrivacyLockConfirmedOff()
    }

    private func isCurrent(_ document: YapShelfDocument) -> Bool {
        documents.contains { $0.id == document.id && $0.version == document.version }
    }

    private func read() {
        guard work == nil, !mustWait else { return }
        let hasModel = YapShelfModel.isAvailable
        let waiting = shelf.unread(among: documents, hasModel: hasModel, limit: Self.perRound)
        guard !waiting.isEmpty else { return }
        round += 1
        let round = round
        work = Task(priority: .utility) { [weak self] in
            var failures = 0
            var isUnsaved = false
            var isStale = false
            for document in waiting {
                guard let self, self.round == round, !self.mustWait, failures < 3 else { break }
                // Changed, locked or deleted while the ones before it were read: not shown to the model.
                guard self.isCurrent(document) else {
                    isStale = true
                    continue
                }
                let language = NLLanguageRecognizer.dominantLanguage(for: document.text)?.rawValue
                let answer = hasModel ? await YapShelfModel.tags(for: document, language: language) : nil
                // The lock may have come on while the model was reading.
                guard !Task.isCancelled, self.round == round, !self.isLocked,
                      self.app?.store.isPrivacyLockConfirmedOff() == true else { break }
                // Or this one have been changed, locked or deleted. The others are still as they were.
                guard self.isCurrent(document) else {
                    isStale = true
                    continue
                }
                if hasModel, answer == nil { failures += 1 }
                self.shelf.file(answer ?? document.fallbackTags(language: language), on: document)
                isUnsaved = true
            }
            guard let self, self.round == round else { return }
            // Once for all of them. Locked by now, there is no file afterwards.
            if isUnsaved { self.store?.save(self.shelf) }
            self.work = nil
            // The one that changed has been waiting for this to be over.
            if isStale { self.read() }
        }
    }
}

// MARK: - The Model

/// `SystemLanguageModel(useCase: .contentTagging)`, which was trained for exactly this.
private enum YapShelfModel {
    static let timeout: TimeInterval = 20

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { return SystemLanguageModel(useCase: .contentTagging).isAvailable }
        #endif
        return false
    }

    /// `nil` when it cannot: the language, the guardrails, or it took too long.
    static func tags(for document: YapShelfDocument, language: String?) async -> YapShelfTags? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let model = SystemLanguageModel(useCase: .contentTagging)
            guard model.isAvailable, language.map({ model.supportsLocale(Locale(identifier: $0)) }) ?? true else { return nil }
            let text = document.text
            // Unless it is told, it answers in whatever language it likes: English came back in German.
            let name = language.flatMap { Locale(identifier: "en_US").localizedString(forLanguageCode: $0) } ?? "English"
            let draft = await YapModelRace.first(within: timeout) { () -> YapShelfDraft? in
                let session = LanguageModelSession(
                    model: model,
                    instructions: "Provide the most important topics and actions in the text. You MUST respond in \(name)."
                )
                return try? await session.respond(
                    to: text, generating: YapShelfDraft.self,
                    options: GenerationOptions(temperature: 0, maximumResponseTokens: 200)
                ).content
            }
            return draft.map {
                YapShelfTags(topics: $0.topics, mood: $0.mood, actions: $0.actions, source: .model, saidIn: text)
            }
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
/// In this order, and not another: it is the order they are written in, and the tagging model is done
/// once it has written the topics. With those first there was never a mood, and so no answer at all.
@available(iOS 26.0, *)
@Generable
private struct YapShelfDraft: Sendable {
    @Guide(description: "How it sounds", .anyOf(YapShelfTags.moods))
    var mood: String
    @Guide(description: "Most important actions", .maximumCount(YapShelfTags.actionLimit))
    var actions: [String]
    @Guide(description: "Most important topics", .maximumCount(YapShelfTags.topicLimit))
    var topics: [String]
}
#endif

/// The model's answer, or none once the time is up. A request does not always stop when it is told
/// to, so nobody waits for it to.
enum YapModelRace {
    static func first<Value: Sendable>(
        within seconds: TimeInterval, _ work: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        let answer = YapOneAnswer<Value?>()
        let request = Task.detached(priority: .userInitiated) { answer.give(await work()) }
        let timer = Task.detached {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            answer.give(nil)
            request.cancel()
        }
        let first = await withTaskCancellationHandler {
            await answer.wait()
        } onCancel: {
            request.cancel()
            answer.give(nil)
        }
        timer.cancel()
        return first
    }
}

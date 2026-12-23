import SwiftUI
import YapCore
#if canImport(Translation)
import Translation
#endif

/// Apple's Translation framework, for `YapOfflineTranslationEngine`. The app alone links it:
/// the keyboard, the Live Activity and the locked camera must not.
///
/// It never goes online. Every translation asks the system first whether the pair is installed,
/// and is refused when it is not. Downloading a pack is something else, that only a tap on
/// "Download Offline Language Pack…" does (`YapTranslationPackDownload`).
struct YapAppleOfflineTranslator: YapOfflineTranslating {
    /// How long the system gets to say whether a pack is there.
    private static let statusLimit: TimeInterval = 4

    static var isSupported: Bool {
        #if canImport(Translation)
        if #available(iOS 18.0, *) { return true }
        #endif
        return false
    }

    static func status(
        from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) async -> YapTranslationPackStatus {
        #if canImport(Translation)
        guard #available(iOS 18.0, *) else { return .unavailable }
        return await YapTranslationDeadline.value(within: statusLimit) {
            switch await LanguageAvailability().status(from: source.localeLanguage, to: target.localeLanguage) {
            case .installed: return .installed
            case .supported: return .downloadable
            case .unsupported: return .unsupported
            @unknown default: return .unavailable
            }
        } ?? .unavailable
        #else
        return .unavailable
        #endif
    }

    func translate(_ request: YapTranslationRequest) async throws -> String {
        // Asked every time, right before: a pack can be deleted while Yap runs, and a session
        // for a pair that is not there is the one thing that could lead to a download.
        switch await Self.status(from: request.source, to: request.target) {
        case .installed: break
        case .downloadable:
            throw YapTranslationFailure.packsMissing([request.source.pack(for: request.target)])
        case .unsupported, .unavailable: throw YapTranslationFailure.failed
        }
        #if canImport(Translation)
        if #available(iOS 26.0, *) {
            // This kind of session cannot ask for a download, and needs no view.
            let session = TranslationSession(
                installedSource: request.source.localeLanguage, target: request.target.localeLanguage)
            return try await session.translate(request.text).targetText
        }
        if #available(iOS 18.0, *) {
            return try await YapTranslationSessionHost.shared.translate(request)
        }
        #endif
        throw YapTranslationFailure.failed
    }
}

#if canImport(Translation)

/// iOS 18 only hands out a session to a view, so there is one with nothing in it
/// (`YapTranslationHostView`), and what is to be translated waits here for it.
@available(iOS 18.0, *)
@MainActor
final class YapTranslationSessionHost: ObservableObject {
    static let shared = YapTranslationSessionHost()

    @Published fileprivate private(set) var configuration: TranslationSession.Configuration?

    private struct Job {
        let id = UUID()
        let request: YapTranslationRequest
        let continuation: CheckedContinuation<String, any Error>
    }

    /// In a scene that is not in front the view may never be given its session.
    private static let limit: TimeInterval = 8
    private var jobs: [Job] = []
    private var isRunning = false

    func translate(_ request: YapTranslationRequest) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let job = Job(request: request, continuation: continuation)
            jobs.append(job)
            startNext()
            Task {
                try? await Task.sleep(for: .seconds(Self.limit))
                guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
                jobs.remove(at: index).continuation.resume(throwing: YapTranslationFailure.failed)
            }
        }
    }

    private func startNext() {
        guard !isRunning, let next = jobs.first?.request else { return }
        let source = next.source.localeLanguage, target = next.target.localeLanguage
        if configuration?.source == source, configuration?.target == target {
            // The same pair again: only a changed configuration brings another session.
            configuration?.invalidate()
        } else {
            configuration = .init(source: source, target: target)
        }
    }

    fileprivate func run(_ session: TranslationSession) async {
        guard !isRunning else { return }
        isRunning = true
        while let index = jobs.firstIndex(where: {
            $0.request.source.localeLanguage == session.sourceLanguage
                && $0.request.target.localeLanguage == session.targetLanguage
        }) {
            let job = jobs.remove(at: index)
            do {
                job.continuation.resume(returning: try await session.translate(job.request.text).targetText)
            } catch {
                job.continuation.resume(throwing: error)
            }
        }
        isRunning = false
        startNext()
    }
}

@available(iOS 18.0, *)
private struct YapTranslationSessionView: View {
    @ObservedObject private var host = YapTranslationSessionHost.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .translationTask(host.configuration) { session in await host.run(session) }
            .accessibilityHidden(true)
    }
}

#endif

/// Behind Yap's root view. Nothing at all from iOS 26, where a session needs no view, and
/// before iOS 18, where there is none.
struct YapTranslationHostView: View {
    var body: some View {
        #if canImport(Translation)
        if #available(iOS 26.0, *) {
            EmptyView()
        } else if #available(iOS 18.0, *) {
            YapTranslationSessionView()
        }
        #endif
    }
}

/// Shows Apple's own download sheet for a pair when `pair` is set, which only a tap does.
struct YapTranslationPackDownload: ViewModifier {
    struct Pair: Equatable {
        /// A second tap for the same pair asks again.
        let id = UUID()
        let source: YapTranslationLanguage
        let target: YapTranslationLanguage
    }

    @Binding var pair: Pair?
    let onFinish: @MainActor () async -> Void

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.background {
                if let pair {
                    Color.clear
                        .translationTask(source: pair.source.localeLanguage, target: pair.target.localeLanguage) { session in
                            // Throws when the user says no. Then nothing has changed.
                            try? await session.prepareTranslation()
                            await onFinish()
                            if self.pair == pair { self.pair = nil }
                        }
                        .id(pair.id)
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

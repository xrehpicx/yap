import AppKit
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Apple's Translation framework, for the pairs whose packs are on this Mac.
struct AppleOfflineTranslator: OfflineTranslating {
    /// How long the system gets to say whether a pack is there.
    private static let statusLimit: TimeInterval = 4

    static var isSupported: Bool {
        #if canImport(Translation)
        if #available(macOS 15.0, *) { return true }
        #endif
        return false
    }

    func status(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationPackStatus {
        // Outside an app the framework never answers and keeps a core busy trying to connect.
        guard !TestDataGuard.isRunningUnderXCTest else { return .unavailable }
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return .unavailable }
        return await TranslationDeadline.value(within: Self.statusLimit) {
            switch await LanguageAvailability().status(from: source.locale, to: target.locale) {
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

    func translate(_ text: String, from source: TranslationLanguage, to target: TranslationLanguage) async throws -> String {
        // `translateIfInstalled` has asked already. Asked here as well, so that no other caller
        // can reach a session, which is what could lead to a download, for a pair that is not here.
        if let problem = await status(from: source, to: target).problem(from: source, to: target) { throw problem }
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            // This kind of session cannot ask for a download, and needs no view.
            let session = TranslationSession(installedSource: source.locale, target: target.locale)
            return try await session.translate(text).targetText
        }
        if #available(macOS 15.0, *) {
            return try await HostedTranslation.translate(text, from: source, to: target)
        }
        #endif
        throw TranslationFailure.failed
    }
}

#if canImport(Translation)

/// macOS 15 only hands out a session to a view that is in a window, so this puts one there,
/// a single clear point that takes no clicks, for as long as one translation takes.
@available(macOS 15.0, *)
@MainActor
enum HostedTranslation {
    private static let limit: TimeInterval = 8

    static func translate(_ text: String, from source: TranslationLanguage, to target: TranslationLanguage) async throws -> String {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        defer { window.close() }
        let answer: Result<String, any Error> = await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Result<String, any Error>, Never>? = continuation
            func finish(_ result: Result<String, any Error>) {
                waiting?.resume(returning: result)
                waiting = nil
            }
            window.contentView = NSHostingView(rootView: Color.clear
                .translationTask(source: source.locale, target: target.locale) { session in
                    do { finish(.success(try await session.translate(text).targetText)) } catch { finish(.failure(error)) }
                })
            window.orderFrontRegardless()
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(limit))
                finish(.failure(TranslationFailure.failed))
            }
        }
        return try answer.get()
    }
}

#endif

/// Shows Apple's own download sheet for a pair when `pair` is set, which only a click does.
struct TranslationPackDownload: ViewModifier {
    struct Pair: Equatable {
        /// A second click for the same pair asks again.
        let id = UUID()
        let source: TranslationLanguage
        let target: TranslationLanguage
    }

    @Binding var pair: Pair?
    let onFinish: @MainActor () async -> Void

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            content.background {
                if let pair {
                    Color.clear
                        .translationTask(source: pair.source.locale, target: pair.target.locale) { session in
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

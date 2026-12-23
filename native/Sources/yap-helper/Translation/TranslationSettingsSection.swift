import SwiftUI

/// Which packs this Mac has for a target. Asked only while a section that shows it is open.
@MainActor
final class TranslationPacks: ObservableObject {
    @Published private(set) var statuses: [TranslationLanguage: TranslationPackStatus] = [:]
    private let translator: any OfflineTranslating

    init(translator: any OfflineTranslating = AppleOfflineTranslator()) { self.translator = translator }

    func refresh(to target: TranslationLanguage) async {
        var found: [TranslationLanguage: TranslationPackStatus] = [:]
        for source in TranslationLanguage.offered where source != target {
            let status = await translator.status(from: source, to: target)
            guard !Task.isCancelled else { return }
            found[source] = status
            // A service that does not answer will not answer for the others either.
            if status == .unavailable { break }
        }
        // Turns that had no pack may have one now.
        if found.values.contains(.installed), found != statuses {
            BilingualSubtitles.engine.forgetMissingPacks()
        }
        statuses = found
    }

    func downloadable(source: TranslationLanguage?) -> [TranslationLanguage] {
        TranslationLanguage.offered.filter { statuses[$0] == .downloadable && (source == nil || source == $0) }
    }

    /// "Installed", "12 installed": what stands on the badge.
    func summary(source: TranslationLanguage?) -> (text: String, isReady: Bool) {
        guard AppleOfflineTranslator.isSupported else { return ("Needs macOS 15", false) }
        if let source {
            switch statuses[source] {
            case .installed: return ("Installed", true)
            case .downloadable: return ("Not installed", false)
            case .unsupported: return ("Not offered by Apple", false)
            case .unavailable: return ("Unavailable", false)
            case nil: return (statuses.isEmpty ? "Checking…" : "Not offered by Apple", false)
            }
        }
        if statuses.isEmpty { return ("Checking…", false) }
        if statuses.values.allSatisfy({ $0 == .unavailable }) { return ("Unavailable", false) }
        let ready = statuses.values.filter { $0 == .installed }.count
        return ready == 0 ? ("None installed", false) : ("\(ready) installed", true)
    }
}

/// The badge that says whether the packs are here, and the one button that downloads any.
private struct TranslationPackRow: View {
    /// Nil: any language, so the button asks which.
    let source: TranslationLanguage?
    let target: TranslationLanguage
    let detail: String

    @StateObject private var packs = TranslationPacks()
    @State private var download: TranslationPackDownload.Pair?

    var body: some View {
        let summary = packs.summary(source: source)
        let downloadable = packs.downloadable(source: source)
        LabeledContent {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(summary.isReady ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(summary.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
                if !downloadable.isEmpty {
                    Menu("Download Offline Pack…") {
                        ForEach(downloadable, id: \.self) { language in
                            Button("\(language.displayName()) → \(target.displayName())") {
                                download = .init(source: language, target: target)
                            }
                        }
                    }
                    .fixedSize()
                }
            }
        } label: {
            Text("Offline packs")
            Text(detail)
        }
        .modifier(TranslationPackDownload(pair: $download) { await packs.refresh(to: target) })
        .task(id: target) { await packs.refresh(to: target) }
    }
}

/// Settings → Dictation → Translation.
struct DictationTranslationSection: View {
    let store: AppStore

    private var target: TranslationLanguage { TranslationLanguage(store.config.dictationTranslateTarget) ?? .english }
    private var source: TranslationLanguage? { TranslationLanguage(store.config.dictationTranslateSource) }
    private var model: ModelID { ModelID(rawValue: store.config.model) ?? .fluidPro }

    /// Between which languages the speech model itself translates needs no pack.
    private var plan: DictationTranslationPlan? {
        .make(enabled: true, source: store.config.dictationTranslateSource, target: target.tag, model: model)
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { store.config.dictationTranslateEnabled },
                set: { isOn in store.updateConfig { $0.dictationTranslateEnabled = isOn } }
            )) {
                Text("Translate my dictations")
                Text("Speak one language and paste another, all on this Mac. Text appears when you finish, not as you speak.")
            }
            if store.config.dictationTranslateEnabled {
                Picker(selection: Binding(
                    get: { source?.tag ?? DictationTranslationPlan.automatic },
                    set: { tag in store.updateConfig { $0.dictationTranslateSource = tag } }
                )) {
                    Text(model == .canary ? "English (Canary’s default)" : "Detect automatically")
                        .tag(DictationTranslationPlan.automatic)
                    ForEach(TranslationLanguage.offered, id: \.self) { Text($0.displayName()).tag($0.tag) }
                } label: {
                    Text("I speak")
                    Text("\(model.displayName) hears \(hears).")
                }
                Picker(selection: Binding(
                    get: { target.tag },
                    set: { tag in store.updateConfig { $0.dictationTranslateTarget = tag } }
                )) {
                    ForEach(TranslationLanguage.offered, id: \.self) { Text($0.displayName()).tag($0.tag) }
                } label: {
                    Text("Paste in")
                }
                if let plan {
                    if plan.translatesInModel {
                        LabeledContent {
                            Text("Ready").foregroundStyle(.secondary)
                        } label: {
                            Text("Translated by \(model.displayName)")
                            Text("The speech model translates while it listens, so this pair needs no language pack.")
                        }
                    } else {
                        TranslationPackRow(
                            source: source, target: target,
                            detail: "Without the pack for a language, your words are pasted as you said them.")
                    }
                } else {
                    Text("You speak the language you paste in, so nothing is translated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Translation")
        }
    }

    private var hears: String {
        switch model.languages {
        case "English": return "English only"
        case "Multilingual": return "several languages"
        default: return model.languages
        }
    }
}

/// Settings → Ambient → Subtitles. Meetings show them too.
struct BilingualSubtitleSection: View {
    let store: AppStore

    private var target: TranslationLanguage { TranslationLanguage(store.config.ambientBilingualSubtitleTarget) ?? .english }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { store.config.ambientBilingualSubtitlesEnabled },
                set: { isOn in store.updateConfig { $0.ambientBilingualSubtitlesEnabled = isOn } }
            )) {
                Text("Offline subtitles")
                Text("Shows a translation under what was said in another language, in Ambient and in meetings. Never saved, and gone when this Mac locks.")
            }
            .disabled(!AppleOfflineTranslator.isSupported)
            if store.config.ambientBilingualSubtitlesEnabled {
                Picker(selection: Binding(
                    get: { target.tag },
                    set: { tag in store.updateConfig { $0.ambientBilingualSubtitleTarget = tag } }
                )) {
                    ForEach(TranslationLanguage.offered, id: \.self) { Text($0.displayName()).tag($0.tag) }
                } label: {
                    Text("Subtitles in")
                }
                if store.config.ambientEncryptWithSecureEnclave {
                    Text("Ambient is encrypted, so its moments have no subtitles. Meetings do.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TranslationPackRow(source: nil, target: target, detail: "A turn whose language has no pack here says so under it.")
            }
        } header: {
            Text("Subtitles")
        }
    }
}

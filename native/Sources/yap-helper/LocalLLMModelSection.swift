import SwiftUI

/// Settings → Models: pick the on-device language model (Auto by RAM tier, or one of the four models),
/// with RAM footprint, download status, and Download / Delete per model.
struct LocalLLMModelSection: View {
    @ObservedObject var store: AppStore
    @StateObject private var models = LocalLLMModelState()

    private var selected: LocalLLMModelChoice { store.config.localLLMModel }
    private var recommended: LocalLLMModelChoice { LocalLLMModelChoice.auto.resolved() }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "memorychip")
                    .font(.system(size: 15))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recommended for your \(LocalLLMChoiceRow.gbText(LocalLLMModelChoice.thisMacGB)) Mac: \(recommended.shortName)")
                        .font(.system(size: 13, weight: .semibold))
                    Text(engineNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)

            ForEach([LocalLLMModelChoice.auto] + LocalLLMModelChoice.models) { choice in
                LocalLLMChoiceRow(
                    choice: choice,
                    selected: selected == choice,
                    recommended: choice == recommended,
                    cached: models.cached[choice.resolved()] ?? false,
                    bytesOnDisk: models.bytes[choice.resolved()],
                    progress: models.progress[choice.resolved()],
                    error: models.errors[choice.resolved()],
                    onSelect: { select(choice) },
                    onDownload: { models.download(choice) },
                    onDelete: { models.delete(choice) }
                )
            }
        } header: {
            Text("Local Language Model")
        } footer: {
            Text("Rewords text for Read Aloud, polishes dictation, and names meetings and moments, all on this Mac. The model unloads after 10 idle minutes and gives its memory back.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { models.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: ModelStorageManager.storageDidChangeNotification)) { _ in
            models.refresh()
        }
    }

    private var engineNote: String {
        if SpeechRewriter.isMLXHelperAvailable {
            return "Runs on Apple silicon with MLX, built into Yap. No extra installs."
        }
        if SpeechRewriter.isLlamaServerInstalled {
            return "The MLX helper isn't in this build, so Yap uses LFM 2.5 1.2B through llama-server."
        }
        return "The MLX helper isn't in this build. Reinstall Yap, or install llama.cpp for the legacy model."
    }

    private func select(_ choice: LocalLLMModelChoice) {
        store.updateConfig { $0.localLLMModel = choice }
        if !(models.cached[choice.resolved()] ?? false) {
            models.download(choice)
        }
    }
}

@MainActor
final class LocalLLMModelState: ObservableObject {
    @Published var cached: [LocalLLMModelChoice: Bool] = [:]
    @Published var bytes: [LocalLLMModelChoice: Int64] = [:]
    @Published var progress: [LocalLLMModelChoice: Double] = [:]
    @Published var errors: [LocalLLMModelChoice: String] = [:]

    func refresh() {
        Task.detached(priority: .utility) {
            var cached: [LocalLLMModelChoice: Bool] = [:]
            var bytes: [LocalLLMModelChoice: Int64] = [:]
            for model in LocalLLMModelChoice.models {
                cached[model] = LocalLLMPaths.isCached(model)
                if let size = LocalLLMPaths.cachedBytes(model) { bytes[model] = size }
            }
            await MainActor.run {
                self.cached = cached
                self.bytes = bytes
            }
        }
    }

    func download(_ choice: LocalLLMModelChoice) {
        let model = choice.resolved()
        guard progress[model] == nil else { return }
        progress[model] = 0
        errors[model] = nil
        Task { [weak self] in
            let ok: Bool
            switch model.engine {
            case .mlx:
                ok = await MLXModelDownloads.shared.download(model) { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, let current = self.progress[model] else { return }
                        self.progress[model] = max(current, fraction)
                    }
                }
            case .llamaServer:
                do {
                    try await SpeechRewriter.ensureGGUFDownloaded()
                    ok = true
                } catch {
                    ok = false
                }
            }
            guard let self else { return }
            self.progress[model] = nil
            if !ok {
                self.errors[model] =
                    model.engine == .mlx && !SpeechRewriter.isMLXHelperAvailable
                    ? "The MLX helper isn't in this build" : "Download didn't finish. Try again."
            }
            self.refresh()
            NotificationCenter.default.post(name: ModelStorageManager.storageDidChangeNotification, object: nil)
        }
    }

    func delete(_ choice: LocalLLMModelChoice) {
        let model = choice.resolved()
        Task { [weak self] in
            await MLXModelDownloads.shared.cancel(model)
            // Stop the engine first if it is serving this model, so nothing reads deleted weights.
            let active = await SpeechRewriter.shared.activeBackend
            switch active {
            case .mlx(let running, _) where running == model:
                await SpeechRewriter.shared.shutdown()
            case .llamaServer where model.engine == .llamaServer:
                await SpeechRewriter.shared.shutdown()
            default:
                break
            }
            do {
                try LocalLLMPaths.deleteCache(model)
            } catch {
                self?.errors[model] = "Couldn't delete: \(error.localizedDescription)"
            }
            self?.refresh()
            NotificationCenter.default.post(name: ModelStorageManager.storageDidChangeNotification, object: nil)
        }
    }
}

struct LocalLLMChoiceRow: View {
    let choice: LocalLLMModelChoice
    let selected: Bool
    let recommended: Bool
    let cached: Bool
    let bytesOnDisk: Int64?
    let progress: Double?
    let error: String?
    let onSelect: () -> Void
    let onDownload: () -> Void
    let onDelete: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var fitsThisMac: Bool { choice.fits(physicalMemory: ProcessInfo.processInfo.physicalMemory) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 14))
                .foregroundStyle(
                    selected ? AnyShapeStyle(Palette.accent) : (hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                )
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(choice.displayName)
                        .font(.system(size: 13, weight: .semibold))
                    if choice == .auto {
                        badge(choice.resolved().shortName, accent: selected)
                    } else if recommended {
                        badge("Recommended", accent: selected)
                    } else if !fitsThisMac {
                        badge("Best with \(choice.minRAMGB) GB+", accent: false)
                    }
                }
                Text(choice.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if choice != .auto {
                    HStack(spacing: 8) {
                        chip(symbol: "memorychip", text: "~\(Self.ramText(choice.approxRAMGB)) RAM")
                        statusChip
                    }
                    .padding(.top, 1)
                }
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer(minLength: 8)

            if choice != .auto {
                trailingControl
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if !selected { onSelect() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(choice.displayName)
        .accessibilityAddTraits(selected ? .isSelected : .isButton)
    }

    @ViewBuilder
    private var trailingControl: some View {
        if let progress {
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
                    .frame(width: 64)
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
            .padding(.top, 2)
        } else if cached {
            Button("Delete", action: onDelete)
                .buttonStyle(MatteButtonStyle())
                .help("Remove the downloaded weights. Yap downloads them again when needed.")
        } else {
            Button("Download", action: onDownload)
                .buttonStyle(MatteButtonStyle())
        }
    }

    private var statusChip: some View {
        if progress != nil {
            return chip(symbol: "arrow.down.circle", text: "Downloading")
        }
        if cached {
            let size = bytesOnDisk.map { " · \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? ""
            return chip(symbol: "checkmark.circle", text: "Downloaded\(size)")
        }
        if choice.engine == .llamaServer && !SpeechRewriter.isLlamaServerInstalled {
            return chip(symbol: "exclamationmark.circle", text: "Needs llama-server")
        }
        return chip(symbol: "arrow.down.circle", text: "Not downloaded")
    }

    private func badge(_ text: String, accent: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(accent ? Palette.accent : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(accent ? Palette.accent.opacity(scheme == .dark ? 0.2 : 0.14) : Surface.control(scheme))
            )
    }

    private func chip(symbol: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    static func ramText(_ gb: Double) -> String {
        String(format: "%.1f GB", gb).replacingOccurrences(of: ".0 GB", with: " GB")
    }

    static func gbText(_ gb: Int) -> String { "\(gb) GB" }
}

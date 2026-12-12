import SwiftUI

/// Settings → Models card for Pure-Swift MLX `FLUX.2-Klein-4B-4bit` (`512×512`, 2-step, Apache 2.0,
/// 0 idle RAM, strictly non-human).
struct LocalImageModelSection: View {
    @ObservedObject var store: AppStore
    @StateObject private var modelState = LocalImageModelState()
    @Environment(\.colorScheme) private var scheme

    private var formattedSize: String {
        guard let bytes = modelState.bytesOnDisk else {
            return LocalImageGenerator.approximateDownloadSizeLabel
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 20)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(LocalImageGenerator.modelDisplayName)
                            .font(.system(size: 13, weight: .semibold))
                        badge("Apache 2.0", accent: true)
                        badge("0 idle RAM", accent: false)
                    }
                    Text("Generates 512×512 editorial square album art for Ambient days, Meetings, Voice Vibes, and \(store.speakImageHotkeyDisplay ?? "⌥⇧I") Speak-an-Image with adaptive cover tinting. Strictly non-human imagery.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        chip(symbol: "arrow.down.circle", text: statusText)
                        chip(symbol: "cpu", text: "Pure Swift MLX · 2-step")
                    }
                    .padding(.top, 1)

                    if let error = modelState.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Spacer(minLength: 8)

                trailingControl
            }
            .padding(.vertical, 3)

            Toggle(isOn: Binding(
                get: { store.config.ambientAlbumArtEnabled },
                set: { val in store.updateConfig { $0.ambientAlbumArtEnabled = val } }
            )) {
                Text("Ambient Day album covers")
                Text("Square architectural cover art & adaptive day backdrop in Ambient Timeline")
            }

            Toggle(isOn: Binding(
                get: { store.config.meetingAlbumArtEnabled },
                set: { val in store.updateConfig { $0.meetingAlbumArtEnabled = val } }
            )) {
                Text("Meeting cover art & living header")
                Text("Square object-study covers & Apple Music–style tinted meeting headers")
            }

            Toggle(isOn: Binding(
                get: { store.config.vibeAlbumArtEnabled },
                set: { val in store.updateConfig { $0.vibeAlbumArtEnabled = val } }
            )) {
                Text("Voice Vibes persona art")
                Text("Refracted crystal cover art & adaptive Voice DNA tinting")
            }
        } header: {
            Text("Local Album Art & Visuals")
        } footer: {
            Text("Opt-in \(LocalImageGenerator.approximateDownloadSizeLabel) download from \(LocalImageGenerator.repoID). Weights load only during a 2-step render and unload immediately so idle memory stays at 0 MB.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { modelState.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: LocalImageGenerator.modelStatusDidChangeNotification)) { _ in
            modelState.refresh()
        }
    }

    private var statusText: String {
        if modelState.progress != nil {
            return "Downloading \(LocalImageGenerator.approximateDownloadSizeLabel)…"
        }
        if modelState.isCached {
            if modelState.isUsingHuggingFaceCache {
                return "Ready via HF cache · \(formattedSize)"
            }
            return "Downloaded · \(formattedSize)"
        }
        return "Not downloaded · \(LocalImageGenerator.approximateDownloadSizeLabel)"
    }

    @ViewBuilder
    private var trailingControl: some View {
        if let progress = modelState.progress {
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
                    .frame(width: 68)
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
                Button("Cancel") {
                    modelState.cancel()
                }
                .buttonStyle(MatteButtonStyle())
            }
            .padding(.top, 2)
        } else if modelState.isCachedInYapDirectory {
            Button("Delete") {
                modelState.delete()
            }
            .buttonStyle(MatteButtonStyle())
            .help("Remove the downloaded FLUX.2-Klein-4B weights. You can download them again anytime.")
        } else if modelState.isCached {
            Text("Installed")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        } else {
            Button("Download (\(LocalImageGenerator.approximateDownloadSizeLabel))") {
                modelState.download()
            }
            .buttonStyle(MatteButtonStyle())
        }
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
}

@MainActor
final class LocalImageModelState: ObservableObject {
    @Published var isCached = false
    @Published var isCachedInYapDirectory = false
    @Published var isUsingHuggingFaceCache = false
    @Published var bytesOnDisk: Int64?
    @Published var progress: Double?
    @Published var errorMessage: String?

    func refresh() {
        Task { [weak self] in
            let (cached, inYap, hf, size) = await PageLoading.run {
                (LocalImageGenerator.isCached, LocalImageGenerator.isCachedInYapDirectory,
                 LocalImageGenerator.isUsingHuggingFaceCache, LocalImageGenerator.cachedSizeBytes())
            }
            let activeProgress = await LocalImageGenerator.shared.currentDownloadProgress()
            guard let self else { return }
            self.isCached = cached
            self.isCachedInYapDirectory = inYap
            self.isUsingHuggingFaceCache = hf
            self.bytesOnDisk = size
            if let activeProgress {
                self.progress = activeProgress
            } else if self.progress != nil && cached {
                self.progress = nil
            }
        }
    }

    func download() {
        guard progress == nil else { return }
        errorMessage = nil
        progress = 0.01
        Task { [weak self] in
            do {
                try await LocalImageGenerator.shared.downloadModel { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, let current = self.progress else { return }
                        self.progress = max(current, fraction)
                    }
                }
                guard let self else { return }
                self.progress = nil
                self.refresh()
            } catch {
                guard let self else { return }
                self.progress = nil
                if case .cancelled = (error as? LocalImageGenerationError) {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = error.localizedDescription
                }
                self.refresh()
            }
        }
    }

    func cancel() {
        errorMessage = nil
        progress = nil
        Task {
            await LocalImageGenerator.shared.cancelDownload()
            await MainActor.run { self.refresh() }
        }
    }

    func delete() {
        errorMessage = nil
        Task { [weak self] in
            do {
                try await LocalImageGenerator.shared.deleteModel()
            } catch {
                await MainActor.run {
                    self?.errorMessage = "Couldn't delete: \(error.localizedDescription)"
                }
            }
            self?.refresh()
        }
    }
}

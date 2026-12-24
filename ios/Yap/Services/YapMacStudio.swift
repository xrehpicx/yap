import Foundation
import ImageIO
import SwiftUI
import YapCore

/// What a meeting's page can ask of a paired Mac: a painted cover, and its audio with the voices
/// brought out (Studio Voice Isolation). Sealed like everything else that goes to a Mac, never
/// asked for under Privacy Lock, and never put into Apple Photos.
@MainActor
final class YapMacStudio: ObservableObject {
    enum Work: Equatable { case cover, voice }

    struct CleanVoice: Identifiable, Equatable {
        let id = UUID()
        var file: URL
        var macName: String
        var improvement: Double?
    }

    @Published private(set) var working: Work?
    @Published var cleanVoice: CleanVoice?

    private var task: Task<Void, Never>?
    private let client = YapMacParityClient(
        transport: YapPhoneSyncE2EETransport.standard,
        versions: .standard,
        isPrivacyLocked: { YapSharedStore.shared.loadSettings().privacyLockEnabled }
    )
    private static let store = YapParityPrivateStore(
        root: YapSharedStore.shared.containerURL.appendingPathComponent("mac-studio", isDirectory: true)
    )

    /// The Mac that would be asked, or `nil`.
    static func mac(_ app: YapAppModel) -> YapPairedMac? {
        app.settings.privacyLockEnabled ? nil : app.sync.computeRoute.macs.first
    }

    /// The cover on this iPhone was painted by a Mac and not composed here.
    static func isPainted(_ entry: YapMeetingLibraryEntry) -> Bool {
        entry.cover.source == .generated && painted.contains("\(entry.id)-v\(entry.cover.variant)")
    }

    nonisolated static func forgetPainted(_ meetingID: String, variant: Int) {
        guard var painted = UserDefaults.standard.stringArray(forKey: paintedKey) else { return }
        painted.removeAll { $0 == "\(meetingID)-v\(variant)" }
        UserDefaults.standard.set(painted, forKey: paintedKey)
    }

    private nonisolated static let paintedKey = "yap.painted-covers"
    /// Which covers a Mac painted, the latest last. The pictures are with the other covers.
    private static var painted: [String] { UserDefaults.standard.stringArray(forKey: paintedKey) ?? [] }

    func cancel() {
        task?.cancel()
        task = nil
        working = nil
        discardVoice()
    }

    func discardVoice() {
        if let file = cleanVoice?.file { try? FileManager.default.removeItem(at: file) }
        cleanVoice = nil
    }

    // MARK: Cover

    /// Paints the next cover of a meeting. `done` gets what to tell the user.
    func paintCover(_ entry: YapMeetingLibraryEntry, _ app: YapAppModel, done: @escaping (String) -> Void) {
        guard working == nil, let mac = Self.mac(app) else { return }
        working = .cover
        let client = client
        let variant = entry.cover.source == .generated ? entry.cover.variant + 1 : entry.cover.variant
        let ticket = app.privacyShutter.beginRequest()
        let print = YapMeetingCoverFingerprint(entry: entry)
        let recipe = YapMeetingCoverArt.recipe(for: print, variant: variant)
        let token = YapMeetingArtworkGenerator.shared.token(for: entry.id)
        task = Task {
            defer { working = nil }
            do {
                let name = "\(entry.id)-v\(variant)"
                let cover = try await client.renderCover(
                    YapMacCoverRequest(mood: print.dominantMood, style: recipe.style, seed: UInt64(variant) &+ 1),
                    id: name, on: mac, store: Self.store
                )
                // It is kept with the meeting's other covers, and goes when the meeting does.
                if let path = cover.path { try? Self.store.remove(path) }
                guard !Task.isCancelled, app.privacyShutter.isOpen(for: ticket),
                      await YapMeetingArtworkGenerator.shared.keepPainted(cover.image, for: print, variant: variant, token: token) != nil
                else { return }
                UserDefaults.standard.set(Array((Self.painted + [name]).suffix(200)), forKey: Self.paintedKey)
                app.useMeetingCover(id: entry.id, variant: variant)
                done("Painted on \(mac.macName)")
            } catch {
                if !(error is CancellationError) { done(Self.message(error, mac.macName)) }
            }
        }
    }

    // MARK: Voice

    func isolateVoice(_ entry: YapMeetingLibraryEntry, _ app: YapAppModel, done: @escaping (String) -> Void) {
        guard working == nil, let mac = Self.mac(app), let meeting = entry.session?.id,
              let stored = YapMeetingAudioRecorder.stored(for: meeting) else { return }
        working = .voice
        let client = client
        let ticket = app.privacyShutter.beginRequest()
        task = Task {
            defer { working = nil }
            do {
                let audio = await Task.detached(priority: .userInitiated) { () -> YapParityAudio? in
                    // Weighed before it is read: a long meeting does not fit, and is not loaded to find out.
                    let size = (try? stored.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
                    guard size <= YapParityAudio.maxBytes, let data = try? Data(contentsOf: stored.url) else { return nil }
                    return YapParityAudio(data: data, format: .m4a)
                }.value
                guard let audio else { throw YapMacParityExtraFailure.tooLarge }
                let voice = try await client.isolateVoice(audio, transcript: nil, on: mac)
                guard !Task.isCancelled, app.privacyShutter.isOpen(for: ticket) else { return }
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Clean Voice \(UUID().uuidString.prefix(8)).\(voice.format.rawValue)")
                try voice.audio.write(to: file, options: [.atomic, .completeFileProtection])
                cleanVoice = CleanVoice(file: file, macName: mac.macName, improvement: voice.snrImprovementDb)
            } catch {
                if !(error is CancellationError) { done(Self.message(error, mac.macName)) }
            }
        }
    }

    private static func message(_ error: Error, _ mac: String) -> String {
        switch error as? YapMacParityExtraFailure {
        case .tooLarge: return "This recording is over 25 MB"
        case .busy: return "\(mac) is busy"
        case .unavailable: return "\(mac) doesn't have the model for this"
        case .unsupported, .updateRequired(.mac): return "Update Yap on \(mac)"
        case .updateRequired(.iPhone): return "Update Yap on this iPhone"
        case .macLocked, .disabled, .notAllowed, .paused: return "\(mac) doesn't allow this right now"
        case .privacyLocked: return "Privacy Lock is on"
        default: return "Couldn't reach \(mac)"
        }
    }
}

extension YapMeetingArtworkGenerator {
    /// Keeps a cover a Mac painted as the meeting's own cover number `variant`: the same file,
    /// the same signature and the same clean-up as one that is composed here.
    func keepPainted(
        _ png: Data, for fingerprint: YapMeetingCoverFingerprint, variant: Int, token: YapMeetingCoverFiles.Token
    ) async -> URL? {
        guard YapMacCoverPNG.isValid(png) else { return nil }
        let palette = YapMeetingCoverArt.palette(for: fingerprint, variant: variant).vibesPalette
        return await keep(
            for: fingerprint.meetingID, signature: YapMeetingCoverArt.signature(for: fingerprint, variant: variant),
            variant: variant, palette: palette, token: token
        ) {
            guard let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return YapMeetingCoverRenderer.jpegData(image)
        }
    }
}

/// The cleaned-up recording: what it gained, and a way to take it out of Yap. The meeting keeps
/// its own audio.
struct YapCleanVoiceSheet: View {
    let voice: YapMacStudio.CleanVoice
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.mic").font(.largeTitle).foregroundStyle(.secondary)
            Text("Voices Brought Out").font(.headline)
            Text(
                voice.improvement.map { "\(voice.macName) lowered the background by \(Int($0.rounded())) dB. The meeting keeps its own recording." }
                    ?? "Cleaned up on \(voice.macName). The meeting keeps its own recording."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            ShareLink(item: voice.file) { Label("Share Recording", systemImage: "square.and.arrow.up") }
                .buttonStyle(.borderedProminent)
            Button("Done") { dismiss() }
        }
        .padding(24)
        .presentationDetents([.medium])
        .accessibilityIdentifier("clean_voice_sheet")
    }
}

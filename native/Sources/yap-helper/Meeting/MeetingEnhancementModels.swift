import FluidAudio
import Foundation

/// Optional on-device Core ML models that enrich meeting finalization. None of them is needed for
/// a transcript, so each is downloaded only when the user turns its feature on in Settings → Meetings.
enum MeetingEnhancementModel: String, CaseIterable, Identifiable, Sendable {
    /// SenseVoice-Small (int8, Neural Engine): per-turn emotion for the Mood ribbon.
    case senseVoice
    /// LocalVQE v1.3: noise, echo, and reverb removal before diarization and transcription.
    case localVqe
    /// CAM++: 192-d speaker embeddings for cross-slice speaker stitching.
    case campPlus

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .senseVoice: return "SenseVoice"
        case .localVqe: return "LocalVQE"
        case .campPlus: return "CAM++"
        }
    }

    static var modelsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FluidAudio/Models", isDirectory: true)
    }

    var repo: Repo {
        switch self {
        case .senseVoice: return .senseVoiceSmall
        case .localVqe: return .localVqe
        case .campPlus: return .campPlus
        }
    }

    var directory: URL {
        Self.modelsRoot.appendingPathComponent(repo.folderName, isDirectory: true)
    }

    /// True when every compiled bundle the feature needs is fully on disk (never downloads).
    var isCached: Bool {
        switch self {
        case .senseVoice:
            return SenseVoiceModels.modelsExist(at: directory, precision: MeetingEmotionAnalyzer.precision)
        case .localVqe:
            return Self.compiledBundleReady(
                directory.appendingPathComponent(MeetingVoiceIsolator.modelFileName))
        case .campPlus:
            return [ModelNames.CampPlus.preprocessorFile, ModelNames.CampPlus.modelFile].allSatisfy {
                Self.compiledBundleReady(directory.appendingPathComponent($0))
            }
        }
    }

    /// Downloads (if needed) the model, reporting a 0…1 fraction.
    func download(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let handler: ProgressHandler = { p in progress?(min(1, max(0, p.fractionCompleted))) }
        switch self {
        case .senseVoice:
            _ = try await SenseVoiceModels.download(
                precision: MeetingEmotionAnalyzer.precision, progressHandler: handler)
        case .localVqe:
            try await MeetingVoiceIsolator.shared.prepareModel(progress: progress)
        case .campPlus:
            _ = try await CampPlusModels.download(progressHandler: handler)
        }
        progress?(1)
    }

    static func compiledBundleReady(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
    }
}

/// Download state for one enhancement model, shown inline in Settings → Meetings.
enum MeetingEnhancementModelState: Equatable, Sendable {
    case notDownloaded
    case downloading(Double)
    case ready
    case failed(String)

    var isReady: Bool { self == .ready }
    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import YapCore

/// A photo the user picked, as it is in the library. One that is too large is never read.
private struct YapPickedPhoto: Transferable {
    /// `nil` when it is over the limit.
    let data: Data?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let size = try received.file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
            guard YapLibraryImport.accepts(byteCount: size) else { return YapPickedPhoto(data: nil) }
            return YapPickedPhoto(data: try Data(contentsOf: received.file))
        }
    }
}

/// Brings photos from the user's library into Ambient, one after another, so that no two of them
/// are in memory at once.
@MainActor
final class YapLibraryImporter: ObservableObject {
    static let shared = YapLibraryImporter()

    @Published private(set) var isImporting = false

    struct Imported {
        var outcome = YapLibraryImport.Outcome()
        var moments: [YapVisualMoment] = []
    }

    /// - Parameter undoFor: how long "Saved · Undo · Lock" will be up, when it will be
    ///   (`YapVisualCaptureService.capture`).
    func bringIn(_ picked: [PhotosPickerItem], undoFor: TimeInterval? = nil) async -> Imported {
        isImporting = true
        defer { isImporting = false }
        var imported = Imported()
        for item in picked.prefix(YapLibraryImport.selectionLimit) {
            guard let photo = try? await item.loadTransferable(type: YapPickedPhoto.self) else {
                imported.outcome.failed += 1
                continue
            }
            guard let data = photo.data else {
                imported.outcome.tooLarge += 1
                continue
            }
            if let moment = await YapVisualCaptureService.shared.importFromLibrary(photoData: data, undoFor: undoFor) {
                imported.outcome.saved += 1
                imported.moments.append(moment)
            } else {
                imported.outcome.failed += 1
            }
        }
        yapLog(.app, "camera.imported", [
            "saved": imported.outcome.saved, "too_large": imported.outcome.tooLarge, "failed": imported.outcome.failed
        ])
        return imported
    }
}

extension View {
    /// The system's photo picker. It runs outside of Yap and hands over what was picked, so there
    /// is no permission to ask for.
    func yapLibraryPicker(isPresented: Binding<Bool>, onPicked: @escaping ([PhotosPickerItem]) -> Void) -> some View {
        modifier(YapLibraryPicker(isPresented: isPresented, onPicked: onPicked))
    }
}

private struct YapLibraryPicker: ViewModifier {
    @Binding var isPresented: Bool
    let onPicked: ([PhotosPickerItem]) -> Void
    @State private var selection: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPresented, selection: $selection, maxSelectionCount: YapLibraryImport.selectionLimit,
                selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current
            )
            .onChange(of: selection) { _, picked in
                guard !picked.isEmpty else { return }
                // Empty again, or the same photo could not be picked twice in a row.
                selection = []
                onPicked(picked)
            }
    }
}

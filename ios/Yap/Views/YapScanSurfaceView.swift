import AVFoundation
import SwiftUI
import UIKit
import VisionKit
import YapCore
import YapVision

// The camera's Scan surface: reads what is in front of it and keeps nothing.
//
// Text and codes light up as the camera finds them (`DataScannerViewController`). A tap on one
// puts it, word for word, in a tray at the bottom, where it can be left for Yap Keyboard,
// copied, opened or called. "Keep Photo" is the only thing here that saves anything.

// MARK: - Model

/// What Scan has been told and has found. The words are here for as long as the surface is, and
/// are never logged.
@MainActor
final class YapScanModel: ObservableObject {
    struct Item: Equatable {
        var text: String
        var isBarcode: Bool
        var kind: YapIncomingChipPayload.Kind
        var action: YapScannedText.Action?
    }

    enum Availability: Equatable {
        case ready
        /// Camera access is off.
        case denied
        /// This iPhone cannot, or it is the Simulator.
        case unsupported
    }

    /// `nil` until the surface is up and the camera is free.
    @Published private(set) var availability: Availability?
    /// What was tapped last.
    @Published private(set) var item: Item?
    /// The tapped text is waiting for the keyboard.
    @Published var isOnKeyboard = false
    @Published var didCopy = false
    /// All the text in view, in reading order: a receipt's total is not on the line its name is.
    private(set) var pageText: String?
    /// Takes the picture, with the scanner that is running.
    fileprivate weak var scanner: DataScannerViewController?
    private var isWanted = false

    func begin() {
        isWanted = true
        guard DataScannerViewController.isSupported else {
            availability = .unsupported
            return
        }
        switch AVCaptureAccess.status {
        case .authorized:
            settle()
        case .notDetermined:
            Task {
                _ = await AVCaptureAccess.request()
                if isWanted { settle() }
            }
        default:
            availability = .denied
        }
    }

    private func settle() {
        availability = DataScannerViewController.isAvailable ? .ready : (AVCaptureAccess.status == .authorized ? .unsupported : .denied)
    }

    func end() {
        isWanted = false
        availability = nil
        pageText = nil
        dismissItem()
    }

    func pick(_ text: String, isBarcode: Bool = false) {
        guard let clean = YapIncomingChipPayload(text: text, source: .liveScan)?.text else { return }
        YapHaptics.light()
        isOnKeyboard = false
        didCopy = false
        item = Item(
            text: clean, isBarcode: isBarcode,
            kind: YapScannedText.kind(of: clean, isBarcode: isBarcode), action: YapScannedText.action(for: clean)
        )
    }

    func dismissItem() {
        item = nil
        isOnKeyboard = false
        didCopy = false
    }

    fileprivate func saw(_ lines: [YapRecognizedTextLine]) {
        pageText = YapVisualOCRText.assemble(lines)
    }

    /// The picture as it is now, for "Keep Photo".
    func photo() async -> Data? {
        guard let scanner, scanner.isScanning, let image = try? await scanner.capturePhoto() else { return nil }
        return await Task.detached(priority: .userInitiated) { image.jpegData(compressionQuality: 0.92) }.value
    }
}

// MARK: - Surface

struct YapScanSurfaceView: View {
    @ObservedObject var scan: YapScanModel
    /// Under Privacy Lock a photo can be kept, as in Capture, and a receipt is not read out.
    let isPrivacyLocked: Bool
    let keepPhoto: (Data) -> Void
    /// Back to the other surface, from where this one cannot be used.
    let capture: () -> Void

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var receipt: YapReceipt?
    @State private var isTakingPhoto = false
    @State private var problem: String?

    /// Room for the deck under the tray.
    private static let deckHeight: CGFloat = 108

    var body: some View {
        ZStack(alignment: .bottom) {
            switch scan.availability {
            case .ready:
                YapDataScanner(scan: scan)
            case .denied:
                unavailable(
                    "Camera Access Is Off", "Allow the camera for Yap in Settings to read text and codes.", "camera.badge.ellipsis"
                )
            case .unsupported:
                #if DEBUG && targetEnvironment(simulator)
                YapScanSamples(scan: scan)
                #else
                unavailable(
                    "Scan Isn't Available", "This iPhone can't read text live. Take a photo instead, and Yap reads the text in it.",
                    "text.viewfinder"
                )
                #endif
            case nil:
                Color.black
            }
            VStack(spacing: 8) {
                if let problem {
                    Text(problem)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.7), in: Capsule())
                }
                if scan.item == nil, scan.availability == .ready {
                    HStack(spacing: 10) {
                        Text("Tap text or a code")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.92))
                        keepButton
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 5)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.62), in: Capsule())
                }
                if let item = scan.item {
                    tray(item)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, Self.deckHeight)
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: scan.item)
        .sheet(isPresented: Binding(get: { receipt != nil }, set: { if !$0 { receipt = nil } })) {
            if let receipt {
                YapReceiptSplitView(receipt: receipt).environmentObject(model)
            }
        }
        .onChange(of: isPrivacyLocked) { _, locked in
            if locked { receipt = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_scan_surface")
    }

    private func unavailable(_ title: String, _ text: String, _ symbol: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(text)
        } actions: {
            if scan.availability == .denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(.bordered)
            } else {
                Button("Use Capture", action: capture)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.bottom, 160)
        .accessibilityIdentifier("camera_scan_unavailable")
    }

    // MARK: Tray

    /// Exactly what was read, and what can be done with it.
    private func tray(_ item: YapScanModel.Item) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.kind.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 22)
                    .accessibilityHidden(true)
                ScrollView {
                    Text(item.text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("scan_tray_text")
                }
                .frame(maxHeight: 132)
                .fixedSize(horizontal: false, vertical: true)
                Button {
                    scan.dismissItem()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("scan_tray_dismiss")
            }
            Button {
                scan.isOnKeyboard = visual.sendToKeyboard(item.text, kind: item.kind, source: .liveScan)
                if scan.isOnKeyboard {
                    YapHaptics.success()
                    AccessibilityNotification.Announcement(YapIncomingChipPayload.confirmation).post()
                } else {
                    say("That couldn't be left for the keyboard.")
                }
            } label: {
                Label(
                    scan.isOnKeyboard ? YapIncomingChipPayload.confirmation : "Send to Keyboard",
                    systemImage: scan.isOnKeyboard ? "checkmark" : "keyboard"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("scan_send_to_keyboard")
            HStack(spacing: 8) {
                trayKey(scan.didCopy ? "Copied" : "Copy", scan.didCopy ? "checkmark" : "doc.on.doc", id: "scan_copy") {
                    model.copyToClipboard(item.text)
                    scan.didCopy = true
                }
                if let action = item.action, let url = action.url {
                    trayKey(action.title, action.symbolName, id: "scan_action") {
                        UIApplication.shared.open(url)
                    }
                } else if let found = pageReceipt(item) {
                    trayKey("Split Receipt", "person.2", id: "scan_split_receipt") { receipt = found }
                }
                if scan.availability == .ready {
                    trayKey("Keep Photo", "photo.badge.plus", id: "scan_keep_photo", action: keep)
                        .disabled(isTakingPhoto)
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scan_tray")
    }

    private func trayKey(_ title: String, _ symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var keepButton: some View {
        Button(action: keep) {
            Text("Keep Photo")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isTakingPhoto)
        .accessibilityHint("Saves what the camera sees to Ambient")
        .accessibilityIdentifier("scan_keep_photo_idle")
    }

    private func keep() {
        guard !isTakingPhoto else { return }
        isTakingPhoto = true
        Task {
            let photo = await scan.photo()
            isTakingPhoto = false
            guard let photo else {
                say("That photo didn't come out. Try again.")
                return
            }
            YapHaptics.light()
            keepPhoto(photo)
        }
    }

    private func say(_ text: String) {
        YapHaptics.warning()
        problem = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if problem == text { problem = nil }
        }
    }

    /// The receipt in view, when an amount on it was tapped and there is a total to be read.
    private func pageReceipt(_ item: YapScanModel.Item) -> YapReceipt? {
        guard item.kind == .amount, !isPrivacyLocked else { return nil }
        return YapReceiptLineReader.receipt(
            ocrText: scan.pageText, capturedAt: Date(), currencyHint: Locale.current.currency?.identifier, gate: model.pureYapGate
        )
    }
}

// MARK: - The System's Scanner

private struct YapDataScanner: UIViewControllerRepresentable {
    let scan: YapScanModel

    func makeCoordinator() -> Coordinator { Coordinator(scan) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.text(), .barcode()],
            qualityLevel: .balanced,
            recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: true,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        scan.scanner = scanner
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !scanner.isScanning else { return }
        try? scanner.startScanning()
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let scan: YapScanModel

        init(_ scan: YapScanModel) {
            self.scan = scan
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            switch item {
            case .text(let text): scan.pick(text.transcript)
            case .barcode(let code):
                if let value = code.payloadStringValue { scan.pick(value, isBarcode: true) }
            @unknown default: break
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            took(allItems, in: dataScanner.view.bounds)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            took(allItems, in: dataScanner.view.bounds)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didRemove removedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            took(allItems, in: dataScanner.view.bounds)
        }

        private func took(_ items: [RecognizedItem], in bounds: CGRect) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            scan.saw(items.compactMap { item in
                guard case .text(let text) = item else { return nil }
                let box = item.bounds
                let height = Double(abs(box.bottomLeft.y - box.topLeft.y) / bounds.height)
                return YapRecognizedTextLine(
                    text: text.transcript, minX: Double(box.topLeft.x / bounds.width),
                    midY: 1 - Double((box.topLeft.y + box.bottomLeft.y) / 2 / bounds.height), height: height
                )
            })
        }
    }
}

/// Whether Yap may use the camera, for a file that has no capture session of its own.
private enum AVCaptureAccess {
    static var status: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }
    static func request() async -> Bool { await AVCaptureDevice.requestAccess(for: .video) }
}

// MARK: - Several Pages

/// The system's own page scanner, for a paper with more than one page.
struct YapDocumentCamera: UIViewControllerRepresentable {
    static var isSupported: Bool { VNDocumentCameraViewController.isSupported }

    /// The pages as JPEGs, laid flat by the system. None when it was cancelled.
    let onFinish: ([Data]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let camera = VNDocumentCameraViewController()
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ camera: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let onFinish: ([Data]) -> Void

        init(_ onFinish: @escaping ([Data]) -> Void) {
            self.onFinish = onFinish
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            // One page at a time: each is a full photo in memory.
            onFinish((0..<scan.pageCount).compactMap { page in
                autoreleasepool { scan.imageOfPage(at: page).jpegData(compressionQuality: 0.9) }
            })
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onFinish([])
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            onFinish([])
        }
    }
}

// MARK: - Simulator Sample

#if DEBUG && targetEnvironment(simulator)
/// The Simulator has no scanner. A few lines to tap stand in for what one would find, and
/// everything after the tap is the real thing.
private struct YapScanSamples: View {
    let scan: YapScanModel

    private let lines = ["Ship beta Friday", "https://yap-dictate.com/beta", "+1 (415) 555-0132", "TOTAL $42.10"]

    var body: some View {
        VStack(spacing: 12) {
            ForEach(lines, id: \.self) { line in
                Button(line) { scan.pick(line) }
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.yellow.opacity(0.28), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 260)
        .background(Color(white: 0.12))
        .onAppear {
            scan.saw([("Trattoria", 0.8), ("Pasta 21.05", 0.7), ("Pizza 21.05", 0.6), ("TOTAL $42.10", 0.5)].map {
                YapRecognizedTextLine(text: $0.0, midY: $0.1, height: 0.04)
            })
        }
    }
}
#endif

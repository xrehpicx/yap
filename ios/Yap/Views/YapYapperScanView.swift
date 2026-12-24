import AVFoundation
import SwiftUI
import UIKit
import YapCore

/// Reads QR codes with the back camera, and nothing else: no photo is taken and nothing is recorded.
/// The camera is not started with Privacy Lock on, and stops when the view goes.
struct YapYapperScanner: View {
    /// Asked right before the camera starts, and before a code is handed on.
    let isLocked: () -> Bool
    /// On the main thread. Returns whether it was the one that was wanted: the camera then stops.
    let onCode: (String) -> Bool

    @StateObject private var camera = YapYapperCamera()

    var body: some View {
        ZStack {
            Color.black
            switch camera.state {
            case .running: YapYapperPreview(session: camera.session)
            case .idle: EmptyView()
            case .denied:
                message("Camera Access Is Off", "Allow the camera for Yap in Settings, or paste their link instead.")
            case .unavailable:
                message("No Camera Here", "Paste their link instead.")
            }
        }
        .onAppear { camera.start(isLocked: isLocked, onCode: onCode) }
        .onDisappear { camera.stop() }
    }

    private func message(_ title: String, _ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 30, weight: .light))
            Text(title).font(.headline)
            Text(text).font(.footnote).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(24)
        .accessibilityElement(children: .combine)
    }
}

final class YapYapperCamera: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    enum State { case idle, running, denied, unavailable }

    @Published private(set) var state = State.idle
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.yapper.scan", qos: .userInitiated)
    // Main thread.
    private var isWanted = false
    private var isLocked: () -> Bool = { true }
    private var onCode: (String) -> Bool = { _ in false }
    private var lastCode: String?

    func start(isLocked: @escaping () -> Bool, onCode: @escaping (String) -> Bool) {
        // Before anything is asked of the camera, and before iOS asks whether Yap may use it.
        guard !isLocked() else { return }
        self.isLocked = isLocked
        self.onCode = onCode
        isWanted = true
        lastCode = nil
        #if DEBUG && targetEnvironment(simulator)
        // The Simulator has no camera. `-YapSampleYapper "yap://id/…"` holds a code up to it.
        if let sample = UserDefaults.standard.string(forKey: "YapSampleYapper") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.saw(sample) }
        }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { granted ? self.run() : (self.state = .denied) }
            }
        default: state = .denied
        }
    }

    /// Main thread. The question about the camera may have taken a while.
    private func run() {
        guard isWanted, !isLocked() else { return }
        queue.async { [self] in
            if session.inputs.isEmpty {
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                      session.canAddInput(input) else { return report(.unavailable) }
                let output = AVCaptureMetadataOutput()
                session.beginConfiguration()
                session.addInput(input)
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    // Asking for a type that this camera does not have is an exception.
                    output.metadataObjectTypes = output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
                }
                session.commitConfiguration()
            }
            // Once more, on the way to the camera: the lock may have come on, or the page gone.
            guard DispatchQueue.main.sync(execute: { self.isWanted && !self.isLocked() }) else { return }
            session.startRunning()
            report(session.isRunning ? .running : .unavailable)
        }
    }

    private func report(_ next: State) {
        DispatchQueue.main.async { if self.isWanted { self.state = next } }
    }

    func stop() {
        isWanted = false
        onCode = { _ in false }
        state = .idle
        queue.async { [session] in if session.isRunning { session.stopRunning() } }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection
    ) {
        for case let code as AVMetadataMachineReadableCodeObject in metadataObjects { if let text = code.stringValue { saw(text) } }
    }

    private func saw(_ text: String) {
        // The same code is seen many times a second. One that was not wanted is not asked about again.
        guard isWanted, text != lastCode else { return }
        guard !isLocked() else { return stop() }
        lastCode = text
        if onCode(text) { stop() }
    }
}

private struct YapYapperPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}
}

// MARK: - Swap in person

/// I scan yours, and the screen turns to mine for you to scan. What is read off a screen that somebody
/// is holding had nobody in between.
struct YapYapperSwapView: View {
    @ObservedObject var yapper: YapperModel
    let isLocked: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var added: YapperContact?
    @State private var showsMine = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                // Opens on the camera, and turns to the user's own code once theirs was read.
                Picker("Swap", selection: Binding(
                    get: { showsMine },
                    set: { mine in withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) { showsMine = mine } }
                )) {
                    Text("Scan Theirs").tag(false)
                    Text("Show Mine").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("yapper_swap_flip")
                Text(title)
                    .font(.yap(22, .bold, relativeTo: .title2, limit: 1.3))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("yapper_swap_title")
                ZStack {
                    if showsMine {
                        if let card = yapper.snapshot.card, let share = yapper.snapshot.share {
                            YapYapperCardView(yapper: yapper, card: card, share: share)
                                .transition(reduceMotion ? .opacity : .asymmetric(insertion: .push(from: .trailing), removal: .opacity))
                        }
                    } else {
                        YapYapperScanner(isLocked: isLocked) { text in
                            guard let contact = yapper.scanned(text) else { return false }
                            YapHaptics.success()
                            added = contact
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) { showsMine = true }
                            return true
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .accessibilityLabel("Camera")
                    }
                }
                if let added, showsMine {
                    Label("\(added.name) · \(added.trust.label)", systemImage: "checkmark.circle.fill")
                        .font(.yap(15, .medium, relativeTo: .subheadline))
                        .foregroundStyle(Color.green)
                        .accessibilityIdentifier("yapper_swap_added")
                }
                if let problem = yapper.problem { YapPeopleProblem(text: problem) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .yapEditorialCanvas()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("yapper_swap_done") }
            }
        }
        // Nothing of either card stays on screen.
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
    }

    private var title: String {
        if showsMine { return added.map { "Now let \($0.name) scan yours" } ?? "Let them scan yours" }
        return "Scan their Yapper ID"
    }
}

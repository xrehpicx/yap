import SwiftUI
import YapCore

/// Ten taps on the back of the iPhone, to learn how this one is held: how hard a tap is, which way it
/// goes first and how far it slips to the side. Three numbers are kept, on this iPhone.
struct YapBackbeatCalibrationView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var calibrator = YapBackbeatCalibrator()
    @State private var veto = YapBackbeatVeto()
    @State private var hasGrip = YapBackbeatListener.shared.grip != nil
    @State private var isOnScreen = false

    private var listener: YapBackbeatListener { .shared }
    private var isLearning: Bool { isOnScreen && scenePhase == .active && calibrator.grip == nil && !isLocked }
    private var isLocked: Bool { model.settings.privacyLockEnabled || !model.store.isPrivacyLockConfirmedOff() }

    var body: some View {
        Group {
            if isLocked {
                ContentUnavailableView(
                    "Paused by Privacy Lock", systemImage: "lock",
                    description: Text("Backbeat doesn’t listen while Privacy Lock is on. Turn the lock off in Settings to calibrate.")
                )
                .accessibilityIdentifier("backbeat_locked")
            } else if listener.isAvailable {
                page
            } else {
                ContentUnavailableView(
                    "No Motion Sensor", systemImage: "iphone.slash",
                    description: Text("Backbeat feels taps with the iPhone’s motion sensor, which isn’t available here.")
                )
            }
        }
        .navigationTitle("Calibrate")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isOnScreen = true }
        .onDisappear {
            isOnScreen = false
            // Now: a view that is gone is not told that something changed.
            listener.stopLearning()
        }
        .onChange(of: isLearning, initial: true) { _, isLearning in
            isLearning ? listener.learn(.learning) { take($0) } : listener.stopLearning()
        }
    }

    private var page: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: calibrator.progress)
                    .stroke(.tint, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: calibrator.progress)
                if calibrator.grip == nil {
                    Text("\(YapBackbeatCalibrator.tapsNeeded - calibrator.taps.count)")
                        .font(.system(size: 54, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                } else {
                    Image(systemName: "checkmark").font(.system(size: 48, weight: .semibold))
                }
            }
            .frame(width: 168, height: 168)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Taps to go")
            .accessibilityValue(calibrator.grip == nil ? "\(YapBackbeatCalibrator.tapsNeeded - calibrator.taps.count)" : "Done")
            .accessibilityIdentifier("backbeat_progress")
            VStack(spacing: 8) {
                Text(headline).font(.title3.weight(.semibold))
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                if calibrator.grip != nil || !calibrator.taps.isEmpty {
                    Button("Start Over") { calibrator.restart() }
                        .accessibilityIdentifier("backbeat_restart")
                }
                if hasGrip {
                    Button("Forget My Grip", role: .destructive) {
                        listener.grip = nil
                        hasGrip = false
                        calibrator.restart()
                    }
                    .accessibilityIdentifier("backbeat_forget")
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        // A finger on the screen moves the iPhone too, and is no tap on its back.
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { value in
            if value.translation == .zero { veto.touched(at: ProcessInfo.processInfo.systemUptime) }
        })
    }

    private var headline: String {
        if calibrator.grip != nil { return "Yap Knows Your Grip" }
        return calibrator.hasFailed ? "Let’s Try That Again" : "Tap the Back 10 Times"
    }

    private var detail: String {
        if calibrator.grip != nil { return "One tap on the back is a Space, and two are a period. Change how light a tap counts with Backbeat Sensitivity." }
        if calibrator.hasFailed { return "Those taps were too different from one another. Tap each time as you would for a Space." }
        return "Hold your iPhone as you do when you type, and tap its back with a finger, about once a second."
    }

    private func take(_ tap: YapBackbeatTap) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let due = veto.tapped(at: tap.at, now: now) else { return }
        Task {
            try? await Task.sleep(for: .seconds(max(due - now, 0) + 0.002))
            guard isLearning, veto.due(at: ProcessInfo.processInfo.systemUptime) > 0 else { return }
            calibrator.take(tap)
            if let grip = calibrator.grip {
                listener.grip = grip
                hasGrip = true
                YapHaptics.success()
            } else if calibrator.hasFailed {
                YapHaptics.warning()
            }
        }
    }
}

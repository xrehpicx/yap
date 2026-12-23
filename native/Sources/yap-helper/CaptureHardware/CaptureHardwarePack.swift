import AppKit
import Foundation

/// Pack 2, Capture Hardware: slides caught from a window during a meeting, pedals and controllers,
/// and whom a recording hears.
final class CaptureHardwarePack: MacSystemPack {
    private let slides = SlideCatcher.shared
    private let triggers = HardwareTriggers.shared
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    func install(_ actions: MacSystemActions, config: Config) {
        slides.environment = SlideEnvironment(
            pass: actions.privacyPass,
            meeting: { MeetingCaptureSignal.shared.live },
            seconds: { MeetingCaptureSignal.shared.seconds },
            excludedApps: { AudioCapturePolicy.shared.rules.excluded },
            isScreenAsleep: { CGDisplayIsAsleep(CGMainDisplayID()) != 0 },
            read: { try ScanText.recognize($0).joined(separator: "\n") },
            notify: { title, detail in actions.notify("rectangle.on.rectangle", title, detail) })
        if #available(macOS 15.2, *) { slides.source = SystemSlideSource() }
        MeetingCaptureSignal.shared.listen {
            // On the main thread, where a meeting is paused and stopped, the capture has ended on return.
            if Thread.isMainThread { return SlideCatcher.shared.conditionsChanged() }
            DispatchQueue.main.async { SlideCatcher.shared.conditionsChanged() }
        }
        triggers.start(actions)
        apply(config)

        let workspace = NSWorkspace.shared.notificationCenter
        watch(workspace, NSWorkspace.screensDidSleepNotification) { $0.nobodyIsHere(.screenAsleep) }
        watch(workspace, NSWorkspace.willSleepNotification) { $0.nobodyIsHere(.screenAsleep) }
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.nobodyIsHere(.locked) }
        watch(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.nobodyIsHere(.locked) }
        // A recording whose sealing was cut short before its slides were.
        DispatchQueue.global(qos: .utility).async {
            let swept = AmbientLocalAttachmentStore.sweepSealedSlides()
            guard let message = Self.message(swept) else { return }
            DispatchQueue.main.async { actions.notify("exclamationmark.triangle.fill", message.title, message.detail) }
        }
    }

    /// What to say of slides that could not be sealed. Nothing when all were.
    static func message(_ swept: AmbientLocalAttachmentStore.SlideSweep) -> (title: String, detail: String)? {
        if swept.readable > 0 {
            return ("A locked recording has readable slides", "Yap could neither encrypt nor delete \(swept.readable) of them")
        }
        if swept.isUnread {
            return ("Slides of locked recordings were not checked", "Yap could not read its attachments folder")
        }
        if swept.unplaced > 0 {
            return ("A locked recording may have readable slides", "Yap can’t tell whose \(swept.unplaced) of its attachments are")
        }
        guard swept.removed > 0 else { return nil }
        return ("Slides of a locked recording were deleted", "Yap could not encrypt \(swept.removed) of them")
    }

    private func watch(_ center: NotificationCenter, _ name: Notification.Name, _ then: @escaping (CaptureHardwarePack) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            if let self { then(self) }
        }
        observers.append((center, token))
    }

    private func nobodyIsHere(_ end: SlideCatcher.End) {
        slides.stop(end)
        triggers.letGo()
    }

    func configChanged(from old: Config, to new: Config) { apply(new) }

    private func apply(_ config: Config) {
        let hardware = config.system.captureHardware
        AudioCapturePolicy.shared.set(AudioCaptureRules(
            excluded: config.ambientExcludedApps, callsAlone: hardware.recordsCallsAlone,
            muted: hardware.mutedWhileRecording))
        triggers.apply(hardware, isPaused: config.paused)
        slides.conditionsChanged()
    }

    func privacyClosed() { slides.stop(.locked) }

    func shutdown() {
        slides.stop(.asked)
        slides.source = nil
        MeetingCaptureSignal.shared.listen(nil)
        triggers.shutdown()
        for observer in observers { observer.center.removeObserver(observer.token) }
        observers = []
    }
}

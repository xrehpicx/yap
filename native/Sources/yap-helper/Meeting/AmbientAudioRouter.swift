import CoreAudio
import Foundation
import IOKit

// MARK: - Ambient Audio Router (AirPods HFP Protection)

/// Protects Bluetooth headphone audio quality (48 kHz A2DP) while Always-On Ambient is enabled:
/// - If the system default input is Bluetooth and NO other app is currently holding Bluetooth input
///   (`kAudioDevicePropertyDeviceIsRunningSomewhere == 0`), binds ambient capture to the Mac's
///   Built-in Microphone (or a wired USB/Display mic in clamshell mode) so AirPods never drop into
///   16 kHz hands-free HFP mode while listening to music or videos.
/// - As soon as another app (Zoom, Meet, FaceTime, Slack) activates Bluetooth input, dynamically
///   switches ambient capture to the Bluetooth mic, and switches back the moment the call ends.
/// - In clamshell mode with only Bluetooth audio attached, pauses idle ambient capture cleanly
///   instead of hijacking AirPods.
final class AmbientAudioRouter: @unchecked Sendable {
    struct AudioInputDevice: Equatable, Sendable {
        let deviceID: AudioDeviceID
        let name: String
        let transportType: UInt32
        let isRunningSomewhere: Bool
        var nominalSampleRate: Double = 0

        var isBluetooth: Bool {
            transportType == kAudioDeviceTransportTypeBluetooth
                || transportType == kAudioDeviceTransportTypeBluetoothLE
        }

        var isBuiltIn: Bool {
            transportType == kAudioDeviceTransportTypeBuiltIn
        }

        var isWiredExternal: Bool {
            !isBluetooth && !isBuiltIn && transportType != kAudioDeviceTransportTypeVirtual
                && transportType != kAudioDeviceTransportTypeAggregate
        }
    }

    struct HardwareSnapshot: Equatable, Sendable {
        let defaultInput: AudioInputDevice?
        let allInputs: [AudioInputDevice]
        let isClamshellClosed: Bool
    }

    enum RouteDecision: Equatable, Sendable {
        /// Capture using this specific device (`nil` = system default input).
        case capture(deviceID: AudioDeviceID?, reason: String)
        /// Clamshell closed with only Bluetooth input and no call active: pause idle ambient mic
        /// so AirPods stay in high-quality A2DP.
        case pauseToProtectBluetooth(reason: String)
        /// No audio input device is available at all.
        case unavailable(reason: String)
    }

    private let queue = DispatchQueue(label: "yap.ambient.audio.router", qos: .utility)
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var btRunningListener: AudioObjectPropertyListenerBlock?
    private var watchedBTDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var lastDecision: RouteDecision?
    private var pollTimer: DispatchSourceTimer?

    var onRouteChange: ((RouteDecision) -> Void)?

    deinit {
        stopMonitoring()
    }

    /// Pure, deterministic routing policy (unit-tested without touching CoreAudio hardware).
    static func resolveRoute(snapshot: HardwareSnapshot) -> RouteDecision {
        guard let def = snapshot.defaultInput else {
            if let builtIn = snapshot.allInputs.first(where: { $0.isBuiltIn }), !snapshot.isClamshellClosed {
                return .capture(deviceID: builtIn.deviceID, reason: "Built-in mic (no default input)")
            }
            if let wired = snapshot.allInputs.first(where: { $0.isWiredExternal }) {
                return .capture(deviceID: wired.deviceID, reason: "External mic (\(wired.name))")
            }
            return .unavailable(reason: "No microphone available")
        }

        if !def.isBluetooth {
            return .capture(deviceID: nil, reason: "Default input (\(def.name))")
        }

        // Default input IS Bluetooth (e.g. AirPods).
        if def.isRunningSomewhere {
            // Another app (Zoom/Meet/FaceTime/Slack) already switched BT to HFP: join it cleanly.
            return .capture(deviceID: def.deviceID, reason: "Bluetooth mic active in call (\(def.name))")
        }

        // No call is active: keep AirPods in 48 kHz A2DP by routing ambient to Built-in or wired mic.
        if !snapshot.isClamshellClosed, let builtIn = snapshot.allInputs.first(where: { $0.isBuiltIn }) {
            return .capture(
                deviceID: builtIn.deviceID,
                reason: "Built-in mic (keeping \(def.name) in high-quality audio)")
        }
        if let wired = snapshot.allInputs.first(where: { $0.isWiredExternal }) {
            return .capture(
                deviceID: wired.deviceID,
                reason: "\(wired.name) (keeping \(def.name) in high-quality audio)")
        }
        return .pauseToProtectBluetooth(
            reason: "Ambient paused in clamshell mode to keep \(def.name) audio crisp")
    }

    func currentDecision() -> RouteDecision {
        Self.resolveRoute(snapshot: Self.readHardwareSnapshot())
    }

    func startMonitoring() {
        queue.async { [weak self] in
            guard let self else { return }
            self.installListenersLocked()
            self.evaluateLocked(forceEmit: true)
        }
    }

    func stopMonitoring() {
        queue.sync {
            pollTimer?.cancel()
            pollTimer = nil
            removeListenersLocked()
            lastDecision = nil
        }
    }

    private func evaluateLocked(forceEmit: Bool) {
        let snap = Self.readHardwareSnapshot()
        updateBTWatcherLocked(defaultInput: snap.defaultInput)
        // Zero background polling when default input is NOT Bluetooth: CoreAudio property
        // listeners already cover device/default changes with 0 wakeups/sec. Only run a slow
        // coalesced 10 s clamshell poll when Bluetooth IS the default input.
        if snap.defaultInput?.isBluetooth == true {
            if pollTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .seconds(10), repeating: .seconds(10), leeway: .seconds(2))
                timer.setEventHandler { [weak self] in
                    self?.evaluateLocked(forceEmit: false)
                }
                pollTimer = timer
                timer.resume()
            }
        } else {
            pollTimer?.cancel()
            pollTimer = nil
        }
        let decision = Self.resolveRoute(snapshot: snap)
        if forceEmit || decision != lastDecision {
            lastDecision = decision
            let cb = onRouteChange
            DispatchQueue.main.async { cb?(decision) }
        }
    }

    private func installListenersLocked() {
        removeListenersLocked()
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.evaluateLocked(forceEmit: false)
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defAddr, queue, defBlock
        ) == noErr {
            defaultInputListener = defBlock
        }

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.evaluateLocked(forceEmit: false)
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, queue, devBlock
        ) == noErr {
            devicesListener = devBlock
        }
    }

    private func updateBTWatcherLocked(defaultInput: AudioInputDevice?) {
        let target: AudioDeviceID = (defaultInput?.isBluetooth == true)
            ? defaultInput!.deviceID
            : AudioDeviceID(kAudioObjectUnknown)
        guard target != watchedBTDeviceID else { return }
        if let block = btRunningListener, watchedBTDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(watchedBTDeviceID, &addr, queue, block)
            btRunningListener = nil
        }
        watchedBTDeviceID = target
        guard target != AudioDeviceID(kAudioObjectUnknown) else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.evaluateLocked(forceEmit: false)
        }
        if AudioObjectAddPropertyListenerBlock(target, &addr, queue, block) == noErr {
            btRunningListener = block
        }
    }

    private func removeListenersLocked() {
        if let block = defaultInputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
            defaultInputListener = nil
        }
        if let block = devicesListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
            devicesListener = nil
        }
        if let block = btRunningListener, watchedBTDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(watchedBTDeviceID, &addr, queue, block)
            btRunningListener = nil
        }
        watchedBTDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    // MARK: - CoreAudio HAL Queries

    static func readHardwareSnapshot() -> HardwareSnapshot {
        let allInputs = enumerateInputDevices()
        let defID = defaultInputDeviceID()
        let defDev = allInputs.first(where: { $0.deviceID == defID })
        return HardwareSnapshot(
            defaultInput: defDev,
            allInputs: allInputs,
            isClamshellClosed: isClamshellClosed()
        )
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return st == noErr ? devID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func enumerateInputDevices() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0
        else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        var result: [AudioInputDevice] = []
        for id in ids where hasInputChannels(id) {
            result.append(AudioInputDevice(
                deviceID: id,
                name: deviceName(id),
                transportType: transportType(id),
                isRunningSomewhere: isRunningSomewhere(id),
                nominalSampleRate: nominalSampleRate(id)
            ))
        }
        return result
    }

    private static func hasInputChannels(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func deviceName(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let st = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return (st == noErr ? (cfName as String?) : nil) ?? "Audio Input"
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = kAudioDeviceTransportTypeUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return value
    }

    private static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func isRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let st = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return st == noErr && value != 0
    }

    static func isClamshellClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        if let prop = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            return prop
        }
        return false
    }
}

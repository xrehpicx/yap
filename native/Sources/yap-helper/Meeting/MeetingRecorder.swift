import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation

// MARK: - Monotonic Hardware Clock Helper

enum MeetingClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Converts a `mach_absolute_time()` delta to exact seconds.
    static func seconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        let delta = end - start
        let numer = Double(timebase.numer)
        let denom = Double(max(1, timebase.denom))
        return (Double(delta) * numer / denom) / 1_000_000_000.0
    }
}

// MARK: - Lock-Free Single-Producer / Single-Consumer Float Ring Buffer

/// Real-time safe SPSC ring buffer for decoupling CoreAudio IOProc / AVAudioEngine callbacks from
/// background disk I/O and resampling. Zero heap allocations and zero locks on `write`.
///
/// Tracks per-batch capture metadata in a companion SPSC ring so the consumer receives the exact
/// `hostTime` of the *first* sample in each drained batch, and uses a single-writer monotonic
/// dropped-sample counter to avoid producer/consumer races.
final class SPSCFloatRingBuffer: @unchecked Sendable {
    private struct BatchMeta {
        var startIndex: Int = 0
        var hostTime: UInt64 = 0
        var sampleRate: Double = 48_000.0
    }

    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>

    private let metaCapacity: Int = 512
    private let metaMask: Int = 511
    private let metaStorage: UnsafeMutablePointer<BatchMeta>

    // Heap-allocated scalar indices accessed across producer/consumer with memory barriers.
    // Producer owns: writeIndexPtr, metaWritePtr, totalDroppedPtr.
    // Consumer owns: readIndexPtr, metaReadPtr, lastObservedDropped.
    private let writeIndexPtr: UnsafeMutablePointer<Int>
    private let readIndexPtr: UnsafeMutablePointer<Int>
    private let metaWritePtr: UnsafeMutablePointer<Int>
    private let metaReadPtr: UnsafeMutablePointer<Int>
    private let totalDroppedPtr: UnsafeMutablePointer<Int>
    private var lastObservedDropped: Int = 0
    private var lastConsumerSampleRate: Double = 48_000.0

    /// Capacity is rounded up to a power of two (default 262,144 floats ≈ 5.4 s @ 48 kHz = 1 MB).
    init(minCapacity: Int = 262_144) {
        var cap = 1
        while cap < minCapacity { cap <<= 1 }
        self.capacity = cap
        self.mask = cap - 1
        self.storage = .allocate(capacity: cap)
        self.storage.initialize(repeating: 0, count: cap)

        self.metaStorage = .allocate(capacity: metaCapacity)
        self.metaStorage.initialize(repeating: BatchMeta(), count: metaCapacity)

        self.writeIndexPtr = .allocate(capacity: 1)
        self.readIndexPtr = .allocate(capacity: 1)
        self.metaWritePtr = .allocate(capacity: 1)
        self.metaReadPtr = .allocate(capacity: 1)
        self.totalDroppedPtr = .allocate(capacity: 1)
        self.writeIndexPtr.initialize(to: 0)
        self.readIndexPtr.initialize(to: 0)
        self.metaWritePtr.initialize(to: 0)
        self.metaReadPtr.initialize(to: 0)
        self.totalDroppedPtr.initialize(to: 0)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        metaStorage.deinitialize(count: metaCapacity)
        metaStorage.deallocate()
        writeIndexPtr.deinitialize(count: 1); writeIndexPtr.deallocate()
        readIndexPtr.deinitialize(count: 1); readIndexPtr.deallocate()
        metaWritePtr.deinitialize(count: 1); metaWritePtr.deallocate()
        metaReadPtr.deinitialize(count: 1); metaReadPtr.deallocate()
        totalDroppedPtr.deinitialize(count: 1); totalDroppedPtr.deallocate()
    }

    /// Resets indices before starting a new recording session (call only while stopped).
    func reset() {
        writeIndexPtr.pointee = 0
        readIndexPtr.pointee = 0
        metaWritePtr.pointee = 0
        metaReadPtr.pointee = 0
        totalDroppedPtr.pointee = 0
        lastObservedDropped = 0
        lastConsumerSampleRate = 48_000.0
        OSMemoryBarrier()
    }

    /// Real-time audio thread producer: copies `count` samples without allocating or blocking.
    @discardableResult
    func write(from ptr: UnsafePointer<Float>, count: Int, hostTime: UInt64, sampleRate: Double) -> Int {
        guard count > 0 else { return 0 }
        OSMemoryBarrier()
        let w = writeIndexPtr.pointee
        let r = readIndexPtr.pointee
        let available = capacity - (w &- r)
        let toWrite = min(count, available)
        if toWrite < count {
            totalDroppedPtr.pointee = totalDroppedPtr.pointee &+ (count - toWrite)
        }
        guard toWrite > 0 else {
            OSMemoryBarrier()
            return 0
        }

        let firstIdx = w & mask
        let firstPart = min(toWrite, capacity - firstIdx)
        storage.advanced(by: firstIdx).update(from: ptr, count: firstPart)
        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            storage.update(from: ptr.advanced(by: firstPart), count: secondPart)
        }

        let mw = metaWritePtr.pointee
        let mr = metaReadPtr.pointee
        if (mw &- mr) < metaCapacity {
            metaStorage[mw & metaMask] = BatchMeta(
                startIndex: w,
                hostTime: hostTime,
                sampleRate: sampleRate
            )
            OSMemoryBarrier()
            metaWritePtr.pointee = mw &+ 1
        } else {
            OSMemoryBarrier()
        }
        writeIndexPtr.pointee = w &+ toWrite
        return toWrite
    }

    /// Background consumer: drains all currently available samples into `out`.
    /// Returns the `hostTime` of the *first* sample in the drained batch, the capture sample rate,
    /// and the count of samples dropped by ring overflow since the previous drain.
    func drain(into out: inout [Float]) -> (firstHostTime: UInt64, sampleRate: Double, dropped: Int) {
        OSMemoryBarrier()
        let w = writeIndexPtr.pointee
        let r = readIndexPtr.pointee
        let avail = w &- r
        let totalDropped = totalDroppedPtr.pointee
        let droppedDelta = totalDropped &- lastObservedDropped
        lastObservedDropped = totalDropped

        let mw = metaWritePtr.pointee
        var mr = metaReadPtr.pointee
        var firstHostTime: UInt64 = 0
        var sr = lastConsumerSampleRate

        while mr != mw {
            let meta = metaStorage[mr & metaMask]
            if firstHostTime == 0 && meta.startIndex >= r {
                firstHostTime = meta.hostTime
            }
            if meta.sampleRate > 0 {
                sr = meta.sampleRate
            }
            mr = mr &+ 1
        }
        lastConsumerSampleRate = sr

        out.removeAll(keepingCapacity: true)
        guard avail > 0 else {
            OSMemoryBarrier()
            metaReadPtr.pointee = mr
            return (firstHostTime, sr, droppedDelta)
        }

        out.reserveCapacity(avail)
        let firstIdx = r & mask
        let firstPart = min(avail, capacity - firstIdx)
        out.append(contentsOf: UnsafeBufferPointer(start: storage.advanced(by: firstIdx), count: firstPart))
        let secondPart = avail - firstPart
        if secondPart > 0 {
            out.append(contentsOf: UnsafeBufferPointer(start: storage, count: secondPart))
        }
        OSMemoryBarrier()
        readIndexPtr.pointee = r &+ avail
        metaReadPtr.pointee = mr
        return (firstHostTime, sr, droppedDelta)
    }
}

// MARK: - CoreAudio Process Tap (macOS 14.2+)

/// Captures system/meeting audio via `AudioHardwareCreateProcessTap` (macOS 14.2+), excluding Yap's
/// own PID so TTS narration and UI click sounds never leak into the meeting recording.
/// Automatically rebuilds the tap + aggregate off-main when the tap format, nominal sample rate,
/// or system default output device changes (e.g. Bluetooth HFP <-> A2DP switch mid-call).
@available(macOS 14.2, *)
final class CoreAudioProcessTapCapture: @unchecked Sendable {
    enum TapError: LocalizedError {
        case osStatus(String, OSStatus)
        var errorDescription: String? {
            switch self {
            case .osStatus(let op, let st): return "System audio tap \(op) failed (OSStatus \(st))"
            }
        }
    }

    private let lifecycleQueue = DispatchQueue(label: "yap.meeting.tap.lifecycle", qos: .userInitiated)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    /// Made anew for every tap, so that a change to the last one is not taken for one to this.
    private var tapFormatListeners: CallAudioListeners?
    private var aggregateRateListeners: CallAudioListeners?
    private var defaultOutputListeners: CallAudioListeners?
    private let ringBuffer: SPSCFloatRingBuffer
    private let sampleRatePtr: UnsafeMutablePointer<Double>
    private let scratchMono: UnsafeMutablePointer<Float>
    private let scratchCapacity = 16_384
    /// Media / music player bundle IDs excluded from the system audio tap in Auto capture mode so
    /// background music never turns an in-person room meeting into an Online Call.
    static let excludedMediaBundleIDs: Set<String> = [
        "com.spotify.client",
        "com.apple.Music",
        "com.apple.podcasts",
        "com.apple.TV",
        "org.videolan.vlc",
        "com.colliderli.iina",
        "com.tidal.desktop",
        "com.deezer.deezer-desktop",
        "tv.plex.plexamp",
        "com.apple.QuickTimePlayerX",
    ]

    static let verifiedPermissionDefaultsKey = "yap.systemAudioTapVerified"

    /// True once Screen & System Audio Recording is granted via TCC (`CGPreflightScreenCaptureAccess`)
    /// or Yap has previously captured real non-zero samples from the CoreAudio process tap.
    static var hasVerifiedSystemAudioPermission: Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return UserDefaults.standard.bool(forKey: verifiedPermissionDefaultsKey)
    }

    static func markSystemAudioPermissionVerified() {
        if !UserDefaults.standard.bool(forKey: verifiedPermissionDefaultsKey) {
            UserDefaults.standard.set(true, forKey: verifiedPermissionDefaultsKey)
        }
    }

    private let excludeMediaApps: Bool
    /// Extra bundle IDs (e.g. `Config.ambientExcludedApps`) excluded alongside the media list.
    private let additionalExcludedBundleIDs: Set<String>
    private var isStarted = false
    private var rebuildPending = false
    /// Decides when the tap is made again as apps come, go, and join or leave calls.
    private var planner = AudioTapPlanner()
    /// Rebuilds in a row that failed: the next try waits longer.
    private var failedRebuilds = 0
    private var processListeners: CallAudioListeners?
    private var planTimer: DispatchSourceTimer?
    private var launchObserver: NSObjectProtocol?
    private var policyListener: Int?
    private var silencer: AppSilencer?
    private var maySilence = false
    private let openPlanLock = NSLock()
    private var openPlan: AudioTapPlan?

    /// Called after an automatic mid-session rebuild with the approximate rebuild gap in seconds.
    var onRebuilt: ((Double) -> Void)?

    init(
        ringBuffer: SPSCFloatRingBuffer,
        excludeMediaApps: Bool = false,
        additionalExcludedBundleIDs: Set<String> = []
    ) {
        self.ringBuffer = ringBuffer
        self.excludeMediaApps = excludeMediaApps
        self.additionalExcludedBundleIDs = additionalExcludedBundleIDs.filter { !$0.isEmpty }
        self.sampleRatePtr = .allocate(capacity: 1)
        self.sampleRatePtr.initialize(to: 48_000.0)
        self.scratchMono = .allocate(capacity: scratchCapacity)
        self.scratchMono.initialize(repeating: 0, count: scratchCapacity)
    }

    /// Nobody else has the tap any more, so nothing is waited for: the last to let go of it may
    /// be `lifecycleQueue` itself.
    deinit {
        stopLocked()
        sampleRatePtr.deinitialize(count: 1)
        sampleRatePtr.deallocate()
        scratchMono.deinitialize(count: scratchCapacity)
        scratchMono.deallocate()
    }

    func start() throws {
        try lifecycleQueue.sync {
            guard !isStarted else { return }
            try openTapAndAggregateLocked()
            defaultOutputListeners = rebuildListeners(
                AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                reason: "default-output-changed")
            isStarted = true
            followProcessesLocked()
            considerLocked()
        }
    }

    func stop() {
        lifecycleQueue.sync { stopLocked() }
    }

    private func stopLocked() {
        isStarted = false
        rebuildPending = false
        Self.stop(&defaultOutputListeners)
        Self.stop(&processListeners)
        planTimer?.cancel()
        planTimer = nil
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil
        if let policyListener { AudioCapturePolicy.shared.stopListening(policyListener) }
        policyListener = nil
        silencer = nil
        failedRebuilds = 0
        cleanupTapAndAggregateLocked()
    }

    // MARK: Whom it hears

    /// Whether the apps set to be muted are silent now. Off while a meeting is paused.
    func setSilencing(_ on: Bool) {
        lifecycleQueue.async { [weak self] in
            guard let self, self.maySilence != on else { return }
            self.maySilence = on
            self.considerLocked()
        }
    }

    private func currentPlanLocked() -> AudioTapPlan? {
        guard let processes = CallAudioGuard.audioProcesses() else { return nil }
        var rules = AudioCapturePolicy.shared.rules
        rules.excluded += additionalExcludedBundleIDs.sorted()
        return AudioCaptureProfileResolver.plan(
            processes: processes, rules: rules, alsoExcluded: excludeMediaApps ? Self.excludedMediaBundleIDs : [],
            mutes: maySilence)
    }

    /// An app that opens, joins a call or starts to play is looked at as it does. The timer is for
    /// one that was already playing when it took the microphone, which CoreAudio tells nobody.
    private func followProcessesLocked() {
        processListeners = CallAudioListeners(queue: lifecycleQueue) { [weak self] in self?.considerLocked() }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lifecycleQueue.async { [weak self] in self?.considerLocked() }
        }
        policyListener = AudioCapturePolicy.shared.listen { [weak self] in
            guard let self else { return }
            self.lifecycleQueue.async { [weak self] in self?.considerLocked() }
        }
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.considerLocked() }
        planTimer = timer
        timer.resume()
    }

    private func considerLocked() {
        guard isStarted else { return }
        // Listened to first and read second, so that nobody comes unseen in between.
        processListeners?.follow(CallAudioListeners.processProperties())
        guard failedRebuilds == 0, let plan = currentPlanLocked() else { return }
        silenceLocked(plan.muted)
        switch planner.consider(plan, at: ProcessInfo.processInfo.systemUptime) {
        case .keep: rememberLocked(planner.open)
        case .rebuild: rebuildLocked(reason: "apps-changed")
        case .wait(let seconds):
            lifecycleQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.considerLocked() }
        }
    }

    private func silenceLocked(_ objects: [AudioObjectID]) {
        guard (silencer?.objects ?? []) != objects else { return }
        silencer = nil
        guard !objects.isEmpty else { return }
        silencer = AppSilencer(objects)
        if silencer == nil { Log.info("meeting-tap: could not mute the apps set to be muted") }
    }

    private func rememberLocked(_ plan: AudioTapPlan?) { openPlanLock.withLock { openPlan = plan } }

    /// Whether somebody this tap hears is playing. False for one that is left out of it.
    func isAnybodyHeardPlaying() -> Bool {
        guard let plan = openPlanLock.withLock({ openPlan }) else { return false }
        return Self.isAnyOtherProcessOutputtingAudio(where: plan.hears)
    }

    /// Rebuilds the tap whenever `selector` of `object` changes, until it is stopped.
    private func rebuildListeners(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, reason: String
    ) -> CallAudioListeners {
        let listeners = CallAudioListeners(queue: lifecycleQueue) { [weak self] in
            self?.scheduleRebuildLocked(reason: reason)
        }
        listeners.follow([.init(object: object, selector: selector)])
        return listeners
    }

    private static func stop(_ listeners: inout CallAudioListeners?) {
        listeners?.follow([])
        listeners = nil
    }

    private func scheduleRebuildLocked(reason: String) {
        guard isStarted, !rebuildPending else { return }
        rebuildPending = true
        lifecycleQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self else { return }
            self.rebuildPending = false
            guard self.isStarted else { return }
            self.rebuildLocked(reason: reason)
        }
    }

    private func rebuildLocked(reason: String, since start: UInt64? = nil) {
        Log.info("meeting-tap: rebuilding tap (\(reason))")
        let t0 = start ?? mach_absolute_time()
        cleanupTapAndAggregateLocked()
        do {
            try openTapAndAggregateLocked()
            failedRebuilds = 0
            if reason != "apps-changed" {
                // Made for the output there was before.
                silencer = nil
                silenceLocked(planner.open?.muted ?? [])
            }
            onRebuilt?(MeetingClock.seconds(from: t0, to: mach_absolute_time()))
        } catch {
            failedRebuilds += 1
            Log.info("meeting-tap: rebuild failed: \(error.localizedDescription)")
            let attempt = failedRebuilds
            lifecycleQueue.asyncAfter(deadline: .now() + min(30, Double(attempt))) { [weak self] in
                // Another change may have made one meanwhile.
                guard let self, self.isStarted, self.failedRebuilds == attempt else { return }
                self.rebuildLocked(reason: "retry", since: t0)
            }
        }
    }

    private func openTapAndAggregateLocked() throws {
        // Yap's own process is left out of every tap, so TTS and cues never bleed into the call audio.
        // Without knowing it, or who else there is, nobody could be left out, and there is no tap.
        guard let own = Self.translatePIDToProcessObject(pid: getpid()), let plan = currentPlanLocked(), !plan.hears(own)
        else { throw TapError.osStatus("process list", OSStatus(kAudioHardwareUnspecifiedError)) }

        let desc: CATapDescription
        switch plan.scope {
        case .only(let objects): desc = CATapDescription(monoMixdownOfProcesses: objects)
        case .allBut(let objects): desc = CATapDescription(monoGlobalTapButExcludeProcesses: objects)
        }
        desc.name = "Yap Meeting Audio Tap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let stTap = AudioHardwareCreateProcessTap(desc, &createdTap)
        guard stTap == noErr, createdTap != kAudioObjectUnknown else {
            throw TapError.osStatus("AudioHardwareCreateProcessTap", stTap)
        }
        self.tapID = createdTap
        planner.opened(plan)
        rememberLocked(plan)

        // Query the tap's native stream format for sample rate.
        var resolvedRate = 48_000.0
        var tapFormat = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(createdTap, &fmtAddr, 0, nil, &fmtSize, &tapFormat) == noErr,
           tapFormat.mSampleRate > 0
        {
            resolvedRate = tapFormat.mSampleRate
        }

        // Wrap the tap in a private CoreAudio aggregate device clocked by the default output device
        // (matching Apple's CoreAudio Process Tap specification so clock domain changes stay stable).
        let tapUID = desc.uuid.uuidString
        let aggUID = "com.yap-dictate.meeting-tap.\(UUID().uuidString)"
        var aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Yap Meeting Tap Device",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUID,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]
            ],
        ]
        if let outputUID = Self.defaultOutputDeviceUID() {
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = outputUID
            aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: outputUID]
            ]
        }

        var aggID = AudioObjectID(kAudioObjectUnknown)
        let stAgg = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard stAgg == noErr, aggID != kAudioObjectUnknown else {
            cleanupTapAndAggregateLocked()
            throw TapError.osStatus("AudioHardwareCreateAggregateDevice", stAgg)
        }
        self.aggregateDeviceID = aggID

        // Query aggregate device nominal sample rate if available.
        var nomSR: Float64 = resolvedRate
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(aggID, &srAddr, 0, nil, &srSize, &nomSR) == noErr, nomSR > 0 {
            resolvedRate = nomSR
        }
        sampleRatePtr.pointee = resolvedRate
        OSMemoryBarrier()

        // Listen for tap format or aggregate sample rate changes (e.g. Bluetooth HFP 16/24 kHz switch).
        tapFormatListeners = rebuildListeners(
            createdTap, kAudioTapPropertyFormat, reason: "tap-format-changed")
        aggregateRateListeners = rebuildListeners(
            aggID, kAudioDevicePropertyNominalSampleRate, reason: "aggregate-sample-rate-changed")

        let ioQueue = DispatchQueue(label: "yap.meeting.tap.io", qos: .userInteractive)
        var procID: AudioDeviceIOProcID?
        let srPtr = self.sampleRatePtr
        let stProc = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) {
            [weak self] inNow, inInputData, _, _, _ in
            guard let self else { return }
            let bufList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard !bufList.isEmpty else { return }

            let first = bufList[0]
            guard let dataPtr = first.mData else { return }
            let channels = max(1, Int(first.mNumberChannels))
            let totalFloats = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let frames = totalFloats / channels
            guard frames > 0 else { return }

            let hostTime = inNow.pointee.mHostTime != 0 ? inNow.pointee.mHostTime : mach_absolute_time()
            let sr = srPtr.pointee

            if bufList.count == 1 && channels == 1 {
                let floatPtr = dataPtr.assumingMemoryBound(to: Float.self)
                self.ringBuffer.write(from: floatPtr, count: frames, hostTime: hostTime, sampleRate: sr)
            } else {
                // Process in scratch-sized chunks so large callbacks are never truncated.
                var offset = 0
                while offset < frames {
                    let n = min(frames - offset, self.scratchCapacity)
                    if bufList.count > 1 {
                        let inv = 1.0 / Float(bufList.count)
                        for i in 0..<n { self.scratchMono[i] = 0 }
                        for b in 0..<bufList.count {
                            guard let bp = bufList[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
                            let src = bp.advanced(by: offset)
                            for i in 0..<n { self.scratchMono[i] += src[i] * inv }
                        }
                    } else {
                        let floatPtr = dataPtr.assumingMemoryBound(to: Float.self)
                        let inv = 1.0 / Float(channels)
                        for i in 0..<n {
                            let base = (offset + i) * channels
                            var sum: Float = 0
                            for c in 0..<channels { sum += floatPtr[base + c] }
                            self.scratchMono[i] = sum * inv
                        }
                    }
                    self.ringBuffer.write(from: self.scratchMono, count: n, hostTime: hostTime, sampleRate: sr)
                    offset += n
                }
            }
        }
        guard stProc == noErr, let procID else {
            cleanupTapAndAggregateLocked()
            throw TapError.osStatus("AudioDeviceCreateIOProcIDWithBlock", stProc)
        }
        self.ioProcID = procID

        let stStart = AudioDeviceStart(aggID, procID)
        guard stStart == noErr else {
            cleanupTapAndAggregateLocked()
            throw TapError.osStatus("AudioDeviceStart", stStart)
        }
    }

    private func cleanupTapAndAggregateLocked() {
        if aggregateDeviceID != kAudioObjectUnknown {
            Self.stop(&aggregateRateListeners)
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            Self.stop(&tapFormatListeners)
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        planner.opened(nil)
        rememberLocked(nil)
    }

    static func defaultOutputDeviceUID() -> String? {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &size, &devID
        ) == noErr, devID != kAudioObjectUnknown else {
            return nil
        }

        var uid: CFString?
        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, ptr)
        }
        guard st == noErr, let uid else { return nil }
        return uid as String
    }

    private static func translatePIDToProcessObject(pid: pid_t) -> AudioObjectID? {
        var pidVal = pid
        var objID = AudioObjectID(kAudioObjectUnknown)
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            UInt32(MemoryLayout<pid_t>.size), &pidVal, &outSize, &objID)
        return (st == noErr && objID != kAudioObjectUnknown) ? objID : nil
    }

    private static func matchesBundleID(_ bundleID: String, in set: Set<String>) -> Bool {
        if set.contains(bundleID) { return true }
        return set.contains { bundleID.hasPrefix($0 + ".") }
    }

    private static func bundleID(forProcessObject proc: AudioObjectID, pid: pid_t) -> String {
        var bid: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = withUnsafeMutablePointer(to: &bid) { ptr in
            AudioObjectGetPropertyData(proc, &addr, 0, nil, &size, ptr)
        }
        if st == noErr, let s = bid as String?, !s.isEmpty {
            return s
        }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
    }

    /// Returns true if any non-system user application OTHER than Yap (and any `excludingBundleIDs`)
    /// currently reports active CoreAudio output. System daemons (`systemsoundserverd`, `com.apple.*`
    /// except FaceTime, and anonymous helper daemons) are ignored to avoid false positives when idle.
    static func isAnyOtherProcessOutputtingAudio(
        excludingBundleIDs: Set<String> = [], where counts: (AudioObjectID) -> Bool = { _ in true }
    ) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0
        else { return false }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var procs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &procs) == noErr
        else { return false }

        let myPID = getpid()
        for proc in procs where counts(proc) {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(proc, &pidAddr, 0, nil, &pidSize, &pid) == noErr, pid == myPID {
                continue
            }
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(proc, &runAddr, 0, nil, &runSize, &running) == noErr, running != 0 else {
                continue
            }
            let bid = bundleID(forProcessObject: proc, pid: pid)
            // Ignore system audio daemons and transient chimes (keep FaceTime).
            if bid.isEmpty || bid == "systemsoundserverd" { continue }
            if bid.hasPrefix("com.apple.") && bid != "com.apple.FaceTime" { continue }
            if !excludingBundleIDs.isEmpty && matchesBundleID(bid, in: excludingBundleIDs) { continue }
            return true
        }
        return false
    }
}

// MARK: - Independent Meeting Microphone Capture

/// Dedicated `AVAudioEngine` microphone capture for Meeting Mode. Completely decoupled from
/// `Recorder.swift` (dictation), NEVER mutates `kAudioDevicePropertyBufferFrameSize`, and runs
/// engine start/stop/device-change recovery strictly off the main thread.
final class MeetingMicCapture: @unchecked Sendable {
    private let lifecycleQueue = DispatchQueue(label: "yap.meeting.mic.lifecycle", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var watchdogTimer: DispatchSourceTimer?
    private let ringBuffer: SPSCFloatRingBuffer
    private let scratchMono: UnsafeMutablePointer<Float>
    private let scratchCapacity = 16_384
    private var isStarted = false
    private var recoveryPending = false
    private var recoveryAttempt = 0
    private var recoveryStartHostTime: UInt64 = 0
    private var recoveryGeneration: UInt64 = 0
    private var preferredInputDeviceID: AudioDeviceID?
    private var activeFormatSnapshot: (deviceID: AudioDeviceID, sampleRate: Double, channels: AVAudioChannelCount)?
    private var recentRebuildTimestamps: [TimeInterval] = []
    private let tapLock = NSLock()
    private var lastTapUptime: TimeInterval = 0
    private let tapBufferSize: AVAudioFrameCount
    private let retryDelaysSeconds: [Double]
    /// Stands in for the audio engine in tests: opens the given input, or the default for nil, and
    /// returns the one it opened.
    private let openForTesting: ((AudioDeviceID?) throws -> AudioDeviceID)?

    static let defaultRetryDelaysSeconds: [Double] = [0.25, 0.5, 1.0, 2.0, 4.0, 4.0]
    private static let watchdogStallSeconds: TimeInterval = 4.5

    /// Called after off-main device-change or watchdog recovery with the approximate gap duration in seconds.
    var onRecovered: ((Double) -> Void)?
    /// Called on the capture's own queue each time a microphone is opened. Must not block.
    var onDeviceOpened: ((AudioDeviceID) -> Void)?
    /// Called if mic recovery exhausts all retries and cannot reopen the audio input device.
    var onRecoveryFailed: ((String) -> Void)?

    init(
        ringBuffer: SPSCFloatRingBuffer,
        preferredInputDeviceID: AudioDeviceID? = nil,
        tapBufferSize: AVAudioFrameCount = 1024,
        retryDelaysSeconds: [Double] = MeetingMicCapture.defaultRetryDelaysSeconds,
        openForTesting: ((AudioDeviceID?) throws -> AudioDeviceID)? = nil
    ) {
        self.ringBuffer = ringBuffer
        self.preferredInputDeviceID = preferredInputDeviceID
        self.retryDelaysSeconds = retryDelaysSeconds
        self.openForTesting = openForTesting
        self.tapBufferSize = tapBufferSize
        self.scratchMono = .allocate(capacity: scratchCapacity)
        self.scratchMono.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        stop()
        scratchMono.deinitialize(count: scratchCapacity)
        scratchMono.deallocate()
    }

    /// Dynamically updates the pinned input device (nil = system default) and restarts the engine if running.
    func setPreferredInputDevice(_ deviceID: AudioDeviceID?) {
        lifecycleQueue.async { [weak self] in
            guard let self, self.preferredInputDeviceID != deviceID else { return }
            self.preferredInputDeviceID = deviceID
            guard self.isStarted else { return }
            if self.recoveryPending {
                // The tries under way were for the old choice: start over for this one, now.
                self.recoveryGeneration &+= 1
                self.recoveryAttempt = 0
                self.attemptRecoveryLocked(generation: self.recoveryGeneration)
            } else {
                self.scheduleRecoveryLocked(reason: "input-device-rebind")
            }
        }
    }

    func waitUntilIdleForTesting() { lifecycleQueue.sync {} }

    /// Nudges off-main engine rebuild (e.g. after macOS system wake).
    func triggerRecovery(reason: String = "manual") {
        lifecycleQueue.async { [weak self] in
            guard let self, self.isStarted else { return }
            self.scheduleRecoveryLocked(reason: reason)
        }
    }

    func start() throws {
        try lifecycleQueue.sync {
            guard !isStarted else { return }
            try openAndStartEngineLocked()
            isStarted = true
            recoveryAttempt = 0
            recoveryPending = false
            touchTapTimestamp()
            startWatchdogLocked()
        }
    }

    func stop() {
        lifecycleQueue.sync {
            isStarted = false
            recoveryPending = false
            recoveryAttempt = 0
            recoveryGeneration &+= 1
            watchdogTimer?.cancel()
            watchdogTimer = nil
            teardownEngineLocked()
        }
    }

    private func touchTapTimestamp() {
        tapLock.lock()
        lastTapUptime = ProcessInfo.processInfo.systemUptime
        tapLock.unlock()
    }

    private func lastTapAge() -> TimeInterval {
        tapLock.lock()
        let last = lastTapUptime
        tapLock.unlock()
        guard last > 0 else { return 0 }
        return max(0, ProcessInfo.processInfo.systemUptime - last)
    }

    private func startWatchdogLocked() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.isStarted, !self.recoveryPending else { return }
            let age = self.lastTapAge()
            if age >= Self.watchdogStallSeconds {
                Log.info(String(format: "meeting-mic: no samples for %.1f s; triggering watchdog recovery", age))
                self.scheduleRecoveryLocked(reason: "watchdog-no-samples")
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func scheduleRecoveryLocked(reason: String) {
        guard isStarted, !recoveryPending else { return }
        let now = ProcessInfo.processInfo.systemUptime
        recentRebuildTimestamps.removeAll { now - $0 > 10.0 }
        let burstCount = recentRebuildTimestamps.count
        recentRebuildTimestamps.append(now)

        recoveryPending = true
        recoveryAttempt = 0
        recoveryStartHostTime = mach_absolute_time()
        recoveryGeneration &+= 1
        let gen = recoveryGeneration
        if burstCount >= 3 {
            let backoff = min(4.0, pow(2.0, Double(burstCount - 3)))
            Log.info(String(format: "meeting-mic: circuit breaker (%d rebuilds in 10s, %@); backing off %.1f s", burstCount + 1, reason, backoff))
            lifecycleQueue.asyncAfter(deadline: .now() + backoff) { [weak self] in
                self?.attemptRecoveryLocked(generation: gen)
            }
            return
        }
        Log.info("meeting-mic: recovering off-main (\(reason))")
        attemptRecoveryLocked(generation: gen)
    }

    private func attemptRecoveryLocked(generation: UInt64) {
        // Overtaken by `stop` or a newer recovery, which keeps `recoveryPending` itself.
        guard isStarted, generation == recoveryGeneration else { return }
        teardownEngineLocked()
        do {
            try openAndStartEngineLocked()
            // From the last sound, not from the start of the repair: a microphone that opened and
            // stayed silent also left a hole, and the system track has gone on without it.
            let gap = max(MeetingClock.seconds(from: recoveryStartHostTime, to: mach_absolute_time()), lastTapAge())
            recoveryPending = false
            recoveryAttempt = 0
            touchTapTimestamp()
            Log.info(String(format: "meeting-mic: recovered in %.2f s", gap))
            onRecovered?(gap)
        } catch {
            let attemptIdx = recoveryAttempt
            recoveryAttempt += 1
            if attemptIdx < retryDelaysSeconds.count {
                let delay = retryDelaysSeconds[attemptIdx]
                Log.info(String(
                    format: "meeting-mic: recovery attempt %d failed (%@); retrying in %.2f s",
                    attemptIdx + 1, error.localizedDescription, delay))
                lifecycleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.attemptRecoveryLocked(generation: generation)
                }
            } else {
                recoveryPending = false
                let msg = "Microphone capture failed to recover: \(error.localizedDescription)"
                Log.info("meeting-mic: \(msg)")
                onRecoveryFailed?(msg)
            }
        }
    }

    private func teardownEngineLocked() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        if let eng = engine {
            engine = nil
            retire(eng)
        }
    }

    /// No more samples from here on. The engine is stopped and let go of on the drain's queue: AVFAudio
    /// may still have a call on its way to it.
    private func retire(_ eng: AVAudioEngine) {
        safeRemoveTap(on: eng.inputNode)
        AudioEngineRetirementDrain.shared.schedule(eng)
    }

    private func openAndStartEngineLocked() throws {
        if let openForTesting {
            onDeviceOpened?(try openForTesting(preferredInputDeviceID))
            return
        }
        // The one before has let go of the device.
        AudioEngineRetirementDrain.shared.waitForScheduledReleasesSync()
        let eng = AVAudioEngine()
        do {
            try startLocked(eng)
        } catch {
            retire(eng)
            throw error
        }
    }

    private func startLocked(_ eng: AVAudioEngine) throws {
        let input = eng.inputNode
        var boundDevID = AudioDeviceID(kAudioObjectUnknown)
        if let au = input.audioUnit {
            var curSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            _ = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &boundDevID, &curSize)
            // Idempotent device selection: only call AudioUnitSetProperty if the current device
            // actually differs, preventing AVAudioEngine from posting a spurious
            // AVAudioEngineConfigurationChange loop on every start.
            if let devID = preferredInputDeviceID, devID != boundDevID {
                var target = devID
                let st = AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &target,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if st == noErr {
                    boundDevID = devID
                } else {
                    Log.info("meeting-mic: could not bind preferred input device \(devID) (OSStatus \(st)); falling back to default")
                }
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Recorder.RecorderError.noInputDevice
        }
        activeFormatSnapshot = (boundDevID, format.sampleRate, format.channelCount)
        try safeInstallTap(on: input, bufferSize: tapBufferSize, format: format) { [weak self] buffer, when in
            guard let self, let channels = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }
            self.touchTapTimestamp()
            let hostTime = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
            let chCount = Int(buffer.format.channelCount)
            // Of this buffer: the route may have changed since the tap was asked for.
            let sr = buffer.format.sampleRate
            if chCount == 1 {
                self.ringBuffer.write(from: channels[0], count: frames, hostTime: hostTime, sampleRate: sr)
            } else {
                // Select active channel(s) so 1-mic multi-channel audio interfaces (e.g. 8ch USB)
                // do not suffer -18 dB attenuation from averaging 7 silent channels.
                var offset = 0
                while offset < frames {
                    let n = min(frames - offset, self.scratchCapacity)
                    var maxPeak: Float = 0
                    var bestCh = 0
                    for c in 0..<chCount {
                        var chPeak: Float = 0
                        vDSP_maxmgv(channels[c].advanced(by: offset), 1, &chPeak, vDSP_Length(n))
                        if chPeak > maxPeak {
                            maxPeak = chPeak
                            bestCh = c
                        }
                    }
                    if maxPeak == 0 || chCount > 2 {
                        // Single active channel (or silent): pass loudest channel directly.
                        self.ringBuffer.write(
                            from: channels[bestCh].advanced(by: offset),
                            count: n,
                            hostTime: hostTime,
                            sampleRate: sr
                        )
                    } else {
                        // Stereo: average only channels within 20 dB of peak (preserves mono-in-stereo gain).
                        let thresh = maxPeak * 0.1
                        var activeCount = 0
                        for i in 0..<n { self.scratchMono[i] = 0 }
                        for c in 0..<chCount {
                            var chPeak: Float = 0
                            vDSP_maxmgv(channels[c].advanced(by: offset), 1, &chPeak, vDSP_Length(n))
                            if chPeak >= thresh {
                                let src = channels[c].advanced(by: offset)
                                for i in 0..<n { self.scratchMono[i] += src[i] }
                                activeCount += 1
                            }
                        }
                        if activeCount > 1 {
                            var inv = 1.0 / Float(activeCount)
                            vDSP_vsmul(self.scratchMono, 1, &inv, self.scratchMono, 1, vDSP_Length(n))
                        }
                        self.ringBuffer.write(from: self.scratchMono, count: n, hostTime: hostTime, sampleRate: sr)
                    }
                    offset += n
                }
            }
        }
        try safeStart(eng)
        engine = eng
        onDeviceOpened?(boundDevID)

        // Observe on posting thread and dispatch immediately to off-main lifecycleQueue so Bluetooth
        // A2DP/HFP switches never stall the main thread or hotkey -> paste latency.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lifecycleQueue.async { [weak self] in
                guard let self, self.isStarted, let curEng = self.engine else { return }
                // Ignore spurious configuration-change notifications when the engine is still
                // running with the exact same (deviceID, sampleRate, channels).
                if curEng.isRunning, let snap = self.activeFormatSnapshot {
                    let curFmt = curEng.inputNode.outputFormat(forBus: 0)
                    var curDev = AudioDeviceID(kAudioObjectUnknown)
                    if let au = curEng.inputNode.audioUnit {
                        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
                        _ = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &curDev, &sz)
                    }
                    if curDev == snap.deviceID
                        && abs(curFmt.sampleRate - snap.sampleRate) < 1.0
                        && curFmt.channelCount == snap.channels
                    {
                        return
                    }
                }
                self.scheduleRecoveryLocked(reason: "audio-configuration-changed")
            }
        }
    }
}

// MARK: - Long-Session Disk-Backed Meeting Recorder

/// Orchestrates 30–90+ minute dual-channel (mic + CoreAudio Process Tap) or single-mic recording
/// directly to 60-second crash-resilient 16 kHz Int16 WAV chunks with bounded RAM (~2 MB total).
final class MeetingRecorder: @unchecked Sendable {
    static let targetSampleRate = 16_000.0
    static let chunkDurationSeconds = 60.0
    static let chunkTargetFrames: Int64 = Int64(targetSampleRate * chunkDurationSeconds)

    final class ChannelWriter {
        let channel: MeetingChannel
        let directory: URL
        let resampler = StreamingResampler(targetSampleRate: MeetingRecorder.targetSampleRate)
        var currentFile: PCM16WAVFile?
        var chunkIndex = 0
        var chunkStartSample: Int64 = 0
        var totalSamplesWritten: Int64 = 0
        var chunkAnchors: [MeetingTimeAnchor] = []
        var lastAnchorSessionSec: Double = -10
        var lastHostTime: UInt64 = 0
        var level: Float = 0
        /// Where this recording begins: before it is what a resumed meeting already had.
        let firstSample: Int64
        /// The chunks that were closed last, for `dropWindow`: as many as hold twice what a window can
        /// reach, however short a sleep or a pause has made them.
        private var closedChunks: [(url: URL, frames: Int64)] = []
        /// Microphone only: how loudly people talk here, for the meter. Starts from how the user talks
        /// and follows whoever is in the room, so it is never saved.
        var heard = VoiceLevelAnalyzer(voice: PersonalVoiceFloorStore.shared.load())

        init(
            channel: MeetingChannel,
            directory: URL,
            startingChunkIndex: Int = 0,
            existingSamples: Int64 = 0,
            lastAnchorSessionSec: Double = -10
        ) {
            self.channel = channel
            self.directory = directory
            self.chunkIndex = startingChunkIndex
            self.totalSamplesWritten = existingSamples
            self.firstSample = existingSamples
            self.lastAnchorSessionSec = lastAnchorSessionSec
        }

        func openChunkIfNeeded() throws {
            if currentFile == nil {
                let name = String(format: "%06d.wav", chunkIndex)
                let url = directory.appendingPathComponent(name)
                currentFile = try PCM16WAVFile(creating: url, sampleRate: Int(MeetingRecorder.targetSampleRate))
                chunkStartSample = totalSamplesWritten
                chunkAnchors.removeAll(keepingCapacity: true)
            }
        }

        func append(
            samples16k: [Float],
            firstHostTime: UInt64,
            anchorSessionSeconds: Double,
            sessionDir: URL
        ) throws {
            guard !samples16k.isEmpty else { return }
            try openChunkIfNeeded()
            guard let file = currentFile else { return }

            var rms: Float = 0
            samples16k.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress!, 1, &rms, vDSP_Length(samples16k.count))
                if channel == .mic {
                    heard.process(buf.baseAddress!, count: buf.count, sampleRate: MeetingRecorder.targetSampleRate)
                }
            }
            level = channel == .mic ? heard.meterLevel(rms: rms) : min(1.0, rms * 8.0)

            // Anchor pairs the FIRST sample index of this batch with its hardware IOProc hostTime.
            let batchStartSample = totalSamplesWritten
            if anchorSessionSeconds - lastAnchorSessionSec >= 1.0 && firstHostTime != 0 {
                chunkAnchors.append(MeetingTimeAnchor(
                    sampleIndex: batchStartSample,
                    hostTime: firstHostTime,
                    sessionSeconds: anchorSessionSeconds
                ))
                lastAnchorSessionSec = anchorSessionSeconds
            }

            try file.append(floats: samples16k)
            totalSamplesWritten += Int64(samples16k.count)
            if firstHostTime != 0 { lastHostTime = firstHostTime }

            if file.framesWritten >= MeetingRecorder.chunkTargetFrames {
                try rotateChunk(sessionDir: sessionDir)
            }
        }

        /// Writes pre-rolled 16 kHz mono samples (e.g. when continuing a hands-free dictation
        /// take into a meeting), rotating cleanly across 60 s chunk boundaries.
        func appendPreRoll(samples16k: [Float], sessionDir: URL) throws {
            guard !samples16k.isEmpty else { return }
            try openChunkIfNeeded()
            var offset = 0
            while offset < samples16k.count {
                try openChunkIfNeeded()
                guard let file = currentFile else { return }
                let room = max(1, Int(MeetingRecorder.chunkTargetFrames - file.framesWritten))
                let step = min(samples16k.count - offset, room)
                let slice = Array(samples16k[offset..<(offset + step)])
                try file.append(floats: slice)
                totalSamplesWritten += Int64(step)
                offset += step
                if file.framesWritten >= MeetingRecorder.chunkTargetFrames {
                    try rotateChunk(sessionDir: sessionDir)
                }
            }
        }

        /// Writes aligned leading silence for a secondary channel matching a primary channel's
        /// pre-roll frame count (without emitting a `.gap` dropout event).
        func appendPreRollSilence(frames: Int, sessionDir: URL) throws {
            guard frames > 0 else { return }
            var remaining = frames
            while remaining > 0 {
                try openChunkIfNeeded()
                guard let file = currentFile else { return }
                let room = max(1, Int(MeetingRecorder.chunkTargetFrames - file.framesWritten))
                let step = min(remaining, room)
                try file.appendSilence(frames: step)
                totalSamplesWritten += Int64(step)
                remaining -= step
                if file.framesWritten >= MeetingRecorder.chunkTargetFrames {
                    try rotateChunk(sessionDir: sessionDir)
                }
            }
        }

        /// Pads a detected audio drop or device-change gap with silence so mic and system channels
        /// stay sample-aligned for bleed suppression and timeline mapping, and logs `.gap`.
        func appendSilenceGap(
            frames: Int,
            sessionSeconds: Double,
            sessionDir: URL
        ) throws {
            guard frames > 0 else { return }
            try openChunkIfNeeded()
            guard let file = currentFile else { return }
            var remaining = frames
            while remaining > 0 {
                let room = max(1, Int(MeetingRecorder.chunkTargetFrames - file.framesWritten))
                let step = min(remaining, room)
                try file.appendSilence(frames: step)
                totalSamplesWritten += Int64(step)
                remaining -= step
                if file.framesWritten >= MeetingRecorder.chunkTargetFrames {
                    try rotateChunk(sessionDir: sessionDir)
                    if remaining > 0 { try openChunkIfNeeded() }
                }
            }
            let gapSeconds = Double(frames) / MeetingRecorder.targetSampleRate
            try MeetingStore.appendManifestEvent(
                .gap(
                    channel: channel,
                    sessionSeconds: sessionSeconds,
                    gapSeconds: gapSeconds,
                    paddedFrames: Int64(frames)
                ),
                in: sessionDir
            )
        }

        func rotateChunk(sessionDir: URL) throws {
            guard let file = currentFile else { return }
            let frames = file.framesWritten
            let filename = file.url.lastPathComponent
            file.close(sync: true)
            currentFile = nil
            let record = MeetingChunkRecord(
                channel: channel,
                index: chunkIndex,
                filename: filename,
                startSampleIndex: chunkStartSample,
                frameCount: frames,
                sampleRate: MeetingRecorder.targetSampleRate,
                anchors: chunkAnchors
            )
            closedChunks.append((file.url, frames))
            let reach = Int64(2 * GhostWindowEngine.reach * MeetingRecorder.targetSampleRate)
            var held = closedChunks.reduce(0) { $0 + $1.frames }
            while let first = closedChunks.first, held - first.frames >= reach {
                held -= first.frames
                closedChunks.removeFirst()
            }
            try MeetingStore.appendManifestEvent(.chunkClosed(record), in: sessionDir)
            chunkIndex += 1
            chunkAnchors.removeAll(keepingCapacity: true)
        }

        /// Silences the newest `seconds` of this recording and nothing before it.
        func silenceTail(seconds: Double, sessionDir: URL) {
            _ = resampler.flush()
            try? rotateChunk(sessionDir: sessionDir)
            let rate = MeetingRecorder.targetSampleRate
            var left = min(Int64((seconds * rate).rounded(.up)), totalSamplesWritten - firstSample)
            for chunk in closedChunks.reversed() where left > 0 {
                let from = Double(max(0, chunk.frames - left)) / rate
                _ = AmbientEpisodeSpool.ChannelWriter.scrubWAVFile(
                    chunk.url, spans: [(start: from, end: Double(chunk.frames) / rate)], sampleRate: rate)
                left -= chunk.frames
            }
        }

        func flushAndClose(sessionDir: URL, sessionSeconds: Double) {
            let tail = resampler.flush()
            if !tail.isEmpty {
                try? append(
                    samples16k: tail,
                    firstHostTime: lastHostTime,
                    anchorSessionSeconds: sessionSeconds,
                    sessionDir: sessionDir
                )
            }
            try? rotateChunk(sessionDir: sessionDir)
        }
    }

    private let lock = NSLock()
    private var _isRecording = false
    private var _isPaused = false
    private var _micLevel: Float = 0
    private var _systemLevel: Float = 0
    private var _systemAudioPermissionWarning = false
    private var _sessionID: String?
    private var _sessionDir: URL?
    private var _title: String = ""
    private var _captureMode: MeetingCaptureMode = .dualChannel
    private var _languageMode: MeetingLanguageMode = .auto
    private var startUptime: TimeInterval = 0
    private var startHostTime: UInt64 = 0
    private var preRollSeconds: Double = 0
    private var pausedAtUptime: TimeInterval?
    private var accumulatedPausedSeconds: Double = 0
    private var pausedAtHostTime: UInt64?
    private var accumulatedPausedHostSeconds: Double = 0
    /// The pauses of the last minute, by the clock of `systemUptime`, for `dropWindow`.
    private var recentPauses: [(from: TimeInterval, to: TimeInterval)] = []
    /// Since when what is heard only waits in the rings, which have room for five seconds.
    private var heldSinceUptime: TimeInterval?
    private var recordingLock: SessionFolder.Lock?

    private let micRing = SPSCFloatRingBuffer()
    private let sysRing = SPSCFloatRingBuffer()
    private var micCapture: MeetingMicCapture?
    /// Set before `start` / `resume`.
    var isAutoMicSwitchEnabled = false
    private var autoMic: MeetingAutoMic?
    private var _openMicID: AudioDeviceID?
    private var _pickedMicID: AudioDeviceID?
    /// The recording has opened a microphone. On the main thread.
    var onMicOpened: (() -> Void)?
    /// The microphone the recording listens through. `nil` while there is no recording.
    var openMicID: AudioDeviceID? { lock.withLock { _isRecording ? _openMicID : nil } }
    /// The one the user picked for this recording; `nil` when nobody has.
    var pickedMicID: AudioDeviceID? { lock.withLock { _isRecording ? _pickedMicID : nil } }
    private var tapCaptureStorage: AnyObject? // CoreAudioProcessTapCapture on macOS 14.2+
    private var micWriter: ChannelWriter?
    private var sysWriter: ChannelWriter?
    private let writerQueue = DispatchQueue(label: "yap.meeting.writer", qos: .utility)
    private var drainTimer: DispatchSourceTimer?

    // System audio permission check state (accessed only on writerQueue)
    private var exactZeroTapSeconds: Double = 0
    private var hasHeardNonZeroTapAudio = false
    private var lastPermissionCheckUptime: TimeInterval = 0
    private var consecutiveSilentActiveChecks = 0
    private var didWarnPermission = false
    private var lastDiskSpaceCheckUptime: TimeInterval = 0
    private var pausedBySleep = false
    private var sleepWallDate: Date?
    private var sleepWakeToken: UInt64 = 0

    static let minFreeDiskBytes: Int64 = 2 * 1024 * 1024 * 1024

    /// Called on the writer queue with each 16 kHz mono audio batch `(channel, samples16k, sessionSeconds)`.
    var onLiveAudio: ((MeetingChannel, [Float], Double) -> Void)?
    /// Collaborative rooms: called on the writer queue with exactly what was just written to disk
    /// `(channel, samples16k, startSampleIndex, monotonicNanos)`. Must not block (the room engine
    /// copies into a bounded buffer and returns).
    var onCapturedPCM: ((MeetingChannel, [Float], Int64, UInt64) -> Void)?
    /// Called on the main thread when a disk write fails or free disk space drops below the emergency brake.
    var onDiskError: ((String) -> Void)?
    /// Mute + hold-to-talk dictation in rooms: zeroes the mic **before** the disk write and the
    /// network tap, so private dictation can never reach anyone's room audio.
    let sourceZeroGate = CollabSourceZeroGate()

    /// Local monotonic nanoseconds at session second 0 (pre-roll and paused time accounted for).
    var sessionOriginMonotonicNanos: UInt64 {
        lock.lock(); defer { lock.unlock() }
        let startNs = Int64(bitPattern: CollabMonotonicClock.nanoseconds(fromMachTicks: startHostTime))
        let shift = Int64(((preRollSeconds - accumulatedPausedHostSeconds) * 1e9).rounded())
        return UInt64(bitPattern: startNs &- shift)
    }
    /// Called on the main thread when system audio tap delivers exact zeros while another app is outputting audio.
    var onSystemAudioPermissionWarning: ((Bool) -> Void)?

    var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isRecording
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isRecording && _isPaused
    }

    var micLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return _micLevel
    }

    var systemLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return _systemLevel
    }

    var combinedLevel: Float {
        max(micLevel, systemLevel)
    }

    private func activeElapsedLocked(atUptime now: TimeInterval) -> Double {
        let effectiveNow = pausedAtUptime ?? now
        return max(0, effectiveNow - startUptime - accumulatedPausedSeconds)
    }

    var elapsedSeconds: Double {
        lock.lock()
        let active = _isRecording
        let elapsed = active ? activeElapsedLocked(atUptime: ProcessInfo.processInfo.systemUptime) : 0
        lock.unlock()
        return elapsed
    }

    /// Pauses or resumes audio capture into the active meeting without losing channel alignment
    /// or injecting paused dead air into the saved WAV timeline.
    func setPaused(_ paused: Bool) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowHost = mach_absolute_time()
        lock.lock()
        guard _isRecording, _isPaused != paused else {
            lock.unlock()
            return
        }
        if paused {
            _isPaused = true
            pausedAtUptime = nowUptime
            pausedAtHostTime = nowHost
            _micLevel = 0
            _systemLevel = 0
        } else {
            if let pUptime = pausedAtUptime {
                accumulatedPausedSeconds += max(0, nowUptime - pUptime)
                recentPauses.removeAll { nowUptime - $0.to > 60 }
                recentPauses.append((pUptime, nowUptime))
            }
            if let pHost = pausedAtHostTime {
                accumulatedPausedHostSeconds += MeetingClock.seconds(from: pHost, to: nowHost)
            }
            pausedAtUptime = nil
            pausedAtHostTime = nil
            _isPaused = false
        }
        let mover = autoMic
        let tapObj = tapCaptureStorage
        lock.unlock()
        mover?.setPaused(paused)
        if #available(macOS 14.2, *) { (tapObj as? CoreAudioProcessTapCapture)?.setSilencing(!paused) }
        MeetingCaptureSignal.shared.setPaused(paused)
    }

    /// What is heard from here on is not written, shown or sent until this is lifted. For the
    /// moment it takes to read a beacon (`GhostWindowEngine.holdLimit`).
    func setHeld(_ isHeld: Bool) {
        lock.withLock { heldSinceUptime = isHeld && _isRecording ? ProcessInfo.processInfo.systemUptime : nil }
    }

    /// Takes back what was recorded from `cutoff` on, on every channel and whoever is in it: silence
    /// takes its place, and it is left out of the transcript as a dictation is. Called once nothing
    /// more is taken in. Returns where in the recording that begins.
    func dropWindow(from cutoff: Date) -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        let since = now - max(0, Date().timeIntervalSince(cutoff))
        lock.lock()
        guard _isRecording, let dir = _sessionDir else { lock.unlock(); return nil }
        // Only while it was recording, or sound from before the cutoff would go for the time a
        // pause took.
        let pauses = recentPauses + (pausedAtUptime.map { [($0, now)] } ?? [])
        func recorded(until end: TimeInterval) -> Double {
            max(0, end - since - pauses.reduce(0.0) { $0 + max(0, min($1.to, end) - max($1.from, since)) })
        }
        let length = recorded(until: now), written = recorded(until: heldSinceUptime ?? now)
        heldSinceUptime = nil
        let end = activeElapsedLocked(atUptime: now)
        lock.unlock()
        writerQueue.async { [self] in
            // Held, or on its way when it was paused.
            _ = micRing.drain(into: &scratchDrain)
            for index in scratchDrain.indices { scratchDrain[index] = 0 }
            if sysWriter != nil { _ = sysRing.drain(into: &scratchDrain) }
            for index in scratchDrain.indices { scratchDrain[index] = 0 }
            scratchDrain.removeAll(keepingCapacity: true)
            for writer in [micWriter, sysWriter].compactMap({ $0 }) { writer.silenceTail(seconds: written, sessionDir: dir) }
            guard length > 0 else { return }
            try? MeetingStore.appendManifestEvent(
                .dictationSpan(MeetingDictationSpan(startSessionSeconds: max(0, end - length), endSessionSeconds: end)), in: dir)
        }
        return max(0, end - length)
    }

    /// Flushes and seals open WAV chunks before macOS sleeps and pauses solo capture cleanly
    /// (never holding a sleep-preventing `IOPMAssertion`). Logs `.systemSleep` to `manifest.jsonl`.
    func handleSystemSleep() {
        lock.lock()
        guard _isRecording, let dir = _sessionDir else { lock.unlock(); return }
        let elapsed = activeElapsedLocked(atUptime: ProcessInfo.processInfo.systemUptime)
        let wasAlreadyPaused = _isPaused
        sleepWallDate = Date()
        sleepWakeToken &+= 1
        pausedBySleep = !wasAlreadyPaused
        lock.unlock()

        if !wasAlreadyPaused {
            setPaused(true)
        }
        writerQueue.sync {
            try? self.micWriter?.rotateChunk(sessionDir: dir)
            try? self.sysWriter?.rotateChunk(sessionDir: dir)
            let iso = ISO8601DateFormatter().string(from: Date())
            try? MeetingStore.appendManifestEvent(.systemSleep(wallTime: iso, sessionSeconds: elapsed), in: dir)
        }
        Log.info(String(format: "meeting: flushed chunks for system sleep at %.1f s", elapsed))
    }

    /// Re-arms solo capture after a 2.0 s wake settle delay so CoreAudio devices finish re-enumerating,
    /// and logs `.systemWake` with actual wall-clock sleep duration.
    func handleSystemWake() {
        lock.lock()
        guard _isRecording, let dir = _sessionDir, let sleptAt = sleepWallDate else {
            lock.unlock()
            return
        }
        let shouldResume = pausedBySleep
        let token = sleepWakeToken
        sleepWallDate = nil
        pausedBySleep = false
        lock.unlock()

        let sleepDur = max(0, Date().timeIntervalSince(sleptAt))
        writerQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self._isRecording, self._sessionDir == dir, self.sleepWakeToken == token else {
                self.lock.unlock()
                return
            }
            let elapsed = self.activeElapsedLocked(atUptime: ProcessInfo.processInfo.systemUptime)
            let micCap = self.micCapture
            self.lock.unlock()

            let iso = ISO8601DateFormatter().string(from: Date())
            try? MeetingStore.appendManifestEvent(
                .systemWake(wallTime: iso, sessionSeconds: elapsed, sleepDurationSeconds: sleepDur),
                in: dir
            )
            micCap?.triggerRecovery(reason: "system-wake")
            if shouldResume {
                self.setPaused(false)
            }
            Log.info(String(format: "meeting: resumed after %.1f s system sleep", sleepDur))
        }
    }

    static func availableDiskBytes(at url: URL) -> Int64? {
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let avail = vals.volumeAvailableCapacity {
                return Int64(avail)
            }
        }
        return nil
    }

    private func handleDiskFailure(_ message: String, sessionDir: URL) {
        Log.info("meeting: disk safety pause — \(message)")
        setPaused(true)
        try? micWriter?.rotateChunk(sessionDir: sessionDir)
        try? sysWriter?.rotateChunk(sessionDir: sessionDir)
        DispatchQueue.main.async { [weak self] in
            self?.onDiskError?(message)
        }
    }

    var activeSessionDirectory: URL? {
        lock.lock(); defer { lock.unlock() }
        return _sessionDir
    }

    var activeSessionID: String? {
        lock.lock(); defer { lock.unlock() }
        return _sessionID
    }

    var activeTitle: String {
        lock.lock(); defer { lock.unlock() }
        return _title
    }

    var activeCaptureMode: MeetingCaptureMode {
        lock.lock(); defer { lock.unlock() }
        return _captureMode
    }

    /// Starts a new meeting recording session on disk. Safe to call off the main thread.
    /// Optional `initialMicSamples` (16 kHz mono) seeds the start of the recording when promoting
    /// an in-progress hands-free dictation into a meeting, padding `sys/` with matching leading
    /// silence in dual-channel mode so both channels remain sample-aligned.
    @discardableResult
    func start(
        title: String? = nil,
        captureMode: MeetingCaptureMode = .dualChannel,
        excludeMediaApps: Bool = false,
        languageMode: MeetingLanguageMode = .auto,
        initialMicSamples: [Float] = [],
        root: URL = MeetingStore.rootDirectory
    ) throws -> (id: String, directory: URL, title: String) {
        guard !isRecording else {
            throw NSError(domain: "Yap", code: 10, userInfo: [NSLocalizedDescriptionKey: "A meeting is already being recorded."])
        }

        let created = try MeetingStore.createSession(
            title: title, captureMode: captureMode, languageMode: languageMode, root: root)

        // Acquire an exclusive advisory lock (`recording.lock`) so external CLI processes and
        // crash recovery scanners can reliably detect that this session is actively recording.
        let sessionLock = MeetingStore.acquireSessionLock(in: created.directory)

        let cleanupOnFailure: () -> Void = {
            sessionLock?.release()
            try? FileManager.default.removeItem(at: created.directory)
        }

        micRing.reset()
        sysRing.reset()

        let micW = ChannelWriter(channel: .mic, directory: created.directory.appendingPathComponent("mic", isDirectory: true))
        let sysW = ChannelWriter(channel: .system, directory: created.directory.appendingPathComponent("sys", isDirectory: true))

        // Start microphone capture. If this fails, remove the empty session folder immediately.
        let micCap = MeetingMicCapture(ringBuffer: micRing)
        let mover = connect(micCap)
        do {
            try micCap.start()
        } catch {
            cleanupOnFailure()
            throw error
        }

        // Start CoreAudio Process Tap if dual-channel on macOS 14.2+.
        var tapStarted = false
        var activeTap: AnyObject?
        if captureMode == .dualChannel {
            if #available(macOS 14.2, *) {
                do {
                    let tap = CoreAudioProcessTapCapture(ringBuffer: sysRing, excludeMediaApps: excludeMediaApps)
                    tap.onRebuilt = { [weak self] gapSec in
                        self?.padChannelGap(channel: .system, gapSeconds: gapSec)
                    }
                    try tap.start()
                    activeTap = tap
                    tapStarted = true
                } catch {
                    Log.info("meeting: system audio tap unavailable (\(error.localizedDescription)); continuing with mic only")
                }
            }
        }

        let preRollFrames = initialMicSamples.count
        let preRollSec = Double(preRollFrames) / Self.targetSampleRate

        // Seed any pre-rolled audio synchronously on writerQueue BEFORE live draining starts so
        // pre-roll samples occupy indices 0..<preRollFrames and live capture appends seamlessly after.
        if preRollFrames > 0 {
            do {
                try writerQueue.sync {
                    try micW.appendPreRoll(samples16k: initialMicSamples, sessionDir: created.directory)
                    if tapStarted {
                        try sysW.appendPreRollSilence(frames: preRollFrames, sessionDir: created.directory)
                    }
                }
            } catch {
                micCap.stop()
                if #available(macOS 14.2, *), let tap = activeTap as? CoreAudioProcessTapCapture {
                    tap.stop()
                }
                cleanupOnFailure()
                throw error
            }
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowHost = mach_absolute_time()

        lock.lock()
        _isRecording = true
        _isPaused = false
        _sessionID = created.id
        _sessionDir = created.directory
        _title = created.title
        _captureMode = tapStarted ? .dualChannel : .singleMic
        _languageMode = languageMode
        _micLevel = 0
        _systemLevel = 0
        _systemAudioPermissionWarning = false
        startUptime = nowUptime - preRollSec
        startHostTime = nowHost
        preRollSeconds = preRollSec
        pausedAtUptime = nil
        recentPauses = []
        accumulatedPausedSeconds = 0
        pausedAtHostTime = nil
        accumulatedPausedHostSeconds = 0
        recordingLock = sessionLock
        micCapture = micCap
        autoMic = mover
        tapCaptureStorage = activeTap
        micWriter = micW
        sysWriter = tapStarted ? sysW : nil
        lock.unlock()

        writerQueue.async { [weak self] in
            self?.exactZeroTapSeconds = 0
            self?.hasHeardNonZeroTapAudio = false
            self?.lastPermissionCheckUptime = 0
            self?.consecutiveSilentActiveChecks = 0
            self?.didWarnPermission = false
        }

        startDrainTimer()
        announce(id: created.id, directory: created.directory, tap: activeTap)
        if preRollFrames > 0 {
            Log.info(String(
                format: "meeting: started session %@ mode=%@ (%.1f s pre-roll)",
                created.id, tapStarted ? "dual-channel" : "single-mic", preRollSec))
        } else {
            Log.info("meeting: started session \(created.id) mode=\(tapStarted ? "dual-channel" : "single-mic")")
        }
        return (created.id, created.directory, created.title)
    }

    /// Resumes recording into an existing meeting session directory (completed or interrupted),
    /// repairing any unclosed WAV headers, aligning mic/system sample counts to the same boundary,
    /// and appending new 60-second chunks starting after the highest existing chunk index.
    @discardableResult
    func resume(
        sessionDirectory: URL,
        captureModeOverride: MeetingCaptureMode? = nil,
        excludeMediaApps: Bool = false,
        languageModeOverride: MeetingLanguageMode? = nil
    ) throws -> (
        id: String,
        directory: URL,
        title: String,
        baseSeconds: Double,
        existingNotes: String,
        existingSegments: [MeetingSegment]
    ) {
        guard !isRecording else {
            throw NSError(domain: "Yap", code: 10, userInfo: [NSLocalizedDescriptionKey: "A meeting is already being recorded."])
        }
        guard !MeetingStore.isSessionLocked(sessionDirectory) else {
            throw NSError(domain: "Yap", code: 14, userInfo: [NSLocalizedDescriptionKey: "This meeting is already being recorded."])
        }

        let info = try MeetingStore.inspectSessionForResume(in: sessionDirectory)
        let resolvedCaptureMode = captureModeOverride ?? info.captureMode
        let resolvedLanguageMode = languageModeOverride ?? info.languageMode

        let sessionLock = MeetingStore.acquireSessionLock(in: sessionDirectory)
        let releaseLockOnFailure: () -> Void = {
            sessionLock?.release()
        }

        micRing.reset()
        sysRing.reset()

        let micW = ChannelWriter(
            channel: .mic,
            directory: sessionDirectory.appendingPathComponent("mic", isDirectory: true),
            startingChunkIndex: info.micNextChunkIndex,
            existingSamples: info.micExistingFrames,
            lastAnchorSessionSec: info.baseSeconds - 1.0
        )
        let sysW = ChannelWriter(
            channel: .system,
            directory: sessionDirectory.appendingPathComponent("sys", isDirectory: true),
            startingChunkIndex: info.sysNextChunkIndex,
            existingSamples: info.sysExistingFrames,
            lastAnchorSessionSec: info.baseSeconds - 1.0
        )

        let micCap = MeetingMicCapture(ringBuffer: micRing)
        let mover = connect(micCap)
        do {
            try micCap.start()
        } catch {
            releaseLockOnFailure()
            throw error
        }

        var tapStarted = false
        var activeTap: AnyObject?
        if resolvedCaptureMode == .dualChannel {
            if #available(macOS 14.2, *) {
                do {
                    let tap = CoreAudioProcessTapCapture(ringBuffer: sysRing, excludeMediaApps: excludeMediaApps)
                    tap.onRebuilt = { [weak self] gapSec in
                        self?.padChannelGap(channel: .system, gapSeconds: gapSec)
                    }
                    try tap.start()
                    activeTap = tap
                    tapStarted = true
                } catch {
                    Log.info("meeting: system audio tap unavailable on resume (\(error.localizedDescription)); continuing with mic only")
                }
            }
        }

        // Align both channels to `info.baseFrames` before live draining starts so bleed gating
        // and playback mixing stay sample-locked across the resume boundary.
        let micPadFrames = Int(max(0, info.baseFrames - info.micExistingFrames))
        let sysPadFrames = tapStarted ? Int(max(0, info.baseFrames - info.sysExistingFrames)) : 0
        do {
            try writerQueue.sync {
                if micPadFrames > 0 {
                    try micW.appendPreRollSilence(frames: micPadFrames, sessionDir: sessionDirectory)
                }
                if sysPadFrames > 0 {
                    try sysW.appendPreRollSilence(frames: sysPadFrames, sessionDir: sessionDirectory)
                }
                // Remove stale playback files so finalization/playback rebuilds the full extended meeting.
                let fm = FileManager.default
                try? fm.removeItem(at: sessionDirectory.appendingPathComponent("audio.m4a"))
                try? fm.removeItem(at: sessionDirectory.appendingPathComponent("audio.wav"))
            }
        } catch {
            micCap.stop()
            if #available(macOS 14.2, *), let tap = activeTap as? CoreAudioProcessTapCapture {
                tap.stop()
            }
            releaseLockOnFailure()
            throw error
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowHost = mach_absolute_time()

        lock.lock()
        _isRecording = true
        _isPaused = false
        _sessionID = info.id
        _sessionDir = sessionDirectory
        _title = info.title
        _captureMode = tapStarted ? .dualChannel : .singleMic
        _languageMode = resolvedLanguageMode
        _micLevel = 0
        _systemLevel = 0
        _systemAudioPermissionWarning = false
        startUptime = nowUptime - info.baseSeconds
        startHostTime = nowHost
        preRollSeconds = info.baseSeconds
        pausedAtUptime = nil
        recentPauses = []
        accumulatedPausedSeconds = 0
        pausedAtHostTime = nil
        accumulatedPausedHostSeconds = 0
        recordingLock = sessionLock
        micCapture = micCap
        autoMic = mover
        tapCaptureStorage = activeTap
        micWriter = micW
        sysWriter = tapStarted ? sysW : nil
        lock.unlock()

        writerQueue.async { [weak self] in
            self?.exactZeroTapSeconds = 0
            self?.hasHeardNonZeroTapAudio = false
            self?.lastPermissionCheckUptime = 0
            self?.consecutiveSilentActiveChecks = 0
            self?.didWarnPermission = false
        }

        startDrainTimer()
        announce(id: info.id, directory: sessionDirectory, tap: activeTap)
        Log.info(String(
            format: "meeting: resumed session %@ from %.1f s mode=%@ (mic chunk %d, sys chunk %d)",
            info.id, info.baseSeconds, tapStarted ? "dual-channel" : "single-mic",
            info.micNextChunkIndex, info.sysNextChunkIndex))
        return (info.id, sessionDirectory, info.title, info.baseSeconds, info.existingNotes, info.existingSegments)
    }

    /// The recording has begun: apps set to be muted go quiet, and what runs beside a meeting may.
    private func announce(id: String, directory: URL, tap: AnyObject?) {
        if #available(macOS 14.2, *) { (tap as? CoreAudioProcessTapCapture)?.setSilencing(true) }
        MeetingCaptureSignal.shared.began(id: id, directory: directory) { [weak self] in self?.elapsedSeconds ?? 0 }
    }

    /// Records a Yap hold-to-talk dictation or TTS playback span so it can be excluded from both
    /// dual-channel and room-mode transcripts during finalization.
    func recordExcludedSpan(startUptime spanStart: TimeInterval, endUptime spanEnd: TimeInterval) {
        lock.lock()
        guard _isRecording, !_isPaused, let dir = _sessionDir else { lock.unlock(); return }
        let base = self.startUptime
        let pausedOffset = self.accumulatedPausedSeconds
        lock.unlock()

        let s0 = max(0, spanStart - base - pausedOffset)
        let s1 = max(s0, spanEnd - base - pausedOffset)
        guard s1 - s0 > 0.05 else { return }
        writerQueue.async {
            try? MeetingStore.appendManifestEvent(
                .dictationSpan(MeetingDictationSpan(startSessionSeconds: s0, endSessionSeconds: s1)),
                in: dir)
        }
    }

    /// Same as `recordExcludedSpan`, already in session seconds (Nearby pairing audio). Any thread.
    func recordExcludedSessionSpan(startSessionSeconds: Double, endSessionSeconds: Double) {
        lock.lock()
        guard _isRecording, let dir = _sessionDir else { lock.unlock(); return }
        lock.unlock()
        let s0 = max(0, startSessionSeconds)
        let s1 = max(s0, endSessionSeconds)
        guard s1 - s0 > 0.05 else { return }
        writerQueue.async {
            try? MeetingStore.appendManifestEvent(
                .dictationSpan(MeetingDictationSpan(startSessionSeconds: s0, endSessionSeconds: s1)),
                in: dir)
        }
    }

    /// Stops recording, flushes all buffered audio to disk cleanly, writes `.sessionEnd`, and
    /// releases `recording.lock`. Pass `pendingExcludedSpanStart` if a dictation/TTS span is still
    /// open at the moment the meeting stops so it is not lost.
    func stop(pendingExcludedSpanStart: TimeInterval? = nil) -> (id: String, directory: URL, durationSeconds: Double)? {
        let stopUptime = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard _isRecording, let id = _sessionID, let dir = _sessionDir else {
            lock.unlock()
            return nil
        }
        let wasPaused = _isPaused
        let baseStart = startUptime
        let pausedOffset = accumulatedPausedSeconds
        let duration = activeElapsedLocked(atUptime: stopUptime)
        _isRecording = false
        _isPaused = false
        heldSinceUptime = nil
        pausedAtUptime = nil
        pausedAtHostTime = nil
        recentPauses = []
        accumulatedPausedSeconds = 0
        accumulatedPausedHostSeconds = 0
        let micCap = micCapture
        let tapObj = tapCaptureStorage
        let sessionLock = recordingLock
        micCapture = nil
        autoMic = nil
        tapCaptureStorage = nil
        recordingLock = nil
        _micLevel = 0
        _systemLevel = 0
        lock.unlock()
        MeetingCaptureSignal.shared.ended()

        micCap?.stop()
        if #available(macOS 14.2, *), let tap = tapObj as? CoreAudioProcessTapCapture {
            tap.stop()
        }

        drainTimer?.cancel()
        drainTimer = nil

        // Drain final ring buffer contents synchronously on writerQueue so no trailing words are lost.
        writerQueue.sync {
            if !wasPaused, let spanStart = pendingExcludedSpanStart {
                let s0 = max(0, spanStart - baseStart - pausedOffset)
                let s1 = max(s0, duration)
                if s1 - s0 > 0.05 {
                    try? MeetingStore.appendManifestEvent(
                        .dictationSpan(MeetingDictationSpan(startSessionSeconds: s0, endSessionSeconds: s1)),
                        in: dir)
                }
            }
            if wasPaused {
                _ = self.micRing.drain(into: &self.scratchDrain)
                if self.sysWriter != nil {
                    _ = self.sysRing.drain(into: &self.scratchDrain)
                }
            } else {
                self.drainOnce(sessionDir: dir, sessionSeconds: duration)
            }
            self.micWriter?.flushAndClose(sessionDir: dir, sessionSeconds: duration)
            self.sysWriter?.flushAndClose(sessionDir: dir, sessionSeconds: duration)
            self.micWriter = nil
            self.sysWriter = nil
            let endedAt = ISO8601DateFormatter().string(from: Date())
            try? MeetingStore.appendManifestEvent(.sessionEnd(endedAt: endedAt, durationSeconds: duration), in: dir)
        }

        sessionLock?.release()

        lock.lock()
        _sessionID = nil
        _sessionDir = nil
        lock.unlock()

        Log.info(String(format: "meeting: stopped session %@ (%.1f s)", id, duration))
        return (id, dir, duration)
    }

    private func padChannelGap(channel: MeetingChannel, gapSeconds: Double) {
        guard gapSeconds >= 0.02 else { return }
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self._isRecording, !self._isPaused, let dir = self._sessionDir else { self.lock.unlock(); return }
            let elapsed = self.activeElapsedLocked(atUptime: ProcessInfo.processInfo.systemUptime)
            self.lock.unlock()

            let frames = Int((gapSeconds * Self.targetSampleRate).rounded())
            guard frames > 0 else { return }
            if channel == .mic {
                try? self.micWriter?.appendSilenceGap(frames: frames, sessionSeconds: elapsed, sessionDir: dir)
            } else if channel == .system {
                try? self.sysWriter?.appendSilenceGap(frames: frames, sessionSeconds: elapsed, sessionDir: dir)
            }
        }
    }

    /// Moves the recording to a microphone the user picked, or with `nil` gives the choice back.
    /// The session goes on: the capture opens the new one into the same ring, and the time that
    /// takes is written down as silence (`padChannelGap`). Holds for this recording.
    func selectMicrophone(_ id: AudioDeviceID?) {
        lock.lock()
        guard _isRecording else { return lock.unlock() }
        _pickedMicID = id
        let capture = micCapture
        let mover = autoMic
        lock.unlock()
        if let mover {
            mover.userPicked(id)
        } else {
            capture?.setPreferredInputDevice(id)
        }
    }

    /// What every meeting's microphone reports back. Returns what may move it, or nil when that is
    /// switched off; the caller keeps it alive.
    func connect(_ capture: MeetingMicCapture) -> MeetingAutoMic? {
        let mover = isAutoMicSwitchEnabled ? makeAutoMic(for: capture) : nil
        mover?.follow(capture)
        lock.withLock {
            _openMicID = nil
            _pickedMicID = nil
        }
        let told = capture.onDeviceOpened
        capture.onDeviceOpened = { [weak self] id in
            told?(id)
            guard let self else { return }
            self.lock.withLock { self._openMicID = id }
            DispatchQueue.main.async { [weak self] in self?.onMicOpened?() }
        }
        capture.onRecovered = { [weak self] gapSec in
            self?.padChannelGap(channel: .mic, gapSeconds: gapSec)
        }
        return mover
    }

    private func makeAutoMic(for capture: MeetingMicCapture) -> MeetingAutoMic {
        MeetingAutoMic(
            selectMic: { [weak capture] id in capture?.setPreferredInputDevice(id) },
            onSwitched: { [weak self] mic in
                guard let self, let dir = self.activeSessionDirectory else { return }
                try? MeetingStore.appendManifestEvent(
                    .micSwitched(MicSwitchMark(atSessionSeconds: self.elapsedSeconds, microphone: mic.label)), in: dir)
            })
    }

    private func startDrainTimer() {
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self._isRecording, let dir = self._sessionDir else { self.lock.unlock(); return }
            let elapsed = self.activeElapsedLocked(atUptime: ProcessInfo.processInfo.systemUptime)
            self.lock.unlock()
            self.drainOnce(sessionDir: dir, sessionSeconds: elapsed)
        }
        drainTimer = timer
        timer.resume()
    }

    private var scratchDrain: [Float] = []

    private static func monotonicNanos(firstHostTime: UInt64) -> UInt64 {
        firstHostTime != 0
            ? CollabMonotonicClock.nanoseconds(fromMachTicks: firstHostTime)
            : CollabMonotonicClock.nowNanoseconds()
    }

    private func drainOnce(sessionDir: URL, sessionSeconds: Double) {
        lock.lock()
        let paused = _isPaused
        let isHeld = heldSinceUptime != nil
        let baseHostTime = startHostTime
        let preRollOffset = preRollSeconds
        let pausedHostOffset = accumulatedPausedHostSeconds
        lock.unlock()

        if paused {
            // Drain rings while paused so lock-free buffers never overflow, discarding muted audio.
            _ = micRing.drain(into: &scratchDrain)
            if sysWriter != nil {
                _ = sysRing.drain(into: &scratchDrain)
            }
            return
        }

        guard !isHeld else { return }

        // Emergency free-disk brake (< 2 GB free pauses capture cleanly instead of corrupting WAVs).
        let nowCheck = ProcessInfo.processInfo.systemUptime
        if nowCheck - lastDiskSpaceCheckUptime >= 5.0 {
            lastDiskSpaceCheckUptime = nowCheck
            if let freeBytes = Self.availableDiskBytes(at: sessionDir), freeBytes < Self.minFreeDiskBytes {
                let freeGB = Double(freeBytes) / (1024.0 * 1024.0 * 1024.0)
                handleDiskFailure(
                    String(format: "Low disk space (%.1f GB free). Recording paused to protect your meeting.", freeGB),
                    sessionDir: sessionDir)
                return
            }
        }

        if let micW = micWriter {
            let (firstHT, sr, dropped) = micRing.drain(into: &scratchDrain)
            let anchorSec = firstHT != 0
                ? max(0, preRollOffset + MeetingClock.seconds(from: baseHostTime, to: firstHT) - pausedHostOffset)
                : sessionSeconds
            if dropped > 0 {
                let padFrames = Int((Double(dropped) * Self.targetSampleRate / max(1.0, sr)).rounded())
                try? micW.appendSilenceGap(frames: padFrames, sessionSeconds: anchorSec, sessionDir: sessionDir)
            }
            if !scratchDrain.isEmpty {
                var s16 = micW.resampler.process(scratchDrain, sampleRate: sr)
                sourceZeroGate.apply(&s16)
                let startIndex = micW.totalSamplesWritten
                do {
                    try micW.append(
                        samples16k: s16,
                        firstHostTime: firstHT,
                        anchorSessionSeconds: anchorSec,
                        sessionDir: sessionDir
                    )
                } catch {
                    handleDiskFailure("Could not write microphone audio: \(error.localizedDescription)", sessionDir: sessionDir)
                    return
                }
                lock.lock(); _micLevel = micW.level; let mover = autoMic; lock.unlock()
                if !s16.isEmpty {
                    // In a shared room every Mac's microphone is lined up by its own delay: stay put.
                    mover?.ingest(s16, mayMove: onCapturedPCM == nil)
                    onLiveAudio?(.mic, s16, anchorSec)
                    if let tap = onCapturedPCM {
                        tap(.mic, s16, startIndex, Self.monotonicNanos(firstHostTime: firstHT))
                    }
                }
            }
        }

        if let sysW = sysWriter {
            let (firstHT, sr, dropped) = sysRing.drain(into: &scratchDrain)
            let anchorSec = firstHT != 0
                ? max(0, preRollOffset + MeetingClock.seconds(from: baseHostTime, to: firstHT) - pausedHostOffset)
                : sessionSeconds
            if dropped > 0 {
                let padFrames = Int((Double(dropped) * Self.targetSampleRate / max(1.0, sr)).rounded())
                try? sysW.appendSilenceGap(frames: padFrames, sessionSeconds: anchorSec, sessionDir: sessionDir)
            }
            if !scratchDrain.isEmpty {
                // Check raw tap buffer for exact bit-zero output (denied System Audio Recording TCC
                // returns exact 0.0 samples, unlike active call silence or low room noise).
                var rawMaxAbs: Float = 0
                scratchDrain.withUnsafeBufferPointer { buf in
                    vDSP_maxmgv(buf.baseAddress!, 1, &rawMaxAbs, vDSP_Length(scratchDrain.count))
                }

                var s16 = sysW.resampler.process(scratchDrain, sampleRate: sr)
                let roomZeroed = sourceZeroGate.applyRoomPause(&s16)
                let sysStartIndex = sysW.totalSamplesWritten
                do {
                    try sysW.append(
                        samples16k: s16,
                        firstHostTime: firstHT,
                        anchorSessionSeconds: anchorSec,
                        sessionDir: sessionDir
                    )
                } catch {
                    handleDiskFailure("Could not write system audio: \(error.localizedDescription)", sessionDir: sessionDir)
                    return
                }
                lock.lock(); _systemLevel = sysW.level; lock.unlock()
                if !s16.isEmpty {
                    onLiveAudio?(.system, s16, anchorSec)
                    if let tap = onCapturedPCM {
                        tap(.system, s16, sysStartIndex, Self.monotonicNanos(firstHostTime: firstHT))
                    }
                }

                if #available(macOS 14.2, *) {
                    if rawMaxAbs > 0 {
                        if !hasHeardNonZeroTapAudio {
                            hasHeardNonZeroTapAudio = true
                            CoreAudioProcessTapCapture.markSystemAudioPermissionVerified()
                        }
                        exactZeroTapSeconds = 0
                        consecutiveSilentActiveChecks = 0
                        if didWarnPermission {
                            didWarnPermission = false
                            lock.lock(); _systemAudioPermissionWarning = false; lock.unlock()
                            DispatchQueue.main.async { [weak self] in
                                self?.onSystemAudioPermissionWarning?(false)
                            }
                        }
                    } else if !roomZeroed && !hasHeardNonZeroTapAudio && !CoreAudioProcessTapCapture.hasVerifiedSystemAudioPermission {
                        exactZeroTapSeconds += Double(s16.count) / Self.targetSampleRate
                        let now = ProcessInfo.processInfo.systemUptime
                        if exactZeroTapSeconds >= 6.0 && !didWarnPermission && (now - lastPermissionCheckUptime) >= 6.0 {
                            lastPermissionCheckUptime = now
                            // Only who the tap hears: an app left out of it plays without a sample here.
                            let tap = lock.withLock { tapCaptureStorage } as? CoreAudioProcessTapCapture
                            if tap?.isAnybodyHeardPlaying() == true {
                                consecutiveSilentActiveChecks += 1
                                if consecutiveSilentActiveChecks >= 2 {
                                    didWarnPermission = true
                                    lock.lock(); _systemAudioPermissionWarning = true; lock.unlock()
                                    DispatchQueue.main.async { [weak self] in
                                        self?.onSystemAudioPermissionWarning?(true)
                                    }
                                }
                            } else {
                                consecutiveSilentActiveChecks = 0
                            }
                        }
                    }
                }
            }
        }
    }
}

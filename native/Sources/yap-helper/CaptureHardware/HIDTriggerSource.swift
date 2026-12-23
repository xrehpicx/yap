import Foundation
import IOKit.hid

/// Which devices are read at all.
enum HIDDevicePolicy {
    struct Usage: Equatable, Sendable {
        var page: Int
        var usage: Int
    }

    /// Whether macOS takes it for something one types or points with. Reading one of those needs
    /// Input Monitoring, and could read what is typed.
    static func typesOrPoints(_ usages: [Usage]) -> Bool {
        usages.contains { item in
            if item.page == kHIDPage_Digitizer { return true }
            guard item.page == kHIDPage_GenericDesktop else { return false }
            return [kHIDUsage_GD_Pointer, kHIDUsage_GD_Mouse, kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad].contains(item.usage)
        }
    }

    /// Never the Mac's own keyboard and trackpad, and never a device that does not say what it is.
    static func allows(_ usages: [Usage], isBuiltIn: Bool, keyboards: Bool) -> Bool {
        guard !isBuiltIn, !usages.isEmpty else { return false }
        return keyboards || !typesOrPoints(usages)
    }

    /// A change of one control, or nil for one that says nothing. `last` is where it stood before.
    static func event(value: Int, isRelative: Bool, reading: TriggerReading, last: Int?) -> TriggerEvent? {
        if isRelative { return value == 0 ? nil : .turn(value) }
        guard reading == .position else { return value == 0 ? .up : .down }
        guard let last, last != value else { return nil }
        return .turn(value - last)
    }
}

/// Finds out which control of a device was meant: the one that goes down and comes up again, or a
/// dial that turns. What a device sends besides stays as it is, and is not taken for a press.
struct TriggerLearner {
    /// An endless MIDI dial turned one way only ever says "up".
    static let turns = 3

    private var down: Set<TriggerControl> = []
    private var ups: [TriggerControl: Int] = [:]

    mutating func heard(_ event: TriggerEvent, _ control: TriggerControl) -> TriggerControl? {
        switch event {
        case .down:
            down.insert(control)
            return nil
        case .up:
            if down.contains(control) { return control }
            guard case .midi(let midi) = control, midi.kind == .control else { return nil }
            ups[control, default: 0] += 1
            return ups[control, default: 0] >= Self.turns ? control : nil
        case .turn: return control
        }
    }
}

/// Reads pedals, dials and decks through IOKit, beside whatever else reads them: no device is ever
/// taken for Yap alone. Main thread.
///
/// Only devices something is bound on are opened, and of those only the bound controls are read,
/// except while the user is choosing one in Settings.
final class HIDTriggerSource {
    var onEvent: ((TriggerEvent, TriggerControl, _ device: TriggerDevice, _ name: String) -> Void)?
    var onGone: ((TriggerDevice) -> Void)?

    private var manager: IOHIDManager?
    private var controls: [TriggerControl.HIDControl: TriggerReading] = [:]
    /// Where each knob stood last, on each device.
    private var positions: [UInt64: [TriggerControl.HIDControl: Int]] = [:]
    private var keyboards = false
    private var isLearning = false

    private struct Open {
        let number: UInt64
        let vendor: Int
        let product: Int
        let name: String
    }
    private var open: [IOHIDDevice: Open] = [:]

    var isRunning: Bool { manager != nil }

    /// Whether macOS lets Yap read keyboards. Does not ask.
    static var mayReadKeyboards: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }

    /// Asks for Input Monitoring. Only the switch in Settings that says so calls this.
    static func askToReadKeyboards() { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }

    func run(_ controls: [TriggerControl.HIDControl: TriggerReading], keyboards: Bool, learning: Bool) {
        guard manager == nil || controls != self.controls || keyboards != self.keyboards || learning != isLearning else { return }
        stop()
        guard learning || !controls.isEmpty else { return }
        self.controls = controls
        self.keyboards = keyboards
        isLearning = learning

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager
        if learning {
            IOHIDManagerSetDeviceMatching(manager, nil)
        } else {
            let wanted = controls.keys.map { [kIOHIDVendorIDKey: $0.vendor, kIOHIDProductIDKey: $0.product] }
            IOHIDManagerSetDeviceMatchingMultiple(manager, wanted as CFArray)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HIDTriggerSource>.fromOpaque(context).takeUnretainedValue().found(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HIDTriggerSource>.fromOpaque(context).takeUnretainedValue().lost(device)
        }, context)
        // The manager itself is never opened: that would open every device it finds.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    func stop() {
        guard let manager else { return }
        for (device, known) in open {
            close(device)
            // Nobody will say any more that a pedal on it came up.
            onGone?(.hid(known.number))
        }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        self.manager = nil
        controls = [:]
        positions = [:]
    }

    deinit { stop() }

    private static func number(_ device: IOHIDDevice, _ key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }

    private static func usages(_ device: IOHIDDevice) -> [HIDDevicePolicy.Usage] {
        let pairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] ?? []
        return pairs.compactMap { pair in
            guard let page = (pair[kIOHIDDeviceUsagePageKey] as? NSNumber)?.intValue,
                  let usage = (pair[kIOHIDDeviceUsageKey] as? NSNumber)?.intValue
            else { return nil }
            return HIDDevicePolicy.Usage(page: page, usage: usage)
        }
    }

    private func found(_ device: IOHIDDevice) {
        guard manager != nil, open[device] == nil,
              let vendor = Self.number(device, kIOHIDVendorIDKey), let product = Self.number(device, kIOHIDProductIDKey)
        else { return }
        let usages = Self.usages(device)
        let isBuiltIn = Self.number(device, kIOHIDBuiltInKey) == 1
        guard HIDDevicePolicy.allows(usages, isBuiltIn: isBuiltIn, keyboards: keyboards && Self.mayReadKeyboards),
              IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess
        else { return }
        var number: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &number)
        let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Device"
        open[device] = Open(number: number, vendor: vendor, product: product, name: name)
        if !isLearning {
            let mine = controls.keys.filter { $0.vendor == vendor && $0.product == product }
            let elements = mine.map { [kIOHIDElementUsagePageKey: $0.page, kIOHIDElementUsageKey: $0.usage] }
            IOHIDDeviceSetInputValueMatchingMultiple(device, elements as CFArray)
        }
        IOHIDDeviceRegisterInputValueCallback(device, { context, _, sender, value in
            guard let context, let sender else { return }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            Unmanaged<HIDTriggerSource>.fromOpaque(context).takeUnretainedValue().changed(value, on: device)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    private func changed(_ value: IOHIDValue, on device: IOHIDDevice) {
        guard let known = open[device] else { return }
        let element = IOHIDValueGetElement(value)
        let usage = Int(IOHIDElementGetUsage(element))
        // Raw reports of several bytes, and places in a list that name no control.
        guard IOHIDValueGetLength(value) <= 4, usage > 0, usage < 0xFFFF else { return }
        let control = TriggerControl.HIDControl(
            vendor: known.vendor, product: known.product, page: Int(IOHIDElementGetUsagePage(element)), usage: usage)
        let reading = controls[control]
        guard isLearning || reading != nil else { return }
        let number = IOHIDValueGetIntegerValue(value)
        let last = positions[known.number]?[control]
        positions[known.number, default: [:]][control] = number
        guard let event = HIDDevicePolicy.event(
            value: number, isRelative: IOHIDElementIsRelative(element), reading: reading ?? .press, last: last)
        else { return }
        onEvent?(event, .hid(control), .hid(known.number), known.name)
    }

    private func lost(_ device: IOHIDDevice) {
        guard let known = open[device] else { return }
        close(device)
        positions[known.number] = nil
        onGone?(.hid(known.number))
    }

    private func close(_ device: IOHIDDevice) {
        guard open.removeValue(forKey: device) != nil else { return }
        IOHIDDeviceRegisterInputValueCallback(device, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }
}

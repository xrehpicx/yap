import CoreMIDI
import Foundation

/// Reads notes and controls out of MIDI, and nothing else of it.
enum MIDITriggerParser {
    struct Heard: Equatable, Sendable {
        var kind: TriggerControl.MIDIControl.Kind
        var channel: Int
        var number: Int
        var value: Int
    }

    /// `words` are whole Universal MIDI Packets. System exclusive, clocks and everything else that
    /// is no note and no control is stepped over unread.
    static func parse(_ words: [UInt32]) -> [Heard] {
        var heard: [Heard] = []
        var at = 0
        while at < words.count {
            let word = words[at]
            let type = Int(word >> 28)
            at += length(ofType: type)
            guard type == 2 else { continue }
            let status = Int(word >> 20) & 0xF
            let channel = Int(word >> 16) & 0xF
            let number = Int(word >> 8) & 0x7F
            let value = Int(word) & 0x7F
            switch status {
            case 0x8: heard.append(Heard(kind: .note, channel: channel, number: number, value: 0))
            case 0x9: heard.append(Heard(kind: .note, channel: channel, number: number, value: value))
            case 0xB: heard.append(Heard(kind: .control, channel: channel, number: number, value: value))
            default: break
            }
        }
        return heard
    }

    private static func length(ofType type: Int) -> Int {
        switch type {
        case 0, 1, 2, 6, 7: return 1
        case 3, 4, 8, 9, 10: return 2
        case 11, 12: return 3
        default: return 4
        }
    }

    /// An endless dial tells its steps as most do: 1 to 63 one way, and 127 down to 65 the other. A
    /// pedal is down from half way. `last` is where a knob stood before.
    static func event(_ heard: Heard, reading: TriggerReading, last: Int?) -> TriggerEvent? {
        guard heard.kind == .control else { return heard.value > 0 ? .down : .up }
        switch reading {
        case .press: return heard.value >= 64 ? .down : .up
        case .steps:
            guard heard.value != 0, heard.value != 64 else { return nil }
            return .turn(heard.value < 64 ? heard.value : heard.value - 128)
        case .position:
            guard let last, last != heard.value else { return nil }
            return .turn(heard.value - last)
        }
    }
}

/// Listens to MIDI controllers through CoreMIDI. `run`, `stop` and the callbacks on the main thread.
final class MIDITriggerSource {
    var onEvent: ((TriggerEvent, TriggerControl, _ device: TriggerDevice, _ name: String) -> Void)?
    var onGone: ((TriggerDevice) -> Void)?

    /// What CoreMIDI's own thread needs to know. A port outlives nothing it points at: it holds this.
    private final class Filter: @unchecked Sendable {
        private let lock = NSLock()
        /// Nil lets every note and control through, for choosing one.
        private var wanted: [TriggerControl.MIDIControl: TriggerReading]?
        private var positions: [TriggerControl.MIDIControl: Int] = [:]

        func set(_ wanted: [TriggerControl.MIDIControl: TriggerReading]?) {
            lock.withLock {
                self.wanted = wanted
                positions = [:]
            }
        }

        func events(_ words: [UInt32], from port: Int32) -> [(TriggerEvent, TriggerControl)] {
            let heard = MIDITriggerParser.parse(words)
            guard !heard.isEmpty else { return [] }
            return lock.withLock {
                heard.compactMap { item in
                    let control = TriggerControl.MIDIControl(
                        port: port, kind: item.kind, channel: item.channel, number: item.number)
                    if let wanted, wanted[control] == nil { return nil }
                    let last = positions.updateValue(item.value, forKey: control)
                    let event = MIDITriggerParser.event(item, reading: wanted?[control] ?? .press, last: last)
                    return event.map { ($0, .midi(control)) }
                }
            }
        }
    }

    /// What is asked of CoreMIDI once there is a client. A test, which may have none, brings its own.
    struct System {
        var connect: (MIDIPortRef, MIDIEndpointRef, Int32) -> Bool = { input, endpoint, number in
            MIDIPortConnectSource(input, endpoint, UnsafeMutableRawPointer(bitPattern: Int(number))) == noErr
        }
        var disconnect: (MIDIPortRef, MIDIEndpointRef) -> Void = { _ = MIDIPortDisconnectSource($0, $1) }
        var disposePort: (MIDIPortRef) -> Void = { _ = MIDIPortDispose($0) }
        var disposeClient: (MIDIClientRef) -> Void = { _ = MIDIClientDispose($0) }
    }

    private let system: System
    private let filter = Filter()
    private var client: MIDIClientRef
    private var input: MIDIPortRef
    /// The ports being listened to, by CoreMIDI's number for them.
    private var connected: [Int32: (endpoint: MIDIEndpointRef, name: String)] = [:]
    private var ports: Set<Int32>?

    /// `client` and `input` are made when there is something to listen for. Only a test has them before.
    init(system: System = System(), client: MIDIClientRef = 0, input: MIDIPortRef = 0) {
        self.system = system
        self.client = client
        self.input = input
    }

    var isRunning: Bool { client != 0 }

    func run(_ controls: [TriggerControl.MIDIControl: TriggerReading], learning: Bool) {
        guard learning || !controls.isEmpty else { return stop() }
        filter.set(learning ? nil : controls)
        ports = learning ? nil : Set(controls.keys.map(\.port))
        if client == 0 { open() }
        connect()
    }

    private func open() {
        MIDIClientCreateWithBlock("Yap" as CFString, &client) { [weak self] _ in
            // Something was plugged in, pulled out or renamed. Which does not matter: all are looked at.
            DispatchQueue.main.async { self?.connect() }
        }
        guard client != 0 else { return }
        let filter = filter
        let status = MIDIInputPortCreateWithProtocol(client, "Yap triggers" as CFString, ._1_0, &input) { [weak self] list, context in
            let port = Int32(truncatingIfNeeded: Int(bitPattern: context))
            var words: [UInt32] = []
            for packet in list.unsafeSequence() { words.append(contentsOf: packet.words()) }
            let events = filter.events(words, from: port)
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { self?.deliver(events, from: port) }
        }
        if status != noErr { stop() }
    }

    func deliver(_ events: [(TriggerEvent, TriggerControl)], from port: Int32) {
        // Gone since: a press that was on its way would never be let go of.
        guard let name = connected[port]?.name else { return }
        for (event, control) in events { onEvent?(event, control, .midi(port), name) }
    }

    /// Listens to every port that is there and wanted, and lets go of those that are not any more.
    private func connect() {
        guard client != 0 else { return }
        var present: [Int32: (endpoint: MIDIEndpointRef, name: String)] = [:]
        for index in 0..<MIDIGetNumberOfSources() {
            let endpoint = MIDIGetSource(index)
            var number: Int32 = 0
            var offline: Int32 = 0
            MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyOffline, &offline)
            guard endpoint != 0, offline == 0,
                  MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &number) == noErr, number != 0,
                  ports?.contains(number) ?? true
            else { continue }
            var name: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name)
            present[number] = (endpoint, name?.takeRetainedValue() as String? ?? "MIDI")
        }
        found(present)
    }

    /// These are the ports there are now.
    func found(_ present: [Int32: (endpoint: MIDIEndpointRef, name: String)]) {
        for (number, port) in connected where present[number]?.endpoint != port.endpoint {
            system.disconnect(input, port.endpoint)
            connected[number] = nil
            onGone?(.midi(number))
        }
        for (number, port) in present where connected[number] == nil {
            if system.connect(input, port.endpoint, number) { connected[number] = port }
        }
    }

    func stop() {
        let gone = connected.keys.sorted()
        tearDown()
        gone.forEach { onGone?(.midi($0)) }
    }

    /// Lets go of every port listened to, then of the port that listens, then of the client.
    private func tearDown() {
        for port in connected.values { system.disconnect(input, port.endpoint) }
        connected = [:]
        if input != 0 { system.disposePort(input) }
        input = 0
        if client != 0 { system.disposeClient(client) }
        client = 0
    }

    deinit { tearDown() }
}

import CoreBluetooth
import Foundation
import YapCore

/// Bluetooth for Ghost Mode, and the only file of Yap's that knows of it. When to do what is decided
/// by `YapGhostRadio`, which is unit tested. The iPhone and the Mac have the same file, and a test on
/// the Mac compares the two.
///
/// What goes on the air of Yap's own: one service, the same for every device with Yap, and to whoever
/// reads it a frame that is made for them. Never the name of this device: it is not put in the
/// advertisement, and nobody else's is asked for or looked at. Not in the log, any of it.
@MainActor
final class YapGhostBluetooth: NSObject, YapGhostRadioHardware {
    /// The same on every device: it says "Yap, in Ghost Mode" and not whose.
    static let service = CBUUID(string: "09BAD1D0-B6F1-424D-AF3B-1B95AB4029BB")
    static let frame = CBUUID(string: "0A2BB260-3742-4C52-A5D8-ACEA0FA5E7C9")
    /// All there ever is in an advertisement of Yap's.
    static var advertisement: [String: Any] { [CBAdvertisementDataServiceUUIDsKey: [service]] }
    /// Without this key the system ends whoever uses Bluetooth, as it would a test.
    static let usageKey = "NSBluetoothAlwaysUsageDescription"

    var onEvent: ((YapGhostRadioEvent) -> Void)?
    var onRequest: ((UUID, Int) -> Data?)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    /// Kept, or the system lets go of them.
    private var beacons: [UUID: CBPeripheral] = [:]
    private var reading: Set<UUID> = []
    private var isWanted = false
    /// iOS went on announcing for a Yap that is no longer running, and somebody may be reading right
    /// now. Until Bluetooth is turned off, or it has been taken over or ended.
    private var isStillOnTheAir = false

    static func permission(_ authorization: CBManagerAuthorization) -> YapGhostRadioPermission {
        switch authorization {
        case .notDetermined: return .unasked
        case .allowedAlways: return .granted
        case .restricted, .denied: return .refused
        @unknown default: return .refused
        }
    }

    static func power(_ state: CBManagerState) -> YapGhostRadioPower {
        switch state {
        case .poweredOn: return .on
        case .poweredOff: return .off
        case .resetting: return .resetting
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    var permission: YapGhostRadioPermission { Self.permission(CBManager.authorization) }

    // MARK: - What It Is Told

    func powerUp() {
        beacons = [:]
        reading = []
        isStillOnTheAir = false
        // That Bluetooth is off is said next to the switch, not by the system in an alert.
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        var options: [String: Any] = [CBPeripheralManagerOptionShowPowerAlertKey: false]
        #if os(iOS)
        // iOS goes on announcing when it has ended Yap to make room, and starts Yap when it is read.
        options[CBPeripheralManagerOptionRestoreIdentifierKey] = "com.yap-dictate.ghost"
        #endif
        peripheral = CBPeripheralManager(delegate: self, queue: nil, options: options)
    }

    func publish() {
        guard let peripheral, peripheral.state == .poweredOn else { return }
        isWanted = true
        if isStillOnTheAir {
            // Taking it down and putting it up again would cut off whoever is reading.
            isStillOnTheAir = false
            if peripheral.isAdvertising { onEvent?(.published(true)) } else { peripheral.startAdvertising(Self.advertisement) }
            return
        }
        peripheral.stopAdvertising()
        peripheral.removeAllServices()
        let service = CBMutableService(type: Self.service, primary: true)
        // With no value here, every reading is asked for.
        service.characteristics = [
            CBMutableCharacteristic(type: Self.frame, properties: .read, value: nil, permissions: .readable),
        ]
        peripheral.add(service)
    }

    func unpublish() {
        isWanted = false
        isStillOnTheAir = false
        guard let peripheral, peripheral.state == .poweredOn else { return }
        peripheral.stopAdvertising()
        peripheral.removeAllServices()
    }

    func scan() {
        guard let central, central.state == .poweredOn else { return }
        central.stopScan()
        central.scanForPeripherals(withServices: [Self.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScanning() {
        guard let central, central.state == .poweredOn else { return }
        central.stopScan()
    }

    func read(_ beacon: UUID) {
        guard let central, central.state == .poweredOn, let peer = beacons[beacon] else {
            onEvent?(.lost(beacon))
            return
        }
        reading.insert(beacon)
        peer.delegate = self
        central.connect(peer)
    }

    func cancel(_ beacon: UUID) {
        reading.remove(beacon)
        guard let central, central.state == .poweredOn, let peer = beacons[beacon] else { return }
        central.cancelPeripheralConnection(peer)
    }

    func keep(only beacons: Set<UUID>) {
        self.beacons = self.beacons.filter { beacons.contains($0.key) }
    }

    /// What iOS says it kept going is all of what `publish` puts on the air, and nothing else.
    static func isWhole(restored state: [String: Any]) -> Bool {
        guard let services = state[CBPeripheralManagerRestoredStateServicesKey] as? [CBService], services.count == 1,
              let restored = services.first, restored.uuid == service,
              restored.characteristics?.map(\.uuid) == [frame], restored.characteristics?.first?.value == nil,
              let advertised = state[CBPeripheralManagerRestoredStateAdvertisementDataKey] as? [String: Any]
        else { return false }
        return advertised[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] == [service]
    }

    /// The reading is over, one way or the other, and so is the connection.
    private func finish(_ peer: CBPeripheral, _ event: YapGhostRadioEvent) {
        guard reading.contains(peer.identifier) else { return }
        cancel(peer.identifier)
        onEvent?(event)
    }

    private func powerChanged() {
        guard let central, let peripheral else { return }
        onEvent?(.power(.both(Self.power(central.state), Self.power(peripheral.state))))
    }
}

// MARK: - Looking For Others

extension YapGhostBluetooth: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        powerChanged()
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        beacons[peripheral.identifier] = peripheral
        onEvent?(.sighted(peripheral.identifier, rssi: RSSI.intValue))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard reading.contains(peripheral.identifier) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        // How near it is now: in the background nothing else says so after the first time.
        peripheral.readRSSI()
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(peripheral, .lost(peripheral.identifier))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        finish(peripheral, .lost(peripheral.identifier))
    }
}

extension YapGhostBluetooth: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, reading.contains(peripheral.identifier) else { return }
        onEvent?(.sighted(peripheral.identifier, rssi: RSSI.intValue))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { return finish(peripheral, .lost(peripheral.identifier)) }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            return finish(peripheral, .frame(peripheral.identifier, nil))
        }
        peripheral.discoverCharacteristics([Self.frame], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { return finish(peripheral, .lost(peripheral.identifier)) }
        guard let frame = service.characteristics?.first(where: { $0.uuid == Self.frame }) else {
            return finish(peripheral, .frame(peripheral.identifier, nil))
        }
        peripheral.readValue(for: frame)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        finish(peripheral, error == nil
            ? .frame(peripheral.identifier, characteristic.value) : .lost(peripheral.identifier))
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        // It was turned off, or on again, just now.
        finish(peripheral, .lost(peripheral.identifier))
    }
}

// MARK: - Being Found

extension YapGhostBluetooth: @preconcurrency CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === self.peripheral else { return }
        // Whatever was on the air ended with the radio.
        if peripheral.state != .poweredOn { isStillOnTheAir = false }
        powerChanged()
    }

    #if os(iOS)
    /// iOS started Yap again, perhaps because somebody is reading. As soon as Bluetooth is on,
    /// `YapGhostRadio` takes over what is still on the air, or has it end. Anything but the whole of
    /// it is begun anew.
    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        isStillOnTheAir = Self.isWhole(restored: dict)
    }
    #endif

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard isWanted else { return }
        guard error == nil else {
            onEvent?(.published(false))
            return
        }
        peripheral.startAdvertising(Self.advertisement)
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard isWanted else { return }
        onEvent?(.published(error == nil))
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == Self.frame,
              let value = onRequest?(request.central.identifier, request.offset)
        else {
            peripheral.respond(to: request, withResult: request.offset == 0 ? .readNotPermitted : .invalidOffset)
            return
        }
        request.value = value
        peripheral.respond(to: request, withResult: .success)
    }
}

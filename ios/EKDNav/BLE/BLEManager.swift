import CoreBluetooth
import Foundation
import Combine

enum BLEStatus: String {
    case disconnected = "Frakoblet"
    case scanning = "Søger"
    case connecting = "Forbinder"
    case connected = "Forbundet"
    case reconnecting = "Genopfinder"
}

struct DiscoveredDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
}

/// Raw BLE transport for the EKD01 display (PROTOCOL.md §1).
///
/// Key facts implemented here:
/// - Nordic UART Service with REVERSED roles: 0x...002 = write (phone→display),
///   0x...003 = notify (display→phone). We additionally arbitrate by
///   characteristic properties in case firmware differs.
/// - Subscribe to notifications BEFORE the first write; wait ~500 ms after
///   connect before writing.
/// - All writes serialized through a single queue (WriteReq, one at a time).
/// - Reconnect with exponential backoff 1/2/4/8/16 s (cap 30 s), max 5 tries.
final class BLEManager: NSObject, ObservableObject {

    static let deviceNamePrefix = "EKD01"
    private static let nusService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let postConnectSettleMs = 500

    // MARK: Published state

    @Published private(set) var status: BLEStatus = .disconnected
    @Published private(set) var discovered: [DiscoveredDevice] = []
    @Published private(set) var connectedDeviceName: String?
    @Published private(set) var lastError: String?

    /// Raw notification bytes from the display (before protocol parsing).
    var onRawData: ((Data) -> Void)?
    /// Called once the link is up and settled (notifications subscribed + 500 ms).
    var onSettled: (() -> Void)?

    private var central: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]

    private var manualDisconnect = false
    private var reconnectAttempts = 0
    private var reconnectTimer: Timer?
    private var settleTimer: Timer?

    // MARK: Write queue

    private struct QueuedWrite {
        let data: Data
        let completion: (Error?) -> Void
    }
    private var writeQueue: [QueuedWrite] = []
    private var isWriting = false
    private var currentWriteCompletion: ((Error?) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var isPoweredOn: Bool {
        central?.state == .poweredOn
    }

    // MARK: Scanning

    /// The actual CBPeripheral behind a discovered device id (for connecting).
    func peripheral(for id: UUID) -> CBPeripheral? {
        discoveredPeripherals[id]
    }

    func startScan() {
        guard central.state == .poweredOn else {
            lastError = "Bluetooth ikke tilgængelig"
            return
        }
        discovered = []
        discoveredPeripherals = [:]
        status = .scanning
        central.scanForPeripherals(withServices: nil, options: nil)
        // Auto-stop scanning after 20 s to save battery.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            if self?.status == .scanning { self?.stopScan() }
        }
    }

    func stopScan() {
        guard central.state == .poweredOn else { return }
        central.stopScan()
        if status == .scanning { status = .disconnected }
    }

    // MARK: Connect / disconnect

    private var connectContinuation: CheckedContinuation<Void, Error>?

    /// Connects and waits until the link is fully settled (notifications
    /// subscribed + 500 ms settle time) before returning.
    func connect(peripheral: CBPeripheral) async throws {
        stopScan()
        manualDisconnect = false
        connectedPeripheral = peripheral
        writeCharacteristic = nil
        notifyCharacteristic = nil
        status = .connecting
        lastError = nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.connectContinuation = continuation
            self.central.connect(peripheral, options: nil)
        }
    }

    private func finishConnect(success: Bool, error: String? = nil) {
        guard let cont = connectContinuation else { return }
        connectContinuation = nil
        if success {
            cont.resume()
        } else {
            cont.resume(throwing: NSError(domain: "EKDNav", code: -5,
                                          userInfo: [NSLocalizedDescriptionKey: error ?? "Forbindelse fejlede"]))
        }
    }

    func disconnect() {
        manualDisconnect = true
        stopReconnect()
        finishConnect(success: false, error: "Forbindelse afbrudt")
        if let p = connectedPeripheral {
            central.cancelPeripheralConnection(p)
        }
        connectedPeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        connectedDeviceName = nil
        status = .disconnected
    }

    /// Called by the client layer when the link is presumed dead despite no
    /// GATT disconnect callback (e.g. repeated heartbeat/write failures).
    func reportDeadLink() {
        guard !manualDisconnect, let p = connectedPeripheral else { return }
        central.cancelPeripheralConnection(p)
    }

    private func startReconnect() {
        guard !manualDisconnect, let p = connectedPeripheral else { return }
        status = .reconnecting
        stopReconnectTimer()
        reconnectAttempts += 1
        if reconnectAttempts > 5 {
            lastError = "Genopforbindelse mislykkedes — prøv at forbinde manuelt"
            status = .disconnected
            return
        }
        let delay = min(pow(2.0, Double(reconnectAttempts - 1)), 30.0) // 1,2,4,8,16 s
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.central.state == .poweredOn, let p = self.connectedPeripheral else { return }
            self.status = .connecting
            self.central.connect(p, options: nil)
        }
    }

    private func stopReconnect() {
        reconnectAttempts = 0
        stopReconnectTimer()
    }

    private func stopReconnectTimer() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
    }

    // MARK: Writes (serialized)

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueueWrite(data) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func enqueueWrite(_ data: Data, _ completion: @escaping (Error?) -> Void) {
        guard let peripheral = connectedPeripheral,
              let ch = writeCharacteristic,
              peripheral.state == .connected,
              status == .connected || status == .connecting else {
            completion(NSError(domain: "EKDNav", code: -1,
                               userInfo: [NSLocalizedDescriptionKey: "Ikke forbundet"]))
            return
        }
        writeQueue.append(QueuedWrite(data: data, completion: completion))
        pumpWrites()
    }

    private func pumpWrites() {
        guard !isWriting, !writeQueue.isEmpty,
              let peripheral = connectedPeripheral,
              let ch = writeCharacteristic,
              peripheral.state == .connected else { return }
        isWriting = true
        let next = writeQueue.removeFirst()
        currentWriteCompletion = next.completion
        peripheral.writeValue(next.data, for: ch, type: .withResponse)
    }

    private func finishCurrentWrite(_ error: Error?) {
        isWriting = false
        let completion = currentWriteCompletion
        currentWriteCompletion = nil
        completion?(error)
        if !writeQueue.isEmpty {
            pumpWrites()
        }
    }

    private func failAllQueuedWrites() {
        let error = NSError(domain: "EKDNav", code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Forbindelse afbrudt under skrivning"])
        let pending = writeQueue
        writeQueue = []
        for q in pending { q.completion(error) }
        isWriting = false
        currentWriteCompletion = nil
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if status == .disconnected { lastError = nil }
        case .unsupported:
            lastError = "Bluetooth Low Energy understøttes ikke"
            status = .disconnected
        case .unauthorized:
            lastError = "Bluetooth-adgang nægtet — tillad Bluetooth for EKD Nav i Indstillinger"
            status = .disconnected
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
        guard let name = localName, name.hasPrefix(Self.deviceNamePrefix) else { return }
        discoveredPeripherals[peripheral.identifier] = peripheral
        let device = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        if let idx = discovered.firstIndex(where: { $0.id == device.id }) {
            discovered[idx] = device
        } else {
            discovered.append(device)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([Self.nusService])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        let msg = "Forbindelse fejlede: \(error?.localizedDescription ?? "ukendt")"
        lastError = msg
        finishConnect(success: false, error: msg)
        startReconnect()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        failAllQueuedWrites()
        writeCharacteristic = nil
        notifyCharacteristic = nil
        if connectContinuation != nil {
            finishConnect(success: false, error: "Forbindelse afbrudt under etablering")
            return
        }
        guard !manualDisconnect else {
            manualDisconnect = false
            connectedPeripheral = nil
            connectedDeviceName = nil
            status = .disconnected
            return
        }
        startReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.nusService })
        else {
            lastError = "NUS-service ikke fundet på displayet"
            finishConnect(success: false, error: lastError)
            startReconnect()
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            lastError = "Karakteristikker ikke fundet"
            finishConnect(success: false, error: lastError)
            startReconnect()
            return
        }
        // Roles are reversed vs standard NUS (0x...002 = write, 0x...003 = notify),
        // but arbitrate by properties for robustness.
        let writeUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
        let notifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

        writeCharacteristic = chars.first(where: { $0.uuid == writeUUID && $0.properties.contains(.write) })
            ?? chars.first(where: { $0.properties.contains(.write) && !$0.properties.contains(.notify) })
        notifyCharacteristic = chars.first(where: { $0.uuid == notifyUUID && $0.properties.contains(.notify) })
            ?? chars.first(where: { $0.properties.contains(.notify) })

        guard let write = writeCharacteristic, let notify = notifyCharacteristic else {
            lastError = "Write-/notify-karakteristikker ikke fundet"
            finishConnect(success: false, error: lastError)
            startReconnect()
            return
        }
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, characteristic.isNotifying else {
            lastError = "Kunne ikke abonnere på notifications"
            finishConnect(success: false, error: lastError)
            startReconnect()
            return
        }
        // Display needs ~500 ms settle time after GATT connect before first write.
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: Double(Self.postConnectSettleMs) / 1000.0,
                                           repeats: false) { [weak self] _ in
            guard let self else { return }
            self.reconnectAttempts = 0
            self.connectedDeviceName = peripheral.name
            self.status = .connected
            self.finishConnect(success: true)
            self.onSettled?()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, characteristic.uuid == notifyCharacteristic?.uuid,
              let data = characteristic.value else { return }
        onRawData?(data)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        // A failed write is a strong disconnect signal (PROTOCOL.md §10.3).
        if let error {
            finishCurrentWrite(error)
            central.cancelPeripheralConnection(peripheral)
        } else {
            finishCurrentWrite(nil)
        }
    }
}
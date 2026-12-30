import CoreBluetooth
import Foundation
import Combine

struct DeviceInfo {
    var deviceName: String?
    var modelName: String?
    var batteryRaw: [UInt8]?
}

struct Telemetry {
    var speedKmh: Double?
    var assistLevel: Int?
    var odometerKm: Double?
    var batteryPercent: Int?   // NOTE: PROTOCOL.md §9.2 flags this as unreliable
    var lastUpdate: Date?
}

struct LogEntry: Identifiable {
    enum Direction: String {
        case tx = "→"
        case rx = "←"
        case info = "ℹ"
        case error = "✗"
    }
    let id = UUID()
    let time = Date()
    let direction: Direction
    let label: String
    let hex: String
}

/// Protocol-level client: authentication handshake, init sequence, telemetry
/// parsing, control writes, keep-alive heartbeat and nav-frame pushing.
///
/// Implements PROTOCOL.md rev 1.3:
/// - §4 AES-128-ECB challenge/response auth
/// - §5 post-auth init (light-status read at 0xE0 deliberately SKIPPED per rev 1.2)
/// - §6 control writes tracked optimistically (display never echoes state)
/// - §7 heartbeat every 15 s, paused while a request is in flight
/// - §8 nav data pushes, arrival burst + auto-stop
/// - §9 telemetry dispatch (SUB 0x06, PARAM 0x01 / 0x09)
@MainActor
final class ECD01Client: ObservableObject {

    // MARK: Published state

    @Published private(set) var status: BLEStatus = .disconnected
    @Published private(set) var isInitialized = false
    @Published private(set) var isInitializing = false
    @Published private(set) var deviceInfo = DeviceInfo()
    @Published private(set) var telemetry = Telemetry()
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var lastError: String?
    @Published private(set) var discovered: [DiscoveredDevice] = []
    @Published private(set) var radioError: String?

    /// Optimistic control state (display ACKs but never echoes values back, §6).
    @Published private(set) var lightsOn: Bool? = nil
    @Published private(set) var brightness: Int? = nil
    @Published private(set) var speedUnitMph: Bool = false

    let ble = BLEManager()

    // Hook for the navigation controller to resume the nav stream after reconnect (§8.6).
    var onSettled: (() -> Void)?

    // MARK: Internal state

    private var navSeq: UInt8 = 0
    private var heartbeatTimer: Timer?
    private var heartbeatFailures = 0
    private var cancellables = Set<AnyCancellable>()

    private final class Pending {
        let expectSub: UInt8
        let expectParam: UInt8
        let label: String
        let continuation: CheckedContinuation<RXFrame, Error>
        var resolved = false
        init(expectSub: UInt8, expectParam: UInt8, label: String,
             continuation: CheckedContinuation<RXFrame, Error>) {
            self.expectSub = expectSub
            self.expectParam = expectParam
            self.label = label
            self.continuation = continuation
        }
        func resolve(_ frame: RXFrame) {
            guard !resolved else { return }
            resolved = true
            continuation.resume(returning: frame)
        }
        func fail(_ error: Error) {
            guard !resolved else { return }
            resolved = true
            continuation.resume(throwing: error)
        }
    }
    private var pending: Pending?

    private static let aesKey: [UInt8] = [
        0x32, 0x43, 0x54, 0x44, 0x55, 0x34, 0x30, 0x71,
        0x4E, 0x79, 0x43, 0x67, 0x54, 0x6A, 0x62, 0x31,
    ] // "2CTDU40qNyCgTjb1" — fixed hardware key, not a security boundary

    init() {
        ble.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in
                Task { @MainActor in self?.status = s }
            }
            .store(in: &cancellables)

        ble.onRawData = { [weak self] data in
            Task { @MainActor in self?.handleRawData(data) }
        }
        ble.onSettled = { [weak self] in
            Task { @MainActor in
                self?.log(.info, "Forbundet og stabiliseret")
                self?.onSettled?()
            }
        }

        ble.$discovered
            .receive(on: DispatchQueue.main)
            .sink { [weak self] d in
                Task { @MainActor in self?.discovered = d }
            }
            .store(in: &cancellables)

        ble.$lastError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] e in
                Task { @MainActor in self?.radioError = e }
            }
            .store(in: &cancellables)
    }

    // MARK: Scanning pass-through

    func startScan() {
        lastError = nil
        ble.startScan()
    }

    func stopScan() {
        ble.stopScan()
    }

    // MARK: Logging

    func log(_ direction: LogEntry.Direction, _ label: String, _ data: Data? = nil) {
        let hex: String
        if let data {
            hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        } else {
            hex = ""
        }
        logs.append(LogEntry(direction: direction, label: label, hex: hex))
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
    }

    func clearLogs() { logs = [] }

    // MARK: Connect + auth + init

    func connectAndInitialize(deviceId: UUID) async throws {
        guard let peripheral = ble.peripheral(for: deviceId) else {
            throw protocolError("Enhed ikke fundet — scan igen")
        }
        isInitializing = true
        lastError = nil
        defer { isInitializing = false }

        do {
            try await ble.connect(peripheral: peripheral)
            try await performHandshake()
            try await runInitSequence()
            isInitialized = true
            log(.info, "Init fuldført — display klar")
            startHeartbeat()
        } catch {
            lastError = error.localizedDescription
            log(.error, "Forbindelse/init fejlede: \(error.localizedDescription)")
            // Abort any automatic reconnect loop so the user can retry cleanly.
            ble.disconnect()
            throw error
        }
    }

    func disconnect() {
        stopHeartbeat()
        isInitialized = false
        ble.disconnect()
    }

    // MARK: §4 Authentication handshake

    private func performHandshake() async throws {
        // 1) Read the 4-byte challenge (target 0x10, SUB 0x01, PARAM 0x00).
        let challengeFrame = FrameCodec.readFrame(target: FrameTarget.system,
                                                  param: FrameParam.authChallenge, size: 4)
        logTX(challengeFrame, "Auth: læs challenge")
        let challengeResp = try await sendRequest(challengeFrame,
                                                  expectSub: FrameSub.read,
                                                  expectParam: FrameParam.authChallenge,
                                                  label: "challenge")
        guard challengeResp.payload.count >= 4 else {
            throw protocolError("Challenge payload for kort (\(challengeResp.payload.count) bytes)")
        }
        let challenge = Array(challengeResp.payload.prefix(4))
        log(.info, "Challenge modtaget: \(challenge.map { String(format: "%02X", $0) }.joined(separator: " "))")

        // 2) AES-128-ECB(challenge || 12 zero bytes)
        var plaintext = [UInt8](repeating: 0, count: 16)
        for i in 0..<4 { plaintext[i] = challenge[i] }
        let ciphertext = try AESECB.encrypt(plaintext, key: Self.aesKey)
        log(.info, "Ciphertext beregnet")

        // 3) Send handshake (target 0x10, SUB 0x20, PARAM 0x00).
        let hsFrame = FrameCodec.makeFrame(target: FrameTarget.system, sub: FrameSub.auth,
                                           param: FrameParam.authChallenge, payload: ciphertext)
        logTX(hsFrame, "Auth: handshake")
        let hsResp = try await sendRequest(hsFrame,
                                           expectSub: FrameSub.auth,
                                           expectParam: FrameParam.authChallenge,
                                           label: "handshake")
        guard let first = hsResp.payload.first, first == 0x00 else {
            throw protocolError("Handshake afvist (code=\(hsResp.payload.first ?? 0xFF))")
        }
        log(.info, "Handshake accepteret — displayet forlader QR-skærmen")
    }

    // MARK: §5 Init sequence (minimal viable + advisory reads; light-status read skipped)

    private struct InitStep {
        let name: String
        let frame: Data
        let expectSub: UInt8
        let expectParam: UInt8
        let fatal: Bool
        let process: (@MainActor (RXFrame) -> Void)?
    }

    private func runInitSequence() async throws {
        var steps: [InitStep] = []

        steps.append(InitStep(name: "read-device-name",
                              frame: FrameCodec.readFrame(target: FrameTarget.settings, param: FrameParam.deviceName, size: 24),
                              expectSub: FrameSub.read, expectParam: FrameParam.deviceName, fatal: false,
                              process: { [weak self] rx in
                                  self?.deviceInfo.deviceName = Self.decodeString(rx.payload)
                              }))

        steps.append(InitStep(name: "read-model-name",
                              frame: FrameCodec.readFrame(target: FrameTarget.settings, param: FrameParam.modelName, size: 24),
                              expectSub: FrameSub.read, expectParam: FrameParam.modelName, fatal: false,
                              process: { [weak self] rx in
                                  self?.deviceInfo.modelName = Self.decodeString(rx.payload)
                              }))

        steps.append(InitStep(name: "sync-time",
                              frame: FrameCodec.timeSyncFrame(),
                              expectSub: FrameSub.write, expectParam: FrameParam.timeSync, fatal: false,
                              process: nil))

        steps.append(InitStep(name: "sys-write-42",
                              frame: FrameCodec.makeFrame(target: FrameTarget.system, sub: FrameSub.write,
                                                          param: FrameParam.sysWrite42,
                                                          payload: [0xA0, 0x8C, 0x00, 0x00]),
                              expectSub: FrameSub.write, expectParam: FrameParam.sysWrite42, fatal: false,
                              process: nil))

        steps.append(InitStep(name: "sys-write-46",
                              frame: FrameCodec.makeFrame(target: FrameTarget.system, sub: FrameSub.write,
                                                          param: FrameParam.sysWrite46,
                                                          payload: [0xAA, 0x6A, 0x24, 0x6A]),
                              expectSub: FrameSub.write, expectParam: FrameParam.sysWrite46, fatal: false,
                              process: nil))

        steps.append(InitStep(name: "read-assist-level",
                              frame: FrameCodec.readFrame(target: FrameTarget.settings, param: FrameParam.assistLevel, size: 2),
                              expectSub: FrameSub.read, expectParam: FrameParam.assistLevel, fatal: false,
                              process: { [weak self] rx in
                                  if let level = rx.payload.first {
                                      self?.telemetry.assistLevel = Int(level)
                                  }
                              }))

        steps.append(InitStep(name: "read-battery",
                              frame: FrameCodec.readFrame(target: FrameTarget.misc, param: FrameParam.batteryInfo, size: 24),
                              expectSub: FrameSub.read, expectParam: FrameParam.batteryInfo, fatal: false,
                              process: { [weak self] rx in
                                  self?.deviceInfo.batteryRaw = rx.payload
                              }))

        for step in steps {
            do {
                let rx = try await sendRequest(step.frame, expectSub: step.expectSub,
                                               expectParam: step.expectParam, label: step.name)
                step.process?(rx)
                log(.info, "Init: \(step.name) ok")
            } catch {
                if step.fatal { throw error }
                log(.error, "Init: \(step.name) sprunget over (\(error.localizedDescription))")
            }
        }
        // NOTE: the stock app's redundant model-name re-reads (steps 9–14) and the
        // 0xE0 "light status" read are intentionally omitted: rev 1.2 field notes
        // say the 0xE0 reading corrupts light state and must not seed it.
    }

    private static func decodeString(_ bytes: [UInt8]) -> String {
        var s = ""
        for b in bytes {
            if b == 0 { break }
            s.unicodeScalars.append(UnicodeScalar(b) ?? UnicodeScalar(0xFFFD))
        }
        return s
    }

    // MARK: Request/response (§2.3, §10.3: 2000 ms timeout, 1 retry)

    private func sendRequest(_ frame: Data, expectSub: UInt8, expectParam: UInt8,
                             label: String, attempts: Int = 2) async throws -> RXFrame {
        var lastError: Error?
        for attempt in 0..<max(1, attempts) {
            do {
                return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RXFrame, Error>) in
                    let p = Pending(expectSub: expectSub, expectParam: expectParam,
                                    label: label, continuation: continuation)
                    self.pending = p
                    // Timeout after 2000 ms.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self, self.pending === p else { return }
                        self.pending = nil
                        p.fail(self.timeoutError("Timeout: \(label)"))
                    }
                    Task { @MainActor in
                        do {
                            try await self.ble.write(frame)
                        } catch {
                            guard self.pending === p else { return }
                            self.pending = nil
                            p.fail(error)
                        }
                    }
                }
            } catch {
                lastError = error
                if attempt < attempts - 1 {
                    log(.error, "\(label): forsøg \(attempt + 1) fejlede, prøver igen")
                }
            }
        }
        throw lastError ?? protocolError("\(label): intet svar")
    }

    private func timeoutError(_ msg: String) -> NSError {
        NSError(domain: "EKDNav", code: -3, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    private func protocolError(_ msg: String) -> NSError {
        NSError(domain: "EKDNav", code: -4, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    /// Handles one raw notification: log, parse, dispatch telemetry or resolve pending request.
    private func handleRawData(_ data: Data) {
        let bytes = [UInt8](data)
        log(.rx, "RX", data)
        guard let rx = FrameCodec.parseRX(bytes) else {
            log(.error, "RX: checksum/layout-uoverensstemmelse — droppet")
            return
        }

        // Unsolicited telemetry (§9).
        if rx.sub == FrameSub.telemetry {
            handleTelemetry(rx)
            return
        }

        // Resolve pending request (§2.3 matching: sub echoed or ACK 0x04/0x05, param echoed).
        guard let p = pending else { return }
        guard rx.param == p.expectParam else { return }
        guard rx.sub == p.expectSub || rx.sub == FrameSub.ack || rx.sub == FrameSub.ackError else { return }
        pending = nil
        p.resolve(rx)
    }

    // MARK: §9 Telemetry

    private func handleTelemetry(_ rx: RXFrame) {
        switch rx.param {
        case 0x01: // speed & assist
            guard rx.payload.count >= 5 else { return }
            let speedRaw = Int(rx.payload[2]) | (Int(rx.payload[3]) << 8)
            telemetry.speedKmh = Double(speedRaw) / 100.0
            telemetry.assistLevel = Int(rx.payload[4])
            telemetry.lastUpdate = Date()
        case 0x09: // odometer & battery
            guard rx.payload.count >= 7 else { return }
            let distRaw = Int(rx.payload[0]) | (Int(rx.payload[1]) << 8)
                | (Int(rx.payload[2]) << 16) | (Int(rx.payload[3]) << 24)
            telemetry.odometerKm = Double(distRaw) / 1000.0
            telemetry.batteryPercent = Int(rx.payload[6]) // flagged unreliable, §9.2
            telemetry.lastUpdate = Date()
        default:
            log(.info, "Telemetry: ukendt PARAM 0x\(String(rx.param, radix: 16)) ignoreret")
        }
    }

    // MARK: §6 Control commands (optimistic, fire-and-forget with ACK wait)

    func setAssistLevel(_ level: Int) {
        let frame = FrameCodec.setAssistFrame(level)
        fireAndForget(frame, "Assist level \(level)")
        telemetry.assistLevel = level
    }

    func setLights(on: Bool) {
        let frame = FrameCodec.setLightsFrame(on: on)
        fireAndForget(frame, on ? "Lys TIL" : "Lys FRA")
        lightsOn = on
    }

    func setBrightness(_ level: Int) {
        let frame = FrameCodec.setBrightnessFrame(level)
        fireAndForget(frame, "Lysstyrke \(level)")
        brightness = level
    }

    func setSpeedUnit(mph: Bool) {
        let frame = FrameCodec.setSpeedUnitFrame(mph: mph)
        fireAndForget(frame, mph ? "Enhed: mph" : "Enhed: km/t")
        speedUnitMph = mph
    }

    private func fireAndForget(_ frame: Data, _ label: String) {
        logTX(frame, label)
        Task {
            do {
                try await ble.write(frame)
            } catch {
                log(.error, "\(label): write-fejl — \(error.localizedDescription)")
            }
        }
    }

    private func logTX(_ frame: Data, _ label: String) {
        log(.tx, label, frame)
    }

    // MARK: §7 Heartbeat / keep-alive

    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.heartbeatTick() }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        heartbeatFailures = 0
    }

    private func heartbeatTick() async {
        // Pause while connecting, initializing, or a request is in flight (§7.1).
        guard status == .connected, !isInitializing, pending == nil else { return }
        let frame = FrameCodec.readFrame(target: FrameTarget.settings,
                                         param: FrameParam.assistLevel, size: 2)
        do {
            let rx = try await sendRequest(frame, expectSub: FrameSub.read,
                                           expectParam: FrameParam.assistLevel,
                                           label: "heartbeat", attempts: 1)
            if let level = rx.payload.first {
                telemetry.assistLevel = Int(level)
            }
            heartbeatFailures = 0
        } catch {
            heartbeatFailures += 1
            log(.error, "Heartbeat fejlede (\(heartbeatFailures)/3)")
            if heartbeatFailures >= 3 {
                log(.error, "Heartbeat-timeouts ×3 — anser link for død")
                heartbeatFailures = 0
                ble.reportDeadLink()
            }
        }
    }

    // MARK: §8 Nav pushing

    func pushNav(curDist: Int, curMan: ManeuverCode,
                 nextDist: Int, nextMan: ManeuverCode,
                 nnextDist: Int, nnextMan: ManeuverCode,
                 totalDist: Int) {
        navSeq = navSeq &+ 1 // wraps 0x00–0xFF
        let frame = FrameCodec.encodeNav(seq: navSeq,
                                         curDist: curDist, curMan: curMan,
                                         nextDist: nextDist, nextMan: nextMan,
                                         nnextDist: nnextDist, nnextMan: nnextMan,
                                         totalDist: totalDist)
        fireAndForget(frame, "Nav push")
    }

    /// Arrival: three ARRIVE frames 500 ms apart, then stop the session 10 s later (§8.2).
    func pushArrivalBurst() {
        Task { @MainActor in
            for _ in 0..<3 {
                pushNav(curDist: 0, curMan: .arrive,
                        nextDist: 0, nextMan: .arrive,
                        nnextDist: 0, nnextMan: .arrive,
                        totalDist: 0)
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            stopNavSession()
        }
    }

    func stopNavSession() {
        let frame = FrameCodec.navStopFrame()
        fireAndForget(frame, "Nav stop")
    }
}
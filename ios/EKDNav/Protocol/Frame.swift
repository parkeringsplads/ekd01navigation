import Foundation

// MARK: - Protocol constants (see PROTOCOL.md, rev 1.3)

enum FrameTarget {
    static let system: UInt8 = 0x10
    static let settings: UInt8 = 0xA5
    static let misc: UInt8 = 0xA6
    static let navigation: UInt8 = 0xF1
}

enum FrameSub {
    static let read: UInt8 = 0x01
    static let write: UInt8 = 0x02
    static let navData: UInt8 = 0x03
    static let ack: UInt8 = 0x04
    static let ackError: UInt8 = 0x05
    static let telemetry: UInt8 = 0x06
    static let auth: UInt8 = 0x20
}

enum FrameParam {
    static let authChallenge: UInt8 = 0x00
    static let timeSync: UInt8 = 0x3E
    static let sysWrite42: UInt8 = 0x42
    static let sysWrite46: UInt8 = 0x46
    static let modelName: UInt8 = 0x18
    static let assistLevel: UInt8 = 0xA4
    static let lights: UInt8 = 0xA6
    static let brightness: UInt8 = 0xA7
    static let speedUnit: UInt8 = 0xE0
    static let deviceName: UInt8 = 0x88
    static let batteryInfo: UInt8 = 0x1C
    static let navStatus: UInt8 = 0x01
    static let navControl: UInt8 = 0x02 // nav stop payload register (§8.5)
}

enum ManeuverCode: UInt8 {
    case straight = 0x01
    case left = 0x02
    case right = 0x03
    case slightLeft = 0x04
    case slightRight = 0x05
    case sharpLeft = 0x06
    case sharpRight = 0x07
    case uturn = 0x08
    case arrive = 0x0A
}

/// A parsed display→phone frame (PROTOCOL.md §2.3).
struct RXFrame {
    let cmd: UInt8
    let sub: UInt8
    let param: UInt8
    let payload: [UInt8]
}

enum FrameCodec {

    // MARK: Checksums (§2.2)

    /// Dual checksum: cs1 = complement of low byte (0xFE base!), cs2 = negation of carry.
    static func checksums(_ bytes: [UInt8]) -> (UInt8, UInt8) {
        var sum = 0
        for b in bytes { sum += Int(b) }
        let cs1 = UInt8((0xFE - (sum & 0xFF)) & 0xFF)
        let cs2 = UInt8((0x100 - ((sum >> 8) & 0xFF)) & 0xFF)
        return (cs1, cs2)
    }

    // MARK: Build phone→display frame (§2.1)

    static func makeFrame(target: UInt8, sub: UInt8, param: UInt8, payload: [UInt8] = []) -> Data {
        var body: [UInt8] = [0x55, 0xAA, UInt8(payload.count), 0x11, target, sub, param]
        body.append(contentsOf: payload)
        let (cs1, cs2) = checksums(body)
        body.append(cs1)
        body.append(cs2)
        return Data(body)
    }

    // MARK: Parse display→phone frames (§2.3 arbitration recipe)
    //
    // Layout A: [55 AA LEN cmd 11 sub param payload...] total LEN+9
    // Layout B: [55 AA LEN cmd sub param payload...]    total LEN+8
    // Rule: if byte[4] == 0x11 treat as A (SUB is never 0x11);
    // otherwise try B first, then A. Both must satisfy the length
    // equation and verify the dual checksum.

    static func parseRX(_ data: [UInt8]) -> RXFrame? {
        guard data.count >= 8, data[0] == 0x55, data[1] == 0xAA else { return nil }
        let len = Int(data[2])

        func checksumOK(_ payloadStart: Int) -> Bool {
            guard data.count >= payloadStart + len + 2 else { return false }
            let region = Array(data[0..<(payloadStart + len)])
            let (cs1, cs2) = checksums(region)
            return data[payloadStart + len] == cs1 && data[payloadStart + len + 1] == cs2
        }

        func layoutA() -> RXFrame? {
            guard data.count == len + 9, checksumOK(7) else { return nil }
            return RXFrame(cmd: data[3], sub: data[5], param: data[6],
                           payload: Array(data[7..<(7 + len)]))
        }

        func layoutB() -> RXFrame? {
            guard data.count == len + 8, checksumOK(6) else { return nil }
            return RXFrame(cmd: data[3], sub: data[4], param: data[5],
                           payload: Array(data[6..<(6 + len)]))
        }

        if data.count > 4, data[4] == 0x11 {
            return layoutA() ?? layoutB()
        }
        return layoutB() ?? layoutA()
    }

    // MARK: Navigation data frame (§8.1) — 18-byte payload

    static func encodeNav(seq: UInt8,
                          curDist: Int, curMan: ManeuverCode,
                          nextDist: Int, nextMan: ManeuverCode,
                          nnextDist: Int, nnextMan: ManeuverCode,
                          totalDist: Int) -> Data {
        func u24(_ v: Int) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF)]
        }
        func u32(_ v: Int) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        var payload: [UInt8] = [seq, 0x02]
        payload += u24(curDist); payload.append(curMan.rawValue)
        payload += u24(nextDist); payload.append(nextMan.rawValue)
        payload += u24(nnextDist); payload.append(nnextMan.rawValue)
        payload += u32(totalDist)
        return makeFrame(target: FrameTarget.navigation, sub: FrameSub.navData, param: 0x00, payload: payload)
    }

    // MARK: Control frames (§6)

    static func setAssistFrame(_ level: Int) -> Data {
        let l = UInt8(max(0, min(5, level)))
        return makeFrame(target: FrameTarget.settings, sub: FrameSub.write, param: FrameParam.assistLevel,
                         payload: [l, 0]) // uint16 LE
    }

    /// Light/walk assist. NOTE (rev 1.2 field correction): payloads are INVERTED
    /// on hardware vs the stock-app assumption — 00 00 = ON, 01 00 = OFF.
    static func setLightsFrame(on: Bool) -> Data {
        return makeFrame(target: FrameTarget.settings, sub: FrameSub.write, param: FrameParam.lights,
                         payload: on ? [0x00, 0x00] : [0x01, 0x00])
    }

    static func setBrightnessFrame(_ level: Int) -> Data {
        let l = UInt8(max(1, min(5, level)))
        return makeFrame(target: FrameTarget.settings, sub: FrameSub.write, param: FrameParam.brightness,
                         payload: [l])
    }

    static func setSpeedUnitFrame(mph: Bool) -> Data {
        return makeFrame(target: FrameTarget.settings, sub: FrameSub.write, param: FrameParam.speedUnit,
                         payload: [mph ? 1 : 0])
    }

    static func timeSyncFrame() -> Data {
        let now = UInt32(Date().timeIntervalSince1970)
        return makeFrame(target: FrameTarget.system, sub: FrameSub.write, param: FrameParam.timeSync,
                         payload: [UInt8(now & 0xFF), UInt8((now >> 8) & 0xFF),
                                   UInt8((now >> 16) & 0xFF), UInt8((now >> 24) & 0xFF)])
    }

    // MARK: Misc frames

    static func readFrame(target: UInt8, param: UInt8, size: Int) -> Data {
        return makeFrame(target: target, sub: FrameSub.read, param: param, payload: [UInt8(size)])
    }

    static func navStopFrame() -> Data {
        return makeFrame(target: FrameTarget.navigation, sub: FrameSub.write, param: FrameParam.navControl,
                         payload: [0x00])
    }
}
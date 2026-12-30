import Foundation
import CommonCrypto

/// AES-128-ECB for the EKD01 hardware handshake (PROTOCOL.md §4).
///
/// ECB with a fixed, factory-burned key provides no security boundary — it is
/// only used here to replay the display's challenge/response protocol.
/// Input must be a whole number of 16-byte blocks (the handshake plaintext is
/// exactly one block: 4 challenge bytes + 12 zero bytes), so no padding is used.
enum AESECB {

    enum AESError: LocalizedError {
        case invalidInput
        case encryptionFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidInput: return "Ugyldig input til AES-kryptering"
            case .encryptionFailed(let code): return "AES-fejl (kode \(code))"
            }
        }
    }

    static func encrypt(_ plaintext: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard plaintext.count % 16 == 0, !plaintext.isEmpty, key.count == 16 else {
            throw AESError.invalidInput
        }
        var out = [UInt8](repeating: 0, count: plaintext.count)
        var moved = 0
        let status = key.withUnsafeBufferPointer { keyBuffer -> Int32 in
            plaintext.withUnsafeBufferPointer { inBuffer -> Int32 in
                out.withUnsafeMutableBufferPointer { outBuffer -> Int32 in
                    // The C enum constants are imported as Int, but CCCrypt's
                    // parameters are UInt32-based types — convert explicitly.
                    CCCrypt(CCOperation(truncatingIfNeeded: kCCEncrypt),
                            CCAlgorithm(truncatingIfNeeded: kCCAlgorithmAES),
                            CCOptions(truncatingIfNeeded: kCCOptionECBMode),
                            keyBuffer.baseAddress, key.count, nil,
                            inBuffer.baseAddress, plaintext.count,
                            outBuffer.baseAddress, outBuffer.count,
                            &moved)
                }
            }
        }
        guard status == Int32(truncatingIfNeeded: kCCSuccess) else {
            throw AESError.encryptionFailed(status)
        }
        return out
    }
}

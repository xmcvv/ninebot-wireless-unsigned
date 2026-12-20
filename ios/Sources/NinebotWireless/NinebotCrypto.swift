import Foundation
import CommonCrypto
import CryptoKit

/// Ninebot Encryption2：与 NinebotDebug `NinebotEncryption2.java` 逐行对应。
///
/// - 初始帧（未建会话，仅 `0x5B` 身份读取用）：`header(3) + (body xor initialMask) + [0,0,ck_lo,ck_hi,0,0]`
///   `initialMask = AES-ECB(key = SHA1(name16 || APK_CONSTANT)[0..16], block = APK_CONSTANT)`
/// - 会话帧：`header(3) + CTR(body) + MAC(4) + counter(2, BE)`
///   `sessionKey = SHA1(password16 || auth16)[0..16]`，nonce = `[0,0, ct_hi, ct_lo, auth[0..8]]`
/// - 线上总长恒为 `len + 13`
final class NinebotCrypto {

    static let apkConstant: [UInt8] = [
        0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE,
        0x56, 0x00, 0x2B, 0x3B, 0x34, 0x78, 0x0A, 0x5D
    ]

    private var first16 = [UInt8](repeating: 0, count: 16)
    private let fallbackPassword: [UInt8]
    private let initialMask: [UInt8]
    private var sessionKey: [UInt8]?
    private var authParameter: [UInt8]?

    var hasSession: Bool { sessionKey != nil && authParameter != nil }

    init(bluetoothName: String) {
        let ascii = Self.ascii(bluetoothName)
        for i in 0..<min(16, ascii.count) { first16[i] = ascii[i] }
        fallbackPassword = ascii.count > 16 ? Array(ascii.suffix(16)) : first16
        let digest = Self.sha1(first16 + Self.apkConstant)
        initialMask = Self.aesBlock(key: Array(digest.prefix(16)), block: Self.apkConstant)
    }

    func establish(password16: [UInt8], auth16: [UInt8]) {
        precondition(password16.count == 16 && auth16.count == 16, "password/auth must be 16 bytes")
        let digest = Self.sha1(password16 + auth16)
        sessionKey = Array(digest.prefix(16))
        authParameter = auth16
    }

    func establishPairing(auth16: [UInt8]) {
        establish(password16: fallbackPassword, auth16: auth16)
    }

    // MARK: 初始帧

    func encryptInitial(_ plain: [UInt8]) -> [UInt8] {
        precondition(plain.count >= 3 && plain[0] == 0x5A && plain[1] == 0xA5, "invalid plain frame")
        var out = Array(plain[0..<3])
        out.reserveCapacity(plain.count + 6)
        var sum = 0
        for index in 3..<plain.count {
            let value = Int(plain[index])
            out.append(plain[index] ^ initialMask[(index - 3) & 15])
            sum = (sum + value) & 0xFFFF
        }
        let complemented = (~sum) & 0xFFFF
        out.append(0); out.append(0)
        out.append(UInt8(complemented & 0xFF)); out.append(UInt8((complemented >> 8) & 0xFF))
        out.append(0); out.append(0)
        return out
    }

    func decryptInitial(_ wire: [UInt8]) -> [UInt8] {
        precondition(wire.count >= 9, "initial frame too short")
        var plain = Array(wire[0..<(wire.count - 6)])
        if plain.count > 3 {
            for index in 3..<plain.count {
                plain[index] ^= initialMask[(index - 3) & 15]
            }
        }
        return plain
    }

    // MARK: 会话帧

    func encryptFrame(counter: Int, plain: [UInt8]) -> [UInt8] {
        precondition(hasSession, "session not established")
        precondition(plain.count >= 3 && plain[0] == 0x5A && plain[1] == 0xA5, "invalid plain frame")
        precondition(counter >= 1 && counter <= 0xFFFF, "counter out of range")
        let body = counterXor(counter: counter, body: Array(plain[3...]))
        let tag = mac(counter: counter, plainFrame: plain)
        var out = Array(plain[0..<3])
        out.append(contentsOf: body)
        out.append(contentsOf: tag)
        out.append(UInt8((counter >> 8) & 0xFF))
        out.append(UInt8(counter & 0xFF))
        return out
    }

    func decryptFrame(_ wire: [UInt8]) -> (counter: Int, valid: Bool, plain: [UInt8]) {
        precondition(hasSession, "session not established")
        precondition(wire.count >= 9, "frame too short")
        let counter = (Int(wire[wire.count - 2]) << 8) | Int(wire[wire.count - 1])
        let body = counterXor(counter: counter, body: Array(wire[3..<(wire.count - 6)]))
        let plain = Array(wire[0..<3]) + body
        let expected = mac(counter: counter, plainFrame: plain)
        var valid = true
        for i in 0..<4 where expected[i] != wire[wire.count - 6 + i] { valid = false }
        return (counter, valid, plain)
    }

    private func nonce(_ counter: Int) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 13)
        nonce[2] = UInt8((counter >> 8) & 0xFF)
        nonce[3] = UInt8(counter & 0xFF)
        guard let auth = authParameter else { return nonce }
        for i in 0..<8 { nonce[4 + i] = auth[i] }
        return nonce
    }

    private func counterXor(counter: Int, body: [UInt8]) -> [UInt8] {
        guard let key = sessionKey else { return body }
        let n = nonce(counter)
        var result = [UInt8](repeating: 0, count: body.count)
        var offset = 0
        var blockIndex = 1
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            for i in 0..<n.count { block[1 + i] = n[i] }
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = Self.aesBlock(key: key, block: block)
            let count = min(16, body.count - offset)
            for i in 0..<count { result[offset + i] = body[offset + i] ^ mask[i] }
            offset += 16
            blockIndex += 1
        }
        return result
    }

    private func mac(counter: Int, plainFrame: [UInt8]) -> [UInt8] {
        guard let key = sessionKey else { return [0, 0, 0, 0] }
        let n = nonce(counter)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 0x59
        for i in 0..<n.count { block[1 + i] = n[i] }
        block[15] = UInt8((plainFrame.count - 3) & 0xFF)
        var state = Self.aesBlock(key: key, block: block)

        let header = Array(plainFrame[0..<3])
        var paddedHeader = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(16, header.count) { paddedHeader[i] = header[i] }
        state = Self.aesBlock(key: key, block: Self.xor(state, paddedHeader))

        var offset = 3
        while offset < plainFrame.count {
            let length = min(16, plainFrame.count - offset)
            var bodyBlock = [UInt8](repeating: 0, count: 16)
            for i in 0..<length { bodyBlock[i] = plainFrame[offset + i] }
            state = Self.aesBlock(key: key, block: Self.xor(state, bodyBlock))
            offset += 16
        }

        block[0] = 1
        block[15] = 0
        let mask = Self.aesBlock(key: key, block: block)
        var tag = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { tag[i] = state[i] ^ mask[i] }
        return tag
    }

    // MARK: 基础

    static func ascii(_ value: String) -> [UInt8] {
        var out: [UInt8] = []
        for scalar in value.unicodeScalars {
            out.append(scalar.value <= 0x7F ? UInt8(scalar.value) : 0x3F)
        }
        return out
    }

    static func sha1(_ data: [UInt8]) -> [UInt8] {
        let digest = Insecure.SHA1.hash(data: Data(data))
        return Array(digest)
    }

    static func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: a.count)
        for i in 0..<a.count { out[i] = a[i] ^ b[i] }
        return out
    }

    /// AES-128 ECB，无填充，单块 16 字节
    static func aesBlock(key: [UInt8], block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var outLength: size_t = 0
        let status: CCCryptorStatus = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { blockPtr in
                out.withUnsafeMutableBytes { outPtr in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil,
                            blockPtr.baseAddress, block.count,
                            outPtr.baseAddress, 16, &outLength)
                }
            }
        }
        precondition(status == kCCSuccess && outLength == 16, "AES-ECB failed status=\(status)")
        return out
    }
}

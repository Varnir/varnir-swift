import Crypto
import Foundation

/// The few primitives Varnir calls directly. Signing, key generation,
/// recovery phrases and canonical JSON are NOT here: they come from
/// Activeledger's own Swift SDK (see `Keys` and `Signing`). What is left is a
/// hash for the identity id, an HMAC for webhooks, and encodings.
enum Primitives {
    static func sha256(_ data: some DataProtocol) -> Data { Data(SHA256.hash(data: data)) }

    static func sha256Hex(_ text: String) -> String { hex(sha256(Data(text.utf8))) }

    static func hmacSHA256(key: some DataProtocol, message: some DataProtocol) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(key))))
    }

    /// A constant-time comparison, for MACs.
    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: Encodings

    static func hex(_ data: some Sequence<UInt8>) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Bare or `0x`-prefixed hex, either case. Nil for anything else.
    static func unhex(_ text: String) -> Data? {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        if body.hasPrefix("0x") || body.hasPrefix("0X") { body = body.dropFirst(2) }
        guard body.count % 2 == 0 else { return nil }
        var out = Data(capacity: body.count / 2)
        var index = body.startIndex
        while index < body.endIndex {
            let next = body.index(index, offsetBy: 2)
            guard let byte = UInt8(body[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

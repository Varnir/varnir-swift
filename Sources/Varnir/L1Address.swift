import Foundation

/// L1 destination validation, run by `VarnirClient.send` before anything is
/// looked up, signed or sent (core contract section 5.2).
///
/// One rule per address family, chosen by the NETWORK's registry family:
/// - `evm`: `0x` + 40 hex. A mixed-case address must carry a valid EIP-55
///   checksum; all-lower or all-upper carries none and is accepted.
/// - `tron`: a base58check T-address (21 bytes, version byte `0x41`).
/// - `bitcoin`: btc-core's rules for the network (`Bitcoin.decode`).
///
/// Any other family FAILS CLOSED: it is refused, naming the family. Pinned by `vectors/addresses.json`,
/// generated from the TypeScript reference. Keccak-256 (EIP-55 uses the
/// original Keccak padding, not NIST SHA-3, which swift-crypto does not offer)
/// is a hash function, written out here because no dependency has it.
public enum L1Address {
    private static let roundConstants: [UInt64] = [
        0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808a, 0x8000_0000_8000_8000,
        0x0000_0000_0000_808b, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009,
        0x0000_0000_0000_008a, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000a,
        0x0000_0000_8000_808b, 0x8000_0000_0000_008b, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003,
        0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800a, 0x8000_0000_8000_000a,
        0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
    ]
    private static let rotations: [[UInt64]] = [
        [0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14],
    ]

    private static func rol(_ x: UInt64, _ n: UInt64) -> UInt64 { n == 0 ? x : (x << n) | (x >> (64 - n)) }

    private static func keccakF(_ a: inout [[UInt64]]) {
        for rc in roundConstants {
            var c = [UInt64](repeating: 0, count: 5)
            for x in 0..<5 { c[x] = a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] }
            var d = [UInt64](repeating: 0, count: 5)
            for x in 0..<5 { d[x] = c[(x + 4) % 5] ^ rol(c[(x + 1) % 5], 1) }
            var b = [[UInt64]](repeating: [UInt64](repeating: 0, count: 5), count: 5)
            for x in 0..<5 {
                for y in 0..<5 { b[y][(2 * x + 3 * y) % 5] = rol(a[x][y] ^ d[x], rotations[x][y]) }
            }
            for x in 0..<5 {
                for y in 0..<5 { a[x][y] = b[x][y] ^ (~b[(x + 1) % 5][y] & b[(x + 2) % 5][y]) }
            }
            a[0][0] ^= rc
        }
    }

    /// Ethereum's Keccak-256 (original padding).
    public static func keccak256(_ data: [UInt8]) -> [UInt8] {
        let rate = 136
        var padded = data + [0x01]
        while padded.count % rate != 0 { padded.append(0) }
        padded[padded.count - 1] |= 0x80
        var state = [[UInt64]](repeating: [UInt64](repeating: 0, count: 5), count: 5)
        var offset = 0
        while offset < padded.count {
            for i in 0..<(rate / 8) {
                var lane: UInt64 = 0
                for k in (0..<8).reversed() { lane = (lane << 8) | UInt64(padded[offset + 8 * i + k]) }
                state[i % 5][i / 5] ^= lane
            }
            keccakF(&state)
            offset += rate
        }
        var out: [UInt8] = []
        for i in 0..<4 {
            let lane = state[i % 5][i / 5]
            for k in 0..<8 { out.append(UInt8((lane >> UInt64(8 * k)) & 0xff)) }
        }
        return out
    }

    private static func isEvmShape(_ address: String) -> Bool {
        let u = Array(address.utf8)
        guard u.count == 42, u[0] == 0x30, u[1] == 0x78 else { return false }
        return u[2...].allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) }
    }

    private static func evmChecksumOK(_ address: String) -> Bool {
        let body = String(address.dropFirst(2))
        if body == body.lowercased() || body == body.uppercased() { return true }
        let lower = Array(body.lowercased().utf8)
        let digest = keccak256(lower)
        var expected = ""
        for i in 0..<lower.count {
            let byte = digest[i / 2]
            let nibble = i % 2 == 0 ? byte >> 4 : byte & 0x0f
            let ch = String(UnicodeScalar(lower[i]))
            expected += nibble >= 8 ? ch.uppercased() : ch
        }
        return expected == body
    }

    private static func tronOK(_ address: String) -> Bool {
        guard let payload = try? Bitcoin.base58checkDecode(address) else { return false }
        return payload.count == 21 && payload[0] == 0x41 && address.count == 34
    }

    /// Why `address` is not a valid destination on `network` (any registry
    /// code or alias, enabled or not), or nil when it is. An unknown network
    /// is itself a problem.
    public static func problem(network: String, address: String) -> String? {
        guard let entry = Networks.registryEntry(network), let canonical = entry["canonical"].stringValue else {
            return "unknown chain \"\(network)\""
        }
        if address.isEmpty { return "the address is empty" }
        switch entry["family"].stringValue {
        case "evm":
            if !isEvmShape(address) {
                return "\(address) is not an EVM address (0x and 40 hex characters) for \(canonical)"
            }
            return evmChecksumOK(address) ? nil : "\(address) fails its EIP-55 checksum"
        case "tron":
            return tronOK(address)
                ? nil : "\(address) is not a valid Tron address (base58check, starts with T) for \(canonical)"
        case "bitcoin":
            do {
                _ = try Bitcoin.decode(network: canonical, address: address)
                return nil
            } catch {
                return "\(address) is not a valid Bitcoin address for \(canonical): \((error as? VarnirError)?.message ?? "\(error)")"
            }
        default:
            return "\(canonical) is in the '\(entry["family"].stringValue ?? "?")' address family, which has no destination rules; refusing rather than send unchecked"
        }
    }

    /// Whether `address` is a valid destination on `network`.
    public static func isValid(network: String, address: String) -> Bool { problem(network: network, address: address) == nil }

    /// Throws a `VarnirError` with `.validation` naming the problem; returns when valid.
    public static func assertValid(network: String, address: String) throws {
        if let problem = problem(network: network, address: address) { throw VarnirError.validation(problem) }
    }
}

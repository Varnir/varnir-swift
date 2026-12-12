import Foundation

/// A decoded Bitcoin address.
public struct BtcAddress: Equatable, Sendable {
    /// "p2pkh", "p2sh", "p2wpkh", "p2wsh" or "p2tr".
    public let type: String
    /// The hash or witness program the address commits to.
    public let hash: Data
    /// The canonical form (bech32 lower-case, base58 as given).
    public let address: String
}

/// Bitcoin address validation: bech32/bech32m and base58check.
///
/// A port of the btc-core package's `address.ts` (`decodeAddress` /
/// `normaliseBtcAddress`), pinned by `vectors/bitcoin.json`, which is generated
/// FROM btc-core. We pay P2PKH, P2SH, P2WPKH, P2WSH and P2TR; witness versions
/// 2-16 and v1 programs that are not 32 bytes are refused (fail closed), and so
/// is an address for another Bitcoin network.
public enum Bitcoin {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let base58 = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let generator: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
    private static let bech32Const: UInt32 = 1
    private static let bech32mConst: UInt32 = 0x2bc8_30a3

    /// btc-core's BTC_NETWORKS: code -> (hrp, p2pkh version, p2sh version).
    private static let networks: [String: (hrp: String, p2pkh: UInt8, p2sh: UInt8)] = [
        "btc": ("bc", 0x00, 0x05),
        "btc-testnet4": ("tb", 0x6f, 0xc4),
        "btc-signet": ("tb", 0x6f, 0xc4),
        "btc-regtest": ("bcrt", 0x6f, 0xc4),
    ]

    private static func polymod(_ values: [UInt32]) -> UInt32 {
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = ((chk & 0x1ff_ffff) << 5) ^ v
            for i in 0..<5 where (top >> UInt32(i)) & 1 == 1 { chk ^= generator[i] }
        }
        return chk
    }

    private static func hrpExpand(_ hrp: String) -> [UInt32] {
        let units = hrp.unicodeScalars.map { $0.value }
        return units.map { $0 >> 5 } + [0] + units.map { $0 & 31 }
    }

    private static func bech32Decode(_ s: String) throws -> (hrp: String, data: [UInt32], constant: UInt32) {
        let scalars = Array(s.unicodeScalars)
        if scalars.count > 90 { throw VarnirError.validation("Bech32 string too long") }
        var hasLower = false
        var hasUpper = false
        for c in scalars {
            if c.value < 33 || c.value > 126 { throw VarnirError.validation("Bech32 character out of range") }
            if c.value >= 97 && c.value <= 122 { hasLower = true }
            if c.value >= 65 && c.value <= 90 { hasUpper = true }
        }
        if hasLower && hasUpper { throw VarnirError.validation("Bech32 mixed case") }
        let lower = Array(s.lowercased())
        guard let pos = lower.lastIndex(of: "1"), pos >= 1 else {
            throw VarnirError.validation("Bech32 missing or empty human-readable part")
        }
        if pos + 7 > lower.count { throw VarnirError.validation("Bech32 checksum too short") }
        let hrp = String(lower[0..<pos])
        var data: [UInt32] = []
        for ch in lower[(pos + 1)...] {
            guard let d = charset.firstIndex(of: ch) else {
                throw VarnirError.validation("Bech32 invalid data character")
            }
            data.append(UInt32(d))
        }
        let check = polymod(hrpExpand(hrp) + data)
        if check != bech32Const && check != bech32mConst { throw VarnirError.validation("Bech32 invalid checksum") }
        return (hrp, Array(data.dropLast(6)), check)
    }

    private static func bits5to8(_ data: [UInt32]) throws -> [UInt8] {
        var acc: UInt32 = 0
        var bits: UInt32 = 0
        var out: [UInt8] = []
        for v in data {
            acc = (acc << 5) | v
            bits += 5
            while bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> bits) & 0xff))
            }
            acc &= (1 << bits) - 1
        }
        if bits >= 5 || acc != 0 { throw VarnirError.validation("Invalid padding") }
        return out
    }

    private static func decodeSegwit(_ expectedHrp: String, _ addr: String) throws -> (version: Int, program: [UInt8]) {
        let d = try bech32Decode(addr)
        if d.hrp != expectedHrp { throw VarnirError.validation("Wrong network prefix") }
        guard let first = d.data.first else { throw VarnirError.validation("Empty data section") }
        let version = Int(first)
        if version > 16 { throw VarnirError.validation("Invalid witness version") }
        let program = try bits5to8(Array(d.data.dropFirst()))
        if program.count < 2 || program.count > 40 { throw VarnirError.validation("Invalid program length") }
        if version == 0 && program.count != 20 && program.count != 32 {
            throw VarnirError.validation("Invalid program length for witness version 0")
        }
        if (version == 0) != (d.constant == bech32Const) {
            throw VarnirError.validation(version == 0 ? "Witness v0 must use bech32" : "Witness v1+ must use bech32m")
        }
        return (version, program)
    }

    /// base58check to its payload; throws a validation `VarnirError` otherwise.
    static func base58checkDecode(_ s: String) throws -> [UInt8] {
        // Base-256 big number, little-endian, built digit by digit.
        var num: [UInt8] = []
        for ch in s {
            guard let d = base58.firstIndex(of: ch) else { throw VarnirError.validation("Invalid base58 character") }
            var carry = d
            for i in 0..<num.count {
                carry += Int(num[i]) * 58
                num[i] = UInt8(carry & 0xff)
                carry >>= 8
            }
            while carry > 0 {
                num.append(UInt8(carry & 0xff))
                carry >>= 8
            }
        }
        let zeros = s.prefix { $0 == "1" }.count
        let raw = [UInt8](repeating: 0, count: zeros) + num.reversed()
        if raw.count < 5 { throw VarnirError.validation("base58check too short") }
        let payload = Array(raw.dropLast(4))
        let check = Array(raw.suffix(4))
        let digest = Primitives.sha256(Primitives.sha256(Data(payload)))
        if Array(digest.prefix(4)) != check { throw VarnirError.validation("Invalid base58check checksum") }
        return payload
    }

    /// Decodes an address for one network ("btc", "btc-testnet4", "btc-signet" or
    /// "btc-regtest"). Throws a `VarnirError` with `.validation` on anything
    /// malformed, on an address for another network, and on witness versions
    /// we refuse to pay.
    public static func decode(network: String, address: String) throws -> BtcAddress {
        guard let params = networks[network] else {
            throw VarnirError.validation("Unknown Bitcoin network: \(network)")
        }
        if address.isEmpty { throw VarnirError.validation("Empty address") }
        if address.trimmingCharacters(in: .whitespacesAndNewlines) != address {
            throw VarnirError.validation("Address has surrounding whitespace")
        }
        if address.lowercased().hasPrefix(params.hrp + "1") {
            let (version, program) = try decodeSegwit(params.hrp, address)
            let canonical = address.lowercased()
            if version == 0 {
                return BtcAddress(type: program.count == 20 ? "p2wpkh" : "p2wsh", hash: Data(program), address: canonical)
            }
            if version == 1 && program.count == 32 {
                return BtcAddress(type: "p2tr", hash: Data(program), address: canonical)
            }
            throw VarnirError.validation("Unsupported witness version \(version)")
        }
        let payload: [UInt8]
        do {
            payload = try base58checkDecode(address)
        } catch {
            throw VarnirError.validation("Not a valid Bitcoin address for this network")
        }
        if payload.count != 21 { throw VarnirError.validation("Invalid base58 address length") }
        let hash = Data(payload.dropFirst())
        if payload[0] == params.p2pkh { return BtcAddress(type: "p2pkh", hash: hash, address: address) }
        if payload[0] == params.p2sh { return BtcAddress(type: "p2sh", hash: hash, address: address) }
        throw VarnirError.validation("Address is for a different network")
    }

    /// The canonical form of a valid address; throws exactly when `decode` does.
    public static func normalise(network: String, address: String) throws -> String {
        try decode(network: network, address: address).address
    }

    /// Whether `decode` accepts the address.
    public static func isValid(network: String, address: String) -> Bool {
        (try? decode(network: network, address: address)) != nil
    }
}

extension Networks {
    /// ANY registry network, enabled or not, by canonical code, ledger code or
    /// alias (case-insensitive): its decoded entry, or nil when not carried.
    static func registryEntry(_ nameOrCode: String) -> JSONValue? {
        guard let doc = try? JSONValue.parse(registryJSON), let networks = doc["networks"].arrayValue else {
            return nil
        }
        let want = nameOrCode.trimmingCharacters(in: .whitespaces).lowercased()
        for n in networks {
            var names = [n["canonical"].stringValue, n["ledger"].stringValue]
            names += (n["aliases"].arrayValue ?? []).map { $0.stringValue }
            if names.contains(where: { $0?.lowercased() == want }) { return n }
        }
        return nil
    }

    /// The family of ANY registry network, enabled or not: "evm", "tron",
    /// "solana" or "bitcoin"; nil for a code the registry does not carry.
    /// Unlike `chainConfig` it reads the whole registry, so a disabled network
    /// such as "btc-testnet4" still answers.
    public static func family(_ nameOrCode: String) -> String? {
        registryEntry(nameOrCode)?["family"].stringValue
    }
}

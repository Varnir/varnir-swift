import Foundation

/// One network Varnir settles on, as the ledger names it.
public struct Chain: Equatable, Hashable, Sendable {
    /// The short name a caller passes: "niles", "sep", "tbnb".
    public let alias: String
    /// What the ledger and the contracts use. Case is significant and NOT
    /// uniform - "TRX-NILE" is upper, "tBNB" is mixed - so it is stored
    /// rather than derived from the alias.
    public let ledgerCode: String
    public let nativeDecimals: Int
    /// Display only.
    public let nativeSymbol: String
    /// The pregenerated-wallet pool this chain claims from. The KEY FAMILY,
    /// not the chain: every EVM chain shares the one "eth" pool, because one
    /// secp256k1 key gives the same address on all of them.
    public let poolSymbol: String
    /// Held back from a native-asset send so the resulting L1 transaction can
    /// pay for itself, in smallest units.
    public let nativeSendGasReserve: String

    public init(
        alias: String, ledgerCode: String, nativeDecimals: Int, nativeSymbol: String, poolSymbol: String,
        nativeSendGasReserve: String
    ) {
        self.alias = alias
        self.ledgerCode = ledgerCode
        self.nativeDecimals = nativeDecimals
        self.nativeSymbol = nativeSymbol
        self.poolSymbol = poolSymbol
        self.nativeSendGasReserve = nativeSendGasReserve
    }
}

public enum Networks {
    /// The network registry, copied in from `@varnir/network-codes` by
    /// `copy-vectors.sh` (the same bytes as
    /// `Tests/VarnirTests/vectors/networks.json`; a test checks they
    /// have not drifted).
    public static let registryJSON: String = {
        guard let url = Bundle.module.url(forResource: "networks", withExtension: "json"),
            let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8)
        else {
            preconditionFailure("Varnir: the bundled networks.json is missing")
        }
        return text
    }()

    /// The chain table, read once from the bundled registry rather than
    /// written out by hand, and gated by the shared golden vectors - which is
    /// what stops this drifting into another spelling of the same table.
    public static let chains: [Chain] = {
        do {
            return try chainsFromRegistry(registryJSON)
        } catch {
            preconditionFailure("Varnir: the bundled networks.json is unreadable: \(error)")
        }
    }()

    /// Builds the chain table from a networks.json document: every enabled
    /// TESTNET entry with a pregen pool, in registry order - the reference's
    /// own rule (generate.ts). An enabled production entry is not a chain
    /// this SDK can settle on yet.
    public static func chainsFromRegistry(_ json: String) throws -> [Chain] {
        let doc = try JSONValue.parse(json)
        guard let networks = doc["networks"].arrayValue else {
            throw VarnirError.validation("networks.json carries no networks list")
        }
        return networks.compactMap { network -> Chain? in
            guard network["enabled"].boolValue == true, network["environment"].stringValue == "testnet",
                let pool = network["pool"]["symbol"].stringValue,
                let canonical = network["canonical"].stringValue, let ledger = network["ledger"].stringValue,
                let decimals = network["nativeDecimals"].intValue
            else { return nil }
            return Chain(
                alias: canonical, ledgerCode: ledger, nativeDecimals: Int(decimals),
                nativeSymbol: network["nativeSymbol"].stringValue ?? "", poolSymbol: pool,
                nativeSendGasReserve: network["nativeGasReserve"].stringValue ?? "0")
        }
    }

    /// The chain for an alias or a ledger code, either case.
    public static func chainConfig(_ nameOrCode: String) -> Chain? {
        let key = nameOrCode.trimmingCharacters(in: .whitespaces)
        return chains.first {
            $0.alias.caseInsensitiveCompare(key) == .orderedSame
                || $0.ledgerCode.caseInsensitiveCompare(key) == .orderedSame
        }
    }

    /// Maps an alias or a ledger code to the ledger's own spelling.
    ///
    /// An unknown value is UPPER-CASED and returned rather than rejected,
    /// matching every other Varnir SDK: a network the table has not learned
    /// yet should reach the ledger and be refused there, by the component
    /// that actually knows what exists, rather than blocked here by a stale
    /// table.
    public static func toLedgerCode(_ nameOrCode: String) -> String {
        chainConfig(nameOrCode)?.ledgerCode ?? nameOrCode.trimmingCharacters(in: .whitespaces).uppercased()
    }
}

/// The partition a chain's own coin lives under, as opposed to a token.
public let nativeTokenKey = "#native"

/// An L1 contract address as the registry and the L2 partition key store it:
/// lowercase, with no `0x` (EVM) or `41` (Tron hex) prefix.
///
/// Mirrors minigate's own normalisation. If the two ever disagreed, every
/// deposit of that token would miss its registry entry in silence.
public func normaliseTokenAddress(_ address: String) -> String {
    let lowered = address.trimmingCharacters(in: .whitespaces).lowercased()
    if lowered.hasPrefix("0x") { return String(lowered.dropFirst(2)) }
    if lowered.count == 42 && lowered.hasPrefix("41") { return String(lowered.dropFirst(2)) }
    return lowered
}

/// A caller's token address as the registry keys it on `network`. The registry
/// keys a Tron token by its hex address without the `41` prefix, not base58,
/// so on a Tron network a `T…` address is decoded (base58check, 21 bytes,
/// version 0x41) to that form; a bad checksum or version is a validation
/// error. A Tron address on any other network is refused too, never decoded.
/// Both refusals come before any registry read and before anything is signed.
/// Every other spelling goes through `normaliseTokenAddress` unchanged, so EVM
/// handling is as before.
func registryTokenKey(network: String, token: String) throws -> String {
    let text = token.trimmingCharacters(in: .whitespacesAndNewlines)
    let base58 = text.hasPrefix("T") && text.allSatisfy { base58Alphabet.contains($0) }
    let family = Networks.family(network)
    if family == "tron" && base58 {
        guard let payload = try? Bitcoin.base58checkDecode(text), payload.count == 21, payload[0] == 0x41 else {
            throw VarnirError.validation("\(token) is not a valid Tron address.")
        }
        return Primitives.hex(payload.dropFirst())
    }
    if family != "tron" && base58 && text.count == 34 {
        let alias = Networks.registryEntry(network)?["canonical"].stringValue ?? network
        throw VarnirError.validation("\(token): a Tron address is not a token on \(alias).")
    }
    return normaliseTokenAddress(token)
}

private let base58Alphabet = Set("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")

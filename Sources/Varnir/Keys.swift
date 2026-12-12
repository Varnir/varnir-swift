@_exported import enum Activeledger.KeyType
import Activeledger
import ActiveledgerFalcon
import Foundation

/// A key pair in Varnir's own string encoding - the strings
/// `VarnirClient.Options.privateKey` takes and the ledger stores.
///
/// A secp256k1 key is plain `0x`-hex on both sides. A post-quantum key is
/// tagged with its type so the type travels with the key:
///
///     private  <type>:<base64 secretKey>:<base64 publicKey>
///     public   <type>:<base64 publicKey>
///
/// BOTH halves ride in the private string because a post-quantum public key
/// is not cheaply re-derivable from its secret the way a secp256k1 one is -
/// so a client can be rebuilt from the private string alone. The encoding is
/// the reference's (the TypeScript SDK's `src/pq-keys.ts`), so a key string
/// moves between every Varnir SDK unchanged. The halves themselves are
/// exactly what Activeledger's SDK generates and signs with.
public struct KeyPair: Equatable, Sendable {
    public let type: KeyType
    /// What you keep, and the only thing that can ever sign for the identity
    /// it mints. Nothing can hand it back later.
    public let privateKey: String
    public let publicKey: String

    public init(type: KeyType, privateKey: String, publicKey: String) {
        self.type = type
        self.privateKey = privateKey
        self.publicKey = publicKey
    }
}

/// Registers the Falcon-512 add-on once, lazily and thread-safely, before
/// any key operation. Varnir signs with Falcon by default, so needing a
/// startup call the caller could forget would make the default fail.
private let falconRegistered: Void = ActiveledgerFalcon.enable()

public enum Keys {
    /// The key types Varnir signs with. Activeledger also knows legacy RSA,
    /// which no Varnir identity uses.
    public static let supportedTypes: [KeyType] = [.falcon512, .mlDsa65, .secp256k1]

    /// The key type a Varnir key string encodes. Post-quantum keys are tagged
    /// `<type>:...`; anything without a known tag is secp256k1 by definition,
    /// which keeps every pre-existing `0x`-hex key resolving correctly.
    /// Works on a private or a public key string.
    public static func keyType(of key: String) -> KeyType {
        for type in [KeyType.falcon512, .mlDsa65] where key.hasPrefix("\(type.wire):") {
            return type
        }
        return .secp256k1
    }

    /// The ledger `$i`-input form of a public key: the untagged value the
    /// node stores in `meta.authorities[].public` (and hashes to name the
    /// identity stream), plus its type for the sibling `type` field. Accepts
    /// a tagged private key, a tagged public key, or a plain secp256k1 key,
    /// which comes back unchanged.
    public static func onWirePublicKey(_ key: String) throws -> (type: KeyType, publicKey: String) {
        let type = keyType(of: key)
        if type == .secp256k1 { return (type, key) }
        let parts = key.dropFirst(type.wire.count + 1).split(separator: ":", omittingEmptySubsequences: false)
        // Private: "<type>:<sk>:<pk>" -> parts[1]. Public: "<type>:<pk>" -> parts[0].
        let publicKey = parts.count >= 2 ? String(parts[1]) : String(parts[0])
        guard !publicKey.isEmpty else {
            throw VarnirError.validation(
                "a \(type.wire) key string is missing its public half: expected "
                    + "'\(type.wire):<base64 publicKey>' or '\(type.wire):<base64 secretKey>:<base64 publicKey>'")
        }
        return (type, publicKey)
    }

    /// Derives an identity stream id from a public key:
    /// `sha256(onWirePublicKey + "identity")`, as lowercase hex.
    ///
    /// A VARNIR contract, not an Activeledger default - Activeledger
    /// deliberately fixes no public-key-to-identity map, which is why this
    /// lives here rather than upstream. No network call: an identity is
    /// computable offline, which is what lets a caller check an authority
    /// against a stream id without a round trip.
    public static func computeIdentity(_ publicKey: String) throws -> String {
        let (_, onWire) = try onWirePublicKey(publicKey)
        return Primitives.sha256Hex(onWire + "identity")
    }

    /// The public key for a private key, in Varnir's encoding: compressed
    /// `0x`-hex for secp256k1, tagged `<type>:<base64>` for post-quantum
    /// (read out of the private string, which carries it).
    public static func publicKey(forPrivateKey privateKey: String) throws -> String {
        let type = keyType(of: privateKey)
        if type == .secp256k1 {
            let scalar = try secpScalar(privateKey)
            let (publicKey, _) = try upstream("that secp256k1 private key is not usable") {
                try Secp256k1.keyPair(fromScalar: scalar, compressed: true)
            }
            return Secp256k1.toHex(publicKey)
        }
        let (secret, publicKey) = try postQuantumHalves(privateKey, type: type)
        // Checked, not assumed: a string whose halves belong to two different
        // keys would sign as one identity and name another. Upstream cannot
        // derive a post-quantum public key from its secret, so the check is
        // a signature made with one half and verified with the other.
        let probe = "varnir key check"
        let provider = DefaultCryptoProvider()
        let holds = (try? provider.sign(probe, privateKey: secret, type: type)).map {
            provider.verify(probe, signature: $0, publicKey: publicKey, type: type)
        }
        guard holds == true else {
            throw VarnirError.validation(
                "that \(type.wire) private key does not hold together: its public half is not the "
                    + "public key of its secret half, or a half is not valid base64 of the right length")
        }
        return "\(type.wire):\(publicKey)"
    }

    /// Compares two public keys as the ledger stores them.
    ///
    /// Varnir carries two encodings. secp256k1 is hex - case-insensitive,
    /// sometimes `0x`-prefixed. A post-quantum key is base64, which is
    /// CASE-SENSITIVE: case-folding one to "normalise" it corrupts it. So:
    /// exact first, which is always correct, and case-insensitive only when
    /// BOTH sides are unambiguously hex. The reference's `samePublicKey`.
    public static func samePublicKey(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespaces)
        let y = b.trimmingCharacters(in: .whitespaces)
        if x.isEmpty || y.isEmpty { return false }
        if x == y { return true }
        func strip(_ value: String) -> Substring {
            value.hasPrefix("0x") || value.hasPrefix("0X") ? value.dropFirst(2) : Substring(value)
        }
        let hx = strip(x)
        let hy = strip(y)
        let isHex = { (s: Substring) in !s.isEmpty && s.allSatisfy(\.isHexDigit) }
        guard isHex(hx), isHex(hy) else { return false }
        return hx.lowercased() == hy.lowercased()
    }

    // MARK: Generation

    /// A fresh key pair, generated by Activeledger's SDK.
    ///
    /// Defaults to Falcon-512, as the TypeScript reference and Varnir's
    /// wallet do. Pass `.mlDsa65` or `.secp256k1` for the others.
    public static func generateKey(_ type: KeyType = .falcon512) throws -> KeyPair {
        try requireVarnirType(type, "generateKey")
        let material = try upstream("generateKey") {
            try DefaultCryptoProvider().generate(type: type, compressed: true)
        }
        return keyPair(type, material)
    }

    // MARK: Recovery phrases

    /// A new 12-word BIP-39 recovery phrase (128 bits of entropy), from
    /// Activeledger's SDK. Keep it; any key type can be recovered from it
    /// with `deriveKeyPair(fromPhrase:)`.
    public static func generateRecoveryPhrase() -> String {
        // Throws only for an entropy size other than 128-256 bits.
        try! Recovery.generateMnemonic(strength: 128)
    }

    /// Whether a phrase is a valid 12-24 word BIP-39 phrase - wordlist AND
    /// checksum - after the reference's normalisation (trim, lowercase,
    /// collapse whitespace).
    public static func isValidRecoveryPhrase(_ phrase: String) -> Bool {
        (try? Recovery.validate(normaliseForVarnir(phrase))) != nil
    }

    /// The key pair a BIP-39 recovery phrase derives, recovered by
    /// Activeledger's SDK - so byte-for-byte what every Activeledger SDK
    /// derives from it: the BIP-39 seed, then HKDF-SHA512 with a per-type
    /// info string for the post-quantum types, and the BIP-32 master key for
    /// secp256k1.
    ///
    /// The checksum is verified, not just the wordlist. A mistyped phrase
    /// that is not checked does not fail: it derives a perfectly valid key
    /// for an identity nobody owns, and the only symptom is the ledger not
    /// recognising it.
    ///
    /// A secp256k1 phrase is first normalised as `@varnir/signing` does
    /// (trim, lowercase, collapse whitespace); a post-quantum one is used as
    /// given, as upstream's `restoreBip39Key` is. An identity created before
    /// `@varnir/signing` dropped its extra `m/44'/1'/0'/0/0` step derives
    /// DIFFERENTLY now - same twelve words, different identity, nothing
    /// raised. A private key is unaffected; only a words-only backup from
    /// then is.
    public static func deriveKeyPair(fromPhrase phrase: String, type: KeyType = .falcon512) throws -> KeyPair {
        try requireVarnirType(type, "deriveKeyPair(fromPhrase:)")
        var words = phrase
        if type == .secp256k1 {
            words = normaliseForVarnir(phrase)
            guard isValidRecoveryPhrase(words) else {
                throw VarnirError.validation("That recovery phrase is not valid.")
            }
        }
        let key = try upstream("could not recover a key from that phrase") {
            // Compressed, as the ledger stores it: the uncompressed point is
            // the same key and a DIFFERENT identity.
            try KeyHandler().restoreBip39Key("varnir", phrase: words, type: type, compressed: true)
        }
        return keyPair(type, key.key)
    }

    // MARK: Internals

    /// Refuses legacy RSA, which Activeledger knows and Varnir never uses.
    static func requireVarnirType(_ type: KeyType, _ place: String) throws {
        _ = falconRegistered
        guard supportedTypes.contains(type) else {
            throw VarnirError.validation(
                "\(place): \(type.wire) is not a Varnir key type - use falcon-512, ml-dsa-65 or secp256k1")
        }
    }

    static func keyPair(_ type: KeyType, _ material: KeyMaterial) -> KeyPair {
        if type == .secp256k1 {
            return KeyPair(type: type, privateKey: material.privateKey, publicKey: material.publicKey)
        }
        return KeyPair(
            type: type, privateKey: "\(type.wire):\(material.privateKey):\(material.publicKey)",
            publicKey: "\(type.wire):\(material.publicKey)")
    }

    /// Splits `<type>:<b64 sk>:<b64 pk>`.
    static func postQuantumHalves(_ privateKey: String, type: KeyType) throws -> (secret: String, publicKey: String) {
        _ = falconRegistered
        let parts = privateKey.dropFirst(type.wire.count + 1).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw VarnirError.validation(
                "a \(type.wire) private key must be encoded '\(type.wire):<base64 secretKey>:<base64 publicKey>' "
                    + "- got a value carrying only one half, which may be a public key or an older encoding")
        }
        return (String(parts[0]), String(parts[1]))
    }

    /// A secp256k1 private key's 32-byte scalar, from bare or `0x` hex in
    /// either case.
    static func secpScalar(_ privateKey: String) throws -> [UInt8] {
        guard let bytes = Primitives.unhex(privateKey) else {
            throw VarnirError.validation("a secp256k1 private key must be hex")
        }
        return [UInt8](bytes)
    }

    /// The reference's `normalizeRecoveryPhrase`.
    static func normaliseForVarnir(_ phrase: String) -> String {
        phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Runs an upstream call, reporting its refusal as a VALIDATION error.
    static func upstream<T>(_ what: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ActiveledgerError {
            throw VarnirError.validation("\(what): \(error.message)")
        }
    }
}

extension ActiveledgerError {
    /// The message without upstream's type-name prefix.
    var message: String {
        switch self {
        case .invalidArgument(let m), .keyTypeUnavailable(let m), .onboard(let m), .ledger(let m): return m
        case .http(let code, let body): return "HTTP \(code): \(body)"
        }
    }
}

import Activeledger
import Foundation

/// Signing and verification with a Varnir key string. This SDK implements no
/// signing: it reads the key's own tag and hands the work to Activeledger's
/// SDK, whose signatures the nodes verify.
public enum Signing {
    /// Signs a message with a Varnir private key, returning a base64
    /// signature - the form the ledger verifies and `$sigs` carries.
    ///
    /// The message is the exact text to sign, normally a transaction's
    /// `canonicalString`. Serialise ONCE and sign THOSE bytes. The key's own
    /// tag picks the algorithm; a caller never chooses one.
    ///
    /// secp256k1 is RFC 6979 deterministic, so its signatures are
    /// byte-identical to every other Varnir SDK's. Post-quantum signing is
    /// hedged: two signatures over one message differ, and both verify.
    public static func signPayload(_ message: String, privateKey: String) throws -> String {
        let type = Keys.keyType(of: privateKey)
        try Keys.requireVarnirType(type, "signPayload")
        let key: String
        if type == .secp256k1 {
            key = Secp256k1.toHex(try Keys.secpScalar(privateKey))
        } else {
            key = try Keys.postQuantumHalves(privateKey, type: type).secret
        }
        return try Keys.upstream("could not sign") {
            try DefaultCryptoProvider().sign(message, privateKey: key, type: type)
        }
    }

    /// Signs a JSON value: its canonical serialisation, signed once.
    public static func signPayload(_ payload: JSONValue, privateKey: String) throws -> String {
        try signPayload(payload.canonicalString, privateKey: privateKey)
    }

    /// Verifies a base64 signature against a Varnir public key.
    ///
    /// Returns false, never throws: a failure is never a valid auth result,
    /// and an exception on an auth path tends to surface as a 500 rather than
    /// a clean rejection. PERMISSIVE ABOUT HIGH-S for secp256k1, as the
    /// ledger (which verifies through OpenSSL) and upstream are.
    public static func verifyPayload(_ message: String, signature: String, publicKey: String) -> Bool {
        guard let (type, onWire) = try? Keys.onWirePublicKey(publicKey),
            (try? Keys.requireVarnirType(type, "verifyPayload")) != nil
        else { return false }
        var key = onWire
        if type == .secp256k1 {
            guard let bytes = Primitives.unhex(onWire) else { return false }
            key = Secp256k1.toHex([UInt8](bytes))
        }
        return DefaultCryptoProvider().verify(message, signature: signature, publicKey: key, type: type)
    }

    public static func verifyPayload(_ payload: JSONValue, signature: String, publicKey: String) -> Bool {
        guard let message = try? payload.canonicalString else { return false }
        return verifyPayload(message, signature: signature, publicKey: publicKey)
    }
}

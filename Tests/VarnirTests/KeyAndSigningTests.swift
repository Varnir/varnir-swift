import Foundation
import XCTest

import Activeledger
@testable import Varnir

/// Keys, phrases and signatures, checked against values produced by the
/// reference's OWN libraries (`@noble/post-quantum`, `@activeledger/sdk-web`,
/// `bip39`, `@scure/bip32`) - see `fixtures/generate.mjs` - never against
/// this SDK itself.
final class KeyAndSigningTests: XCTestCase {
    let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    let checksumTypo =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon"

    // MARK: ML-DSA-65 against @noble/post-quantum

    /// Upstream generates, from a seed, the key pair noble generates, and a
    /// Varnir key string built from noble's halves is accepted as holding
    /// together.
    func testMlDsaKeyGenerationMatchesNoble() throws {
        let v = try fixture("mldsa-vector.json")
        let seed = try XCTUnwrap(Data(base64Encoded: v["seed"].stringValue!))
        let material = try DefaultCryptoProvider().generateFromSeed([UInt8](seed), type: .mlDsa65, compressed: true)
        XCTAssertEqual(material.publicKey, v["pk"].stringValue, "public key from the same seed")
        XCTAssertEqual(material.privateKey, v["sk"].stringValue, "expanded secret key from the same seed")
        let privateKey = "ml-dsa-65:\(v["sk"].stringValue!):\(v["pk"].stringValue!)"
        XCTAssertEqual(try Keys.publicKey(forPrivateKey: privateKey), "ml-dsa-65:\(v["pk"].stringValue!)")
    }

    /// Noble's signatures verify here, and this SDK's verify under noble's
    /// key. Hedged signing means the bytes differ each time, so a signature
    /// is checked by verifying it, never by comparing it.
    func testMlDsaSignaturesInteroperateWithNoble() throws {
        let v = try fixture("mldsa-vector.json")
        let publicKey = "ml-dsa-65:\(v["pk"].stringValue!)"
        let privateKey = "ml-dsa-65:\(v["sk"].stringValue!):\(v["pk"].stringValue!)"
        let message = v["msg"].stringValue!
        for name in ["sig", "detSig"] {
            let signature = v[name].stringValue!
            XCTAssertTrue(Signing.verifyPayload(message, signature: signature, publicKey: publicKey), name)
            XCTAssertFalse(
                Signing.verifyPayload(#"{"a":2}"#, signature: signature, publicKey: publicKey),
                "\(name) over a different message")
        }
        let ours = try Signing.signPayload(message, privateKey: privateKey)
        let again = try Signing.signPayload(message, privateKey: privateKey)
        XCTAssertNotEqual(ours, again, "signing is hedged: two signatures over the same message differ")
        XCTAssertTrue(Signing.verifyPayload(message, signature: ours, publicKey: publicKey))
        XCTAssertEqual(Data(base64Encoded: ours)?.count, 3309)
    }

    // MARK: Phrases against @activeledger/sdk-web and bip39 + @scure/bip32

    func testPhrasesDeriveTheKeysTheReferenceLibrariesDerive() throws {
        let cases = try XCTUnwrap(try fixture("phrase-vectors.json").arrayValue)
        XCTAssertEqual(cases.count, 3)
        for c in cases {
            let phrase = c["phrase"].stringValue!
            let mlDsa = try Keys.deriveKeyPair(fromPhrase: phrase, type: .mlDsa65)
            XCTAssertEqual(mlDsa.privateKey, c["mlDsa65"]["privateKey"].stringValue, phrase)
            XCTAssertEqual(mlDsa.publicKey, c["mlDsa65"]["publicKey"].stringValue, phrase)
            let secp = try Keys.deriveKeyPair(fromPhrase: phrase, type: .secp256k1)
            XCTAssertEqual(secp.privateKey, c["secp256k1"]["privateKey"].stringValue, phrase)
            XCTAssertEqual(secp.publicKey, c["secp256k1"]["publicKey"].stringValue, phrase)
        }
    }

    /// The pins every other Varnir SDK carries for the same phrase.
    func testAPhraseDerivesTheKeysEverySDKPins() throws {
        let mlDsa = try Keys.deriveKeyPair(fromPhrase: phrase, type: .mlDsa65)
        func fromSeed(_ hex: String) throws -> String {
            let seed = [UInt8](Primitives.unhex(hex)!)
            return "ml-dsa-65:" + (try DefaultCryptoProvider().generateFromSeed(seed, type: .mlDsa65, compressed: true)).publicKey
        }
        XCTAssertEqual(mlDsa.publicKey, try fromSeed("7db7d85d62ef7ba64259174ee791626db05d53de7aaed04e4a462a6a0950d0a6"))
        // The legacy m/44'/1'/0'/0/0 seed is NOT what a phrase derives now.
        XCTAssertNotEqual(mlDsa.publicKey, try fromSeed("bd49c16faf003a9bee0b9f7c4dba699f6d95b2d5705c08952d097a5dfee8ccc0"))

        let secp = try Keys.deriveKeyPair(fromPhrase: phrase, type: .secp256k1)
        XCTAssertEqual(secp.privateKey, "0x1837c1be8e2995ec11cda2b066151be2cfb48adf9e47b151d46adab3a21cdf67")
        XCTAssertEqual(secp.publicKey, "0x03d902f35f560e0470c63313c7369168d9d7df2d49bf295fd9fb7cb109ccee0494")
        XCTAssertEqual(try Keys.computeIdentity(secp.publicKey), "e2fdb1930d5d880ba71c26049004762ea4e49856b2e43e50ebb9b4b49640098f")
        XCTAssertEqual(try Keys.deriveKeyPair(fromPhrase: phrase, type: .mlDsa65).privateKey, mlDsa.privateKey, "deterministic")
        let falcon = try Keys.deriveKeyPair(fromPhrase: phrase)
        XCTAssertEqual(falcon.type, .falcon512, "falcon-512 is the default, as in the reference")
        XCTAssertEqual(try Keys.deriveKeyPair(fromPhrase: phrase).privateKey, falcon.privateKey, "deterministic")
    }

    /// A mistyped phrase that is not checked derives a valid key for an
    /// identity nobody owns.
    func testAPhraseThatFailsItsChecksumIsRefused() {
        for type in [KeyType.falcon512, .mlDsa65, .secp256k1] {
            XCTAssertThrowsError(try Keys.deriveKeyPair(fromPhrase: checksumTypo, type: type), "\(type)")
            XCTAssertThrowsError(try Keys.deriveKeyPair(fromPhrase: "not twelve words", type: type), "\(type)")
        }
        XCTAssertFalse(Keys.isValidRecoveryPhrase(checksumTypo))
        XCTAssertTrue(Keys.isValidRecoveryPhrase("  ABANDON abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about "))
    }

    func testAGeneratedPhraseIsValidAndRecovers() throws {
        let generated = Keys.generateRecoveryPhrase()
        XCTAssertEqual(generated.split(separator: " ").count, 12)
        XCTAssertTrue(Keys.isValidRecoveryPhrase(generated))
        XCTAssertEqual(try Keys.deriveKeyPair(fromPhrase: generated), try Keys.deriveKeyPair(fromPhrase: generated))
    }

    // MARK: Generation and signing

    func testGeneratedKeysAreInVarnirsOwnEncodingAndSignForTheirIdentity() throws {
        let falcon = try Keys.generateKey()
        XCTAssertEqual(falcon.type, .falcon512, "falcon-512 is the default, as in the reference")
        let mlDsa = try Keys.generateKey(.mlDsa65)
        for pair in [falcon, mlDsa] {
            XCTAssertEqual(Keys.keyType(of: pair.privateKey), pair.type)
            XCTAssertEqual(Keys.keyType(of: pair.publicKey), pair.type)
            XCTAssertEqual(try Keys.onWirePublicKey(pair.privateKey).publicKey, try Keys.onWirePublicKey(pair.publicKey).publicKey)
            XCTAssertEqual(try Keys.publicKey(forPrivateKey: pair.privateKey), pair.publicKey)
        }

        let secp = try Keys.generateKey(.secp256k1)
        XCTAssertTrue(secp.privateKey.hasPrefix("0x"))
        XCTAssertEqual(secp.publicKey.count, 68)
        XCTAssertEqual(try Keys.publicKey(forPrivateKey: secp.privateKey), secp.publicKey)

        for pair in [falcon, mlDsa, secp] {
            XCTAssertEqual(try Keys.computeIdentity(pair.publicKey).count, 64)
            let signature = try Signing.signPayload(#"{"$tx":1}"#, privateKey: pair.privateKey)
            XCTAssertTrue(Signing.verifyPayload(#"{"$tx":1}"#, signature: signature, publicKey: pair.publicKey))
            XCTAssertFalse(Signing.verifyPayload(#"{"$tx":2}"#, signature: signature, publicKey: pair.publicKey))
        }
        XCTAssertNotEqual(try Keys.generateKey().publicKey, try Keys.generateKey().publicKey)
    }

    /// Falcon-512, the wallet's default, works end to end with no setup
    /// call: a client builds from a Falcon key and signs for its identity.
    func testFalconWorksWithoutASetupCall() throws {
        let key = try Keys.generateKey(.falcon512)
        let identity = try Keys.computeIdentity(key.publicKey)
        var options = VarnirClient.Options(identity: identity, privateKey: key.privateKey)
        options.gateways = ["http://g.invalid"]
        let client = try VarnirClient(options)
        XCTAssertEqual(client.publicKey, key.publicKey)
    }

    /// Activeledger also knows legacy RSA, which no Varnir identity uses.
    func testRsaIsRefusedByName() {
        XCTAssertThrowsError(try Keys.generateKey(.rsa)) { error in
            XCTAssertTrue((error as? VarnirError)?.message.contains("rsa is not a Varnir key type") == true, "\(error)")
        }
        XCTAssertFalse(Signing.verifyPayload("{}", signature: "AAAA", publicKey: "falcon-512:cHVibGlj"))
    }

    /// A malformed signature is false, never a crash on the auth path; a
    /// high-S secp256k1 signature is ACCEPTED, as the ledger accepts it.
    func testVerificationIsPermissiveAboutHighSAndSafeOnGarbage() throws {
        let pair = try Keys.generateKey(.secp256k1)
        XCTAssertFalse(Signing.verifyPayload("{}", signature: "not-base64-!!", publicKey: pair.publicKey))
        XCTAssertFalse(Signing.verifyPayload("{}", signature: "", publicKey: pair.publicKey))

        let lowS = try XCTUnwrap(Data(base64Encoded: try Signing.signPayload("{}", privateKey: pair.privateKey)))
        let highS = try XCTUnwrap(flipS(lowS))
        XCTAssertNotEqual(highS, lowS)
        XCTAssertTrue(Signing.verifyPayload("{}", signature: highS.base64EncodedString(), publicKey: pair.publicKey))
    }

    /// A key string whose two halves belong to different keys would sign as
    /// one identity and name another.
    func testAMismatchedPostQuantumKeyIsRefused() throws {
        for type in [KeyType.falcon512, .mlDsa65] {
            let a = try Keys.generateKey(type)
            let b = try Keys.generateKey(type)
            let secret = a.privateKey.split(separator: ":")[1]
            let spliced = "\(type.wire):\(secret):\(try Keys.onWirePublicKey(b.publicKey).publicKey)"
            XCTAssertThrowsError(try Keys.publicKey(forPrivateKey: spliced), type.wire)
        }
    }

    /// Base64 is case-sensitive, so two post-quantum keys are never folded;
    /// hex is compared case-insensitively.
    func testSamePublicKeyFoldsHexButNotBase64() {
        XCTAssertTrue(Keys.samePublicKey("0xABCDEF", "abcdef"))
        XCTAssertFalse(Keys.samePublicKey("ml-dsa-65:QUJD", "ml-dsa-65:qujd"))
    }

    /// Replaces S with n - S in a DER signature.
    private func flipS(_ der: Data) -> Data? {
        let order = BigUInt("115792089237316195423570985008687907852837564279074904382605163141518161494337")!
        let bytes = [UInt8](der)
        guard bytes.count > 8, bytes[0] == 0x30 else { return nil }
        let rLength = Int(bytes[3])
        let sStart = 4 + rLength
        let sLength = Int(bytes[sStart + 1])
        let s = bytes[(sStart + 2)..<(sStart + 2 + sLength)]
        let sValue = BigUInt(decimal(of: Array(s)))!
        var flipped = hexBytes(of: (order - sValue).description)
        if flipped.first.map({ $0 >= 0x80 }) == true { flipped.insert(0, at: 0) }
        let r = Array(bytes[2..<(2 + 2 + rLength)])
        let body = r + [0x02, UInt8(flipped.count)] + flipped
        return Data([0x30, UInt8(body.count)] + body)
    }

    private func decimal(of bytes: [UInt8]) -> String {
        var value = BigUInt.zero
        for byte in bytes { value = value * BigUInt(256) + BigUInt(UInt64(byte)) }
        return value.description
    }

    private func hexBytes(of decimal: String) -> [UInt8] {
        var value = BigUInt(decimal)!
        var out: [UInt8] = []
        while !value.isZero {
            let (q, r) = value.quotientAndRemainder(dividingBy: BigUInt(256))
            out.insert(UInt8(r.description)!, at: 0)
            value = q
        }
        return out
    }
}

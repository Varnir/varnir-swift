import Foundation
import XCTest

@testable import Varnir

/// The shared golden vectors, generated FROM the TypeScript client and copied
/// in from `Tests/VarnirTests/vectors/core.json`.
///
/// A port that agrees with itself proves nothing. These bytes are what make
/// this a port rather than a second implementation with the same intentions.
final class CoreVectorTests: XCTestCase {
    let identity = "3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d256"
    let expire: Int64 = 1_800_000_000_000

    func testAmountsMatchTheReference() throws {
        let v = try vectors("core.json")
        let toRaw = try XCTUnwrap(v["toRawAmount"].arrayValue)
        XCTAssertFalse(toRaw.isEmpty, "vectors loaded but empty")
        for c in toRaw {
            let amount = c["amount"].stringValue!
            let decimals = Int(c["decimals"].intValue!)
            // An empty expectation is a case the reference refuses.
            guard let expected = c["expected"].nonEmptyString else {
                XCTAssertThrowsError(try Varnir.toRaw(amount, decimals: decimals), "toRaw(\(amount), \(decimals))")
                continue
            }
            XCTAssertEqual(try Varnir.toRaw(amount, decimals: decimals), expected, "toRaw(\(amount), \(decimals))")
        }
        for c in try XCTUnwrap(v["fromRawAmount"].arrayValue) {
            let raw = c["raw"].stringValue!
            let decimals = Int(c["decimals"].intValue!)
            XCTAssertEqual(try fromRaw(raw, decimals: decimals), c["expected"].stringValue, "fromRaw(\(raw), \(decimals))")
        }
    }

    func testChainsMatchTheReference() throws {
        let v = try vectors("core.json")
        for c in try XCTUnwrap(v["chains"].arrayValue) {
            let alias = c["alias"].stringValue!
            let chain = try XCTUnwrap(Networks.chainConfig(alias), "chain \(alias)")
            XCTAssertEqual(chain.ledgerCode, c["ledgerCode"].stringValue)
            XCTAssertEqual(Int64(chain.nativeDecimals), c["nativeDecimals"].intValue)
            XCTAssertEqual(chain.nativeSymbol, c["nativeSymbol"].stringValue)
            XCTAssertEqual(chain.nativeSendGasReserve, c["nativeSendGasReserve"].stringValue)
        }
        for c in try XCTUnwrap(v["toLedgerCode"].arrayValue) {
            XCTAssertEqual(Networks.toLedgerCode(c["input"].stringValue!), c["expected"].stringValue)
        }
    }

    func testIdentityMatchesTheReference() throws {
        for c in try XCTUnwrap(try vectors("core.json")["keyTypeAndIdentity"].arrayValue) {
            let publicKey = c["publicKey"].stringValue!
            XCTAssertEqual(try Keys.onWirePublicKey(publicKey).publicKey, c["onWire"].stringValue)
            XCTAssertEqual(try Keys.computeIdentity(publicKey), c["identity"].stringValue)
        }
    }

    /// secp256k1 signatures are DETERMINISTIC (RFC 6979, low-S), so the
    /// bytes must match the reference's, not merely verify.
    func testSecpSignaturesAreByteIdenticalToTheReference() throws {
        let signing = try vectors("core.json")["signing"]
        let privateKey = signing["privateKey"].stringValue!
        let publicKey = signing["publicKey"].stringValue!
        XCTAssertEqual(try Keys.publicKey(forPrivateKey: privateKey), publicKey)
        let cases = try XCTUnwrap(signing["cases"].arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let message = c["message"].stringValue!
            let expected = c["signature"].stringValue!
            XCTAssertEqual(try Signing.signPayload(message, privateKey: privateKey), expected, message)
            XCTAssertTrue(Signing.verifyPayload(message, signature: expected, publicKey: publicKey), message)
        }
    }

    func testRejectionsClassifyLikeTypeScript() throws {
        let cases = try XCTUnwrap(try vectors("core.json")["classifyRejectionMessage"].arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let message = c["message"].stringValue!
            XCTAssertEqual(classifyRejection(message).rawValue, c["expected"].stringValue, message)
        }
    }

    func testRepeatRefusalsParseLikeTypeScript() throws {
        let cases = try XCTUnwrap(try vectors("core.json")["repeatRefusals"].arrayValue)
        XCTAssertFalse(cases.isEmpty, "no repeatRefusals in the golden vectors")
        for c in cases {
            let message = c["message"].stringValue!
            let got = parseRepeatRefusal(message)
            guard let prior = c["prior"].objectValue else {
                XCTAssertNil(got, "\(message): expected no match")
                continue
            }
            XCTAssertEqual(got?.priorUmid, prior["priorUmid"]?.stringValue, message)
            XCTAssertEqual(got?.priorAt, prior["priorAt"]?.stringValue, message)
            let error = VarnirError.fromRejection(message)
            XCTAssertEqual(error.code, .repeatPayment, message)
            XCTAssertEqual(error.priorUmid, prior["priorUmid"]?.stringValue, message)
            XCTAssertEqual(error.priorAt, prior["priorAt"]?.stringValue, message)
        }
    }

    /// The test this package exists to pass: the signature is over the exact
    /// bytes, so "close enough" is a payment the ledger refuses.
    func testTransactionShapesAreByteIdenticalToTheReference() throws {
        var want: [String: String] = [:]
        for shape in try XCTUnwrap(try vectors("core.json")["txShapes"].arrayValue) {
            want[shape["name"].stringValue!] = shape["canonical"].stringValue!
        }
        let built: [(String, String)] = [
            (
                "onboard",
                try Transactions.onboard(
                    publicKey: "0xabc", keyType: .secp256k1, contract: "onboardcontract", namespace: "varnir",
                    expire: expire
                ).canonicalString
            ),
            (
                "send-with-to",
                try Transactions.send(
                    identity: identity, network: "TRX-NILE", token: "#native", amount: "1000000", to: "TSC9KBw",
                    contract: "transfercontract", namespace: "varnir", expire: expire
                ).canonicalString
            ),
            (
                "send-without-to",
                try Transactions.send(
                    identity: identity, network: "TRX-NILE", token: "#native", amount: "1000000", to: nil,
                    contract: "transfercontract", namespace: "varnir", expire: expire
                ).canonicalString
            ),
            (
                "transfer-on-ledger",
                try Transactions.transferOnLedger(
                    identity: identity, toIdentity: "deadbeef", network: "TRX-NILE", token: "#native",
                    amount: "1000000", contract: "transfercontract", namespace: "varnir", expire: expire
                ).canonicalString
            ),
            (
                "transfer-on-ledger-with-wallet",
                try Transactions.transferOnLedger(
                    identity: identity, toIdentity: "deadbeef", network: "TRX-NILE", token: "#native",
                    amount: "1000000", wallet: "W", toAddress: "0xresolvable", contract: "transfercontract",
                    namespace: "varnir", expire: expire
                ).canonicalString
            ),
            (
                "key-change",
                try Transactions.addKey(
                    identity: identity, publicKey: "0xabc", keyType: .secp256k1, contract: "keyscontract",
                    namespace: "varnir", expire: expire
                ).canonicalString
            ),
        ]
        for (name, got) in built {
            XCTAssertEqual(got, try XCTUnwrap(want[name], "no vector named \(name)"), "\(name) is NOT byte-identical")
        }
        XCTAssertEqual(built.count, want.count, "the shapes and the vectors have diverged")
    }

    /// `{"to":""}` and no `to` at all are different signed messages.
    func testAnOmittedFieldIsAbsentNotEmpty() throws {
        let without = try Transactions.send(
            identity: identity, network: "TRX-NILE", token: "#native", amount: "1000000", to: nil,
            contract: "transfercontract", namespace: "varnir", expire: expire
        ).canonicalString
        XCTAssertFalse(without.contains("\"to\""))
        let emptyTo = try Transactions.send(
            identity: identity, network: "TRX-NILE", token: "#native", amount: "1000000", to: "",
            contract: "transfercontract", namespace: "varnir", expire: expire
        ).canonicalString
        XCTAssertEqual(emptyTo, without, "an empty `to` must be omitted, not sent empty")
    }

    func testExpireIsLastAndOnboardAndKeyChangeOmitEntry() throws {
        let onboard = try Transactions.onboard(
            publicKey: "0xabc", keyType: .secp256k1, contract: "onboardcontract", namespace: "varnir", expire: expire
        ).canonicalString
        XCTAssertTrue(onboard.hasSuffix(#""$expire":1800000000000}"#), onboard)
        let keyChange = try Transactions.addKey(
            identity: identity, publicKey: "0xabc", keyType: .secp256k1, contract: "keyscontract", namespace: "varnir",
            expire: expire
        ).canonicalString
        for got in [onboard, keyChange] { XCTAssertFalse(got.contains("\"$entry\""), got) }
    }

    /// The PHP port rejected this and Go accepted it; only the vectors caught
    /// it.
    func testALeadingDotDecimalIsAcceptedAndExcessPrecisionRefused() throws {
        XCTAssertEqual(try Varnir.toRaw(".5", decimals: 6), "500000")
        XCTAssertThrowsError(try Varnir.toRaw("0.1", decimals: 0)) { error in
            XCTAssertTrue((error as? VarnirError)?.message.contains("more precision") ?? false, "\(error)")
        }
    }

    /// The chain table is the embedded registry: the bundled networks.json is
    /// the shared file byte for byte, and the table holds what the old hand
    /// table said.
    func testChainTableIsNetworksJSON() throws {
        let generated = try vectorText("networks.json")
        XCTAssertEqual(Networks.registryJSON, generated, "bundled networks.json drifted - run ./copy-vectors.sh")
        XCTAssertEqual(Networks.chains, try Networks.chainsFromRegistry(generated))
        let old = [
            Chain(alias: "sep", ledgerCode: "SEP", nativeDecimals: 18, nativeSymbol: "ETH", poolSymbol: "eth", nativeSendGasReserve: "100000000000000"),
            Chain(alias: "niles", ledgerCode: "TRX-NILE", nativeDecimals: 6, nativeSymbol: "TRX", poolSymbol: "trx", nativeSendGasReserve: "1100000"),
            Chain(alias: "tbnb", ledgerCode: "tBNB", nativeDecimals: 18, nativeSymbol: "BNB", poolSymbol: "eth", nativeSendGasReserve: "500000000000000"),
            Chain(alias: "base-sepolia", ledgerCode: "base-sepolia", nativeDecimals: 18, nativeSymbol: "ETH", poolSymbol: "eth", nativeSendGasReserve: "720000000000000"),
            Chain(alias: "arb-sepolia", ledgerCode: "arb-sepolia", nativeDecimals: 18, nativeSymbol: "ETH", poolSymbol: "eth", nativeSendGasReserve: "1800000000000000"),
            Chain(alias: "polygon-amoy", ledgerCode: "polygon-amoy", nativeDecimals: 18, nativeSymbol: "POL", poolSymbol: "eth", nativeSendGasReserve: "24000000000000000"),
            // Bitcoin Signet. Testnet4 is on hold (disabled) since 2026-10-02, so it is not a chain.
            Chain(alias: "btc-signet", ledgerCode: "btc-signet", nativeDecimals: 8, nativeSymbol: "BTC", poolSymbol: "btc", nativeSendGasReserve: "0"),
        ]
        XCTAssertEqual(Networks.chains, old)
    }

    /// generate.ts lists enabled TESTNET entries with a pool; so must this.
    func testAnEnabledProductionEntryIsNotAChain() throws {
        let doc = try JSONValue.parse(Networks.registryJSON)
        var networks = try XCTUnwrap(doc["networks"].arrayValue)
        for index in networks.indices where networks[index]["canonical"] == .string("eth") {
            networks[index] = .object(networks[index].objectValue!.setting("enabled", true))
        }
        let edited = doc.objectValue!.setting("networks", .array(networks))
        let chains = try Networks.chainsFromRegistry(edited.canonicalString)
        XCTAssertFalse(chains.contains { $0.alias == "eth" })
    }

    /// JSON.stringify's own number and escape rules, which the signature is
    /// over.
    func testCanonicalJSONMatchesJSONStringify() throws {
        let parsed = try JSONValue.parse(#"{"b":1,"a":[true,null,1.5,1e21,-0,"é\n\" "],"c":{}}"#)
        XCTAssertEqual(try parsed.canonicalString, #"{"b":1,"a":[true,null,1.5,1e+21,0,"é\n\"\#u{2028}"],"c":{}}"#)
    }
}

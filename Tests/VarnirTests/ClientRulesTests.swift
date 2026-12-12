import Foundation
import XCTest

@testable import Varnir

/// The client's small rules, each load-bearing in its own direction.
final class ClientRulesTests: XCTestCase {
    func testAColonInAStreamIdIsEncoded() {
        XCTAssertEqual(encodeURIComponent("abc:stream"), "abc%3Astream")
        XCTAssertEqual(encodeURIComponent("a b/é!~*'()"), "a%20b%2F%C3%A9!~*'()")
    }

    func testInstantsParseInTheFormsTheLedgerWrites() {
        XCTAssertEqual(parseISO8601Ms("1970-01-01T00:00:00.000Z"), 0)
        XCTAssertEqual(parseISO8601Ms("2026-09-21T12:00:00Z"), 1_789_992_000_000)
        XCTAssertEqual(parseISO8601Ms("2026-09-21T13:00:00+01:00"), 1_789_992_000_000)
        XCTAssertEqual(parseISO8601Ms("2026-09-21T12:00:00.5Z"), 1_789_992_000_500)
        XCTAssertNil(parseISO8601Ms("not a date"))
    }

    /// The two expiry rules are opposites. A test that only checked one would
    /// let the other be "fixed" into agreeing with it.
    func testAMissingExpiryFailsClosedForAProposalAndOpenForAKey() {
        let undated = TransferProposal(id: "P1", umid: "", request: ProposalRequest())
        XCTAssertTrue(undated.isExpired, "an undated proposal must read as expired")
        let unreadable = TransferProposal(id: "P1", umid: "", request: ProposalRequest(), expiresAt: "soon")
        XCTAssertTrue(unreadable.isExpired)

        let key = LedgerKey(
            publicKey: "0xabc", keyType: "secp256k1", stake: 80, label: nil, umid: nil, role: .dual, isOwner: false,
            scopes: [], policy: nil, expire: nil)
        XCTAssertFalse(key.isExpired, "an undated authority must read as live")
    }

    /// A read-only key carries stake 9000, which passes any `>= 80` test.
    func testAReadOnlyKeyHasNoTreasuryAuthorityDespiteItsStake() {
        let readonly = LedgerKey(
            publicKey: "0xabc", keyType: "secp256k1", stake: 9000, label: "read", umid: nil,
            role: deriveKeyRole(stake: 9000, label: "read"), isOwner: false, scopes: [], policy: nil, expire: nil)
        XCTAssertEqual(readonly.role, .readonly)
        XCTAssertFalse(hasTreasuryAuthority(readonly))
        XCTAssertEqual(deriveKeyRole(stake: 100, label: "read"), .owner)
        XCTAssertEqual(deriveKeyRole(stake: 80, label: nil), .dual)
        XCTAssertEqual(deriveKeyRole(stake: 9000, label: nil), .readonly)
        XCTAssertEqual(deriveKeyRole(stake: 10, label: nil), .proposer)
    }

    func testTokenAddressesNormaliseTheWayTheRegistryStoresThem() {
        XCTAssertEqual(normaliseTokenAddress("0xABC"), "abc")
        XCTAssertEqual(
            normaliseTokenAddress("41a614f803b6fd780986a42c78ec9c7f77e6ded13c"),
            "a614f803b6fd780986a42c78ec9c7f77e6ded13c")
    }

    func testIdentityIdsAreExactly64LowercaseHex() {
        XCTAssertTrue(isIdentityId(String(repeating: "a", count: 64)))
        XCTAssertFalse(isIdentityId(String(repeating: "A", count: 64)))
        XCTAssertFalse(isIdentityId("0x" + String(repeating: "a", count: 62)))
        XCTAssertFalse(isIdentityId(RequestVectorTests.address))
    }

    /// COMMIT DECIDES SUCCESS, NOT ERRORS: a committed transaction can carry
    /// errors from a node that voted late, and reading those as failure
    /// invites a double send.
    func testCommitDecidesSuccessNotErrors() throws {
        let receipt = try readLedgerResponse(
            #"{"$summary":{"commit":1,"errors":["late vote"]},"$umid":"U"}"#, hadTransportFailure: false)
        XCTAssertEqual(receipt.umid, "U")
        XCTAssertThrowsError(
            try readLedgerResponse(#"{"$summary":{"commit":0,"errors":["Balance Too Low"]}}"#, hadTransportFailure: true)
        ) { error in
            let error = error as? VarnirError
            XCTAssertEqual(error?.code, .insufficientBalance)
            XCTAssertEqual(error?.afterTransportFailure, true)
        }
    }

    /// A market order walks the best RATE first and rounds its fill down to
    /// the order's dust-free step.
    func testAMarketOrderTakesTheBestRateAndLeavesNoDust() async throws {
        typealias R = RequestVectorTests
        func row(_ maker: String, give: String, want: String, at: Int) -> String {
            ##"{"order":{"maker":"\##(maker)","give":{"network":"TRX-NILE","token":"#native","amount":"\##(give)"},"want":{"network":"SEP","token":"#native","amount":"\##(want)"},"expire":9999999999999,"salt":"0f","domain":{"namespace":"varnir","contract":"\##(R.swap)"}},"sig":"S","orderHash":"H\##(at)","receivedAt":\##(at)}"##
        }
        let worse = row(R.other, give: "100", want: "10", at: 1)
        let better = row(String(repeating: "c", count: 64), give: "300", want: "20", at: 2)
        let (client, t) = try R.makeClient { request in
            request.path == "/orders" ? ok("[\(worse),\(better)]") : ok(R.committed)
        }
        // Give 0.000000000000000015 SEP = 15 wei against the better order's
        // step of 20 / gcd(300, 20) = 1: 15 wei takes 225 of its 300.
        let result = try await client.marketOrder(
            give: OrderLeg(chain: "sep", amount: "0.000000000000000015"), wantNetwork: "niles", maxSlippageBps: 100)
        XCTAssertEqual(result.fills.map(\.orderHash), ["H2"])
        XCTAssertEqual(result.spentGive, "15")
        XCTAssertEqual(result.receivedWant, "225")
        XCTAssertEqual(result.unfilledGive, "0")
        let tx = try JSONValue.parse(try XCTUnwrap(t.captured.last?.body))["$tx"]
        XCTAssertEqual(tx["$i"]["taker"]["minReceive"].stringValue, "222", "225 less 1%, rounded down")
    }
}

import XCTest

@testable import Varnir

/// Cross-language conformance for the tenant deposit fee: `deposit-fee.json`
/// is generated FROM `@varnir/chain-client` by
/// `generate-deposit-fee.ts` and copied in by
/// `copy-vectors.sh`.
final class DepositFeeVectorTests: XCTestCase {
    func group(_ name: String) throws -> [JSONValue] { try vectors("deposit-fee.json")[name].arrayValue ?? [] }

    func testEveryVectorCaseIsDriven() throws {
        XCTAssertEqual(try group("quotes").count, 33)
        XCTAssertEqual(try group("charged").count, 43)
        XCTAssertEqual(try group("parses").count, 32)
    }

    func testQuotes() throws {
        for c in try group("quotes") {
            let name = c["name"].stringValue ?? ""
            let run = {
                try TenantTag.quoteDepositFee(
                    c["rule"], assetKey: c["assetKey"].stringValue!, amount: c["amount"].stringValue!,
                    first: c["first"].boolValue!)
            }
            if let want = c["expected"].stringValue {
                XCTAssertEqual(try run().description, want, name)
            } else {
                XCTAssertThrowsError(try run(), name)
            }
        }
    }

    func testCharged() throws {
        for c in try group("charged") {
            let got = try TenantTag.depositFeeCharged(
                wallet: c["wallet"], current: c["current"], ceiling: c["ceiling"],
                assetKey: c["assetKey"].stringValue!, amount: c["amount"].stringValue!)
            XCTAssertEqual(got.description, c["expected"].stringValue, c["name"].stringValue ?? "")
        }
    }

    func testParses() throws {
        for c in try group("parses") {
            XCTAssertEqual(TenantTag.parseDepositFeeRule(c["state"]) ?? .null, c["expected"], c["name"].stringValue ?? "")
        }
    }
}

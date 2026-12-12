import Foundation
import XCTest

@testable import Varnir

/// Bitcoin conformance. `vectors/bitcoin.json` is generated FROM
/// `@varnir/btc-core` and the network registry (`generate-bitcoin.ts`). A
/// failure means this port accepts or refuses an address btc-core does not.
final class BitcoinVectorTests: XCTestCase {
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    func testAddressesMatchBtcCore() throws {
        let v = try vectors("bitcoin.json")
        let cases = try XCTUnwrap(v["addresses"].arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 20, "vectors loaded but short")
        for c in cases {
            let network = c["network"].stringValue!
            let input = c["input"].stringValue!
            let label = "\(network) \"\(input)\""
            if c["ok"].boolValue == true {
                let d = try Bitcoin.decode(network: network, address: input)
                XCTAssertEqual(d.address, c["normalised"].stringValue, label)
                XCTAssertEqual(d.type, c["type"].stringValue, label)
                XCTAssertEqual(hex(d.hash), c["hash"].stringValue, label)
                XCTAssertEqual(try Bitcoin.normalise(network: network, address: input), c["normalised"].stringValue, label)
                XCTAssertTrue(Bitcoin.isValid(network: network, address: input), label)
            } else {
                XCTAssertFalse(Bitcoin.isValid(network: network, address: input), label)
                XCTAssertThrowsError(try Bitcoin.normalise(network: network, address: input), label) { error in
                    XCTAssertEqual((error as? VarnirError)?.code, .validation, label)
                }
            }
        }
    }

    func testNetworkFamiliesMatchTheRegistry() throws {
        let v = try vectors("bitcoin.json")
        let families = try XCTUnwrap(v["families"].arrayValue)
        XCTAssertTrue(families.contains { $0["family"].stringValue == "bitcoin" })
        for f in families {
            XCTAssertEqual(Networks.family(f["canonical"].stringValue!), f["family"].stringValue)
            XCTAssertEqual(Networks.family(f["ledger"].stringValue!), f["family"].stringValue)
        }
        XCTAssertEqual(Networks.family("btc-testnet4"), "bitcoin")
        XCTAssertNil(Networks.family("nope"))
    }
}

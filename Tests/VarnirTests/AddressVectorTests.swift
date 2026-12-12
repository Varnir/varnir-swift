import Foundation
import XCTest

@testable import Varnir

/// `send`'s destination validation. `vectors/addresses.json` is generated FROM
/// the TypeScript reference (`generate-addresses.ts`). An invalid address must
/// be refused with `.validation` before any lookup, signature or request.
final class AddressVectorTests: XCTestCase {
    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    func testKeccak256MatchesTheReference() throws {
        let v = try vectors("addresses.json")
        let list = try XCTUnwrap(v["keccak"].arrayValue)
        XCTAssertGreaterThanOrEqual(list.count, 5)
        for k in list {
            XCTAssertEqual(hex(L1Address.keccak256(Array(k["input"].stringValue!.utf8))), k["hex"].stringValue)
        }
    }

    func testTheValidatorMatchesTheReference() throws {
        let v = try vectors("addresses.json")
        let cases = try XCTUnwrap(v["cases"].arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 30)
        for c in cases {
            let network = c["network"].stringValue!
            let address = c["address"].stringValue!
            XCTAssertEqual(
                L1Address.isValid(network: network, address: address), c["ok"].boolValue,
                "\(network) \"\(address)\" (\(c["why"].stringValue ?? ""))")
        }
    }

    func testSendRefusesAnInvalidAddressBeforeAnyRequest() async throws {
        let v = try vectors("addresses.json")
        let sendChains: Set<String> = ["sep", "tbnb", "base-sepolia", "polygon-amoy", "niles", "btc-testnet4", "btc-signet", "sol", "soldev"]
        for c in try XCTUnwrap(v["cases"].arrayValue) {
            let network = c["network"].stringValue!
            let address = c["address"].stringValue!
            guard c["ok"].boolValue == false, sendChains.contains(network) else { continue }
            for mode in [Settlement.auto, .l1, .ledger] {
                // An identity id is a ledger target under auto/ledger; only .l1 treats it as an address.
                if address.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil && mode != .l1 { continue }
                let (client, transport) = try RequestVectorTests.makeClient({ _ in ok("[]") })
                let error = await assertThrowsVarnir(
                    try await client.send(chain: network, to: address, amount: "1", settlement: mode))
                XCTAssertEqual(error?.code, .validation, "\(network) \"\(address)\" \(mode)")
                XCTAssertTrue(transport.captured.isEmpty, "\(network) \"\(address)\" \(mode)")
            }
        }
    }

    func testRegressionsStayRefused() async throws {
        let v = try vectors("addresses.json")
        let list = try XCTUnwrap(v["regressions"].arrayValue)
        XCTAssertGreaterThanOrEqual(list.count, 13)
        for r in list {
            let id = r["id"].stringValue!
            let mode: Settlement =
                r["settlement"].stringValue == "l1" ? .l1 : (r["settlement"].stringValue == "ledger" ? .ledger : .auto)
            let (client, transport) = try RequestVectorTests.makeClient({ _ in ok("[]") })
            let error = await assertThrowsVarnir(
                try await client.send(
                    chain: r["network"].stringValue!, to: r["address"].stringValue!, amount: "1", settlement: mode))
            XCTAssertEqual(error?.code, .validation, id)
            XCTAssertTrue(transport.captured.isEmpty, "\(id): a request was made")
        }
    }
}

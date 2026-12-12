import Foundation
import XCTest

@testable import Varnir

/// A token address resolves against the live registry shape in every spelling
/// a caller has, including a Tron base58 `T…` address, which the registry keys
/// by its hex form without the `41` prefix.
///
/// The fixture is a trimmed copy of the testnet registry stream as the nodes
/// served it on 2026-11-27. A base58 address is decoded only on a Tron network;
/// a bad one, or a Tron address on another network, is a validation error
/// before the registry is read and before anything is signed.
final class RegistryBase58Tests: XCTestCase {
    static let nileUSDT = "9b28202c90af764ffa36279857a6d7cd928bb06c"
    static let nileUSDTBase58 = "TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsL"
    static let tbnbUSDT = "4ea636f3ba863577dcced852b749f618951f2cca"
    /// A 40-hex EVM address that happens to start 41: it must never lose those two characters.
    static let amoyUSDC = "41e94eb019c0762f9bfcf9fb1e58725bfb0e7582"

    /// The testnet registry stream as the nodes served it on 2026-11-27, trimmed to three networks.
    static let liveRegistry = """
        {"_id":"\(RequestVectorTests.tokenRegistry)","tokens":{\
        "TBNB":{"\(tbnbUSDT)":{"addedAt":"2026-09-26T22:58:59.611Z","addedBy":"\(String(repeating: "9f", count: 32))",\
        "chargeable":true,"decimals":18,"enabled":true,"symbol":"USDT"}},\
        "TRX-NILE":{"\(nileUSDT)":{"addedAt":"2026-09-05T10:48:46.998Z","addedBy":"\(String(repeating: "7d", count: 32))",\
        "chargeable":true,"decimals":6,"enabled":true,"symbol":"USDT"}},\
        "POLYGON-AMOY":{"\(amoyUSDC)":{"addedAt":"2026-10-01T09:12:00.000Z","addedBy":"\(String(repeating: "7d", count: 32))",\
        "chargeable":true,"decimals":6,"enabled":true,"symbol":"USDC"}}}}
        """

    static func client() throws -> (VarnirClient, FakeTransport) {
        try RequestVectorTests.makeClient { request in
            if request.path.contains(RequestVectorTests.tokenRegistry) { return ok(liveRegistry) }
            if request.path == "/" { return ok(RequestVectorTests.committed) }
            if request.path.hasPrefix("/orders") { return ok("[]") }
            return ok("{}")
        }
    }

    /// The signed transfer's token key and raw amount, or the error it threw.
    static func transfer(chain: String, token: String) async throws -> (key: String?, amount: String?, transport: FakeTransport) {
        let (client, t) = try client()
        _ = try await client.transferOnLedger(
            chain: chain, toIdentity: RequestVectorTests.other, amount: "1", token: token)
        let sent = try XCTUnwrap(t.captured.first { $0.path == "/" }?.body, "nothing was submitted")
        let owner = try JSONValue.parse(sent)["$tx"]["$i"]["owner"]
        return (owner["token"].stringValue, owner["amount"].stringValue, t)
    }

    func testEverySpellingOfANileTokenResolvesToTheRegistryHexKey() async throws {
        for spelling in [Self.nileUSDT, "0X" + Self.nileUSDT.uppercased(), "41" + Self.nileUSDT, Self.nileUSDTBase58] {
            let r = try await Self.transfer(chain: "niles", token: spelling)
            XCTAssertEqual(r.key, Self.nileUSDT, spelling)
            XCTAssertEqual(r.amount, "1000000", "\(spelling) is scaled by the registry's 6 decimals")
        }
    }

    func testAnEVMTokenResolvesAsBefore() async throws {
        let tbnb = try await Self.transfer(chain: "tbnb", token: Self.tbnbUSDT)
        XCTAssertEqual(tbnb.key, Self.tbnbUSDT)
        XCTAssertEqual(tbnb.amount, "1" + String(repeating: "0", count: 18))
        for spelling in ["0x" + Self.amoyUSDC, Self.amoyUSDC] {
            let r = try await Self.transfer(chain: "polygon-amoy", token: spelling)
            XCTAssertEqual(r.key, Self.amoyUSDC, "\(spelling) keeps its leading 41")
        }
    }

    /// This SDK takes a contract address, not a ticker: a symbol matches no
    /// registry key and is refused as before.
    func testASymbolIsRefusedAsNotInTheRegistry() async throws {
        let (client, t) = try Self.client()
        let error = await assertThrowsVarnir(
            try await client.transferOnLedger(chain: "niles", toIdentity: RequestVectorTests.other, amount: "1", token: "USDT"))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("not in the token registry") == true, error?.message ?? "")
        XCTAssertFalse(t.captured.contains { $0.path == "/" }, "the transfer was submitted anyway")
    }

    func testABadTronAddressOrATronAddressOnAnEVMNetworkIsRefusedBeforeAnyRequest() async throws {
        let cases: [(chain: String, token: String, message: String)] = [
            ("niles", "TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsM", "not a valid Tron address"),  // bad checksum
            ("niles", "ToTCnt8jV3hLHoJ8A3JREuqFo6bbvvn4sF", "not a valid Tron address"),  // wrong version byte
            ("niles", String(Self.nileUSDTBase58.dropLast()), "not a valid Tron address"),  // wrong length
            ("tbnb", "TH94ppRvVP2PobHDUrxB3xiLMMptKCbCd8", "a Tron address is not a token on tbnb"),
        ]
        for c in cases {
            let (client, t) = try Self.client()
            let error = await assertThrowsVarnir(
                try await client.transferOnLedger(chain: c.chain, toIdentity: RequestVectorTests.other, amount: "1", token: c.token))
            XCTAssertEqual(error?.code, .validation, c.token)
            XCTAssertTrue(error?.message.contains(c.message) == true, error?.message ?? "")
            XCTAssertTrue(
                t.captured.isEmpty, "\(c.token): refused after \(t.captured.map(\.path)) - nothing may be read or sent")
        }
    }

    static let tronOnTBNB = "TH94ppRvVP2PobHDUrxB3xiLMMptKCbCd8"

    func testSendOnL1AppliesTheSameRule() async throws {
        let (client, t) = try Self.client()
        _ = try await client.send(
            chain: "niles", to: RequestVectorTests.address, amount: "1", token: Self.nileUSDTBase58, settlement: .l1)
        let sent = try XCTUnwrap(t.captured.first { $0.path == "/" }?.body, "nothing was submitted")
        let owner = try JSONValue.parse(sent)["$tx"]["$i"]["owner"]
        XCTAssertEqual(owner["token"].stringValue, Self.nileUSDT)
        XCTAssertEqual(owner["amount"].stringValue, "1000000")

        let (refusing, r) = try Self.client()
        let error = await assertThrowsVarnir(
            try await refusing.send(
                chain: "tbnb", to: "0x" + String(repeating: "ab", count: 20), amount: "1", token: Self.tronOnTBNB,
                settlement: .l1))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("a Tron address is not a token on tbnb") == true, error?.message ?? "")
        XCTAssertTrue(r.captured.isEmpty, "refused after \(r.captured.map(\.path))")
    }

    func testASwapLegAppliesTheSameRule() async throws {
        let maker = String(repeating: "e", count: 64)
        let taker = String(repeating: "d", count: 64)
        let (client, _) = try Self.client()
        let tx = try await client.buildSwap(
            maker: SwapLeg(identity: maker, chain: "niles", amount: "1", token: Self.nileUSDTBase58),
            taker: SwapLeg(identity: taker, chain: "niles", amount: "1"))
        let leg = JSONValue.object(tx.body)["$i"]["maker"]
        XCTAssertEqual(leg["token"].stringValue, Self.nileUSDT)
        XCTAssertEqual(leg["amount"].stringValue, "1000000")

        let (refusing, r) = try Self.client()
        let error = await assertThrowsVarnir(
            try await refusing.buildSwap(
                maker: SwapLeg(identity: maker, chain: "tbnb", amount: "1", token: Self.tronOnTBNB),
                taker: SwapLeg(identity: taker, chain: "tbnb", amount: "1")))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("a Tron address is not a token on tbnb") == true, error?.message ?? "")
        XCTAssertTrue(r.captured.isEmpty, "refused after \(r.captured.map(\.path))")
    }

    func testMarketOrdersWantSideAppliesTheSameRule() async throws {
        // The give leg is a token, so it reads the registry: the want side must be refused first.
        let give = OrderLeg(chain: "niles", amount: "1", token: Self.nileUSDT)
        // The book is empty, so a resolved want side ends in "no crossing liquidity", naming its key.
        let (client, _) = try Self.client()
        let found = await assertThrowsVarnir(
            try await client.marketOrder(give: give, wantNetwork: "TRX-NILE", wantToken: Self.nileUSDTBase58))
        XCTAssertTrue(found?.message.contains("TRX-NILE/\(Self.nileUSDT)") == true, found?.message ?? "")

        let (refusing, r) = try Self.client()
        let error = await assertThrowsVarnir(
            try await refusing.marketOrder(give: give, wantNetwork: "tbnb", wantToken: Self.tronOnTBNB))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("a Tron address is not a token on tbnb") == true, error?.message ?? "")
        XCTAssertTrue(r.captured.isEmpty, "refused after \(r.captured.map(\.path))")
    }

    func testGetTokenAppliesTheSameRule() async throws {
        let (client, _) = try Self.client()
        let found = try await client.getToken(network: "TRX-NILE", address: Self.nileUSDTBase58)
        XCTAssertEqual(found?.address, Self.nileUSDT)
        let error = await assertThrowsVarnir(
            try await client.getToken(network: "TRX-NILE", address: "TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsM"))
        XCTAssertEqual(error?.code, .validation)
    }
}

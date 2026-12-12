import Foundation
import XCTest

@testable import Varnir

/// `send`'s settlement routing and its payout-speed record, the two parts of
/// the money path the request vectors only see one shape of each.
final class SendTests: XCTestCase {
    typealias R = RequestVectorTests
    let recipient = String(repeating: "a", count: 64)
    let external = R.address

    /// A gateway whose address lookup and transaction answers are scripted,
    /// recording the `$tx` of every transaction posted.
    func client(
        lookup: Response? = R.notFound, lookupFails: Bool = false,
        submit: @escaping @Sendable (JSONValue) -> String = { _ in R.committed },
        speed: [Response] = [], api: String? = "https://api.test"
    ) throws -> (VarnirClient, FakeTransport) {
        let speeds = Queue(speed)
        return try R.makeClient({ request in
            if request.path.hasPrefix("/wallets/by-address/") {
                if lookupFails { throw VarnirError.unreachable("gateway down (simulated)") }
                return lookup!
            }
            if request.path == "/api/withdrawals/speed" {
                guard let next = speeds.next() else { throw VarnirError.unreachable("API down (simulated)") }
                return next
            }
            if request.verb == .post, let body = request.body, request.path == "/" {
                return ok(submit(try JSONValue.parse(body)["$tx"]))
            }
            return ok("[]")
        }) { $0.apiBaseURL = api }
    }

    func submitted(_ t: FakeTransport) throws -> [JSONValue] {
        try t.captured.filter { $0.path == "/" }.map { try JSONValue.parse($0.body!)["$tx"] }
    }

    func lookups(_ t: FakeTransport) -> Int { t.captured.filter { $0.path.hasPrefix("/wallets/by-address/") }.count }

    // MARK: Routing

    func testAnIdentitySettlesOnTheLedgerWithNoLookup() async throws {
        let (c, t) = try client()
        let result = try await c.send(chain: R.chain, to: recipient, amount: "1")
        XCTAssertEqual(result.settledOn, .ledger)
        XCTAssertNil(result.speed)
        XCTAssertEqual(lookups(t), 0)
        XCTAssertEqual(try submitted(t).first?["$entry"], "transfer")
        XCTAssertEqual(try submitted(t).first?["$o"]["to"]["$stream"].stringValue, recipient)
    }

    func testAResolvableAddressSettlesOnTheLedgerCarryingTheWallet() async throws {
        let (c, t) = try client(lookup: ok(#"{"id":"W1","owner":"\#(recipient)"}"#))
        let result = try await c.send(chain: R.chain, to: external, amount: "1")
        XCTAssertEqual(result.settledOn, .ledger)
        let tx = try XCTUnwrap(try submitted(t).first)
        XCTAssertEqual(tx["$o"]["to"]["wallet"].stringValue, "W1")
        XCTAssertEqual(tx["$i"]["owner"]["toAddress"].stringValue, external)
    }

    func testA404OrAnUnownedWalletFallsBackToL1() async throws {
        for lookup in [R.notFound, ok(#"{"id":"W1","owner":null}"#)] {
            let (c, t) = try client(lookup: lookup)
            let result = try await c.send(chain: R.chain, to: external, amount: "1")
            XCTAssertEqual(result.settledOn, .l1)
            XCTAssertEqual(try submitted(t).first?["$entry"], "sign")
        }
    }

    func testSettlementL1SkipsTheLookupEntirely() async throws {
        let (c, t) = try client(lookup: ok(#"{"id":"W1","owner":"\#(recipient)"}"#))
        let result = try await c.send(chain: R.chain, to: external, amount: "1", settlement: .l1)
        XCTAssertEqual(result.settledOn, .l1)
        XCTAssertEqual(lookups(t), 0)
    }

    func testSettlementLedgerWithNoRouteRefusesAndSendsNothing() async throws {
        let (c, t) = try client()
        let error = await assertThrowsVarnir(try await c.send(chain: R.chain, to: external, amount: "1", settlement: .ledger))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(try submitted(t).isEmpty)
    }

    /// A lookup outage never blocks `.auto`, and never downgrades `.ledger`.
    func testALookupOutageFallsBackUnderAutoOnly() async throws {
        let (auto, autoT) = try client(lookupFails: true)
        let result = try await auto.send(chain: R.chain, to: external, amount: "1")
        XCTAssertEqual(result.settledOn, .l1)
        XCTAssertEqual(try submitted(autoT).count, 1)

        let (ledger, ledgerT) = try client(lookupFails: true)
        let error = await assertThrowsVarnir(try await ledger.send(chain: R.chain, to: external, amount: "1", settlement: .ledger))
        XCTAssertEqual(error?.code, .nodeUnreachable)
        XCTAssertTrue(try submitted(ledgerT).isEmpty)
    }

    /// A wallet whose owner was recovered: `.auto` goes to L1, where the
    /// deposit is swept to the new identity; `.ledger` rethrows.
    func testARecoveredOwnerFallsBackToL1UnderAutoAndRethrowsUnderLedger() async throws {
        let newIdentity = String(repeating: "b", count: 64)
        let refusal: @Sendable (JSONValue) -> String = { tx in
            tx["$entry"] == "transfer"
                ? #"{"$summary":{"commit":0,"errors":["Identity recovered - new identity is \#(newIdentity)"]}}"#
                : R.committed
        }
        let (auto, autoT) = try client(lookup: ok(#"{"id":"W1","owner":"\#(recipient)"}"#), submit: refusal)
        let result = try await auto.send(chain: R.chain, to: external, amount: "1")
        XCTAssertEqual(result.settledOn, .l1)
        XCTAssertEqual(try submitted(autoT).map { $0["$entry"].stringValue }, ["transfer", "sign"])

        let (ledger, _) = try client(lookup: ok(#"{"id":"W1","owner":"\#(recipient)"}"#), submit: refusal)
        let error = await assertThrowsVarnir(try await ledger.send(chain: R.chain, to: external, amount: "1", settlement: .ledger))
        XCTAssertEqual(error?.code, .identityRecovered)
        XCTAssertEqual(error?.newIdentity, newIdentity)
    }

    /// Over real sockets: a 404 from one gateway advances to the next, and
    /// once every gateway has failed the LAST status is reported.
    func testGetCheckedAdvancesPastA404AndReportsTheLastStatus() async throws {
        let first = OneShotServer(status: 404, body: "{}")
        let second = OneShotServer(status: 200, body: #"{"id":"W1"}"#)
        let found = try await HTTPTransport(gateways: [first.url, second.url], timeout: 5).getChecked("/x")
        XCTAssertEqual(found.body, #"{"id":"W1"}"#)

        let failing = OneShotServer(status: 500, body: "{}")
        let missing = OneShotServer(status: 404, body: "{}")
        do {
            _ = try await HTTPTransport(gateways: [failing.url, missing.url], timeout: 5).getChecked("/x")
            XCTFail("expected a failure")
        } catch let error as VarnirError {
            XCTAssertEqual(error.status, 404)
            XCTAssertEqual(error.code, .notFound)
        }
    }

    // MARK: Payout speed

    func testPayoutSpeedsAreTheThreeInPickerOrderAndParseStrictly() {
        XCTAssertEqual(PayoutSpeed.allCases.map(\.rawValue), ["economy", "standard", "instant"])
        XCTAssertEqual(try PayoutSpeed.parse("instant"), .instant)
        for bad in ["Instant", " instant", "fast", ""] {
            XCTAssertThrowsError(try PayoutSpeed.parse(bad)) { error in
                XCTAssertEqual((error as? VarnirError)?.code, .validation)
            }
        }
    }

    func testAnOmittedSpeedDefaultsToEconomyAndSendsNothingExtra() async throws {
        let (c, t) = try client()
        let result = try await c.send(chain: R.chain, to: external, amount: "1")
        XCTAssertEqual(result.speed, .economy)
        XCTAssertNil(result.speedRecorded)
        XCTAssertFalse(t.captured.contains { $0.base == .api })
    }

    func testAnExplicitSpeedIsRecordedByOneSignedPost() async throws {
        for speed in PayoutSpeed.allCases {
            let (c, t) = try client(speed: [ok("{}")])
            let result = try await c.send(chain: R.chain, to: external, amount: "1", speed: speed)
            XCTAssertEqual(result.speed, speed)
            XCTAssertEqual(result.speedRecorded, true)
            let calls = t.captured.filter { $0.path == "/api/withdrawals/speed" }
            XCTAssertEqual(calls.count, 1)
            let call = try XCTUnwrap(calls.first)
            XCTAssertEqual(call.verb, .post)
            XCTAssertEqual(call.base, .api)
            XCTAssertEqual(call.body, #"{"umid":"UMID1","speed":"\#(speed.rawValue)"}"#)
            XCTAssertEqual(call.timeout, 10)
            XCTAssertEqual(header(call, "content-type"), "application/json")
            let timestamp = try XCTUnwrap(header(call, "X-Varnir-Timestamp"))
            let signature = try XCTUnwrap(header(call, "X-Varnir-Signature"))
            XCTAssertLessThan(abs(Int64(timestamp)! - nowMs()), 60_000)
            XCTAssertTrue(
                Signing.verifyPayload(
                    "POST /api/withdrawals/speed\n\(timestamp)\n\(call.body!)", signature: signature, publicKey: R.ownWireKey))
            XCTAssertFalse(try submitted(t)[0].canonicalString.contains("speed"), "never in the signed $tx")
        }
    }

    func testTheTransactionIsIdenticalWithAndWithoutASpeed() async throws {
        let (plain, plainT) = try client(speed: [ok("{}")])
        _ = try await plain.send(chain: R.chain, to: external, amount: "1")
        let (sped, spedT) = try client(speed: [ok("{}")])
        _ = try await sped.send(chain: R.chain, to: external, amount: "1", speed: .instant)
        func strip(_ tx: JSONValue) throws -> String { try tx.objectValue!.setting("$expire", .null).canonicalString }
        XCTAssertEqual(try strip(try submitted(plainT)[0]), try strip(try submitted(spedT)[0]))
    }

    /// Best-effort, and never fails the send: a 503 or a network error is
    /// retried ONCE; anything else is given up at once.
    func testTheSpeedRecordRetriesOnceAndNeverFailsTheSend() async throws {
        let cases: [([Response], Bool?, Int)] = [
            ([Response(status: 503, body: ""), ok("{}")], true, 2),
            ([Response(status: 503, body: ""), Response(status: 503, body: "")], false, 2),
            ([Response(status: 500, body: "")], false, 1),
            ([Response(status: 429, body: "")], false, 1),
            ([Response(status: 401, body: "")], false, 1),
            ([], false, 2),  // a network error, twice
        ]
        for (replies, recorded, attempts) in cases {
            let (c, t) = try client(speed: replies)
            c.withdrawalSpeedRetryDelay = 0
            let result = try await c.send(chain: R.chain, to: external, amount: "1", speed: .standard)
            XCTAssertEqual(result.speedRecorded, recorded, "\(replies.map(\.status))")
            let calls = t.captured.filter { $0.path == "/api/withdrawals/speed" }
            XCTAssertEqual(calls.count, attempts, "\(replies.map(\.status))")
            XCTAssertEqual(Set(calls.map(\.body)).count, 1, "every attempt sends the same bytes")
        }
    }

    func testNoAPIBaseURLReportsUnrecordedWithoutFailingTheSend() async throws {
        let (c, t) = try client(api: nil)
        let result = try await c.send(chain: R.chain, to: external, amount: "1", speed: .instant)
        XCTAssertEqual(result.speedRecorded, false)
        XCTAssertFalse(t.captured.contains { $0.base == .api })
    }

    func testALedgerSettlementIgnoresTheSpeed() async throws {
        let (c, t) = try client(speed: [ok("{}")])
        let result = try await c.send(chain: R.chain, to: recipient, amount: "1", speed: .instant)
        XCTAssertNil(result.speed)
        XCTAssertNil(result.speedRecorded)
        XCTAssertFalse(t.captured.contains { $0.base == .api })
    }

    /// A held proposal: nothing went out, so no speed and nothing recorded -
    /// and the result must say NOT settled.
    func testAHeldProposalCarriesNoSpeedAndIsNotSettled() async throws {
        let proposal = String(repeating: "p", count: 64)
        let (c, t) = try R.makeClient { request in
            if request.path.hasPrefix("/wallets/by-address/") { return R.notFound }
            if request.path == "/console/stream/\(proposal)" {
                return ok(#"{"requiresTreasury":true,"umid":"U","request":{"amount":"1000000"},"expiresAt":"2999-01-01T00:00:00Z"}"#)
            }
            if request.path == "/" { return ok(#"{"$summary":{"commit":1},"$streams":{"new":[{"id":"\#(proposal)"}]},"$umid":"U"}"#) }
            return ok("[]")
        }
        let result = try await c.send(chain: R.chain, to: R.address, amount: "1", speed: .instant)
        XCTAssertTrue(result.held)
        XCTAssertFalse(result.settled)
        XCTAssertEqual(result.proposal?.id, proposal)
        XCTAssertNil(result.speed)
        XCTAssertNil(result.speedRecorded)
        XCTAssertFalse(t.captured.contains { $0.base == .api })
    }

    /// Over real sockets: `send` would turn a 500 into "unreachable", which
    /// must not be mistaken for a 503 and retried.
    func testOverHTTPA500IsNotMistakenForA503() async throws {
        let api = OneShotServer(status: 500, body: "{}")
        // The API call goes over real HTTP; the gateway stays a fake.
        let split = SplitTransport(gateway: FakeTransport { request in
            if request.path.hasPrefix("/wallets/by-address/") { return R.notFound }
            return request.path == "/" ? ok(R.committed) : ok("[]")
        }, api: HTTPTransport(gateways: [], apiBaseURL: api.url, timeout: 5))
        var options = VarnirClient.Options(identity: R.identity, privateKey: R.privateKey)
        options.apiBaseURL = api.url
        options.transferContract = R.cryptoTransfer
        options.transport = split
        let client = try VarnirClient(options)
        client.withdrawalSpeedRetryDelay = 0
        let result = try await client.send(chain: R.chain, to: R.address, amount: "1", speed: .instant)
        XCTAssertEqual(result.speedRecorded, false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(api.hits, 1, "a 500 is given up at once")
    }
}

/// Routes gateway requests to one transport and API requests to another.
struct SplitTransport: Transport {
    let gateway: any Transport
    let api: any Transport

    func send(_ request: Request) async throws -> Response {
        try await (request.base == .api ? api : gateway).send(request)
    }

    func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] {
        await (request.base == .api ? api : gateway).sendAll(request)
    }
}

/// A thread-safe queue of canned responses.
final class Queue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Response]

    init(_ items: [Response]) { self.items = items }

    func next() -> Response? {
        lock.lock()
        defer { lock.unlock() }
        return items.isEmpty ? nil : items.removeFirst()
    }
}

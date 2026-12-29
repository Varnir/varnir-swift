import XCTest

@testable import Varnir

/// `retryable` when nobody answers. A read is safe to call again. A submitted
/// write is not: a node may have committed it and lost the reply, and calling
/// again signs a NEW transaction, which can pay twice. The code stays
/// `.nodeUnreachable` either way. The calls whose repeat the SDK makes safe
/// itself (`onboard`, `leaveTenant`, `createInvoice` with a retry token) stay
/// retryable.
final class UnansweredWriteTests: XCTestCase {
    private typealias R = RequestVectorTests
    private let other = String(repeating: "e", count: 64)

    /// Answers every read with an empty document and loses every POST.
    private func client(identity: String = RequestVectorTests.identity) throws -> VarnirClient {
        var options = VarnirClient.Options(identity: identity, privateKey: R.privateKey)
        configure(&options)
        return try VarnirClient(options)
    }

    private func configure(_ options: inout VarnirClient.Options) {
        options.gateways = ["http://node0.test", "http://node1.test"]
        options.apiBaseURL = "http://api.test"
        options.swapContract = R.swap
        options.onboardContract = R.swap
        options.tenantsContract = R.swap
        options.transport = FakeTransport { request in
            if request.verb == .get { return ok("{}") }
            throw VarnirError.unreachable("no node answered (simulated)")
        }
    }

    private func order(_ maker: String) async throws -> SignedOrder {
        try await client(identity: maker).createOrder(
            give: OrderLeg(chain: "sep", amount: "1"), want: OrderLeg(chain: "niles", amount: "1"), expireMs: 9_999_999_999_999)
    }

    func testAWriteNobodyAnsweredIsNotRetryable() async throws {
        let client = try client()
        let mine = try await order(R.identity)
        let theirs = try await order(other)
        let errors = [
            "cancelOrder": await assertThrowsVarnir(try await client.cancelOrder(other)),
            "postOrder": await assertThrowsVarnir(try await client.postOrder(mine)),
            "fillOrder": await assertThrowsVarnir(try await client.fillOrder(theirs)),
            "createScannerInvoice": await assertThrowsVarnir(
                try await client.createScannerInvoice(NewInvoice(walletIds: [other], name: "x", amount: "1"))),
        ]
        for (name, error) in errors {
            XCTAssertEqual(error?.code, .nodeUnreachable, name)
            XCTAssertEqual(error?.retryable, false, name)
        }
    }

    func testACallTheSDKMakesSafeToRepeatStaysRetryable() async throws {
        let client = try client()
        let leave = await assertThrowsVarnir(try await client.leaveTenant())
        XCTAssertEqual(leave?.code, .nodeUnreachable)
        XCTAssertEqual(leave?.retryable, true)

        var options = VarnirClient.Options(identity: "", privateKey: R.privateKey)
        configure(&options)
        let onboard = await assertThrowsVarnir(try await VarnirClient.onboard(options))
        XCTAssertEqual(onboard?.code, .nodeUnreachable)
        XCTAssertEqual(onboard?.retryable, true)
    }

    /// The wallets were assigned, then the invoice request was lost.
    func testAnInvoiceLostAfterTheWalletsWereAssignedNamesTheWallet() async throws {
        let (client, _) = try R.makeClient { request in
            if request.path == "/api/invoices" { throw VarnirError.unreachable("lost") }
            return try R.newWalletsReply(request)
        }
        let error = await assertThrowsVarnir(
            try await client.createScannerInvoice(
                NewInvoice(newWallets: NewInvoiceWallets(chains: ["niles"]), name: "x", amount: "1")))
        XCTAssertEqual(error?.code, .nodeUnreachable)
        XCTAssertEqual(error?.retryable, false)
        XCTAssertEqual(error?.walletId, "WNILE")
    }

    /// The scanner answered, but with no invoice in it.
    func testAnAnswerWithNoInvoiceNamesTheWallet() async throws {
        let (client, _) = try R.makeClient { request in
            request.path == "/api/invoices" ? ok("{}") : try R.newWalletsReply(request)
        }
        let error = await assertThrowsVarnir(
            try await client.createScannerInvoice(
                NewInvoice(newWallets: NewInvoiceWallets(chains: ["niles"]), name: "x", amount: "1")))
        XCTAssertEqual(error?.retryable, false)
        XCTAssertEqual(error?.walletId, "WNILE")
    }

    /// The gateway that did not answer may have booked the order, so the
    /// other one's refusal does not settle it.
    func testAnOrderOneGatewayRefusedAndAnotherLostIsUnknown() async throws {
        let mine = try await order(R.identity)
        let answers: [(String, ErrorCode?)] = [
            (#"{"status":"fail","error":"Malformed order"}"#, nil),
            (#"{"status":"fail","code":"plan_limit","limit":"openOrders","planId":"free","count":5,"cap":5}"#, .planLimit),
            (#"{"status":"fail","code":"APPROVAL_REQUIRED","error":"Order needs approval"}"#, .treasuryGated),
            ("<html>maintenance</html>", nil),
            ("{}", nil),
        ]
        for (refusal, cause) in answers {
            var options = VarnirClient.Options(identity: R.identity, privateKey: R.privateKey)
            configure(&options)
            options.transport = RefusedThenLost(refusal: refusal)
            let client = try VarnirClient(options)
            let error = await assertThrowsVarnir(try await client.postOrder(mine))
            XCTAssertEqual(error?.code, .nodeUnreachable, refusal)
            XCTAssertEqual(error?.retryable, false, refusal)
            XCTAssertEqual(error?.message.contains("may be resting"), true, refusal)
            // The plan cap and the approval gate stay visible, without deciding the outcome.
            XCTAssertEqual((error?.underlying as? VarnirError)?.code, cause, refusal)
        }
    }

    /// One gateway asks for approval, the other loses the post: the proposal
    /// names the same order, and a refused one leaves the outcome unknown.
    func testAnOrderOneGatewayGatesAndAnotherLostIsProposed() async throws {
        func client(_ ledger: String) throws -> VarnirClient {
            var options = VarnirClient.Options(identity: R.identity, privateKey: R.privateKey)
            configure(&options)
            options.transport = RefusedThenLost(
                refusal: #"{"status":"fail","code":"APPROVAL_REQUIRED","error":"Order needs approval"}"#, ledger: ledger)
            return try VarnirClient(options)
        }
        let leg = OrderLeg(chain: "sep", amount: "1")
        let gated = try client(#"{"$umid":"U","$summary":{"commit":1},"$responses":[{"proposal":"PROP1"}]}"#)
        let placed = try await gated.placeOrder(give: leg, want: leg, expireMs: 9_999_999_999_999)
        guard case .awaitingApproval(let awaiting) = placed else { return XCTFail("expected a proposal, got \(placed)") }
        XCTAssertEqual(awaiting.proposal, "PROP1")

        let refused = try client(#"{"$umid":"U","$summary":{"commit":0,"errors":["Order already filled or cancelled"]}}"#)
        let error = await assertThrowsVarnir(try await refused.placeOrder(give: leg, want: leg, expireMs: 9_999_999_999_999))
        XCTAssertEqual(error?.code, .nodeUnreachable)
        XCTAssertEqual(error?.message.contains("may be resting"), true)
    }
}

/// The first gateway refuses the order; the second loses it.
private struct RefusedThenLost: Transport {
    let refusal: String
    /// The ledger's answer to a transaction.
    var ledger = "{}"

    func send(_ request: Request) async throws -> Response { ok(request.verb == .get ? "{}" : ledger) }

    func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] {
        [.success(ok(refusal)), .failure(.unreachable("no answer (simulated)"))]
    }
}

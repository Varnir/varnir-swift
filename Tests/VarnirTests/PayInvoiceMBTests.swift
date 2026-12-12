import Foundation
import XCTest

@testable import Varnir

/// M-B: a tenancy member's invoice payment with tag-free tenancy fees on
/// (the held-fee decision for policy members). `pay-invoice-mb.json` is generated from
/// the TypeScript SDK by `generate-pay-invoice-mb.ts` (format: `README-pay-invoice.md`). A separate file, so the
/// count and key-set guards on `pay-invoice-tenancy.json` stay where they are.
final class PayInvoiceMBVectorTests: XCTestCase {
    static func v() throws -> JSONValue { try vectors("pay-invoice-mb.json") }

    private func rows(_ group: String) throws -> [JSONValue] { try XCTUnwrap(try Self.v()[group].arrayValue) }

    func testEveryVectorGroupIsDriven() throws {
        let v = try Self.v()
        XCTAssertEqual(v.objectValue?.keys.sorted(), ["approvals", "confirms", "context", "proposals", "switchReads"])
        XCTAssertEqual(v["approvals"].arrayValue?.count, 15)
        XCTAssertEqual(v["switchReads"].arrayValue?.count, 17)
        XCTAssertEqual(v["proposals"].arrayValue?.count, 8)
        XCTAssertEqual(v["confirms"].arrayValue?.count, 14)
    }

    func testApprovalsWithTheTagFreeSwitch() throws {
        for c in try rows("approvals") {
            let name = c["name"].stringValue!
            let k = c["key"]
            let key: PayInvoiceTenancy.PayKey? =
                k.isNull
                ? nil : PayInvoiceTenancy.PayKey(stake: k["stake"].intValue!, hash: k["hash"].stringValue, policy: k["policy"].isNull ? nil : k["policy"])
            let g = c["give"]
            let give = Leg(network: g["network"].stringValue!, token: g["token"].stringValue!, amount: g["amount"].stringValue!)
            let payerDoc = c["payerDoc"].isNull ? nil : c["payerDoc"]
            // A case without `tagFreeOn` calls without it (OFF).
            let refusal =
                c.objectValue?.contains("tagFreeOn") == true
                ? PayInvoiceTenancy.approvalProblem(
                    payerDoc: payerDoc, key: key, give: give, tagged: c["tagged"].boolValue!,
                    tenancyInvoice: c["tenancyInvoice"].boolValue!, tagFreeOn: c["tagFreeOn"].boolValue!)
                : PayInvoiceTenancy.approvalProblem(
                    payerDoc: payerDoc, key: key, give: give, tagged: c["tagged"].boolValue!,
                    tenancyInvoice: c["tenancyInvoice"].boolValue!)
            let expected = c["expected"]
            if expected.isNull {
                XCTAssertNil(refusal, name)
            } else {
                XCTAssertEqual(refusal?.code.rawValue, expected["code"].stringValue, name)
                XCTAssertEqual(refusal?.message, expected["message"].stringValue, name)
            }
        }
    }

    func testSwitchReadsFailClosedAndNeedAMajority() async throws {
        for c in try rows("switchReads") {
            let name = c["name"].stringValue!
            let transport = SwitchNodes(c["replies"])
            TagFreeFeesSwitch.clearCache()
            let on = await TagFreeFeesSwitch.readFromNodes(
                transport: transport, nodes: c["nodes"].arrayValue!.map { $0.stringValue! },
                cryptoTransferId: c["cryptoTransferId"].stringValue!, fresh: true)
            TagFreeFeesSwitch.clearCache()
            XCTAssertEqual(on, c["expected"].boolValue!, name)
            XCTAssertEqual(transport.asked.sorted(), c["asked"].arrayValue!.map { $0.stringValue! }, name)
            for body in transport.bodies { XCTAssertEqual(try JSONValue.parse(body), c["body"], name) }
        }
    }

    func testSwitchReadsAreCachedUnlessFresh() async throws {
        let on = try XCTUnwrap(try rows("switchReads").first { $0["name"].stringValue == "all-four-on" })
        let transport = SwitchNodes(on["replies"])
        let nodes = on["nodes"].arrayValue!.map { $0.stringValue! }
        let id = on["cryptoTransferId"].stringValue!
        TagFreeFeesSwitch.clearCache()
        defer { TagFreeFeesSwitch.clearCache() }
        let first = await TagFreeFeesSwitch.readFromNodes(transport: transport, nodes: nodes, cryptoTransferId: id)
        let second = await TagFreeFeesSwitch.readFromNodes(transport: transport, nodes: nodes, cryptoTransferId: id)
        XCTAssertTrue(first && second)
        XCTAssertEqual(transport.asked.count, 4, "the second read is the cached answer")
        let fresh = await TagFreeFeesSwitch.readFromNodes(transport: transport, nodes: nodes, cryptoTransferId: id, fresh: true)
        XCTAssertTrue(fresh)
        XCTAssertEqual(transport.asked.count, 8, "fresh asks the nodes again")
        // Past the cache, the nodes are asked again.
        let later = await TagFreeFeesSwitch.readFromNodes(
            transport: transport, nodes: nodes, cryptoTransferId: id, now: { Date().timeIntervalSince1970 + 121 })
        XCTAssertTrue(later)
        XCTAssertEqual(transport.asked.count, 12)
    }

    func testAReadNoNodeAnsweredIsCachedOnlyBriefly() async throws {
        let down = try XCTUnwrap(try rows("switchReads").first { $0["name"].stringValue == "all-down-is-off" })
        let transport = SwitchNodes(down["replies"])
        let nodes = down["nodes"].arrayValue!.map { $0.stringValue! }
        let id = down["cryptoTransferId"].stringValue!
        TagFreeFeesSwitch.clearCache()
        defer { TagFreeFeesSwitch.clearCache() }
        let first = await TagFreeFeesSwitch.readFromNodes(transport: transport, nodes: nodes, cryptoTransferId: id)
        let cached = await TagFreeFeesSwitch.readFromNodes(transport: transport, nodes: nodes, cryptoTransferId: id)
        XCTAssertFalse(first || cached)
        XCTAssertEqual(transport.asked.count, 4)
        let later = await TagFreeFeesSwitch.readFromNodes(
            transport: transport, nodes: nodes, cryptoTransferId: id, now: { Date().timeIntervalSince1970 + 31 })
        XCTAssertFalse(later)
        XCTAssertEqual(transport.asked.count, 8, "an unanswered read is reused for 30 s only")
    }

    func testProposalsExposeTheInvoiceAndTheEscrowedFee() throws {
        for c in try rows("proposals") {
            let name = c["name"].stringValue!
            let p = try XCTUnwrap(VarnirClient.proposal(id: c["id"].stringValue!, doc: c["doc"]), name)
            let e = c["expected"]
            XCTAssertEqual(p.entry, e["entry"].stringValue, name)
            XCTAssertEqual(p.recipient?.stream, e["recipient"]["stream"].stringValue, name)
            XCTAssertEqual(p.recipient?.wallet, e["recipient"]["wallet"].stringValue, name)
            XCTAssertEqual(p.recipient?.toAddress, e["recipient"]["toAddress"].stringValue, name)
            if e["invoice"].isNull {
                XCTAssertNil(p.invoice, name)
            } else {
                XCTAssertEqual(p.invoice, ProposalInvoice(id: e["invoice"]["id"].stringValue!, wallet: e["invoice"]["wallet"].stringValue!), name)
            }
            XCTAssertEqual(p.tenantFee, e["tenantFee"].isNull ? nil : e["tenantFee"], name)
        }
    }

    func testConfirmsNameTheInvoiceItsWalletAndTheCreatorsShard() async throws {
        let ctx = try Self.v()["context"]
        for c in try rows("confirms") {
            let name = c["name"].stringValue!
            let proposalId = c["proposalId"].stringValue!
            let proposal = try c["proposal"].canonicalString
            let wire = try Keys.onWirePublicKey(try Keys.publicKey(forPrivateKey: ctx["privateKey"].stringValue!)).publicKey
            let identity = c["identity"].stringValue!
            let transport = FakeTransport { request in
                if request.path == "/console/stream/\(proposalId)" { return ok(proposal) }
                if request.path == "/console/stream/\(identity)%3Astream" {
                    return ok(#"{"authorities":[{"public":"\#(wire)","type":"secp256k1","stake":100,"label":"owner"}]}"#)
                }
                if request.path == "/console/stream/\(identity)" { return ok(#"{"restrictions":{}}"#) }
                return ok(#"{"$summary":{"commit":1,"errors":[]},"$umid":"\#(String(repeating: "cd", count: 32))"}"#)
            }
            var options = VarnirClient.Options(identity: identity, privateKey: ctx["privateKey"].stringValue!)
            options.gateways = ["https://gateway.test"]
            options.ledgerNodes = ["https://node1.test", "https://node2.test"]
            options.transferContract = ctx["cryptoTransfer"].stringValue!
            options.namespace = ctx["namespace"].stringValue!
            options.advisoryWarning = { _ in }
            options.transport = transport
            let client = try VarnirClient(options)
            let streams = c["streams"]
            client.invoiceNodeReadOverride = { ids in
                var out: [String: NodeReadResult] = [:]
                for id in ids {
                    let s = streams[id]
                    if s.stringValue == "unreadable" {
                        out[id] = .failed(reason: "no quorum of nodes answered")
                    } else {
                        // Not in `streams`: the nodes agree it is absent (a Swift nil, not a JSON null).
                        let doc: JSONValue? = streams.objectValue?.contains(id) == true ? s : Optional<JSONValue>.none
                        out[id] = .agreed(doc: doc)
                    }
                }
                return out
            }
            let posted = { transport.captured.filter { $0.verb == .post } }
            let expected = c["expected"]
            if !expected["error"].isNull {
                let e = await assertThrowsVarnir(try await client.confirmTransfer(proposalId))
                XCTAssertEqual(e?.code.rawValue, expected["error"]["code"].stringValue, name)
                XCTAssertEqual(e?.message, expected["error"]["message"].stringValue, name)
                XCTAssertTrue(posted().isEmpty, "\(name): nothing was signed")
                continue
            }
            _ = try await client.confirmTransfer(proposalId)
            XCTAssertEqual(posted().count, 1, name)
            var tx = try XCTUnwrap(try JSONValue.parse(XCTUnwrap(posted().first?.body))["$tx"].objectValue, name)
            XCTAssertNotNil(tx["$expire"]?.intValue, name)
            tx["$expire"] = nil
            // Order-sensitive: `$o` names the outputs in the reference's signed order.
            XCTAssertEqual(JSONValue.object(tx), expected["tx"], name)
        }
    }
}

/// Fakes each node's answer to the switch read from a vector's `replies`: `"down"` (or no entry) is a failed request,
/// otherwise `{status, body}`. Records `<node>/a/stream` and the body of every request.
final class SwitchNodes: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private let replies: JSONValue
    private var askedNodes: [String] = []
    private var sentBodies: [String] = []

    init(_ replies: JSONValue) { self.replies = replies }

    var asked: [String] {
        lock.lock()
        defer { lock.unlock() }
        return askedNodes
    }

    var bodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return sentBodies
    }

    func send(_ request: Request) async throws -> Response { throw VarnirError.unreachable("not a node read") }

    func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        lock.lock()
        askedNodes.append(node + request.path)
        sentBodies.append(request.body ?? "")
        lock.unlock()
        let reply = replies[node]
        guard reply.isObject else { throw VarnirError.unreachable("ECONNREFUSED") }
        return Response(status: Int(reply["status"].intValue!), body: reply["body"].stringValue!)
    }
}

/// `payInvoice` under M-B, end to end over `InvoiceWorld` (the world of `PayInvoiceTenancyTests`): the switch is read
/// only when a member's tagged payment would otherwise be refused, fresh, and fails closed.
final class PayInvoiceMBTests: XCTestCase {
    var world: InvoiceWorld!
    var client: VarnirClient!

    let INV = String(repeating: "d4", count: 32)
    let MERCHANT = "3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d257"
    let T = String(repeating: "b", count: 64)
    let KEY = "trx-nile:#native:2500000"
    let CT = String(repeating: "c7", count: 32)
    var switchId: String { "\(CT):data" }

    var feeConfig: JSONValue {
        .object(JSONObject([
            ("version", 3), ("shards", 1),
            ("rates", .object(JSONObject([("transfer", .object(JSONObject([("bps", 10), ("flat", "1000")])))]))),
        ]))
    }

    func master() -> JSONObject {
        JSONObject([
            ("kind", "varnir.tenant"), ("tenantId", .string(T)), ("suspended", false),
            ("signing", .object(JSONObject([("mode", "membership")]))), ("feeConfig", feeConfig),
        ])
    }

    var ownWire: String { (try? Keys.onWirePublicKey(try Keys.publicKey(forPrivateKey: invKey)).publicKey) ?? "" }

    /// The world of `PayInvoiceTenancyTests.setUpWorld`: tenancy T's invoice, the creator's shard, and this payer (a
    /// member of T unless `member` is false) with `extra` on its stream and its key at `stake`.
    func setUpWorld(member: Bool = true, stake: Int64 = 100, extra: [(String, JSONValue)] = []) throws {
        world = InvoiceWorld()
        client = try world.client { $0.transferContract = String(repeating: "c7", count: 32) }
        world.streams[INV] = JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(MERCHANT)), ("wallet", .string(W1)),
            ("key", .string(KEY)), ("network", "TRX-NILE"), ("token", "#native"), ("amount", "2500000"),
            ("expires", .integer(nowMs() + 3_600_000)), ("tenantId", .string(T)),
            ("fees", ["service": ["bps": 100, "min": "250000", "flat": "0"], "deposit": .null]),
        ])
        world.setOpen(W1, KEY, invoiceId: INV, expires: nowMs() + 3_600_000)
        world.streams[T] = master()
        world.streams[TenantTag.shardStreamId(T, 0)] = JSONObject([
            ("kind", "varnir.tenant.shard"), ("tenantId", .string(T)), ("index", 0),
            ("copy", .object(JSONObject([
                ("epoch", 1), ("validUntil", .integer(nowMs() + 3_600_000)), ("tenantId", .string(T)), ("seq", 1),
                ("feeConfig", feeConfig), ("suspended", false), ("creditPrices", ["invoice.service": 5]),
            ]))),
        ])
        var payer = JSONObject([("layer2", ["TRX-NILE": ["#native": ["balance": "9000000"]]])])
        if member {
            payer["tm"] = .object(JSONObject([
                ("h", .string(TenantTag.memberHash(.object(master()), senderId: invID))), ("issued", .integer(nowMs() - 1000)),
                ("expires", .integer(nowMs() + 86_400_000)), ("m", .string(T)),
            ]))
        }
        for (k, v) in extra { payer[k] = v }
        world.streams[invID] = payer
        world.authorities = [.object(JSONObject([("public", .string(ownWire)), ("type", "secp256k1"), ("stake", .integer(stake))]))]
    }

    /// Sets the switch as every node serves it.
    func switchOn(_ on: Bool) {
        world.streams[switchId] = JSONObject([("data", .object(JSONObject([("tenantFeeFromIdentity", ["enabled": .bool(on)])])))])
    }

    var switchReads: Int { world.reads.filter { $0 == switchId }.count }

    /// A spending policy on this key, as the identity's restrictions keep it.
    var policy: (String, JSONValue) {
        restriction(.object(JSONObject([("rules", .object(JSONObject()))])))
    }

    /// The identity's restrictions holding `policy` for this key.
    func restriction(_ policy: JSONValue) -> (String, JSONValue) {
        let entry = JSONValue.object(JSONObject([("policy", policy)]))
        return ("restrictions", .object(JSONObject([(Primitives.sha256Hex(ownWire), entry)])))
    }

    override func setUp() async throws { try setUpWorld() }

    func testAPolicyKeyPaysTaggedWithTheSwitchOnAndIsRefusedOffReadingItFresh() async throws {
        try setUpWorld(stake: 0, extra: [policy])
        let off = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(off?.code, .validation)
        XCTAssertTrue(off?.message.contains("spending policy cannot send a payment tagged") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(switchReads, 1, "read just before signing")

        switchOn(true)
        let paid = try await client.payInvoice(INV)
        let tx = world.tx()
        XCTAssertEqual(tx["$entry"].stringValue, "payinvoice")
        XCTAssertEqual(tx["$i"]["owner"]["tenant"]["id"].stringValue, T)
        XCTAssertEqual(paid.payerFee, "3500")
        XCTAssertEqual(switchReads, 2, "fresh: never the cached answer")
    }

    func testATaggedPaymentThatNeedsApprovalIsSentWithTheSwitchOnAndRefusedOff() async throws {
        for treasury in [true, false] {
            let extra: [(String, JSONValue)] =
                treasury
                ? [("hasTreasury", true), ("requiresTreasury", "1000")]
                : [restriction(.object(JSONObject([("coSignOver", "1000")])))]
            try setUpWorld(stake: 0, extra: extra)
            switchOn(false)
            let e = await assertThrowsVarnir(try await client.payInvoice(INV))
            XCTAssertEqual(e?.code, .validation)
            XCTAssertTrue(world.sent.isEmpty)
            switchOn(true)
            _ = try await client.payInvoice(INV)
            XCTAssertEqual(world.sent.count, 1)
            XCTAssertEqual(world.tx()["$i"]["owner"]["tenant"]["id"].stringValue, T)
        }
    }

    func testASwitchReadThatFailsIsOff() async throws {
        try setUpWorld(stake: 0, extra: [policy])
        switchOn(true)
        world.unreadable.insert(switchId)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("spending policy") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnUntaggedTenancyInvoicePaymentThatNeedsApprovalStaysRefusedAndReadsNoSwitch() async throws {
        try setUpWorld(member: false, stake: 0, extra: [("hasTreasury", true), ("requiresTreasury", "1000")])
        switchOn(true)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("a tenancy invoice") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(switchReads, 0)
    }

    func testTheOwnerKeysMemberPaymentNeverReadsTheSwitch() async throws {
        switchOn(true)
        _ = try await client.payInvoice(INV)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(switchReads, 0)
    }

    func testANotListedKeyStaysRetryableAndReadsNoSwitch() async throws {
        switchOn(true)
        world.authorities = []
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(switchReads, 0)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testARaisedPaymentReportsTheEscrowedFeeAndTheInvoiceOnItsProposal() async throws {
        try setUpWorld(stake: 0, extra: [("hasTreasury", true), ("requiresTreasury", "1000")])
        switchOn(true)
        let prop = String(repeating: "f1", count: 32)
        let escrow: JSONValue = [
            "state": "held", "shard": .string(String(repeating: "5", count: 64)), "tenantId": .string(T), "fee": "3500",
            "asset": "TRX-NILE:#native",
        ]
        // The proposal the raise creates, as a gateway serves it.
        world.gatewayRegistry = .object(JSONObject([
            ("requiresTreasury", true), ("umid", .string(String(repeating: "ab", count: 32))), ("entry", "payinvoice"),
            ("request", ["$stream": .string(invID)]), ("recipient", ["stream": .string(MERCHANT)]),
            ("invoice", ["id": .string(INV), "wallet": .string(W1)]), ("tenantFee", escrow),
            ("expiresAt", "2099-01-01T00:00:00.000Z"),
        ]))
        world.submitOverride = { _ in
            (#"{"$umid":"\#(String(repeating: "ab", count: 32))","$summary":{"vote":3,"commit":1},"$streams":{"new":[{"id":"\#(prop)"}]}}"#, false)
        }
        let paid = try await client.payInvoice(INV)
        let proposal = try XCTUnwrap(paid.proposal)
        XCTAssertEqual(proposal.id, prop)
        XCTAssertEqual(proposal.entry, "payinvoice")
        XCTAssertEqual(proposal.tenantFee, escrow)
        XCTAssertEqual(proposal.invoice, ProposalInvoice(id: INV, wallet: W1))
        XCTAssertEqual(proposal.tenantFeeShard, String(repeating: "5", count: 64))
    }
}

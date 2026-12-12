import Foundation
import XCTest

@testable import Varnir

/// W2, the member-paid L1 withdrawal, and `quoteTenantFee` (port spec
/// the W2 port spec; mirrors chain-client's W2 block
/// in test/tenant-tag.test.ts and Python's tests/test_member_withdrawal.py).
///
/// Expected values are computed independently of the SDK (Python hashlib,
/// 2026-12-03): shard = sha256(tenantId + "tenant.shard." + index), index =
/// int(sha256(identity)[:8], 16) % shards (3 of 4, 1 of 2) or the priority
/// map's entry; fee = floor(amount * bps / 10000) + flat.
final class MemberWithdrawalTests: XCTestCase {
    typealias R = RequestVectorTests
    static let tenant = String(repeating: "a", count: 64)
    static let parentId = String(repeating: "b", count: 64)
    static let nodes = (1...4).map { "https://node\($0)-testnet.varnir.site" }

    /// sha256(tenant + "tenant.shard.3"): R.identity's shard of 4.
    static let shard4 = "f9b9373f2c184ae74955b0822ce2b9f7f0fe03e7647ecfad0d134285611eae8b"
    /// sha256(tenant + "tenant.shard.1"): R.identity's shard of 2.
    static let shard2 = "e5ff8fdede7359d7020a4959bb8abfdab2a556ff4637a45e2d202dd3cab6f17a"
    /// sha256(tenant + "tenant.shard.257"): a reserved priority shard.
    static let shard257 = "2bbe99439f99b225ae51b758bb9d55fe12c422d16de43e65458619b4e155c930"

    static let bothRates = #"{"transfer":{"bps":100,"flat":"5"},"withdrawal":{"bps":200,"flat":"7"}}"#

    static func master(
        signing: String? = "membership", rates: String = bothRates, extraConfig: String = "", extra: String = ""
    ) -> String {
        let s = signing.map { #","signing":{"mode":"\#($0)"}"# } ?? ""
        return #"{"_id":"\#(tenant)","_rev":"5-aa","kind":"varnir.tenant","tenantId":"\#(tenant)","suspended":false\#(s),"#
            + #""feeConfig":{"version":2,"shards":4,"rates":\#(rates)\#(extraConfig)}\#(extra)}"#
    }

    /// The parent (tenant `b`) carries the rates above; the sub (tenant `a`) its own.
    static let parent =
        #"{"_id":"\#(parentId)","_rev":"1-dd","kind":"varnir.tenant","tenantId":"\#(parentId)","suspended":false,"#
        + #""signing":{"mode":"membership"},"feeConfig":{"version":2,"shards":4,"rates":\#(bothRates)}}"#

    static func sub(rates: String = #"{"withdrawal":{"bps":30,"flat":"1"}}"#) -> String {
        #"{"_id":"\#(tenant)","_rev":"2-aa","kind":"varnir.tenant","tenantId":"\#(tenant)","parentId":"\#(parentId)","#
            + #""suspended":false,"signing":{"mode":"membership"},"feeConfig":{"version":7,"shards":2,"rates":\#(rates)}}"#
    }

    /// The sender's own stream: a membership record of `master` naming `m`.
    static func sender(master: String, m: Bool = true, issued: Int = 1) throws -> String {
        let hash = TenantTag.memberHash(try JSONValue.parse(master), senderId: R.identity)
        let named = m ? #""m":"\#(tenant)","# : ""
        return #"{"_id":"\#(R.identity)","_rev":"9-bb","tm":{\#(named)"h":"\#(hash)","issued":\#(issued)}}"#
    }

    static func plain(expire: Int64 = 1_900_000_000_000) -> JSONObject {
        Transactions.send(
            identity: R.identity, network: "TRX-NILE", token: "#native", amount: "10000", to: R.address, ref: "inv-1",
            contract: R.cryptoTransfer + "@1", namespace: R.namespace, expire: expire)
    }

    static func input(
        master: String = master(), parent: String? = nil, sender: String? = nil, amount: String = "10000",
        maxFee: String? = nil, tenantId: String = tenant
    ) throws -> MemberWithdrawalInput {
        MemberWithdrawalInput(
            tx: plain(), from: R.identity, amount: amount, tenantId: tenantId, master: try JSONValue.parse(master),
            parent: try parent.map { try JSONValue.parse($0) }, senderState: try JSONValue.parse(sender ?? Self.sender(master: master)),
            maxFee: maxFee)
    }

    func assertBuildRefused(
        _ input: MemberWithdrawalInput, _ code: ErrorCode, _ message: String? = nil, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try TenantTag.buildMemberWithdrawal(input), file: file, line: line) { error in
            let e = error as? VarnirError
            XCTAssertEqual(e?.code, code, file: file, line: line)
            if let message { XCTAssertEqual(e?.message, message, file: file, line: line) }
        }
    }

    // MARK: The builder

    func testTheBodyNamesTheShardWithTheFeeBoundAndKeepsTheSignedKeyOrder() throws {
        let input = try Self.input()
        let before = try input.tx.canonicalString
        let built = try TenantTag.buildMemberWithdrawal(input)
        XCTAssertEqual(try input.tx.canonicalString, before, "the input is not changed")
        XCTAssertEqual(built.shardId, Self.shard4)
        XCTAssertEqual(built.quote, TenantQuote(fee: "207", total: "10207"))
        XCTAssertEqual(built.entryLabel, Self.tenant)
        let expected =
            #"{"$contract":"\#(R.cryptoTransfer)@1","$namespace":"varnir","$entry":"sign","#
            + ##""$i":{"owner":{"$stream":"\##(R.identity)","network":"TRX-NILE","token":"#native","amount":"10000","##
            + #""to":"\#(R.address)","ref":"inv-1","tenant":{"version":2}}},"$r":{},"#
            + #""$o":{"tenant":{"$stream":"\#(Self.shard4)"}},"$expire":1900000000000}"#
        XCTAssertEqual(try built.tx.canonicalString, expected)
        XCTAssertEqual(built.tx.keys, ["$contract", "$namespace", "$entry", "$i", "$r", "$o", "$expire"])
    }

    func testACapIsSignedAsMaxFeeAndOneBelowTheQuoteOrMalformedIsRefused() throws {
        for cap in ["207", "300"] {
            let built = try TenantTag.buildMemberWithdrawal(try Self.input(maxFee: cap))
            XCTAssertEqual(try built.tx["$i"]?["owner"]["tenant"].canonicalString, #"{"version":2,"maxFee":"\#(cap)"}"#)
        }
        assertBuildRefused(
            try Self.input(maxFee: "206"), .validation,
            "This identity's tenancy now charges a fee of 207 on this withdrawal, above the 206 agreed. Nothing was signed; review the fee and send again.")
        for bad in ["2.5", "", "-1", String(repeating: "9", count: 41)] {
            assertBuildRefused(
                try Self.input(maxFee: bad), .validation,
                "maxTenantFee must be a whole-number string in the asset's smallest unit")
        }
    }

    func testNoWithdrawalRateIsAZeroFeeThatStillNamesTheShard() throws {
        let master = Self.master(rates: #"{"transfer":{"bps":100,"flat":"5"}}"#)
        let built = try TenantTag.buildMemberWithdrawal(try Self.input(master: master))
        XCTAssertEqual(built.quote, TenantQuote(fee: "0", total: "10000"))
        XCTAssertEqual(built.tx["$o"]?["tenant"]["$stream"].stringValue, Self.shard4)
        let zero = try TenantTag.buildMemberWithdrawal(try Self.input(master: master, maxFee: "0"))
        XCTAssertEqual(try zero.tx["$i"]?["owner"]["tenant"].canonicalString, #"{"version":2,"maxFee":"0"}"#)
        assertBuildRefused(try Self.input(maxFee: "0"), .validation)
    }

    func testAPriorityEntryPicksTheReservedShard() throws {
        let master = Self.master(extraConfig: #","priority":{"\#(R.identity)":257}"#)
        let built = try TenantTag.buildMemberWithdrawal(try Self.input(master: master))
        XCTAssertEqual(built.shardId, Self.shard257)
        let malformed = Self.master(extraConfig: #","priority":{"\#(R.identity)":3}"#)
        assertBuildRefused(try Self.input(master: malformed), .validation, "the tenant's priority shard map is malformed")
    }

    func testASubTenancyAddsParentVersionAndParentAndSplitsTheFee() throws {
        let built = try TenantTag.buildMemberWithdrawal(try Self.input(master: Self.sub(), parent: Self.parent))
        XCTAssertEqual(try built.tx["$i"]?["owner"]["tenant"].canonicalString, #"{"version":7,"parentVersion":2}"#)
        XCTAssertEqual(try built.tx["$r"]?.canonicalString, #"{"parent":"\#(Self.parentId)"}"#)
        XCTAssertEqual(built.tx.keys, ["$contract", "$namespace", "$entry", "$i", "$r", "$o", "$expire"])
        XCTAssertEqual(built.quote, TenantQuote(fee: "238", total: "10238", base: "207", overlay: "31"))
        XCTAssertEqual(built.shardId, Self.shard2)
        XCTAssertEqual(built.entryLabel, Self.parentId)
        assertBuildRefused(
            try Self.input(master: Self.sub()), .notFound, "The sub-tenant's parent master could not be read.")
    }

    func testTheRefusalsInTheReferencesOrder() throws {
        assertBuildRefused(
            try Self.input(tenantId: "AB"), .validation,
            "the tenancy id must be the 64-character hex id of a tenant master")
        for amount in ["0", "1.5", ""] {
            assertBuildRefused(try Self.input(amount: amount), .validation, "amount must be a positive whole-number string")
        }
        let other = String(repeating: "c", count: 64)
        assertBuildRefused(try Self.input(tenantId: other), .notFound, "\(other) is not a tenant stream")
        let noConfig = Self.master().replacingOccurrences(of: #""version":2,"#, with: "")
        assertBuildRefused(try Self.input(master: noConfig), .validation, "The tenant has no usable fee config.")
        for signing in ["live", nil] {
            assertBuildRefused(
                try Self.input(master: Self.master(signing: signing)), .tenantNeedsGateway,
                "This tenant signs every operation (signing live): withdraw through the tenant gateway.")
        }
        // No record, and a revoked one.
        assertBuildRefused(try Self.input(sender: #"{"_id":"\#(R.identity)"}"#), .tenantNotMember)
        let revoked = Self.master(extra: #","revokedBefore":5"#)
        assertBuildRefused(try Self.input(master: revoked, sender: try Self.sender(master: revoked, issued: 5)), .tenantNotMember)
    }

    func testQuoteMemberFeeIsTheFlatQuoteOrTheSubsSplit() throws {
        let master = try JSONValue.parse(Self.master())
        XCTAssertEqual(try TenantTag.quoteMemberFee(master: master, parent: nil, op: "transfer", amount: "10000"), TenantFee(fee: "105"))
        XCTAssertEqual(try TenantTag.quoteMemberFee(master: master, parent: nil, op: "withdrawal", amount: "10000"), TenantFee(fee: "207"))
        let sub = try JSONValue.parse(Self.sub())
        XCTAssertEqual(
            try TenantTag.quoteMemberFee(master: sub, parent: try JSONValue.parse(Self.parent), op: "withdrawal", amount: "10000"),
            TenantFee(fee: "238", base: "207", overlay: "31"))
    }

    // MARK: send() to L1

    static let committed =
        #"{"$summary":{"total":4,"vote":4,"commit":1,"errors":[]},"$streams":{"new":[]},"$umid":"UMID-W"}"#
    static func rejection(_ message: String) -> String {
        #"{"$summary":{"total":4,"vote":0,"commit":0,"errors":["\#(message)"]}}"#
    }
    static let switchOff = "Tenants - a shard named without a tenant id needs tag-free fees (tenantFeeFromIdentity), which are not on"
    static let nameItsShard = "Tenants - this identity belongs to a tenancy: name its shard ($o.tenant)"

    /// The gateway's answer to everything but a submit: an empty book.
    static func emptyBook(_ request: Request) -> Response { ok("[]") }

    func makeClient(
        _ docs: TagFreeDocs, node: @escaping @Sendable (Request) async throws -> Response = { _ in ok(committed) },
        gateway: @escaping @Sendable (Request) throws -> Response = { req in req.verb == .post ? ok(committed) : ok("[]") }
    ) throws -> (VarnirClient, NodeFakeTransport) {
        let transport = NodeFakeTransport(gateway: gateway) { _, request in
            if request.path == "/a/stream" { return TenantTransferTests.reply(docs.docs, to: request) }
            return try await node(request)
        }
        var options = VarnirClient.Options(identity: R.identity, privateKey: R.privateKey)
        options.gateways = ["https://gateway.test"]
        options.namespace = R.namespace
        options.transferContract = R.cryptoTransfer
        options.transport = transport
        options.ledgerNodes = Self.nodes
        options.nodeReadQuorum = 2
        let client = try VarnirClient(options)
        client.ledgerLockRetryDelay = 0.001
        return (client, transport)
    }

    func memberDocs(master: String = master()) throws -> TagFreeDocs {
        TagFreeDocs([Self.tenant: master, R.identity: try Self.sender(master: master)])
    }

    func nodeWrites(_ t: NodeFakeTransport) -> [NodeFakeTransport.Call] { t.nodes.filter { $0.request.path == "/" } }
    func gatewayWrites(_ t: NodeFakeTransport) -> [Request] { t.gateways.filter { $0.verb == .post && $0.path == "/" } }
    func tx(_ body: String?) throws -> JSONValue { try JSONValue.parse(body ?? "{}")["$tx"] }

    func withdraw(_ c: VarnirClient, maxTenantFee: String? = nil) async throws -> SendResult {
        try await c.send(chain: R.chain, to: R.address, amount: "0.01", settlement: .l1, maxTenantFee: maxTenantFee)
    }

    func testAMemberSendsOneWriteNamingItsShardAtTheTenantsEntryNode() async throws {
        let (c, t) = try makeClient(try memberDocs())
        let result = try await withdraw(c)
        XCTAssertEqual(result.umid, "UMID-W")
        XCTAssertEqual(result.settledOn, .l1)
        XCTAssertEqual(result.tenant, TenantTransfer(shardId: Self.shard4, quote: TenantQuote(fee: "207", total: "10207")))
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertTrue(gatewayWrites(t).isEmpty)
        let sent = try XCTUnwrap(nodeWrites(t).first)
        XCTAssertEqual(sent.node, EntryNode.order(Self.nodes, for: Self.tenant)[0])
        let body = try tx(sent.request.body)
        XCTAssertEqual(body["$entry"], "sign")
        XCTAssertEqual(body["$i"]["owner"]["amount"].stringValue, "10000")
        XCTAssertEqual(try body["$i"]["owner"]["tenant"].canonicalString, #"{"version":2}"#)
        XCTAssertEqual(body["$o"]["tenant"]["$stream"].stringValue, Self.shard4)
        XCTAssertEqual(try body["$r"].canonicalString, "{}")
    }

    /// The advisory phantom-order guard checks amount + fee: 10207 against an available 10206.
    func testTheAdvisoryCheckCountsTheTenancyFee() async throws {
        let book = ##"[{"orderHash":"h1","order":{"maker":"\##(R.identity)","give":{"network":"TRX-NILE","token":"#native","amount":"100"}}}]"##
        let stream = ##"{"layer2":{"TRX-NILE":{"#native":{"balance":"10306"}}}}"##
        let gateway: @Sendable (Request) throws -> Response = { req in
            if req.verb == .post { return ok(Self.committed) }
            if req.path == "/book/orders" { return ok(book) }
            if req.path.hasPrefix("/console/stream/") { return ok(stream) }
            return ok("[]")
        }
        let (member, mt) = try makeClient(try memberDocs(), gateway: gateway)
        let error = await assertThrowsVarnir(try await withdraw(member))
        XCTAssertEqual(error?.code, .insufficientBalance)
        XCTAssertTrue(error?.message.hasPrefix("send: 10207 exceeds the available balance of 10206") ?? false, error?.message ?? "")
        XCTAssertTrue(nodeWrites(mt).isEmpty && gatewayWrites(mt).isEmpty)

        let notMember = TagFreeDocs([R.identity: #"{"_id":"\#(R.identity)"}"#])
        let (hub, ht) = try makeClient(notMember, gateway: gateway)
        _ = try await withdraw(hub)
        XCTAssertEqual(gatewayWrites(ht).count, 1, "10000 is within 10206")
    }

    func testACapIsSignedAsMaxFeeAndTheTransferQuoteIsRefused() async throws {
        let (c, t) = try makeClient(try memberDocs())
        _ = try await withdraw(c, maxTenantFee: "300")
        XCTAssertEqual(
            try tx(nodeWrites(t).first?.request.body)["$i"]["owner"]["tenant"].canonicalString,
            #"{"version":2,"maxFee":"300"}"#)
        let error = await assertThrowsVarnir(try await withdraw(c, maxTenantFee: "105"))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("fee of 207 on this withdrawal, above the 105 agreed") ?? false, error?.message ?? "")
        XCTAssertEqual(nodeWrites(t).count, 1, "nothing more was sent")
        XCTAssertTrue(gatewayWrites(t).isEmpty)
    }

    func testAnyoneTheLedgerDoesNotCountAMemberSendsThePlainWithdrawal() async throws {
        let m = Self.master()
        let stopped = m.replacingOccurrences(of: #""suspended":false"#, with: #""suspended":true"#)
        let live = Self.master(signing: "live")
        let cases: [[String: String]] = [
            [Self.tenant: m, R.identity: #"{"_id":"\#(R.identity)"}"#],  // no record
            [Self.tenant: m, R.identity: try Self.sender(master: m, m: false)],  // no m
            [Self.tenant: stopped, R.identity: try Self.sender(master: stopped)],  // suspended
            [Self.tenant: live, R.identity: try Self.sender(master: live)],  // live signing
            [Self.tenant: m],  // own stream absent
        ]
        for docs in cases {
            let (c, t) = try makeClient(TagFreeDocs(docs))
            // A non-member's cap is ignored on L1: nothing to bound.
            let result = try await withdraw(c, maxTenantFee: "1")
            XCTAssertNil(result.tenant)
            XCTAssertTrue(nodeWrites(t).isEmpty)
            let body = try tx(gatewayWrites(t).first?.body)
            XCTAssertTrue(body["$o"].isNull)
            XCTAssertTrue(body["$i"]["owner"]["tenant"].isNull)
        }
    }

    func testTheSwitchOffThenTheMemoryThenTheSwitchOn() async throws {
        let flag = TagFreeSwitch()
        let (c, t) = try makeClient(
            try memberDocs(), node: { _ in ok(flag.on ? Self.committed : Self.rejection(Self.switchOff)) },
            gateway: { req in req.verb == .post ? ok(flag.on ? Self.rejection(Self.nameItsShard) : Self.committed) : ok("[]") })

        // Switch off: the shard is refused, the plain withdrawal goes once, remembered.
        let first = try await withdraw(c)
        XCTAssertNil(first.tenant)
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertEqual(gatewayWrites(t).count, 1)
        XCTAssertTrue(try tx(gatewayWrites(t)[0].body)["$o"].isNull)
        XCTAssertNotNil(c.tagFreeOff)

        // Remembered: plain at once, with a cap too, reading only the own stream.
        let reads = t.nodes.filter { $0.request.path == "/a/stream" }.count
        _ = try await withdraw(c, maxTenantFee: "300")
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertEqual(gatewayWrites(t).count, 2)
        let later = t.nodes.filter { $0.request.path == "/a/stream" }.dropFirst(reads)
        XCTAssertFalse(later.isEmpty)
        XCTAssertFalse(later.contains { ($0.request.body ?? "").contains(Self.tenant) }, "no tenancy read")

        // Switch on: the plain one is refused "name its shard", the memory cleared, the shard named in the same call.
        flag.on = true
        let third = try await withdraw(c)
        XCTAssertEqual(gatewayWrites(t).count, 3)
        XCTAssertEqual(nodeWrites(t).count, 2)
        XCTAssertEqual(third.tenant?.shardId, Self.shard4)
        XCTAssertNil(c.tagFreeOff)
    }

    /// Unlike a transfer, a cap does not skip the switch-off memory: the capped withdrawal names no id either.
    func testACapDoesNotSkipTheWithdrawalMemory() async throws {
        let (c, t) = try makeClient(
            try memberDocs(), node: { _ in ok(Self.rejection(Self.switchOff)) },
            gateway: { req in req.verb == .post ? ok(Self.committed) : ok("[]") })
        _ = try await withdraw(c)
        XCTAssertNotNil(c.tagFreeOff, "the switch-off is remembered")
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertEqual(gatewayWrites(t).count, 1)

        let reads = t.nodes.filter { $0.request.path == "/a/stream" }.count
        let capped = try await withdraw(c, maxTenantFee: "300")
        XCTAssertNil(capped.tenant)
        XCTAssertEqual(nodeWrites(t).count, 1, "no shard named, so no switch-off refusal and no retry")
        XCTAssertEqual(gatewayWrites(t).count, 2, "one plain write")
        let body = try tx(gatewayWrites(t)[1].body)
        XCTAssertTrue(body["$o"].isNull)
        XCTAssertTrue(body["$i"]["owner"]["tenant"].isNull)
        let later = t.nodes.filter { $0.request.path == "/a/stream" }.dropFirst(reads)
        XCTAssertFalse(later.isEmpty)
        XCTAssertTrue(
            later.allSatisfy {
                (try? JSONValue.parse($0.request.body ?? "")["$streams"].canonicalString)
                    == #"["\#(R.identity)","\#(R.identity):stream"]"#
            }, "only the own stream is read")
        XCTAssertNotNil(c.tagFreeOff, "still remembered")
    }

    /// A hub user's cap is ignored on L1: the plain withdrawal, byte for byte as without one.
    func testAHubUsersCapIsIgnored() async throws {
        let (c, t) = try makeClient(TagFreeDocs([Self.tenant: Self.master(), R.identity: #"{"_id":"\#(R.identity)"}"#]))
        let result = try await withdraw(c, maxTenantFee: "5")
        XCTAssertNil(result.tenant)
        XCTAssertTrue(nodeWrites(t).isEmpty)
        let body = try tx(gatewayWrites(t).first?.body)
        XCTAssertEqual(body["$entry"], "sign")
        XCTAssertTrue(body["$o"].isNull)
        XCTAssertEqual(
            body["$i"]["owner"].objectValue?.keys, ["$stream", "network", "token", "amount", "to"], "no tenant, no maxFee")
        XCTAssertFalse((gatewayWrites(t).first?.body ?? "").contains("maxFee"))
    }

    func testTheSwitchOnRefusingBothThrowsTheFirstRefusal() async throws {
        let (c, t) = try makeClient(
            try memberDocs(), node: { _ in ok(Self.rejection(Self.switchOff)) },
            gateway: { req in req.verb == .post ? ok(Self.rejection(Self.nameItsShard)) : ok("[]") })
        let error = await assertThrowsVarnir(try await withdraw(c))
        XCTAssertTrue(error?.message.contains("needs tag-free fees") ?? false, error?.message ?? "")
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertEqual(gatewayWrites(t).count, 1)
        XCTAssertNil(c.tagFreeOff)
    }

    func testAnyOtherRefusalIsOneWriteAndNoRetry() async throws {
        let (c, t) = try makeClient(try memberDocs(), node: { _ in ok(Self.rejection("Insufficient funds")) })
        let error = await assertThrowsVarnir(try await withdraw(c))
        XCTAssertTrue(error?.message.contains("Insufficient funds") ?? false, error?.message ?? "")
        XCTAssertEqual(nodeWrites(t).count, 1)
        XCTAssertTrue(gatewayWrites(t).isEmpty)
    }

    func testASwitchOffRefusalAfterATransportFailureIsNeverRetriedPlain() async throws {
        let counter = TagFreeCallCounter()
        let (c, t) = try makeClient(
            try memberDocs(),
            node: { _ in
                if counter.next() == 1 { throw VarnirError.unreachable("connection reset (simulated)") }
                return ok(Self.rejection(Self.switchOff))
            })
        let error = await assertThrowsVarnir(try await withdraw(c))
        XCTAssertTrue(error?.afterTransportFailure ?? false)
        XCTAssertTrue(gatewayWrites(t).isEmpty, "never a plain write after a transport failure")
    }

    func testAStaleMemoryWhoseMemberLeftThrowsTheRefusalWithNoSecondSend() async throws {
        let docs = try memberDocs()
        let left = try Self.sender(master: Self.master(), m: false)
        let flag = TagFreeSwitch()
        let (c, t) = try makeClient(
            docs, node: { _ in ok(flag.on ? Self.committed : Self.rejection(Self.switchOff)) },
            gateway: { req in
                guard req.verb == .post else { return ok("[]") }
                if !flag.on { return ok(Self.committed) }
                docs.docs[R.identity] = left  // the member left meanwhile
                return ok(Self.rejection(Self.nameItsShard))
            })
        _ = try await withdraw(c)
        XCTAssertNotNil(c.tagFreeOff)
        flag.on = true
        let error = await assertThrowsVarnir(try await withdraw(c))
        XCTAssertTrue(error?.message.contains("name its shard") ?? false, error?.message ?? "")
        XCTAssertEqual(gatewayWrites(t).count, 2, "the plain one only")
        XCTAssertEqual(nodeWrites(t).count, 1, "no second send")
        XCTAssertNil(c.tagFreeOff)
    }

    func testAnUnreadableTenancyIsReadFailedNamingTheWithdrawal() async throws {
        let docs = try memberDocs()
        let transport = NodeFakeTransport { _, request in
            if (request.body ?? "").contains(Self.tenant) { throw VarnirError.unreachable("down (simulated)") }
            return TenantTransferTests.reply(docs.docs, to: request)
        }
        var options = VarnirClient.Options(identity: R.identity, privateKey: R.privateKey)
        options.gateways = ["https://gateway.test"]
        options.namespace = R.namespace
        options.transferContract = R.cryptoTransfer
        options.transport = transport
        options.ledgerNodes = Self.nodes
        let c = try VarnirClient(options)
        let error = await assertThrowsVarnir(try await withdraw(c))
        XCTAssertEqual(error?.code, .tenantReadFailed)
        XCTAssertTrue(error?.message.hasPrefix("Could not read this identity's tenancy \(Self.tenant) from the ledger nodes (") ?? false)
        XCTAssertTrue(
            error?.message.hasSuffix(
                "so whether this withdrawal carries its tenancy fee is unknown. Nothing was signed. Retry shortly.") ?? false,
            error?.message ?? "")
        XCTAssertTrue(transport.gateways.filter { $0.verb == .post }.isEmpty)
    }

    // MARK: quoteTenantFee

    func testQuoteTenantFeeQuotesBothFeesAndSendsNothing() async throws {
        let (c, t) = try makeClient(try memberDocs())
        let quote = try await c.quoteTenantFee(amountRaw: "10000")
        XCTAssertEqual(
            quote,
            TenantFeeQuote(
                tenantId: Self.tenant, shardId: Self.shard4, transfer: TenantFee(fee: "105"), withdrawal: TenantFee(fee: "207")))
        XCTAssertTrue(nodeWrites(t).isEmpty)
        XCTAssertTrue(t.gateways.isEmpty)
    }

    func testQuoteTenantFeeForASubSplitsBothFees() async throws {
        let sub = Self.sub(rates: #"{"transfer":{"bps":30,"flat":"1"}}"#)
        let docs = TagFreeDocs([Self.tenant: sub, Self.parentId: Self.parent, R.identity: try Self.sender(master: sub)])
        let (c, _) = try makeClient(docs)
        let quote = try await c.quoteTenantFee(amountRaw: "10000")
        XCTAssertEqual(quote?.shardId, Self.shard2)
        XCTAssertEqual(quote?.transfer, TenantFee(fee: "136", base: "105", overlay: "31"))
        XCTAssertEqual(quote?.withdrawal, TenantFee(fee: "207", base: "207", overlay: "0"))
    }

    func testQuoteTenantFeeIsNilWithNoTenancyAndRefusesAMalformedAmountFirst() async throws {
        let (hub, _) = try makeClient(TagFreeDocs([Self.tenant: Self.master(), R.identity: try Self.sender(master: Self.master(), m: false)]))
        let none = try await hub.quoteTenantFee(amountRaw: "10000")
        XCTAssertNil(none)
        let (c, t) = try makeClient(try memberDocs())
        for bad in ["1.5", "", String(repeating: "1", count: 41)] {
            let error = await assertThrowsVarnir(try await c.quoteTenantFee(amountRaw: bad))
            XCTAssertEqual(error?.code, .validation)
            XCTAssertEqual(error?.message, "amountRaw must be a whole-number string in the smallest unit of the asset sent.")
        }
        XCTAssertTrue(t.nodes.isEmpty, "checked before any read")
    }

    /// A remembered switch-off does not hide the quote: it reads without the memory.
    func testQuoteTenantFeeIgnoresTheSwitchOffMemory() async throws {
        let (c, _) = try makeClient(
            try memberDocs(), node: { _ in ok(Self.rejection(Self.switchOff)) })
        _ = try await withdraw(c)
        XCTAssertNotNil(c.tagFreeOff)
        let quote = try await c.quoteTenantFee(amountRaw: "10000")
        XCTAssertEqual(quote?.withdrawal, TenantFee(fee: "207"))
    }
}

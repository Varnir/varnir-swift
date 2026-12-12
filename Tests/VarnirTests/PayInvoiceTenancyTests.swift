import Foundation
import XCTest

@testable import Varnir

/// Paying a tenancy invoice, or paying as a tenancy member: the shared `pay-invoice-tenancy.json` vectors (generated
/// from the TypeScript SDK, documented in `README-pay-invoice.md`). A separate file from `pay-invoice.json`, whose
/// 3 builds / 41 checks guard stays in `PayInvoiceVectorTests`.
final class PayInvoiceTenancyVectorTests: XCTestCase {
    static func v() throws -> JSONValue { try vectors("pay-invoice-tenancy.json") }

    private func rows(_ group: String) throws -> [JSONValue] { try XCTUnwrap(try Self.v()[group].arrayValue) }

    private func doc(_ v: JSONValue) -> JSONValue? { v.isNull ? nil : v }

    private func assertRefusal(_ expected: JSONValue, _ refusal: VarnirError?, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        if expected.isNull {
            XCTAssertNil(refusal, name, file: file, line: line)
        } else {
            XCTAssertEqual(refusal?.code.rawValue, expected["code"].stringValue, name, file: file, line: line)
            XCTAssertEqual(refusal?.message, expected["message"].stringValue, name, file: file, line: line)
        }
    }

    func testEveryVectorGroupIsDriven() throws {
        let v = try Self.v()
        XCTAssertEqual(
            v.objectValue?.keys.sorted(),
            ["approvals", "builds", "creatorShard", "docChecks", "funds", "memberHere", "payerTenancy", "unpriceable"])
        XCTAssertEqual(v["builds"].arrayValue?.count, 5)
        XCTAssertEqual(v["docChecks"].arrayValue?.count, 9)
        XCTAssertEqual(v["funds"].arrayValue?.count, 4)
        XCTAssertEqual(v["payerTenancy"].arrayValue?.count, 20)
        XCTAssertEqual(v["memberHere"].arrayValue?.count, 5)
        XCTAssertEqual(v["approvals"].arrayValue?.count, 18)
        XCTAssertEqual(v["creatorShard"].arrayValue?.count, 8)
        XCTAssertEqual(v["unpriceable"].arrayValue?.count, 12)
    }

    func testBuildBytesEqualTheReferencesSerialisation() throws {
        for c in try rows("builds") {
            let name = c["name"].stringValue!
            let i = c["input"]
            if i["tenantId"].isNull {
                let tx = Transactions.payInvoice(
                    payer: i["payer"].stringValue!, invoice: i["invoice"].stringValue!, wallet: i["wallet"].stringValue!,
                    creator: i["creator"].stringValue!, network: i["network"].stringValue!, token: i["token"].stringValue!,
                    amount: i["amount"].stringValue!, contract: i["contract"].stringValue!, namespace: i["namespace"].stringValue!,
                    expire: c["expireAt"].intValue!, invoiceTenant: i["invoiceTenant"].stringValue)
                XCTAssertEqual(try tx.canonicalString, c["json"].stringValue, name)
                XCTAssertEqual(JSONValue.object(tx), c["expected"], name)
            } else {
                let built = try PayInvoiceTenancy.buildMemberPayInvoice(
                    contract: i["contract"].stringValue!, namespace: i["namespace"].stringValue!, payer: i["payer"].stringValue!,
                    invoice: i["invoice"].stringValue!, wallet: i["wallet"].stringValue!, creator: i["creator"].stringValue!,
                    network: i["network"].stringValue!, token: i["token"].stringValue!, amount: i["amount"].stringValue!,
                    invoiceTenant: i["invoiceTenant"].stringValue, tenantId: i["tenantId"].stringValue!, master: i["master"],
                    parent: i["parent"].isNull ? nil : i["parent"], payerState: i["payerState"], expireAt: c["expireAt"].intValue!,
                    now: c["now"].intValue!)
                XCTAssertEqual(try built.tx.canonicalString, c["json"].stringValue, name)
                XCTAssertEqual(built.quote.fee, c["payerFee"].stringValue, name)
                XCTAssertEqual(built.shardId, c["payerShard"].stringValue, name)
                XCTAssertEqual(built.entryLabel, c["entryLabel"].stringValue, name)
            }
        }
    }

    func testDocChecksWithTenancyInvoicesAllowed() throws {
        for c in try rows("docChecks") {
            let name = c["name"].stringValue!
            var refusal: VarnirError?
            var fields: Invoices.PayInvoiceFields?
            switch Invoices.payInvoiceDocProblem(
                invoiceId: c["invoiceId"].stringValue!, payer: c["payer"].stringValue!, doc: c["invoice"], now: c["now"].intValue!,
                tenancy: true)
            {
            case .failure(let e): refusal = e
            case .success(let f): fields = f
            }
            assertRefusal(c["expected"], refusal, name)
            let ef = c["expectedFields"]
            if ef.isNull {
                XCTAssertNil(fields, name)
                continue
            }
            XCTAssertEqual(fields?.wallet, ef["wallet"].stringValue, name)
            XCTAssertEqual(fields?.creator, ef["creator"].stringValue, name)
            XCTAssertEqual(fields?.network, ef["network"].stringValue, name)
            XCTAssertEqual(fields?.token, ef["token"].stringValue, name)
            XCTAssertEqual(fields?.amount, ef["amount"].stringValue, name)
            XCTAssertEqual(fields?.kind, ef["kind"].stringValue, name)
            XCTAssertEqual(fields?.tenantId, ef["tenantId"].stringValue, name)
            XCTAssertEqual(fields?.fees, ef["fees"], name)
        }
    }

    func testFundsIncludeThePayersOwnTenancyFee() throws {
        for c in try rows("funds") {
            let f = c["fields"]
            let fields = Invoices.PayInvoiceFields(
                wallet: "", creator: "", network: f["network"].stringValue!, token: f["token"].stringValue!,
                amount: f["amount"].stringValue!, key: f["key"])
            let refusal = Invoices.payInvoiceFundsProblem(
                invoiceId: c["invoiceId"].stringValue!, fields: fields, walletDoc: doc(c["wallet"]), payerDoc: doc(c["payerDoc"]),
                payerFee: c["payerFee"].stringValue!)
            assertRefusal(c["expected"], refusal, c["name"].stringValue!)
        }
    }

    func testThePayersTenancy() throws {
        for c in try rows("payerTenancy") {
            let name = c["name"].stringValue!
            let hasMaster = c.objectValue?.contains("recordMaster") ?? false
            let got = PayInvoiceTenancy.payerTenancy(
                invoice: c["invoice"], payer: c["payer"].stringValue!, payerDoc: doc(c["payerDoc"]), at: c["at"].intValue!,
                named: c["named"].stringValue, recordMasterRead: hasMaster, recordMaster: doc(c["recordMaster"]))
            let expected = c["expected"]
            if !expected["error"].isNull {
                XCTAssertEqual(got.error?.code.rawValue, expected["error"]["code"].stringValue, name)
                XCTAssertEqual(got.error?.message, expected["error"]["message"].stringValue, name)
            } else if !expected["lookup"].isNull {
                XCTAssertNil(got.error, name)
                XCTAssertEqual(got.lookup, expected["lookup"].stringValue, name)
            } else {
                XCTAssertNil(got.error, name)
                XCTAssertNil(got.lookup, name)
                XCTAssertEqual(got.tenantId, expected["tenantId"].stringValue, name)
                XCTAssertEqual(got.named, expected["named"].boolValue, name)
            }
        }
    }

    func testACallerThatCannotNameATenancyRefusesAMember() throws {
        for c in try rows("memberHere") {
            let refusal = PayInvoiceTenancy.memberHereProblem(payerDoc: doc(c["payerDoc"]), at: c["at"].intValue!)
            assertRefusal(c["expected"], refusal, c["name"].stringValue!)
        }
    }

    func testApprovalsAndGovernedKeys() throws {
        for c in try rows("approvals") {
            let k = c["key"]
            let key: PayInvoiceTenancy.PayKey? = k.isNull
                ? nil : PayInvoiceTenancy.PayKey(stake: k["stake"].intValue!, hash: k["hash"].stringValue, policy: k["policy"].isNull ? nil : k["policy"])
            let g = c["give"]
            let refusal = PayInvoiceTenancy.approvalProblem(
                payerDoc: doc(c["payerDoc"]), key: key,
                give: Leg(network: g["network"].stringValue!, token: g["token"].stringValue!, amount: g["amount"].stringValue!),
                tagged: c["tagged"].boolValue!, tenancyInvoice: c["tenancyInvoice"].boolValue!)
            assertRefusal(c["expected"], refusal, c["name"].stringValue!)
        }
    }

    func testTheCreatorsShard() async throws {
        for c in try rows("creatorShard") {
            let name = c["name"].stringValue!
            let streams = c["streams"]
            let read: (String) async throws -> JSONValue? = { id in streams[id].isNull ? nil : streams[id] }
            let expected = c["expected"]
            do {
                let got = try await PayInvoiceTenancy.invoiceCreatorShard(
                    tenantId: c["tenantId"].stringValue!, creator: c["creator"].stringValue!, readStream: read)
                XCTAssertEqual(got.id, expected["id"].stringValue, name)
                XCTAssertTrue(expected["error"].isNull, name)
            } catch let failure as PayInvoiceTenancy.Failure {
                XCTAssertEqual(failure.message, expected["error"].stringValue, name)
            }
        }
    }

    func testATenancyThatCannotPriceThePayment() throws {
        for c in try rows("unpriceable") {
            let why = PayInvoiceTenancy.invoiceUnpriceable(c["state"], tenantId: c["tenantId"].stringValue!, nowMs: c["now"].intValue!)
            XCTAssertEqual(why, c["expected"].stringValue, c["name"].stringValue!)
        }
    }
}

/// `payInvoice` for tenancy invoices and tenancy members, end to end over `InvoiceWorld`
/// (the tenancy invoice-payment decisions). The pure rules are pinned by the shared vectors above; these
/// tests pin what the client does with them, above all that every refusal happens BEFORE anything is signed
/// (`world.sent` stays empty).
final class PayInvoiceTenancyTests: XCTestCase {
    var world: InvoiceWorld!
    var client: VarnirClient!

    let INV = String(repeating: "d4", count: 32)
    let MERCHANT = "3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d257"
    let T = String(repeating: "b", count: 64)
    let U = String(repeating: "c", count: 64)
    let KEY = "trx-nile:#native:2500000"

    func master(_ id: String, signing: String = "membership", suspended: Bool = false, revokedBefore: Int64? = nil) -> JSONObject {
        var doc = JSONObject([
            ("kind", "varnir.tenant"), ("tenantId", .string(id)), ("suspended", .bool(suspended)),
            ("signing", .object(JSONObject([("mode", .string(signing))]))),
        ])
        if let revokedBefore { doc["revokedBefore"] = .integer(revokedBefore) }
        doc["feeConfig"] = feeConfig
        return doc
    }

    var feeConfig: JSONValue {
        .object(JSONObject([
            ("version", 3), ("shards", 1),
            ("rates", .object(JSONObject([("transfer", .object(JSONObject([("bps", 10), ("flat", "1000")])))]))),
        ]))
    }

    func shard(_ id: String, prices: JSONValue = ["invoice.service": 5]) -> JSONObject {
        JSONObject([
            ("kind", "varnir.tenant.shard"), ("tenantId", .string(id)), ("index", 0),
            ("copy", .object(JSONObject([
                ("epoch", 1), ("validUntil", .integer(nowMs() + 3_600_000)), ("tenantId", .string(id)), ("seq", 1),
                ("feeConfig", feeConfig), ("suspended", false), ("creditPrices", prices),
            ]))),
        ])
    }

    func invoice(tenant: JSONValue? = nil, fees: JSONValue? = nil) -> JSONObject {
        JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(MERCHANT)), ("wallet", .string(W1)),
            ("key", .string(KEY)), ("network", "TRX-NILE"), ("token", "#native"), ("amount", "2500000"),
            ("expires", .integer(nowMs() + 3_600_000)), ("tenantId", tenant ?? .string(T)),
            ("fees", fees ?? ["service": ["bps": 100, "min": "250000", "flat": "0"], "deposit": .null]),
        ])
    }

    func payer(balance: String = "9000000", memberOf: String? = nil, master memberMaster: JSONObject? = nil, extra: [(String, JSONValue)] = []) -> JSONObject {
        var doc = JSONObject([("layer2", ["TRX-NILE": ["#native": ["balance": .string(balance)]]])])
        if let memberOf {
            let hash = TenantTag.memberHash(.object(memberMaster ?? master(memberOf)), senderId: invID)
            doc["tm"] = .object(JSONObject([
                ("h", .string(hash)), ("issued", .integer(nowMs() - 1000)), ("expires", .integer(nowMs() + 86_400_000)),
                ("m", .string(memberOf)),
            ]))
        }
        for (k, v) in extra { doc[k] = v }
        return doc
    }

    func authorities(stake: Int64 = 100) throws -> JSONValue {
        let wire = try Keys.onWirePublicKey(try Keys.publicKey(forPrivateKey: invKey)).publicKey
        return [.object(JSONObject([("public", .string(wire)), ("type", "secp256k1"), ("stake", .integer(stake))]))]
    }

    func shardOf(_ tenant: String) -> String { TenantTag.shardStreamId(tenant, 0) }

    /// The world: tenancy T with its invoice, the creator's shard, an owner key and a payer (a member of T when asked).
    func setUpWorld(balance: String = "9000000", memberOf: String? = "T") throws {
        world = InvoiceWorld()
        client = try world.client { $0.transferContract = String(repeating: "c7", count: 32) }
        world.streams[INV] = invoice()
        world.setOpen(W1, KEY, invoiceId: INV, expires: nowMs() + 3_600_000)
        world.streams[T] = master(T)
        world.streams[shardOf(T)] = shard(T)
        world.streams[invID] = payer(balance: balance, memberOf: memberOf == "T" ? T : memberOf)
        world.authorities = try authorities()
    }

    override func setUp() async throws { try setUpWorld() }

    func testANonMemberPaysATenancyInvoiceNamingTheCreatorsShardLast() async throws {
        try setUpWorld(memberOf: nil)
        let paid = try await client.payInvoice(INV)
        let tx = world.tx()
        XCTAssertEqual(tx["$o"].objectValue?.keys, ["invoice", "wallet", "to", "invoiceTenant"])
        XCTAssertEqual(tx["$o"]["invoiceTenant"]["$stream"].stringValue, shardOf(T))
        XCTAssertTrue(tx["$i"]["owner"]["tenant"].isNull)
        XCTAssertEqual(paid.serviceFee, "250000")
        XCTAssertEqual(paid.payerFee, "0")
        XCTAssertEqual(paid.invoiceShardId, shardOf(T))
        XCTAssertNil(paid.payerShardId)
    }

    func testAMemberOfTheInvoicesOwnTenancyPaysTaggedWithoutNamingIt() async throws {
        let paid = try await client.payInvoice(INV)
        let tx = world.tx()
        XCTAssertEqual(tx["$entry"].stringValue, "payinvoice")
        XCTAssertEqual(tx["$i"]["owner"]["tenant"]["id"].stringValue, T)
        XCTAssertEqual(tx["$i"]["owner"]["tenant"]["maxFee"].stringValue, "3500")
        XCTAssertEqual(tx["$i"]["owner"]["invoiceId"].stringValue, INV)
        XCTAssertEqual(tx["$o"]["invoiceTenant"]["$stream"].stringValue, shardOf(T))
        XCTAssertEqual(paid.payerFee, "3500")
        XCTAssertEqual(paid.serviceFee, "250000")
        XCTAssertEqual(paid.payerShardId, shardOf(T))
    }

    func testAMemberAlwaysPaysAHubInvoiceTaggedNamingItsTenancy() async throws {
        world.streams[INV] = invoice(tenant: .null, fees: .null)
        // A hub invoice has no tenancy of its own to match: the member must name its tenancy, never pays untagged.
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
        let paid = try await client.payInvoice(INV, tenant: TransferTenant(id: T))
        XCTAssertEqual(world.tx()["$i"]["owner"]["tenant"]["id"].stringValue, T)
        XCTAssertTrue(world.tx()["$o"]["invoiceTenant"].isNull)
        XCTAssertEqual(paid.serviceFee, "0")
        XCTAssertEqual(paid.payerFee, "3500")
    }

    func testAMemberOfAnotherTenancyMustNameIt() async throws {
        try setUpWorld(memberOf: U)
        world.streams[U] = master(U)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("pass tenant") ?? false)
        XCTAssertTrue(world.sent.isEmpty)

        _ = try await client.payInvoice(INV, tenant: TransferTenant(id: U))
        XCTAssertEqual(world.tx()["$i"]["owner"]["tenant"]["id"].stringValue, U)
        // The invoice's shard is still the invoice's tenancy's.
        XCTAssertEqual(world.tx()["$o"]["invoiceTenant"]["$stream"].stringValue, shardOf(T))
    }

    func testARevokedMemberPaysUntaggedAndASuspendedTenancyIsRefused() async throws {
        try setUpWorld(memberOf: U)
        world.streams[U] = master(U, revokedBefore: nowMs() + 5000)
        _ = try await client.payInvoice(INV)
        XCTAssertTrue(world.tx()["$i"]["owner"]["tenant"].isNull)

        try setUpWorld(memberOf: U)
        world.streams[U] = master(U, suspended: true)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .contractRejected)
        XCTAssertTrue(e?.message.contains("Nothing was signed") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testALiveSigningTenancyIsRefusedBeforeSigning() async throws {
        world.streams[T] = master(T, signing: "live")
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .tenantNeedsGateway)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnUnreadableRecordTenancyIsRetryableAndSignsNothing() async throws {
        try setUpWorld(memberOf: U)
        world.unreadable.insert(U)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testTheBalanceMustCoverTheAmountAndTheMembersFee() async throws {
        try setUpWorld(balance: "2500000")
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .insufficientBalance)
        XCTAssertTrue(e?.message.contains("3500") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testATenancyThatCannotPriceThePaymentIsRetryableAndSignsNothing() async throws {
        try setUpWorld(memberOf: nil)
        world.streams[shardOf(T)] = shard(T, prices: .object(JSONObject()))
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(e?.message.contains("invoice.service") ?? false)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAShardThatCannotBeWorkedOutIsRetryableAndSignsNothing() async throws {
        try setUpWorld(memberOf: nil)
        world.streams[T] = nil
        world.streams[shardOf(T)] = nil
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAMalformedTenancyInvoiceIsPaidNamingNoShard() async throws {
        try setUpWorld(memberOf: nil)
        world.streams[INV] = invoice(fees: .null)
        let paid = try await client.payInvoice(INV)
        XCTAssertTrue(world.tx()["$o"]["invoiceTenant"].isNull)
        XCTAssertEqual(paid.serviceFee, "0")
    }

    func testAKeyThatWouldNeedApprovalOrHasAPolicyIsRefusedBeforeSigning() async throws {
        // A treasury identity's stake-0 key paying a tenancy invoice over its threshold.
        try setUpWorld(memberOf: nil)
        world.streams[invID] = payer(memberOf: nil, extra: [("hasTreasury", true), ("requiresTreasury", "0")])
        world.authorities = try authorities(stake: 0)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("approval") ?? false)
        XCTAssertTrue(world.sent.isEmpty)

        // The key is not among the identity's keys: unknown, so retryable.
        try setUpWorld(memberOf: nil)
        world.authorities = []
        let u = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(u?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)

        // An untagged payment of a HUB invoice is not checked: it may still be proposed.
        try setUpWorld(memberOf: nil)
        world.streams[INV] = invoice(tenant: .null, fees: .null)
        world.authorities = nil
        _ = try await client.payInvoice(INV)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testASurfaceThatCannotNameATenancyRefusesAMemberBeforeSigning() async throws {
        let e = await assertThrowsVarnir(try await client.payInvoice(INV, asMember: .refuse))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("not available here yet") ?? false)
        XCTAssertTrue(e?.message.contains("Nothing was signed") ?? false)
        XCTAssertTrue(world.sent.isEmpty)

        // A payer with no membership is not refused.
        try setUpWorld(memberOf: nil)
        _ = try await client.payInvoice(INV, asMember: .refuse)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testTheTenancyIdIs64Hex() async throws {
        let e = await assertThrowsVarnir(try await client.payInvoice(INV, tenant: TransferTenant(id: "nope")))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.reads.isEmpty)
    }
}

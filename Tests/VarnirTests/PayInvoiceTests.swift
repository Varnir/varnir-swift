import Foundation
import XCTest

@testable import Varnir

/// `payInvoice` (`Varnir.CryptoTransfer` `payinvoice`): the shared `pay-invoice.json` vectors, then the call end to
/// end over `InvoiceWorld`.
final class PayInvoiceVectorTests: XCTestCase {
    static func v() throws -> JSONValue { try vectors("pay-invoice.json") }

    func testEveryVectorGroupIsDriven() throws {
        let v = try Self.v()
        XCTAssertEqual(v.objectValue?.keys.sorted(), ["builds", "checks"])
        XCTAssertEqual(v["builds"].arrayValue?.count, 3)
        XCTAssertEqual(v["checks"].arrayValue?.count, 41)
    }

    func testBuildKeyOrderIsTheSignedBytes() throws {
        for c in try XCTUnwrap(try Self.v()["builds"].arrayValue) {
            let i = c["input"]
            let tx = Transactions.payInvoice(
                payer: i["payer"].stringValue!, invoice: i["invoice"].stringValue!, wallet: i["wallet"].stringValue!,
                creator: i["creator"].stringValue!, network: i["network"].stringValue!, token: i["token"].stringValue!,
                amount: i["amount"].stringValue!, contract: i["contract"].stringValue!,
                namespace: i["namespace"].stringValue!, expire: c["expireAt"].intValue!)
            XCTAssertEqual(try tx.canonicalString, c["json"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(JSONValue.object(tx), c["expected"], c["name"].stringValue!)
        }
    }

    func testRefusalsBeforeSigning() throws {
        for c in try XCTUnwrap(try Self.v()["checks"].arrayValue) {
            let name = c["name"].stringValue!
            let id = c["invoiceId"].stringValue!
            let expected = c["expected"]
            var refusal: VarnirError?
            var fields: Invoices.PayInvoiceFields?
            switch Invoices.payInvoiceDocProblem(invoiceId: id, payer: c["payer"].stringValue!, doc: c["invoice"], now: c["now"].intValue!) {
            case .failure(let e): refusal = e
            case .success(let f):
                fields = f
                refusal = Invoices.payInvoiceFundsProblem(
                    invoiceId: id, fields: f, walletDoc: c["wallet"].isNull ? nil : c["wallet"],
                    payerDoc: c["payerDoc"].isNull ? nil : c["payerDoc"])
            }
            if expected.isNull {
                XCTAssertNil(refusal, name)
            } else {
                XCTAssertEqual(refusal?.code.rawValue, expected["code"].stringValue, name)
                XCTAssertEqual(refusal?.message, expected["message"].stringValue, name)
            }
            let ef = c["expectedFields"]
            if ef.isNull {
                // Checks 1-7 refused: no fields. (Checks 8-10 refusals still carry them.)
                if refusal != nil && fields != nil { XCTFail("\(name): fields without expectedFields") }
            } else {
                XCTAssertEqual(fields?.wallet, ef["wallet"].stringValue, name)
                XCTAssertEqual(fields?.creator, ef["creator"].stringValue, name)
                XCTAssertEqual(fields?.network, ef["network"].stringValue, name)
                XCTAssertEqual(fields?.token, ef["token"].stringValue, name)
                XCTAssertEqual(fields?.amount, ef["amount"].stringValue, name)
            }
        }
    }
}

final class PayInvoiceTests: XCTestCase {
    var world: InvoiceWorld!
    var client: VarnirClient!

    let INV = String(repeating: "d4", count: 32)
    let MERCHANT = String(repeating: "e5", count: 32)
    let KEY = "trx-nile:#native:2500000"

    override func setUp() async throws {
        world = InvoiceWorld()
        client = try world.client { $0.transferContract = String(repeating: "c7", count: 32) }
        world.streams[INV] = invoice()
        world.setOpen(W1, KEY, invoiceId: INV, expires: nowMs() + 3_600_000)
        world.streams[invID] = JSONObject([
            ("layer2", ["TRX-NILE": ["#native": ["balance": "2500000"]]]),
        ])
    }

    func invoice(_ extra: [(String, JSONValue)] = []) -> JSONObject {
        var doc = JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(MERCHANT)), ("wallet", .string(W1)),
            ("key", .string(KEY)), ("network", "TRX-NILE"), ("token", "#native"), ("amount", "2500000"),
            ("expires", .integer(nowMs() + 3_600_000)), ("tenantId", .null),
        ])
        for (k, v) in extra { doc[k] = v }
        return doc
    }

    func testPaysAnOpenHubInvoice() async throws {
        let paid = try await client.payInvoice(INV)
        XCTAssertEqual(world.sent.count, 1)
        let tx = world.tx()
        XCTAssertEqual(tx.objectValue?.keys, ["$namespace", "$contract", "$entry", "$i", "$o", "$expire"])
        XCTAssertEqual(tx["$entry"].stringValue, "payinvoice")
        XCTAssertEqual(tx["$contract"].stringValue, String(repeating: "c7", count: 32) + "@1")
        XCTAssertEqual(tx["$i"]["owner"].objectValue?.keys, ["$stream", "network", "token", "amount", "invoiceId", "ref"])
        XCTAssertEqual(tx["$i"]["owner"]["invoiceId"].stringValue, INV)
        XCTAssertEqual(tx["$i"]["owner"]["ref"].stringValue, INV)
        XCTAssertEqual(tx["$o"], ["invoice": ["$stream": .string(INV)], "wallet": ["$stream": .string(W1)], "to": ["$stream": .string(MERCHANT)]])
        XCTAssertEqual(world.sent[0]["$sigs"].objectValue?.keys, [invID])
        XCTAssertEqual(paid.invoiceId, INV)
        XCTAssertEqual(paid.umid, world.umid(1))
        XCTAssertFalse(paid.held)
        XCTAssertNil(paid.proposal)
    }

    func testRefusesBeforeSigning() async throws {
        let cases: [(String, ErrorCode, () -> Void)] = [
            ("paid", .alreadySettled, { self.world.streams[self.INV] = self.invoice([("state", "paid")]) }),
            ("own", .validation, { self.world.streams[self.INV] = self.invoice([("creator", .string(invID))]) }),
            ("not an invoice", .notFound, { self.world.streams[self.INV] = JSONObject([("kind", "varnir.wallet")]) }),
            ("absent", .notFound, { self.world.streams[self.INV] = nil }),
            ("unlisted", .alreadySettled, { self.world.removeOpen(W1, self.KEY) }),
            ("reserved", .validation, { self.world.set(W1, "openInvoices", ["trx-nile:#native:2500000": ["invoiceId": .string(self.INV), "expires": .integer(nowMs() + 9_999_999), "reserved": "h1"]]) }),
            ("short", .insufficientBalance, { self.world.streams[invID] = JSONObject([("layer2", ["TRX-NILE": ["#native": ["balance": "2499999"]]])]) }),
        ]
        for (name, code, mutate) in cases {
            setUpWorld()
            mutate()
            let e = await assertThrowsVarnir(try await client.payInvoice(INV))
            XCTAssertEqual(e?.code, code, name)
        }
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAFailedReadIsARetryableErrorNeverNotFound() async throws {
        world.unreadable.insert(INV)
        let e = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testWantsA64HexIdAndATransferContract() async throws {
        let bad = await assertThrowsVarnir(try await client.payInvoice("INV123"))
        XCTAssertEqual(bad?.code, .validation)
        let plain = try world.client()
        let none = await assertThrowsVarnir(try await plain.payInvoice(INV))
        XCTAssertEqual(none?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testALostReplyIsPaidByUsOrUnknown() async throws {
        world.refusals = ["CryptoTransfer - invoice is paid"]
        world.refusalsAfterTransportFailure = true
        let unknown = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(unknown?.code, .outcomeUnknown)

        setUpWorld()
        world.refusals = ["CryptoTransfer - invoice is paid"]
        world.refusalsAfterTransportFailure = true
        world.beforeSubmit = { [weak world] _ in
            world?.streams[self.INV] = self.invoice([("state", "paid"), ("paidBy", .string(invID))])
        }
        let settled = await assertThrowsVarnir(try await client.payInvoice(INV))
        XCTAssertEqual(settled?.code, .alreadySettled)
    }

    private func setUpWorld() {
        world = InvoiceWorld()
        client = try! world.client { $0.transferContract = String(repeating: "c7", count: 32) }
        world.streams[INV] = invoice()
        world.setOpen(W1, KEY, invoiceId: INV, expires: nowMs() + 3_600_000)
        world.streams[invID] = JSONObject([("layer2", ["TRX-NILE": ["#native": ["balance": "2500000"]]])])
    }
}

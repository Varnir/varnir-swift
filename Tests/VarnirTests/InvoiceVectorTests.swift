import Foundation
import XCTest

@testable import Varnir

/// The ledger invoice helpers and the two unsigned transactions, pinned to the
/// shared `invoices.json` (generated from the TypeScript SDK's src/invoices.ts).
final class InvoiceVectorTests: XCTestCase {
    static func v() throws -> JSONValue { try vectors("invoices.json") }

    func testEveryVectorGroupIsDriven() throws {
        let v = try Self.v()
        XCTAssertEqual(v.objectValue?.keys.sorted(), ["cancels", "creates", "ids", "indexKeys", "nextFree", "refusals"])
        let counts = ["ids": 3, "indexKeys": 11, "nextFree": 16, "creates": 3, "cancels": 1, "refusals": 8]
        for (group, count) in counts { XCTAssertEqual(v[group].arrayValue?.count, count, group) }
    }

    func testInvoiceIdIsTheHashOfTheUmid() throws {
        for c in try XCTUnwrap(try Self.v()["ids"].arrayValue) {
            XCTAssertEqual(Invoices.id(ofUmid: c["umid"].stringValue!), c["expected"].stringValue)
        }
    }

    func testIndexKey() throws {
        for c in try XCTUnwrap(try Self.v()["indexKeys"].arrayValue) {
            XCTAssertEqual(
                Invoices.indexKey(network: c["network"].stringValue!, token: c["token"].stringValue, amount: c["amount"].stringValue!),
                c["expected"].stringValue, c["name"].stringValue!)
        }
    }

    func testNextFreeAmount() throws {
        for c in try XCTUnwrap(try Self.v()["nextFree"].arrayValue) {
            let got = Invoices.nextFreeAmount(
                wallet: c["wallet"], network: c["network"].stringValue!, token: c["token"].stringValue,
                amount: c["amount"].stringValue!, now: c["now"].intValue!)
            XCTAssertEqual(got, c["expected"].stringValue, c["name"].stringValue!)
        }
    }

    func testCreateTransactionKeyOrderIsTheSignedBytes() throws {
        for c in try XCTUnwrap(try Self.v()["creates"].arrayValue) {
            let i = c["input"]
            let tx = Transactions.invoiceCreate(
                creator: i["creator"].stringValue!, wallet: i["wallet"].stringValue!, network: i["network"].stringValue!,
                token: i["token"].stringValue ?? nativeTokenKey, amount: i["amount"].stringValue!,
                expires: i["expires"].intValue!, contract: i["contract"].stringValue!,
                namespace: i["namespace"].stringValue!, expire: c["expireAt"].intValue!)
            XCTAssertEqual(try tx.canonicalString, c["json"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(JSONValue.object(tx), c["expected"], c["name"].stringValue!)
        }
    }

    func testCancelTransactionKeyOrderIsTheSignedBytes() throws {
        for c in try XCTUnwrap(try Self.v()["cancels"].arrayValue) {
            let i = c["input"]
            let tx = Transactions.invoiceCancel(
                creator: i["creator"].stringValue!, invoice: i["invoice"].stringValue!, wallet: i["wallet"].stringValue!,
                contract: i["contract"].stringValue!, namespace: i["namespace"].stringValue!,
                expire: c["expireAt"].intValue!)
            XCTAssertEqual(try tx.canonicalString, c["json"].stringValue, c["name"].stringValue!)
        }
    }

    func testAmountTakenRefusal() throws {
        for c in try XCTUnwrap(try Self.v()["refusals"].arrayValue) {
            XCTAssertEqual(Invoices.parseAmountTaken(c["message"].stringValue!), c["expected"].stringValue, c["message"].stringValue!)
        }
    }

    func testTheTokenIsTheWholeString() {
        XCTAssertEqual(Invoices.token("0xAB\n"), "0xAB\n")
        XCTAssertEqual(Invoices.token("0xAB"), "0xab")
        XCTAssertEqual(Invoices.token(nil), "#native")
    }
}

/// The ledger-invoice follow-ups, pinned to the shared `invoices-followups.json`
/// (generated from the TypeScript SDK: entryUmidCandidates, invoiceTermsFor,
/// buildInvoiceCreate with a member-signed tenant, ledgerInvoiceMinimumProblem).
final class InvoiceFollowupVectorTests: XCTestCase {
    static func v() throws -> JSONValue { try vectors("invoices-followups.json") }

    func testEveryVectorGroupIsDriven() throws {
        let v = try Self.v()
        XCTAssertEqual(v.objectValue?.keys.sorted(), ["depositMinimums", "entryUmids", "invoiceTerms", "tenancyCreates"])
        let counts = ["entryUmids": 2, "invoiceTerms": 9, "tenancyCreates": 2, "depositMinimums": 22]
        for (group, count) in counts { XCTAssertEqual(v[group].arrayValue?.count, count, group) }
    }

    func testEntryUmidsAreTheHashesOfTheSerialisedBytes() throws {
        for c in try XCTUnwrap(try Self.v()["entryUmids"].arrayValue) {
            let name = c["name"].stringValue!
            // This SDK's own serialisation of the entry must be the bytes the vector hashed.
            let entry = try XCTUnwrap(c["entry"].objectValue)
            let sent = try entry.canonicalString
            XCTAssertEqual(sent, c["json"].stringValue, name)
            let got = try Invoices.entryUmidCandidates(tx: try XCTUnwrap(c["entry"]["$tx"].objectValue), envelope: sent)
            XCTAssertEqual(got.map { JSONValue.string($0) }, c["expected"].arrayValue, name)
        }
    }

    func testInvoiceTerms() throws {
        for c in try XCTUnwrap(try Self.v()["invoiceTerms"].arrayValue) {
            let name = c["name"].stringValue!
            do {
                let fees = try Invoices.termsFor(
                    master: c["master"], version: c["version"].intValue!, network: c["network"].stringValue!,
                    token: c["token"].stringValue)
                XCTAssertTrue(c["error"].isNull, "\(name): expected \(c["error"])")
                XCTAssertEqual(fees.json, c["expected"], name)
            } catch let error as VarnirError {
                XCTAssertEqual(error.message, c["error"].stringValue, name)
            }
        }
    }

    func testTenancyCreatesKeyOrderIsTheSignedBytes() throws {
        for c in try XCTUnwrap(try Self.v()["tenancyCreates"].arrayValue) {
            let i = c["input"]
            let t = i["tenant"]
            func terms(_ v: JSONValue) -> InvoiceFeeTerms? {
                v.isNull ? nil : InvoiceFeeTerms(bps: v["bps"].intValue!, min: v["min"].stringValue!, flat: v["flat"].stringValue!)
            }
            let fees = InvoiceFees(service: terms(t["fees"]["service"])!, deposit: terms(t["fees"]["deposit"]))
            var tx = Transactions.invoiceCreate(
                creator: i["creator"].stringValue!, wallet: i["wallet"].stringValue!, network: i["network"].stringValue!,
                token: i["token"].stringValue!, amount: i["amount"].stringValue!, expires: i["expires"].intValue!,
                contract: i["contract"].stringValue!, namespace: i["namespace"].stringValue!,
                expire: c["expireAt"].intValue!,
                tenant: InvoiceCreateTenant(
                    id: t["id"].stringValue!, version: t["version"].intValue!, shardId: t["shardId"].stringValue!,
                    fees: fees, memberSigned: t["memberSigned"] == .bool(true)))
            // createInvoice appends `$r.tenant` after the builder, as the reference does.
            tx["$r"] = .object(JSONObject([("tenant", .string(t["id"].stringValue!))]))
            XCTAssertEqual(try tx.canonicalString, c["json"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(JSONValue.object(tx), c["expected"], c["name"].stringValue!)
        }
    }

    func testDepositMinimums() throws {
        for c in try XCTUnwrap(try Self.v()["depositMinimums"].arrayValue) {
            let got = Invoices.depositMinimumProblem(
                ledgerCode: c["ledgerCode"].stringValue!, label: c["label"].stringValue!, token: c["token"].stringValue!,
                symbol: c["symbol"].stringValue!, decimals: Int(c["decimals"].intValue!), amountRaw: c["amountRaw"].stringValue!)
            XCTAssertEqual(got, c["expected"].stringValue, c["name"].stringValue!)
            // The label is the registry's, as createInvoice reads it.
            XCTAssertEqual(Networks.registryEntry(c["ledgerCode"].stringValue!)?["label"].stringValue, c["label"].stringValue)
        }
    }
}

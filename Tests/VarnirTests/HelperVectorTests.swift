import Foundation
import XCTest

@testable import Varnir

/// The deterministic helpers every Varnir client shares, pinned to the
/// `core.json` sections generated from the reference: signed messages,
/// lookalike addresses, payout status, plan-limit refusals, Advanced
/// availability, markets-access text, membership masters, order approval,
/// recovery ids and the withdrawal-hold parsers.
final class HelperVectorTests: XCTestCase {
    static func core() throws -> JSONValue { try vectors("core.json") }

    func testSignedMessagesSignRefuseAndVerifyLikeTheReference() throws {
        let v = try Self.core()["signedMessages"]
        XCTAssertEqual(SignedMessage.prefix, v["prefix"].stringValue)
        XCTAssertEqual(Int64(SignedMessage.maxBytes), v["maxBytes"].intValue)
        let privateKey = try XCTUnwrap(v["privateKey"].stringValue)
        let publicKey = try XCTUnwrap(v["publicKey"].stringValue)
        XCTAssertEqual(try Keys.publicKey(forPrivateKey: privateKey), publicKey)
        let signs = try XCTUnwrap(v["sign"].arrayValue)
        XCTAssertFalse(signs.isEmpty)
        for c in signs {
            let message = c["message"].stringValue!
            XCTAssertEqual(SignedMessage.text(message), c["text"].stringValue, "text of \(message.prefix(20))")
            // secp256k1 is RFC 6979 deterministic: byte-identical.
            XCTAssertEqual(try SignedMessage.sign(message, privateKey: privateKey), c["signature"].stringValue)
            XCTAssertTrue(SignedMessage.verify(message, signature: c["signature"].stringValue!, publicKey: publicKey))
        }
        for c in try XCTUnwrap(v["refuse"].arrayValue) {
            let message = c["message"].stringValue!
            XCTAssertEqual(SignedMessage.problem(message), c["problem"].stringValue)
            let error = try? SignedMessage.sign(message, privateKey: privateKey)
            XCTAssertNil(error, "a refused message must not be signed")
        }
        for c in try XCTUnwrap(v["verify"].arrayValue) {
            XCTAssertEqual(
                SignedMessage.verify(
                    c["message"].stringValue!, signature: c["signature"].stringValue!, publicKey: c["publicKey"].stringValue!),
                c["expected"].boolValue, "\(c)")
        }
    }

    /// Post-quantum signing is hedged, so no vector can pin it: sign, then
    /// verify, and never across keys.
    func testPostQuantumSignedMessagesRoundTrip() throws {
        for type in [KeyType.falcon512, .mlDsa65] {
            let key = try Keys.generateKey(type)
            let other = try Keys.generateKey(type)
            let signature = try SignedMessage.sign("I control this wallet.", privateKey: key.privateKey)
            XCTAssertTrue(SignedMessage.verify("I control this wallet.", signature: signature, publicKey: key.publicKey))
            XCTAssertFalse(SignedMessage.verify("I control this wallet!", signature: signature, publicKey: key.publicKey))
            XCTAssertFalse(SignedMessage.verify("I control this wallet.", signature: signature, publicKey: other.publicKey))
        }
    }

    func testFindLookalikeMatchesTheReference() throws {
        let cases = try XCTUnwrap(try Self.core()["findLookalike"].arrayValue)
        XCTAssertGreaterThan(cases.count, 10)
        for c in cases {
            let got = AddressLookalike.find(
                network: c["network"].stringValue!, candidate: c["candidate"].stringValue!,
                trusted: (c["trusted"].arrayValue ?? []).compactMap(\.stringValue))
            let want = c["expected"]
            if want.isNull {
                XCTAssertNil(got, c["name"].stringValue!)
                continue
            }
            XCTAssertEqual(got?.of, want["of"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(got?.level.rawValue, want["level"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(got.map { Int64($0.start) }, want["start"].intValue, c["name"].stringValue!)
            XCTAssertEqual(got.map { Int64($0.end) }, want["end"].intValue, c["name"].stringValue!)
        }
    }

    func testPayoutStatusMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["payoutStatus"].arrayValue) {
            let input = c["input"]
            let view = PayoutStatus.view(
                status: input["status"].stringValue!, outcome: input["outcome"].stringValue, kind: input["kind"].stringValue,
                hold: input["hold"].stringValue, refundAt: input["refundAt"].stringValue)
            let want = c["expected"]
            XCTAssertEqual(view.tone.rawValue, want["tone"].stringValue, "\(input)")
            XCTAssertEqual(view.label, want["label"].stringValue, "\(input)")
            XCTAssertEqual(view.detail, want["detail"].stringValue, "\(input)")
            XCTAssertEqual(view.final, want["final"].boolValue, "\(input)")
        }
    }

    func testParsePlanLimitMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["parsePlanLimit"].arrayValue) {
            let got = PlanLimits.parse(c["body"])
            let want = c["expected"]
            if want.isNull {
                XCTAssertNil(got, "\(c["body"])")
                continue
            }
            let refusal = try XCTUnwrap(got, "\(c["body"])")
            XCTAssertEqual(refusal.limit, want["limit"].stringValue)
            XCTAssertEqual(refusal.planId, want["planId"].stringValue)
            XCTAssertEqual(refusal.planName, want["planName"].stringValue)
            XCTAssertEqual(refusal.count, want["count"].intValue)
            XCTAssertEqual(refusal.cap, want["cap"].intValue)
            XCTAssertEqual(refusal.network, want["network"].stringValue)
            XCTAssertEqual(refusal.stale, want["stale"] == .bool(true))
            XCTAssertEqual(refusal.over, want["over"] == .bool(true))
            XCTAssertEqual(refusal.error, want["error"].stringValue)
        }
    }

    func testAdvancedOfferedOnMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["advancedOfferedOn"].arrayValue) {
            XCTAssertEqual(
                PlanLimits.advancedOfferedOn(c["network"].stringValue!, environment: c["environment"].stringValue!),
                c["expected"].boolValue, "\(c)")
        }
    }

    func testMarketsAccessMessageMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["marketsAccessMessage"].arrayValue) {
            let f = c["fields"]
            XCTAssertEqual(
                MarketsAccess.message(
                    operator: f["operator"].stringValue!, tenant: f["tenant"].stringValue!,
                    identity: f["identity"].stringValue!, nonce: f["nonce"].stringValue!, at: f["at"].intValue!,
                    leave: c["action"].stringValue == "leave"),
                c["expected"].stringValue)
        }
    }

    func testMembershipMasterOfMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["membershipMasterOf"].arrayValue) {
            XCTAssertEqual(TenantMembership.masterOf(c["tm"]), c["expected"].stringValue, "\(c["tm"])")
        }
    }

    func testOrderNeedsApprovalMatchesTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["orderNeedsApproval"].arrayValue) {
            let give = c["give"]
            let key = c["key"]
            XCTAssertEqual(
                try OrderApproval.needsApproval(
                    state: c["state"], keyStake: key["stake"].intValue!, keyPolicy: key["policy"].isNull ? nil : key["policy"],
                    give: Leg(network: give["network"].stringValue!, token: give["token"].stringValue!, amount: give["amount"].stringValue!)),
                c["expected"].boolValue, c["name"].stringValue!)
        }
    }

    func testRecoveryIdsMatchTheReference() throws {
        for c in try XCTUnwrap(try Self.core()["recoveryIds"].arrayValue) {
            let ids = try VarnirClient.recoveryIds(c["publicKey"].stringValue!)
            XCTAssertEqual(ids.recordId, c["recordId"].stringValue)
            XCTAssertEqual(ids.newIdentity, c["newIdentity"].stringValue)
        }
    }

    // MARK: - The withdrawal hold

    static func holdJSON(_ h: TransferHold?) -> JSONValue { ResultsVectorTests.hold(h) }

    func testWithdrawalHoldHelpersMatchTheReference() throws {
        let v = try Self.core()["withdrawalHold"]
        let now = try XCTUnwrap(parseISO8601Ms(v["now"].stringValue!))
        let constants = v["constants"]
        XCTAssertEqual(WithdrawalHold.holdMs, constants["holdMs"].intValue)
        XCTAssertEqual(WithdrawalHold.disableDelayMs, constants["disableDelayMs"].intValue)
        XCTAssertEqual(Int64(WithdrawalHold.maxAttempts), constants["maxAttempts"].intValue)
        XCTAssertEqual(WithdrawalHold.codePattern, constants["codePattern"].stringValue)
        for c in v["withdrawalHoldKey"].arrayValue ?? [] {
            XCTAssertEqual(
                WithdrawalHold.withdrawalKey(network: c["network"].stringValue!, address: c["address"].stringValue!),
                c["expected"].stringValue)
        }
        for c in v["ledgerHoldKey"].arrayValue ?? [] {
            XCTAssertEqual(WithdrawalHold.ledgerKey(identity: c["identity"].stringValue!), c["expected"].stringValue)
        }
        for c in v["holdKeyNetwork"].arrayValue ?? [] {
            XCTAssertEqual(WithdrawalHold.keyNetwork(c["network"].stringValue!), c["expected"].stringValue)
        }
        for c in v["code"].arrayValue ?? [] {
            XCTAssertEqual(WithdrawalHold.normaliseCode(c["code"].stringValue!), c["normalised"].stringValue)
            XCTAssertEqual(WithdrawalHold.isPlausibleCode(c["code"].stringValue!), c["plausible"].boolValue)
        }
        for c in v["holdKindOfDoc"].arrayValue ?? [] {
            XCTAssertEqual(WithdrawalHold.kind(ofDoc: c["doc"]).rawValue, c["expected"].stringValue, "\(c["doc"])")
        }
        for c in try XCTUnwrap(v["parseTransferHold"].arrayValue) {
            let fallback = c["fallback"]
            let got = WithdrawalHold.parse(
                c["raw"], fallbackId: fallback["id"].stringValue,
                fallbackKind: fallback["kind"].stringValue.flatMap(TransferHoldKind.init(rawValue:)), at: now)
            XCTAssertTrue(
                ResultsVectorTests.same(Self.holdJSON(got), c["expected"]),
                "\(c["name"].stringValue!): \(Self.holdJSON(got))")
        }
        for c in try XCTUnwrap(v["holdFromResponses"].arrayValue) {
            let got = WithdrawalHold.fromResponses(
                c["responses"], kind: TransferHoldKind(rawValue: c["kind"].stringValue!)!, at: now)
            XCTAssertTrue(
                ResultsVectorTests.same(Self.holdJSON(got), c["expected"]),
                "\(c["name"].stringValue!): \(Self.holdJSON(got))")
        }
        for c in try XCTUnwrap(v["readWithdrawalHoldSetting"].arrayValue) {
            let s = WithdrawalHold.readSetting(c["stream"], at: now)
            let want = c["expected"]
            XCTAssertEqual(s.enabled, want["enabled"].boolValue, c["name"].stringValue!)
            XCTAssertEqual(s.disableAt, want["disableAt"].stringValue, c["name"].stringValue!)
            XCTAssertEqual(s.configured, want["configured"].boolValue, c["name"].stringValue!)
            XCTAssertEqual(s.known, (want["known"].arrayValue ?? []).compactMap(\.stringValue), c["name"].stringValue!)
        }
    }

    /// Every `core.json` section has a test here or in CoreVectorTests: a
    /// new section nobody reads fails rather than passing silently.
    func testEveryCoreSectionIsRead() throws {
        let read: Set<String> = [
            "$comment", "toRawAmount", "fromRawAmount", "chains", "toLedgerCode", "keyTypeAndIdentity", "signing",
            "txShapes", "classifyRejectionMessage", "repeatRefusals", "signedMessages", "findLookalike", "payoutStatus",
            "parsePlanLimit", "advancedOfferedOn", "marketsAccessMessage", "membershipMasterOf", "orderNeedsApproval",
            "recoveryIds", "withdrawalHold",
        ]
        let sections = Set(try XCTUnwrap(try Self.core().objectValue).keys)
        XCTAssertEqual(sections.subtracting(read), [], "core.json sections nothing here reads")
    }
}

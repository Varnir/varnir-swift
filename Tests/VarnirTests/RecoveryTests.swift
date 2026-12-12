import Foundation
import XCTest

@testable import Varnir

// Social recovery with guardian identities (Varnir.Recovery, identity-v1).
//
// vectors/recovery-guardian.json is THE shared recovery vector file, read by all eight ports. It is generated FROM
// @varnir/chain-client by generate-recovery-guardian.ts (cross-checked there against
// Varnir's live testnet recovery drill) and copied in by copy-vectors.sh (format:
// README-recovery.md beside it). Every builder and posted body is compared as the exact JSON string, signatures
// included: field order is the signed bytes.

/// A faked ledger: `POST /a/stream` reads answered from `replies` (`{default, perNode}`: a flow's `docs` and
/// `perNode`; `"down"` = HTTP 500), every other node POST captured raw and answered as committed. A gateway call is a
/// failure.
final class RecoveryLedger: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private let replies: JSONValue
    private let txReply: String
    private(set) var sent: [(url: String, body: String)] = []
    private(set) var readIds: [String] = []
    private(set) var gatewayCalls: [String] = []

    init(replies: JSONValue, txReply: String) {
        self.replies = replies
        self.txReply = txReply
    }

    private func gateway(_ what: String) -> VarnirError {
        lock.lock()
        gatewayCalls.append(what)
        lock.unlock()
        return VarnirError.unreachable("gateway call: recovery must go to the ledger nodes")
    }

    func send(_ request: Request) async throws -> Response { throw gateway(request.path) }
    func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] { [.failure(gateway(request.path))] }
    func getChecked(_ path: String) async throws -> Response { throw gateway(path) }
    func submit(_ body: String) async throws -> (body: String, hadTransportFailure: Bool) { throw gateway("submit") }

    func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        let body = request.body ?? ""
        if request.path == "/a/stream" {
            let want = (try JSONValue.parse(body))["$streams"].arrayValue?.compactMap(\.stringValue) ?? []
            lock.lock()
            for id in want where !readIds.contains(id) { readIds.append(id) }
            lock.unlock()
            let perNode = replies["perNode"]
            let served = perNode.objectValue?.contains(node) == true ? perNode[node] : replies["default"]
            if served == .string("down") { return Response(status: 500, body: "down") }
            let docs = (served.arrayValue ?? []).filter { doc in want.contains(doc["_id"].stringValue ?? "") }
            return ok(try JSONValue.array(docs).canonicalString)
        }
        lock.lock()
        sent.append((node + request.path, body))
        lock.unlock()
        return ok(txReply)
    }
}

final class RecoveryTests: XCTestCase {
    static func file() throws -> JSONValue { try vectors("recovery-guardian.json") }

    private func strings(_ value: JSONValue) -> [String] { value.arrayValue?.compactMap(\.stringValue) ?? [] }
    private func int(_ value: JSONValue) -> Int { Int(value.intValue ?? 0) }

    func testEveryGroupIsPresentWithItsExactCount() throws {
        let v = try Self.file()
        XCTAssertEqual(
            v.objectValue?.keys.sorted(),
            [
                "$comment", "buildErrors", "builds", "configs", "constants", "context", "flows", "helpers",
                "refusalTable", "refusals",
            ])
        XCTAssertEqual(
            ["refusalTable", "builds", "buildErrors", "configs", "refusals", "flows"].map { v[$0].arrayValue?.count ?? -1 },
            [40, 19, 22, 24, 67, 71])
    }

    func testConstants() throws {
        let c = try Self.file()["constants"]
        XCTAssertEqual(c["scheme"].stringValue, recoveryScheme)
        XCTAssertEqual(c["domains"]["approve"].stringValue, RecoveryDomains.approve)
        XCTAssertEqual(c["domains"]["withdraw"].stringValue, RecoveryDomains.withdraw)
        XCTAssertEqual(c["domains"]["acknowledge"].stringValue, RecoveryDomains.acknowledge)
        XCTAssertEqual(c["domains"]["bond"].stringValue, RecoveryDomains.bond)
        XCTAssertEqual(c["domains"].objectValue?.count, 4)
        XCTAssertEqual(
            [
                "minGuardians", "maxGuardians", "minThreshold", "statementWindowMs", "statementTtlMs", "bondHoldMs",
                "waitMs", "bondRefundPercent", "bondMinCredits", "bondMaxCredits",
            ].map { c[$0].intValue },
            [
                Int64(recoveryMinGuardians), Int64(recoveryMaxGuardians), Int64(recoveryMinThreshold),
                recoveryStatementWindowMs, recoveryStatementTtlMs, recoveryBondHoldMs, recoveryWaitMs,
                Int64(recoveryBondRefundPercent), Int64(recoveryBondMinCredits), Int64(recoveryBondMaxCredits),
            ])
    }

    /// The pure builder a vector names, as the reference's return value.
    private func build(_ builder: String, _ a: JSONValue) throws -> JSONValue {
        func pair(_ io: RecoveryIO) -> JSONValue { .object(JSONObject(["i": .object(io.i), "o": .object(io.o)])) }
        let s = { (k: String) in a[k].stringValue ?? "" }
        switch builder {
        case "setup":
            return .object(
                try recoverySetupInput(owner: s("owner"), guardians: strings(a["guardians"]), threshold: int(a["threshold"])))
        case "update":
            if a["revert"] == .bool(true) { return .object(recoveryRevertInput(owner: s("owner"))) }
            return .object(
                try recoveryUpdateInput(owner: s("owner"), guardians: strings(a["guardians"]), threshold: int(a["threshold"])))
        case "disable": return .object(recoveryDisableInput(owner: s("owner")))
        case "acknowledge":
            return pair(
                recoveryAcknowledgeInput(
                    guardian: s("guardian"), owner: s("owner"), configVersion: int(a["configVersion"]),
                    setupUmid: s("setupUmid")))
        case "bond":
            return .object(
                try recoveryBondInput(
                    payer: s("payer"), newPublicKey: s("newPublicKey"), target: s("target"), credits: int(a["credits"]),
                    now: a["now"].intValue ?? 0))
        case "releaseBond": return .object(recoveryReleaseBondInput(payer: s("payer")))
        case "start":
            return pair(
                try recoveryStartInput(
                    newPublicKey: s("newPublicKey"), type: s("type"), target: s("target"), payer: s("payer"),
                    carryKeys: strings(a["carryKeys"])))
        case "approve":
            let r = try recoveryApproveInput(
                guardian: s("guardian"), record: s("record"), newPublicKey: s("newPublicKey"), target: s("target"),
                carryKeys: strings(a["carryKeys"]), epoch: int(a["epoch"]), now: a["now"].intValue ?? 0)
            return .object(JSONObject(["i": .object(r.i), "o": .object(r.o), "body": .string(r.body)]))
        case "cancel": return pair(recoveryCancelInput(owner: s("owner"), record: s("record")))
        case "finalize": return pair(recoveryFinalizeInput(record: s("record"), target: s("target")))
        case "expire": return pair(recoveryExpireInput(record: s("record"), target: s("target")))
        case "txBody":
            return .object(
                recoveryTxBody(
                    contract: s("contract"), namespace: s("namespace"), entry: s("entry"), i: a["i"].objectValue!,
                    o: a["o"].objectValue, expire: a["expire"].intValue!))
        default:
            XCTFail("recovery-guardian.json names builder \(builder), which nothing here drives")
            return .null
        }
    }

    func testEveryBuildIsTheReferenceBytes() throws {
        for c in try Self.file()["builds"].arrayValue ?? [] {
            let built = try build(c["builder"].stringValue!, c["args"])
            XCTAssertEqual(try built.canonicalString, c["json"].stringValue, c["name"].stringValue!)
        }
    }

    /// Cases a typed port cannot express (README-recovery.md): a fractional number where the type is an integer.
    static let untyped: Set<String> = ["setup-threshold-fraction", "bond-fraction"]

    func testBuildErrorsAreRefusedBeforeSigning() throws {
        for c in try Self.file()["buildErrors"].arrayValue ?? [] {
            let name = c["name"].stringValue!
            if Self.untyped.contains(name) { continue }
            do {
                _ = try build(c["builder"].stringValue!, c["args"])
                XCTFail("\(name): built")
            } catch let error as VarnirError {
                XCTAssertEqual(error.code, .validation, name)
                XCTAssertEqual(error.message, c["message"].stringValue, name)
            }
        }
    }

    func testHelpers() throws {
        let h = try Self.file()["helpers"]
        for c in h["sha256"].arrayValue ?? [] {
            XCTAssertEqual(recoverySha256(c["input"].stringValue!), c["expected"].stringValue)
        }
        for c in h["carryKeysHash"].arrayValue ?? [] {
            XCTAssertEqual(try recoveryCarryKeysHash(strings(c["carryKeys"])), c["expected"].stringValue)
        }
        for c in h["epochOf"].arrayValue ?? [] {
            let record = c["record"].isNull ? nil : c["record"]
            let label = try c.canonicalString
            XCTAssertEqual(
                Int64(recoveryEpochOf(record, guardian: c["guardian"].stringValue!)), c["expected"].intValue, label)
        }
        for c in h["bondSplit"].arrayValue ?? [] {
            let s = recoveryBondSplit(int(c["credits"]))
            XCTAssertEqual([Int64(s.refund), Int64(s.burnt)], [c["expected"]["refund"].intValue!, c["expected"]["burnt"].intValue!])
        }
        for c in h["recoveryIds"].arrayValue ?? [] {
            let ids = try VarnirClient.recoveryIds(c["publicKey"].stringValue!)
            XCTAssertEqual(ids.recordId, c["expected"]["recordId"].stringValue)
            XCTAssertEqual(ids.newIdentity, c["expected"]["newIdentity"].stringValue)
        }
    }

    func testConfigs() throws {
        for c in try Self.file()["configs"].arrayValue ?? [] {
            let name = c["name"].stringValue!
            let config = c["config"].isNull ? nil : RecoveryConfig(raw: c["config"])
            let got = effectiveRecoveryConfig(config, now: c["now"].intValue!)?.raw ?? .null
            XCTAssertEqual(try got.canonicalString, try c["effective"].canonicalString, name)
            XCTAssertEqual(isRecoveryConfigured(config), c["configured"].boolValue, name)
            XCTAssertEqual(acknowledgedGuardians(config), strings(c["acknowledged"]), name)
            XCTAssertEqual(isRecoveryProtected(config), c["protected"].boolValue, name)
        }
    }

    func testRefusals() throws {
        let v = try Self.file()
        let kinds = v["refusalTable"].arrayValue ?? []
        XCTAssertEqual(recoveryRefusals.map(\.kind), kinds.compactMap { $0["kind"].stringValue })
        for (mine, want) in zip(recoveryRefusals, kinds) {
            XCTAssertEqual(mine.match, strings(want["match"]), mine.kind)
            XCTAssertEqual(mine.reason, want["reason"].stringValue, mine.kind)
        }
        for c in v["refusals"].arrayValue ?? [] {
            let message = c["message"].stringValue!
            for input in [recoveryRefusal(message), recoveryRefusal(VarnirError(code: .validation, message: message))] {
                if c["expected"].isNull {
                    XCTAssertNil(input, message)
                } else {
                    XCTAssertEqual(input?.kind, c["expected"]["kind"].stringValue, message)
                    XCTAssertEqual(input?.reason, c["expected"]["reason"].stringValue, message)
                    XCTAssertEqual(input?.message, message)
                }
            }
        }
        XCTAssertNil(recoveryRefusal(nil))
        XCTAssertNil(recoveryRefusal(42))
    }

    // MARK: - Flows

    private func options(_ ctx: JSONValue, _ f: JSONValue, _ ledger: RecoveryLedger) -> VarnirClient.Options {
        let who = f["client"].stringValue!
        let key = ctx[who == "static" ? "newKey" : who]
        let identity = who == "static" ? "" : key["identity"].stringValue!
        var options = VarnirClient.Options(identity: identity.isEmpty ? "ignored" : identity, privateKey: key["privateKey"].stringValue!)
        let o = f["options"]
        options.gateways = strings(ctx["gateways"])
        options.namespace = ctx["namespace"].stringValue!
        options.recoveryContract = o["noRecoveryContract"] == .bool(true) ? nil : ctx["contract"].stringValue
        options.ledgerNodes = strings(o["nodes"].isNull ? ctx["nodes"] : o["nodes"])
        options.allowSingleNodeRecoveryReads = o["allowSingleNodeRecoveryReads"] == .bool(true)
        options.transport = ledger
        return options
    }

    private func run(_ ctx: JSONValue, _ f: JSONValue) async throws {
        let name = f["name"].stringValue!
        let now = ctx["now"].intValue!
        let ledger = RecoveryLedger(
            replies: .object(JSONObject(["default": f["docs"], "perNode": f["perNode"]])),
            txReply: try ctx["txReply"].canonicalString)
        let opts = options(ctx, f, ledger)
        let a = f["args"]
        var result: JSONValue = .null
        var thrown: VarnirError?
        do {
            if f["method"] == "startRecovery" {
                let r = try await VarnirClient.startRecovery(
                    opts, target: a["target"].stringValue!, payer: a["payer"].stringValue!,
                    carryKeys: strings(a["carryKeys"]), clock: { now })
                result = .object(
                    JSONObject([
                        "recordId": .string(r.recordId), "newIdentity": .string(r.newIdentity), "umid": .string(r.umid),
                        "clientIdentity": .string(r.client.identity),
                    ]))
            } else {
                let c = try VarnirClient(opts)
                c.recoveryClock = { now }
                switch f["method"].stringValue! {
                case "setupRecovery":
                    result = .string(try await c.setupRecovery(guardians: strings(a["guardians"]), threshold: int(a["threshold"])))
                case "updateRecovery":
                    result = .string(
                        a["revert"] == .bool(true)
                            ? try await c.revertRecoveryUpdate()
                            : try await c.updateRecovery(guardians: strings(a["guardians"]), threshold: int(a["threshold"])))
                case "disableRecovery": result = .string(try await c.disableRecovery())
                case "cancelRecovery": result = .string(try await c.cancelRecovery(a["recordId"].stringValue!))
                case "acknowledgeGuardian":
                    let e = a["expected"]
                    result = .string(
                        try await c.acknowledgeGuardian(
                            a["owner"].stringValue!,
                            expected: e.isNull ? nil : (int(e["version"]), e["setupUmid"].stringValue!)))
                case "getRecoveryBond": result = try await c.getRecoveryBond().map { .integer(Int64($0)) } ?? .null
                case "bondRecovery":
                    result = .string(
                        try await c.bondRecovery(
                            newPublicKey: a["newPublicKey"].stringValue!, target: a["target"].stringValue!,
                            credits: a["credits"].intValue.map(Int.init)))
                case "releaseRecoveryBond": result = .string(try await c.releaseRecoveryBond())
                case "getRecoveryConfig": result = try await c.getRecoveryConfig(a["identity"].stringValue)?.raw ?? .null
                case "approveRecovery": result = .string(try await c.approveRecovery(a["recordId"].stringValue!))
                case "finalizeRecovery": result = .string(try await c.finalizeRecovery())
                case "expireRecovery": result = .string(try await c.expireRecovery())
                case "getRecovery": result = try await c.getRecovery(a["recordId"].stringValue)?.json ?? .null
                default: XCTFail("\(name): recovery-guardian.json flow \(f["method"]), which nothing here drives")
                }
            }
        } catch let error as VarnirError {
            thrown = error
        }

        let expected = f["expected"]
        let want = (expected["posts"].arrayValue ?? []).map { "\($0["node"].stringValue!) \($0["body"].stringValue!)" }
        XCTAssertEqual(ledger.sent.map { "\($0.url) \($0.body)" }, want, "\(name): the exact request bodies")
        XCTAssertEqual(ledger.readIds, strings(expected["reads"]), name)
        XCTAssertEqual(ledger.gatewayCalls, [], name)
        if expected["error"].isObject {
            XCTAssertEqual(thrown?.code.rawValue, expected["error"]["code"].stringValue, "\(name): \(String(describing: thrown))")
            XCTAssertEqual(thrown?.retryable, expected["error"]["retryable"].boolValue, name)
        } else {
            XCTAssertNil(thrown, "\(name): \(String(describing: thrown))")
            XCTAssertTrue(
                ResultsVectorTests.same(result, expected["result"]),
                "\(name): \((try? result.canonicalString) ?? "") vs \((try? expected["result"].canonicalString) ?? "")")
        }
    }

    func testEveryFlowSendsAndReturnsWhatTheReferenceDid() async throws {
        let v = try Self.file()
        for f in v["flows"].arrayValue ?? [] { try await run(v["context"], f) }
    }

    func testTheStartSignatureVerifiesUnderTheNewKey() async throws {
        let v = try Self.file()
        let f = try XCTUnwrap(v["flows"].arrayValue?.first { $0["name"] == "start" })
        let body = try JSONValue.parse(try XCTUnwrap(f["expected"]["posts"][0]["body"].stringValue))
        XCTAssertTrue(
            Signing.verifyPayload(
                body["$tx"], signature: body["$sigs"]["otk"].stringValue!,
                publicKey: v["context"]["newKey"]["publicKey"].stringValue!))
    }

    func testACancelledRecoveryReadIsCancellationNotUnreachable() async throws {
        let v = try Self.file()
        let ctx = v["context"]
        let f = try XCTUnwrap(v["flows"].arrayValue?.first { $0["name"] == "finalize" })
        let ledger = RecoveryLedger(replies: .object(JSONObject(["default": "down"])), txReply: "{}")
        let client = try VarnirClient(options(ctx, f, ledger))
        let task = Task { () -> Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await client.finalizeRecovery()
                return nil
            } catch {
                return error
            }
        }
        let thrown = await task.value
        XCTAssertTrue(thrown is CancellationError, "got \(String(describing: thrown))")
        XCTAssertTrue(ledger.sent.isEmpty)
    }

    func testNoLedgerNodesIsValidationBeforeAnythingIsSigned() async throws {
        let ctx = try Self.file()["context"]
        var options = VarnirClient.Options(
            identity: ctx["owner"]["identity"].stringValue!, privateKey: ctx["owner"]["privateKey"].stringValue!)
        options.gateways = strings(ctx["gateways"])
        options.recoveryContract = ctx["contract"].stringValue
        let ledger = RecoveryLedger(replies: .null, txReply: "{}")
        options.transport = ledger
        let error = await assertThrowsVarnir(try await VarnirClient(options).disableRecovery())
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(ledger.sent.isEmpty)
    }
}

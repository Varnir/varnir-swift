import Foundation
import XCTest

@testable import Varnir

/// The wave 1 behaviour no shared vector can see (each marked NOT PINNED in
/// the source), transcribed from the TypeScript reference and pinned here.
final class WaveOneBehaviourTests: XCTestCase {
    typealias R = RequestVectorTests
    static let identity = R.identity
    static let other = R.other
    static let future = "2099-01-01T00:00:00.000Z"

    static func committed(_ extra: String = "") -> String {
        #"{"$umid":"\#(String(repeating: "ab", count: 32))","$summary":{"total":4,"vote":4,"commit":1},"$streams":{"new":[],"updated":[]}\#(extra)}"#
    }

    static let holdResponses =
        #","$responses":[[{"id":"X","partitions":{}},{"id":"HOLDL2","hold":{"kind":"l2","state":"held","until":"2099-01-01T00:00:00.000Z"}}]]"#

    // MARK: - The client's memory of holds

    func testASendThatReportedAHoldIsRefusedByUmidUntilItIsCancelled() async throws {
        let cancelled = Counter()
        let (client, t) = try R.makeClient { request in
            if request.path == "/orders" { return ok("[]") }
            if request.path == "/console/stream/HOLDL2" {
                let state = cancelled.peek > 0 ? "cancelled" : "held"
                return ok(#"{"to":"\#(Self.other)","hold":{"id":"HOLDL2","kind":"l2","until":"\#(Self.future)","state":"\#(state)"}}"#)
            }
            if request.path.hasPrefix("/receipt/") { return ok(#"{"success":true}"#) }
            if request.body?.contains("holdcancel") == true { _ = cancelled.next() }
            return ok(Self.committed(Self.holdResponses))
        }
        let sent = try await client.transferOnLedger(chain: R.chain, toIdentity: Self.other, amount: "1.5")
        XCTAssertEqual(sent.hold?.id, "HOLDL2")
        XCTAssertFalse(sent.settled, "a held payment has not reached its recipient")

        // Only the umid: the client remembers the hold its own send reported.
        let held = await assertThrowsVarnir(try await client.waitForTransfer(sent.umid, interval: 0))
        XCTAssertEqual(held?.code, .withdrawalHeld)
        XCTAssertEqual(held?.holdId, "HOLDL2")
        XCTAssertEqual(held?.holdUntil, Self.future)

        _ = try await client.cancelHeldTransfer("HOLDL2")
        // Forgotten on cancel: the umid alone is polled as normal now.
        t.clear()
        let receipt = try await client.waitForTransfer(sent.umid, interval: 0)
        XCTAssertEqual(receipt["success"], .bool(true))
        XCTAssertEqual(t.captured.map(\.path), ["/receipt/\(sent.umid)"])
    }

    /// A held payinvoice records `invoice: {id, wallet, key, tenantId}` on its
    /// l2.hold stream; the contract refuses the cancel unless it names that
    /// wallet as `$o.wallet`. A plain ledger hold sends `$o.hold` alone.
    func testCancellingAHeldInvoicePaymentNamesTheInvoiceWallet() async throws {
        let wallet = String(repeating: "9", count: 64)
        func outputs(_ doc: String) async throws -> String {
            let (client, t) = try R.makeClient { request in
                if request.path == "/console/stream/HOLDL2" { return ok(doc) }
                return ok(Self.committed())
            }
            _ = try await client.cancelHeldTransfer("HOLDL2")
            let body = try XCTUnwrap(t.captured.compactMap(\.body).first { $0.contains("holdcancel") })
            return try JSONValue.parse(body)["$tx"]["$o"].canonicalString
        }
        let invoiceDoc = #"{"to":"\#(Self.other)","invoice":{"id":"\#(String(repeating: "b", count: 64))","wallet":"\#(wallet)","key":"niles:#native:5","tenantId":null},"hold":{"id":"HOLDL2","kind":"l2","until":"\#(Self.future)","state":"held"}}"#
        let plainDoc = #"{"to":"\#(Self.other)","hold":{"id":"HOLDL2","kind":"l2","until":"\#(Self.future)","state":"held"}}"#
        let withWallet = try await outputs(invoiceDoc)
        XCTAssertEqual(withWallet, #"{"hold":{"$stream":"HOLDL2"},"wallet":{"$stream":"\#(wallet)"}}"#)
        let plain = try await outputs(plainDoc)
        XCTAssertEqual(plain, #"{"hold":{"$stream":"HOLDL2"}}"#)
    }

    func testWaitForTransferTimesOutWithAPlainError() async throws {
        let (client, _) = try R.makeClient { _ in ok("Invalid UMID") }
        do {
            _ = try await client.waitForTransfer("U1", timeout: 0.05, interval: 0.01)
            XCTFail("expected a timeout")
        } catch let error as WaitTimeoutError {
            XCTAssertEqual(error.description, "Transfer U1 had not completed after 50ms.")
        }
    }

    // MARK: - The reserved-balance guard when the book cannot be read

    /// Neither `/book/orders` nor `/orders` answers.
    static func bookDown(_ request: Request) throws -> Response {
        if request.path == "/orders" { throw VarnirError.unreachable("book down") }
        if request.verb == .get { return ok(##"{"layer2":{"TRX-NILE":{"#native":{"balance":"9000000"}}}}"##) }
        return ok(committed())
    }

    func testAnUnreadableBookIsWarnedAndTheSendProceeds() async throws {
        let warnings = Recorder()
        let (client, t) = try R.makeClient({ try Self.bookDown($0) }) { options in
            options.advisoryWarning = { warnings.add($0) }
        }
        _ = try await client.transferOnLedger(chain: R.chain, toIdentity: Self.other, amount: "1.5")
        XCTAssertTrue(t.captured.contains { $0.verb == .post && $0.path == "/" }, "the transfer went out")
        XCTAssertEqual(warnings.values.count, 1)
        XCTAssertTrue(warnings.values.first?.hasPrefix("[varnir] transferOnLedger: could not read open orders") ?? false)
    }

    func testStrictReservedGuardRefusesWhenTheBookCannotBeRead() async throws {
        let warnings = Recorder()
        let (client, t) = try R.makeClient({ try Self.bookDown($0) }) { options in
            options.strictReservedGuard = true
            options.advisoryWarning = { warnings.add($0) }
        }
        let error = await assertThrowsVarnir(
            try await client.transferOnLedger(chain: R.chain, toIdentity: Self.other, amount: "1.5"))
        XCTAssertEqual(error?.code, .nodeUnreachable)
        XCTAssertTrue(error?.message.contains("strictReservedGuard is set") ?? false, error?.message ?? "")
        XCTAssertFalse(t.captured.contains { $0.verb == .post }, "nothing was submitted")
        XCTAssertTrue(warnings.values.isEmpty)
    }

    func testGetBalancesWarnsWhenTheBookCannotBeRead() async throws {
        let warnings = Recorder()
        let (client, _) = try R.makeClient({ try Self.bookDown($0) }) { options in
            options.advisoryWarning = { warnings.add($0) }
        }
        let balances = try await client.getBalances()
        XCTAssertEqual(balances.map(\.reservedKnown), [false])
        XCTAssertTrue(warnings.values.first?.hasPrefix("[varnir] getBalances: could not read open orders") ?? false)
    }

    // MARK: - The owner-key gate

    /// A held payinvoice's release needs the invoice's streams as outputs, which
    /// speedUpTransfer does not name: it refuses before anything is signed.
    func testSpeedingUpAHeldInvoicePaymentIsRefusedBeforeAnythingIsSent() async throws {
        let key = try Keys.generateKey(.secp256k1)
        let identity = try Keys.computeIdentity(key.publicKey)
        let invoiceDoc = #"{"to":"\#(Self.other)","invoice":{"id":"\#(String(repeating: "b", count: 64))","wallet":"\#(String(repeating: "9", count: 64))","key":"niles:#native:5","tenantId":null},"hold":{"id":"HOLDL2","kind":"l2","until":"\#(Self.future)","state":"held"}}"#
        let transport = FakeTransport { request in
            if request.path == "/console/stream/HOLDL2" { return ok(invoiceDoc) }
            return ok(Self.committed())
        }
        var options = VarnirClient.Options(identity: identity, privateKey: key.privateKey)
        options.gateways = ["https://gateway.test"]
        options.transferContract = R.cryptoTransfer
        options.transport = transport
        let client = try VarnirClient(options)
        do {
            _ = try await client.speedUpTransfer("HOLDL2", code: "ABCD EFGH JKMN PQRS")
            XCTFail("a held invoice payment must not be sped up")
        } catch let error as VarnirError {
            XCTAssertEqual(error.code, .validation)
        }
        XCTAssertFalse(transport.captured.contains { ($0.body ?? "").contains("holdrelease") }, "nothing was submitted")
    }

    /// Decision D3 + review M2 (chain-client speedUpTransfer): while a hold's
    /// `tenantFee` is "held" the release names that shard as `$o.tenant` and
    /// enters at the tenancy family's node (the parent's for a sub-tenancy,
    /// read from the shard's copy); a settled fee names nothing.
    func testAHoldHoldingItsTenancyFeeNamesTheShardAndEntersAtTheTenancyFamilyNode() async throws {
        let key = try Keys.generateKey(.secp256k1)
        let identity = try Keys.computeIdentity(key.publicKey)
        let nodes = ["https://n1.test", "https://n2.test", "https://n3.test", "https://n4.test"]
        // Ids whose entry node is neither the first node nor each other's, so
        // the check cannot pass by coincidence.
        func pick(_ avoid: [String]) -> String {
            "123456789abcdef".map { String(repeating: String($0), count: 64) }
                .first { !avoid.contains(EntryNode.order(nodes, for: $0)[0]) }!
        }
        let tenant = pick([nodes[0]])
        let parent = pick([nodes[0], EntryNode.order(nodes, for: tenant)[0]])
        let shard = String(repeating: "7", count: 64)
        let released = Self.committed(#","$responses":[{"hold":{"id":"HOLDL2","kind":"l2","state":"released-early","until":"2099-01-01T00:00:00.000Z","failedAttempts":0}}]"#)
        let cases: [(String, String?, String?)] = [
            ("held", #"{"kind":"varnir.tenant.shard","tenantId":"\#(tenant)"}"#, tenant),
            ("held", #"{"kind":"varnir.tenant.shard","tenantId":"\#(tenant)","copy":{"parentId":"\#(parent)"}}"#, parent),
            ("paid", nil, nil),
        ]
        for (state, shardDoc, family) in cases {
            let holdDoc = #"{"to":"\#(Self.other)","tenantFee":{"state":"\#(state)","tenantId":"\#(tenant)","shard":"\#(shard)","fee":"105","asset":"sep:#native"},"hold":{"id":"HOLDL2","kind":"l2","until":"\#(Self.future)","state":"held","failedAttempts":0}}"#
            let transport = NodeFakeTransport(
                gateway: { request in
                    if request.path == "/console/stream/HOLDL2" { return ok(holdDoc) }
                    if let shardDoc, request.path == "/console/stream/\(shard)" { return ok(shardDoc) }
                    if request.verb == .post { return ok(released) }
                    return Response(status: 404, body: #"{"error":"Stream not found"}"#)
                },
                node: { _, _ in ok(released) })
            var options = VarnirClient.Options(identity: identity, privateKey: key.privateKey)
            options.gateways = ["https://gateway.test"]
            options.ledgerNodes = nodes
            options.transferContract = R.cryptoTransfer
            options.transport = transport
            _ = try await VarnirClient(options).speedUpTransfer("HOLDL2", code: "ABCD EFGH JKMN PQRS")
            let viaGateway: String? = transport.gateways.last(where: { ($0.body ?? "").contains("holdrelease") })?.body
            let sent: String = try XCTUnwrap(transport.nodes.last?.request.body ?? viaGateway)
            let tx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
            let o = try XCTUnwrap((tx["$tx"] as? [String: Any])?["$o"] as? [String: Any])
            if let family {
                XCTAssertEqual((o["tenant"] as? [String: Any])?["$stream"] as? String, shard)
                XCTAssertEqual(transport.nodes.last?.node, EntryNode.order(nodes, for: family)[0], "enters at the tenancy family's node")
            } else {
                XCTAssertNil(o["tenant"], "a settled fee names no shard")
                XCTAssertTrue(transport.nodes.isEmpty, "a release that writes no shard goes the usual way")
            }
        }
    }

    /// An owner key hashes to its identity: no authority read is needed.
    func testAnOwnerKeyThatHashesToItsIdentityNeedsNoRead() async throws {
        let key = try Keys.generateKey(.secp256k1)
        let identity = try Keys.computeIdentity(key.publicKey)
        let transport = FakeTransport { request in
            if request.path == "/console/stream/HOLDL1" {
                return ok(#"{"toAddress":"T","hold":{"id":"HOLDL1","kind":"l1","until":"2099-01-01T00:00:00.000Z","state":"held"}}"#)
            }
            return ok(Self.committed(#","$responses":[{"hold":{"id":"HOLDL1","state":"released-early","until":"2099-01-01T00:00:00.000Z"}}]"#))
        }
        var options = VarnirClient.Options(identity: identity, privateKey: key.privateKey)
        options.gateways = ["https://gateway.test"]
        options.transferContract = R.cryptoTransfer
        options.transport = transport
        let client = try VarnirClient(options)
        let result = try await client.speedUpTransfer("HOLDL1", code: "ABCD EFGH JKMN PQRS")
        XCTAssertTrue(result.released)
        XCTAssertFalse(transport.captured.contains { $0.path.contains("%3Astream") }, "no authority read")
    }

    // MARK: - setWithdrawalHold's effectiveAt

    func testTurningProtectionOnTakesEffectAtTheSubmitTime() async throws {
        let (client, _) = try R.makeClient { _ in ok(Self.committed()) }
        let before = nowMs()
        let result = try await client.setWithdrawalHold(true)
        let at = try XCTUnwrap(parseISO8601Ms(result.effectiveAt))
        XCTAssertTrue((before...nowMs()).contains(at), result.effectiveAt)
    }

    func testTurningProtectionOffFallsBackToTwentyFourHoursWhenNothingSaysWhen() async throws {
        let (client, _) = try R.makeClient { request in
            if request.path.hasSuffix("%3Astream") { return ok(R.ownerMeta) }
            if request.verb == .get { return ok(#"{"restrictions":{}}"#) }
            return ok(Self.committed())
        }
        let before = nowMs()
        let result = try await client.setWithdrawalHold(false)
        let at = try XCTUnwrap(parseISO8601Ms(result.effectiveAt))
        XCTAssertTrue((before + WithdrawalHold.disableDelayMs...nowMs() + WithdrawalHold.disableDelayMs).contains(at))
    }

    // MARK: - learnKnownAddresses validation

    func testLearnKnownAddressesRefusesBadIdsBeforeAnyRequest() async throws {
        let (client, t) = try R.makeClient { _ in ok(Self.committed()) }
        let bad = await assertThrowsVarnir(try await client.learnKnownAddresses(["abc"]))
        XCTAssertEqual(bad?.code, .validation)
        let none = await assertThrowsVarnir(try await client.learnKnownAddresses([], ledgerTransferUmids: []))
        XCTAssertEqual(none?.code, .validation)
        XCTAssertTrue(t.captured.isEmpty)
    }

    // MARK: - leaveTenant

    func testLeavingYourOwnIdentityIsRefused() async throws {
        let (client, t) = try R.makeClient({ _ in ok(Self.committed()) }) { $0.tenantsContract = R.tenantsContract }
        let error = await assertThrowsVarnir(try await client.leaveTenant(tenantId: Self.identity))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(t.captured.isEmpty)
    }

    // MARK: - watchPendingApprovals

    func testWatchPendingApprovalsReportsEachIdOnceAndKeepsGoingAfterAnError() async throws {
        let polls = Counter()
        let (client, _) = try R.makeClient { request in
            if request.path == "/console/stream/\(Self.identity)" {
                // Poll 2 fails; every other poll lists P1 (and P2 from poll 3).
                let n = polls.next()
                if n == 2 { throw VarnirError.unreachable("down") }
                let p2 = n >= 3 ? #","P2":{"umid":"U2"}"# : ""
                return ok(#"{"pendingTreasury":{"P1":{"umid":"U1"}\#(p2)}}"#)
            }
            return ok(#"{"requiresTreasury":true,"umid":"U","request":{},"expiresAt":"2099-01-01T00:00:00.000Z"}"#)
        }
        let seen = Recorder()
        let errors = Counter()
        let stop = client.watchPendingApprovals(interval: 0.02, onError: { _ in _ = errors.next() }) { approval in
            seen.add(approval.id)
        }
        // The first poll runs at once, not after one interval.
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(seen.values, ["P1"])
        for _ in 0..<100 where seen.values.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        stop()
        let after = polls.peek
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(seen.values, ["P1", "P2"], "each id once, in order")
        XCTAssertGreaterThanOrEqual(errors.peek, 1, "the failed poll went to onError")
        XCTAssertLessThanOrEqual(polls.peek, after + 1, "stopping stops the polling")
    }

    // MARK: - addKey's client-side refusals

    func testAddKeyRefusalsComeBeforeAnythingIsSigned() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasSuffix("%3Astream") {
                return ok(#"{"authorities":[{"public":"\#(R.ownWireKey)","type":"secp256k1","stake":100,"expire":"2099-01-01T00:00:00Z"}]}"#)
            }
            return ok(#"{"restrictions":{}}"#)
        }
        let key = R.publicKey
        var errors: [VarnirError?] = []
        errors.append(
            await assertThrowsVarnir(try await client.addKey(publicKey: key, role: .offledger, approvalThreshold: .all("0"))))
        errors.append(
            await assertThrowsVarnir(try await client.addKey(publicKey: key, role: .proposer, approvalThreshold: .all("0"))))
        errors.append(
            await assertThrowsVarnir(
                try await client.addKey(
                    publicKey: key, role: .proposer, policy: SpendPolicy(rules: [("SEP:#native", AssetRule(periodCap: "5"))]))))
        errors.append(await assertThrowsVarnir(try await client.addKey(publicKey: key, role: .proposer, keyType: .mlDsa65)))
        errors.append(
            await assertThrowsVarnir(try await client.addKey(publicKey: key, role: .proposer, expire: "2030-01-01T00:00:00")))
        errors.append(
            await assertThrowsVarnir(try await client.addKey(publicKey: key, role: .proposer, expire: "2020-01-01T00:00:00Z")))
        errors.append(
            await assertThrowsVarnir(
                try await client.addKey(publicKey: R.ownWireKey, role: .proposer, expire: "2099-01-01T00:00:00Z")))
        // The only key with no expiry would be this one: lockout.
        let (lone, _) = try R.makeClient { request in
            if request.path.hasSuffix("%3Astream") {
                return ok(#"{"authorities":[{"public":"\#(R.ownWireKey)","type":"secp256k1","stake":100,"expire":"2099-01-01T00:00:00Z"},{"public":"\#(key)","type":"secp256k1","stake":1}]}"#)
            }
            return ok(#"{"restrictions":{}}"#)
        }
        errors.append(
            await assertThrowsVarnir(try await lone.addKey(publicKey: key, role: .proposer, expire: "2099-01-01T00:00:00Z")))
        XCTAssertEqual(errors.map { $0?.code }, Array(repeating: .validation, count: 8), "\(errors)")
        XCTAssertFalse(t.captured.contains { $0.verb == .post }, "nothing was submitted")
    }

    /// Adding an attached key replaces it, so this would leave the identity
    /// with no owner. The key the identity was computed from is the owner's,
    /// and so is the key that signs the change (`R.ownWireKey`).
    func testAddKeyRefusesTheOwnerKeyInEveryRole() async throws {
        let (signer, sent) = try R.makeClient { _ in ok(Self.committed()) }
        let founded = try Keys.computeIdentity(R.publicKey)
        let (founder, founderSent) = try R.makeClient({ _ in ok(Self.committed()) }) { $0.identity = founded }
        for (client, key) in [
            (signer, R.ownWireKey), (signer, String(R.ownWireKey.dropFirst(2)).uppercased()), (founder, R.publicKey),
        ] {
            var errors = [await assertThrowsVarnir(try await client.addKey(publicKey: key, keyType: .secp256k1))]
            for role in [KeyRole.proposer, .dual, .verifier, .readonly, .offledger] {
                errors.append(await assertThrowsVarnir(try await client.addKey(publicKey: key, role: role)))
            }
            for error in errors {
                XCTAssertEqual(error?.code, .validation)
                XCTAssertTrue(error?.message.contains("own stake-100 owner key") ?? false, "\(String(describing: error))")
            }
        }
        XCTAssertTrue(sent.captured.isEmpty && founderSent.captured.isEmpty, "nothing was sent")
    }

    func testAddKeyWithAnExpireCarriesItOnTheAuthority() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasSuffix("%3Astream") { return ok(R.ownerMeta) }
            if request.verb == .get { return ok(#"{"restrictions":{}}"#) }
            return ok(Self.committed())
        }
        _ = try await client.addKey(publicKey: R.publicKey, role: .readonly, expire: "2099-01-01T00:00:00Z")
        let body = try JSONValue.parse(try XCTUnwrap(t.captured.last?.body))
        XCTAssertEqual(
            try body["$tx"]["$i"]["owner"].canonicalString,
            #"{"$stream":"\#(Self.identity)","read":true,"add":{"public":"\#(R.publicKey)","type":"secp256k1","expire":"2099-01-01T00:00:00Z"}}"#)
    }

    // MARK: - useApiKey

    func testUseApiKeyRefusesHalfAPairOrAMismatchedOne() throws {
        let (client, _) = try R.makeClient { _ in ok("{}") }
        XCTAssertThrowsError(try client.useApiKey(privateKey: R.apiPrivateKey, publicKey: ""))
        XCTAssertThrowsError(try client.useApiKey(privateKey: R.apiPrivateKey, publicKey: R.publicKey))
    }

    /// Ledger transactions and the payout-speed record always sign with the
    /// onboarding key, whatever is attached.
    func testAnAttachedApiKeyNeverSignsTheSpeedRecord() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasPrefix("/wallets/by-address/") { return R.notFound }
            if request.path == "/orders" { return ok("[]") }
            if request.path == "/api/withdrawals/speed" { return ok(#"{"ok":true}"#) }
            return ok(Self.committed())
        }
        client.withdrawalSpeedRetryDelay = 0
        try client.useApiKey(privateKey: R.apiPrivateKey, publicKey: try Keys.publicKey(forPrivateKey: R.apiPrivateKey))
        _ = try await client.send(chain: R.chain, to: R.address, amount: "1.5", speed: .instant)
        let speed = try XCTUnwrap(t.captured.first { $0.path == "/api/withdrawals/speed" })
        XCTAssertEqual(header(speed, "X-Varnir-Api-Key"), R.ownWireKey)
    }

    // MARK: - Recovery
    // The guardian-key recovery client is pinned by RecoveryTests.swift (recovery-guardian.json).

    func testAnUnderlyingErrorIsCarriedButIgnoredByEquality() throws {
        var error = VarnirError(code: .nodeUnreachable, message: "could not read")
        error.underlying = VarnirError.unreachable("down")
        let underlying = try XCTUnwrap(error.underlying as? VarnirError)
        XCTAssertEqual(underlying.message, "down")
        var plain = error
        plain.underlying = nil
        XCTAssertEqual(plain, error)
        XCTAssertNil(VarnirError.unreachable("x").underlying)
    }

    func testRecoveryNeedsItsContractId() async throws {
        let (client, t) = try R.makeClient({ _ in ok("{}") }) { $0.recoveryContract = nil }
        let error = await assertThrowsVarnir(try await client.disableRecovery())
        XCTAssertTrue(error?.message.contains("recoveryContract") ?? false)
        XCTAssertTrue(t.captured.isEmpty)
    }

    // MARK: - placeOrder

    /// Judged free to rest, but the gateways' approval gate says otherwise:
    /// that SAME signed order is raised for approval, once.
    func testAnOrderTheGatewaysGateIsRaisedForApproval() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasSuffix("%3Astream") { return ok(R.ownerMeta) }
            if request.path == "/orders" { return ok("[]") }
            if request.path == "/order" {
                return ok(#"{"status":"fail","code":"APPROVAL_REQUIRED","error":"Order needs approval"}"#)
            }
            if request.verb == .get { return ok(#"{"restrictions":{}}"#) }
            return ok(Self.committed(#","$responses":[{"proposal":"PROP1","expiresAt":"2099-01-01T00:00:00.000Z"}]"#))
        }
        let placed = try await client.placeOrder(
            give: OrderLeg(chain: R.chain, amount: "1.5"), want: OrderLeg(chain: R.chain, amount: "1.5"),
            expireMs: R.orderExpire)
        guard case .awaitingApproval(let awaiting) = placed else { return XCTFail("expected a proposal, got \(placed)") }
        XCTAssertEqual(awaiting.proposal, "PROP1")
        let proposed = try JSONValue.parse(try XCTUnwrap(t.captured.last?.body))["$tx"]
        XCTAssertEqual(proposed["$entry"], "proposeOrder")
        XCTAssertEqual(try proposed["$i"]["maker"]["order"].canonicalString, try JSONValue.object(awaiting.signed.order.raw).canonicalString)
    }

    // MARK: - The wallet check flow

    static let address = R.address

    static func quoteBody(depth: String = "basic", free: Bool = false) -> String {
        #"{"depth":"\#(depth)","size":"small","multisig":false,"premium":false,"service":"check","priceKeys":["check.\#(depth == "basic" ? "basic" : "deep.s")"],"breakdown":[{"key":"check.\#(depth == "basic" ? "basic" : "deep.s")","credits":20}],"price":20,"cap":1000,"ref":"c1.\#(depth == "basic" ? "b" : "d")s00.1fy5dzpc0.AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB","notAfter":4070908800000,"holdMs":900000,"freeEligible":\#(free),"freeReason":null,"freeNextAt":null,"disclaimer":"d"}"#
    }

    static let resultBody =
        #"{"id":"0123456789abcdef0123456789abcdef","report":{"v":1,"chain":"tron","address":"\#(address)","depth":"basic","generatedAt":1,"engineVersion":1,"score":{"value":72,"band":{"id":"normal","min":60,"label":"Normal"},"signals":[],"top3":[],"confidence":"high","notEnoughHistory":false,"scoringVersion":1},"adjustment":null,"writer":{"walletType":{"kind":"personal","confidence":"high","why":"x"},"headline":"h","facts":[],"patterns":[],"changes":[],"caveats":[]},"verification":{"spotChecks":3,"passed":3,"verified":true},"disclaimer":"d"},"score":72,"band":"normal","cached":false,"older":false,"checkedAt":1,"depth":"basic","requestedDepth":"basic","price":20,"charged":true,"free":false,"chargePending":false,"verified":true,"share":null,"disclaimer":"d"}"#

    /// TronGrid, scripted: an account with no history.
    final class TronGrid: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        let firstStatus: Int

        init(firstStatus: Int = 200) { self.firstStatus = firstStatus }

        var seen: [String] {
            lock.lock()
            defer { lock.unlock() }
            return urls
        }

        /// Records a read; true for the first.
        private func record(_ url: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            urls.append(url)
            return urls.count == 1
        }

        var fetch: WalletCheckFetch {
            { url in
                if self.record(url) && self.firstStatus != 200 { return (self.firstStatus, nil) }
                return (200, Self.answer(url))
            }
        }

        static func answer(_ url: String) -> JSONValue {
            let text =
                url.contains("/transactions")
                ? #"{"data":[],"meta":{}}"# : #"{"data":[{"balance":1000,"create_time":1600000000000}]}"#
            return try! JSONValue.parse(text)
        }
    }

    static var fastRead: WalletCheckFetchOptions {
        var options = WalletCheckFetchOptions()
        options.maxRps = 1000
        options.startRps = 1000
        options.rpsMarginMs = 0
        return options
    }

    func testCheckWalletQuotesReadsHoldsAndRuns() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasPrefix("/api/check/quote") { return ok(Self.quoteBody()) }
            if request.path == "/api/check" { return ok(Self.resultBody) }
            return ok(Self.committed())
        }
        let grid = TronGrid()
        let result = try await client.checkWallet(address: Self.address, fetch: grid.fetch, fetchOptions: Self.fastRead)
        XCTAssertEqual(result.score, 72)
        XCTAssertEqual(result.ref, "c1.bs00.1fy5dzpc0.AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB")
        XCTAssertEqual(grid.seen.count, 4, "account, transfers, before-window, txs: \(grid.seen)")
        XCTAssertTrue(grid.seen[0].hasPrefix("https://api.trongrid.io/v1/accounts/\(Self.address)"))

        // The hold: Varnir.Plans holdService, owner-signed, before the run.
        let paths = t.captured.map(\.path)
        XCTAssertEqual(paths, ["/api/check/quote?depth=basic&identity=\(Self.identity)", "/", "/api/check"])
        let hold = try JSONValue.parse(try XCTUnwrap(t.captured[1].body))["$tx"]
        XCTAssertEqual(hold["$contract"].stringValue, R.plansContract + "@1")
        XCTAssertEqual(hold["$entry"], "holdService")
        XCTAssertEqual(
            try hold["$i"].canonicalString,
            #"{"owner":{"$stream":"\#(Self.identity)","service":"check","priceKeys":["check.basic"],"credits":20,"ref":"c1.bs00.1fy5dzpc0.AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB","notAfter":4070908800000}}"#)
        XCTAssertEqual(try hold["$o"].canonicalString, "{}")
        XCTAssertEqual(try hold["$r"].canonicalString, #"{"config":"\#(R.plansConfig)"}"#)
        let run = try JSONValue.parse(try XCTUnwrap(t.captured[2].body))
        XCTAssertEqual(run.objectValue?.keys, ["owner", "depth", "ref", "upload"])
        XCTAssertEqual(run["upload"]["address"].stringValue, Self.address)
        XCTAssertEqual(header(t.captured[2], "X-Varnir-Api-Key"), R.ownWireKey)
    }

    func testAFreeCheckPlacesNoHoldAndAMissingHoldIsPlacedOnce() async throws {
        let posts = Counter()
        let (client, t) = try R.makeClient { request in
            if request.path.hasPrefix("/api/check/quote") { return ok(Self.quoteBody(free: true)) }
            if request.path == "/api/check" {
                return posts.next() == 1
                    ? Response(status: 409, body: #"{"error":"hold_missing"}"#) : ok(Self.resultBody)
            }
            return ok(Self.committed())
        }
        _ = try await client.checkWallet(address: Self.address, fetch: TronGrid().fetch, fetchOptions: Self.fastRead)
        XCTAssertEqual(t.captured.map(\.path).filter { !$0.hasPrefix("/api/check/quote") }, ["/api/check", "/", "/api/check"])
    }

    func testMaxPriceRefusesBeforeTheChainIsRead() async throws {
        let (client, t) = try R.makeClient { _ in ok(Self.quoteBody()) }
        let grid = TronGrid()
        let error = await assertThrowsVarnir(
            try await client.checkWallet(address: Self.address, maxPrice: 10, fetch: grid.fetch, fetchOptions: Self.fastRead))
        XCTAssertEqual(error?.code, .priceTooHigh)
        XCTAssertTrue(grid.seen.isEmpty)
        XCTAssertEqual(t.captured.count, 1)
    }

    func testAWalletCheckNeedsThePlansIds() async throws {
        let (client, t) = try R.makeClient({ _ in ok("{}") }) { $0.plansConfig = nil }
        let error = await assertThrowsVarnir(try await client.checkWallet(address: Self.address))
        XCTAssertEqual(error?.code, .checkNotEnabled)
        let bad = await assertThrowsVarnir(try await client.quoteWalletCheck(depth: .basic, premium: true))
        XCTAssertEqual(bad?.code, .validation)
        XCTAssertTrue(t.captured.isEmpty)
    }

    /// A rate-limited TronGrid sends this and every later read through the
    /// signed proxy.
    func testARateLimitedTronGridFallsBackToTheSignedProxy() async throws {
        let (client, t) = try R.makeClient { request in
            if request.path.hasPrefix("/api/check/quote") { return ok(Self.quoteBody(free: true)) }
            if request.path.hasPrefix("/api/check/chain/") {
                return ok(try TronGrid.answer(request.path).canonicalString)
            }
            if request.path == "/api/check" { return ok(Self.resultBody) }
            return ok(Self.committed())
        }
        let grid = TronGrid(firstStatus: 429)
        _ = try await client.checkWallet(address: Self.address, fetch: grid.fetch, fetchOptions: Self.fastRead)
        XCTAssertEqual(grid.seen.count, 1, "only the first read went to TronGrid")
        let proxied = t.captured.filter { $0.path.hasPrefix("/api/check/chain/") }
        XCTAssertEqual(proxied.count, 4)
        XCTAssertEqual(proxied[0].path, "/api/check/chain/v1/accounts/\(Self.address)?identity=\(Self.identity)")
        let signature = try XCTUnwrap(header(proxied[0], "X-Varnir-Signature"))
        let timestamp = try XCTUnwrap(header(proxied[0], "X-Varnir-Timestamp"))
        XCTAssertTrue(
            Signing.verifyPayload("GET \(proxied[0].path)\n\(timestamp)\n", signature: signature, publicKey: R.ownWireKey))
    }

    func testTronHexAddressesConvertToBase58() {
        XCTAssertEqual(tronHexToBase58("41" + String(repeating: "0", count: 40)), "T9yD14Nj9j7xAB4dbGeiX9h8unkKHxuWwb")
        XCTAssertTrue(isTronAddress(R.address))
        XCTAssertFalse(isTronAddress("0x52908400098527886E0F7030069857D2E4169EE7"))
    }
}

/// A thread-safe list of strings for a `@Sendable` callback.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func add(_ value: String) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }
}

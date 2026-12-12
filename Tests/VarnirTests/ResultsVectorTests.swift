import Foundation
import XCTest

@testable import Varnir

/// What each client method RETURNS, or throws, for scripted answers - and
/// every request it made on the way, NOT deduplicated - pinned to
/// `results.json`, recorded from the TypeScript reference.
///
/// `requests.json` stops at the first refused request, so the parsing half
/// (the balances a stream turns into, the hold a send reports, whether a
/// speed-up released the payment) is pinned here. The transport under test is
/// the REAL `HTTPTransport` over four gateways (the reference's testnet
/// config), with only each host's exchange scripted, so a failover walk shows
/// as one request per gateway exactly as it does in the reference.
final class ResultsVectorTests: XCTestCase {
    static let identity = RequestVectorTests.identity
    static let other = RequestVectorTests.other

    struct Seen: Equatable, CustomStringConvertible {
        var verb: String
        var base: String
        var path: String
        var body: String?
        var description: String { "\(verb) \(base) \(path) \(body ?? "-")" }
    }

    /// Answers every exchange from one case: GETs (and DELETEs) from `reads`
    /// as queues (the next answer; the last repeats; none is a dead host),
    /// ledger submits from `ledger` in order, the one scripted POST.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [String: [JSONValue]]
        private var ledger: [JSONValue]
        private let posts: [String: JSONValue]
        private(set) var seen: [Seen] = []

        init(_ c: JSONValue) {
            var reads: [String: [JSONValue]] = [:]
            for (path, answers) in c["reads"].objectValue?.entries ?? [] { reads[path] = answers.arrayValue ?? [] }
            self.reads = reads
            ledger = c["ledger"].arrayValue ?? []
            var posts: [String: JSONValue] = [:]
            for (path, answer) in c["posts"].objectValue?.entries ?? [] { posts[path] = answer }
            self.posts = posts
        }

        static func substitute(_ text: String) -> String { RequestVectorTests.substitute(text) }

        static func restore(_ text: String) -> String {
            text.replacingOccurrences(of: "{identity}", with: identity).replacingOccurrences(of: "{other}", with: other)
        }

        static func normalise(_ value: JSONValue, key: String? = nil) -> JSONValue {
            if key == "$sigs", let sigs = value.objectValue {
                var out = JSONObject()
                for name in sigs.keys { out[name] = "{sig}" }
                return .object(out)
            }
            if key == "$expire" { return "{expire}" }
            switch value {
            case .array(let items): return .array(items.map { normalise($0) })
            case .object(let object):
                var out = JSONObject()
                for (name, member) in object { out[name] = normalise(member, key: name) }
                return .object(out)
            default: return value
            }
        }

        static func reply(_ answer: JSONValue) throws -> Response {
            var headers: [String: String] = [:]
            for (name, value) in answer["headers"].objectValue?.entries ?? [] {
                headers[name.lowercased()] = value.stringValue ?? ""
            }
            let status = Int(answer["status"].intValue ?? 200)
            if let text = answer["text"].stringValue { return Response(status: status, body: restore(text), headers: headers) }
            return Response(status: status, body: restore(try answer["body"].canonicalString), headers: headers)
        }

        func exchange(_ host: String, _ request: Request) throws -> Response {
            let path = Self.substitute(request.path)
            let isLedger = request.verb == .post && (request.body?.contains("$tx") ?? false)
            var body: String?
            if let text = request.body {
                let raw = Self.substitute(text)
                body = (try? JSONValue.parse(raw)).flatMap { try? Self.normalise($0).canonicalString } ?? raw
            }
            lock.lock()
            defer { lock.unlock() }
            seen.append(
                Seen(
                    verb: request.verb.rawValue,
                    base: request.path.hasPrefix("/api/") ? "api" : isLedger ? "ledger" : "gateway", path: path,
                    body: body))
            if isLedger {
                guard !ledger.isEmpty else { throw VarnirError.unreachable("connect ECONNREFUSED (scripted dead node)") }
                return try Self.reply(ok(ledger.removeFirst()))
            }
            let bare = String(path.split(separator: "?", maxSplits: 1)[0])
            if request.verb == .post, let answer = posts[bare] { return try Self.reply(answer) }
            guard var queue = reads[path], !queue.isEmpty else {
                throw VarnirError.unreachable("connect ECONNREFUSED (scripted dead gateway)")
            }
            let answer = queue.count > 1 ? queue.removeFirst() : queue[0]
            reads[path] = queue
            return try Self.reply(answer)
        }

        private func ok(_ body: JSONValue) -> JSONValue { .object(JSONObject(["status": .integer(200), "body": body])) }
    }

    /// The reference's testnet config, as `generate-results.ts` builds its
    /// clients: four gateways, its contract ids, its registry stream.
    static func client(_ c: JSONValue, script: Script) throws -> VarnirClient {
        let gateways = (1...4).map { "https://gate\($0)-testnet.varnir.site" }
        let transport = HTTPTransport(
            gateways: gateways, apiBaseURL: "https://scanner.varnir.site", timeout: 5, session: nil,
            exchange: { host, request in try script.exchange(host, request) })
        var options = VarnirClient.Options(identity: identity, privateKey: RequestVectorTests.privateKey)
        options.gateways = gateways
        options.apiBaseURL = "https://scanner.varnir.site"
        options.namespace = RequestVectorTests.namespace
        options.transferContract = RequestVectorTests.cryptoTransfer
        options.keysContract = RequestVectorTests.keysContract
        options.swapContract = RequestVectorTests.swap
        options.assignOwnerContract = RequestVectorTests.assignOwner
        options.tokenRegistryStream = RequestVectorTests.tokenRegistry
        options.recoveryContract = RequestVectorTests.recoveryContract
        options.plansContract = RequestVectorTests.plansContract
        options.plansConfig = RequestVectorTests.plansConfig
        options.ledgerNodes = (1...4).map { "https://node\($0)-testnet.varnir.site" }
        if c["client"].stringValue == "tenants" { options.tenantsContract = String(repeating: "d", count: 64) }
        options.advisoryWarning = { _ in }
        options.transport = transport
        let client = try VarnirClient(options)
        client.createdStreamRetryDelays = [0, 0, 0, 0, 0]
        client.withdrawalSpeedRetryDelay = 0
        client.walletCheckRetryDelay = 0
        return client
    }

    // MARK: - Results as the reference's JSON

    static func hold(_ h: TransferHold?) -> JSONValue {
        guard let h else { return .null }
        return .object(
            JSONObject([
                "id": .string(h.id), "until": .string(h.until), "state": .string(h.state.rawValue),
                "reason": .string(h.reason), "emailed": h.emailed.map { .bool($0) } ?? .null,
                "kind": .string(h.kind.rawValue), "attemptsLeft": .integer(Int64(h.attemptsLeft)),
            ]))
    }

    static func optional<T>(_ value: T?, _ make: (T) -> JSONValue) -> JSONValue { value.map(make) ?? .null }

    static func transfer(_ r: SendResult) -> JSONValue {
        var out = JSONObject(["umid": .string(r.umid)])
        if let settledOn = r.settledOn { out["settledOn"] = .string(settledOn.rawValue) }
        if let speed = r.speed { out["speed"] = .string(speed.rawValue) }
        if let recorded = r.speedRecorded { out["speedRecorded"] = .bool(recorded) }
        if let proposal = r.proposal { out["proposal"] = .string(proposal.id) }
        if r.hold != nil { out["hold"] = hold(r.hold) }
        return .object(out)
    }

    static func quote(_ q: WalletCheckQuote) -> JSONValue {
        .object(
            JSONObject([
                "depth": .string(q.depth.rawValue), "size": .string(q.size.rawValue), "multisig": .bool(q.multisig),
                "premium": .bool(q.premium), "service": .string(q.service),
                "priceKeys": .array(q.priceKeys.map { .string($0) }),
                "breakdown": .array(
                    q.breakdown.map { .object(JSONObject(["key": .string($0.key), "credits": .integer($0.credits)])) }),
                "price": .integer(q.price), "cap": .integer(q.cap), "ref": .string(q.ref),
                "notAfter": .integer(q.notAfter), "holdMs": .integer(q.holdMs),
                "freeEligible": optional(q.freeEligible) { .bool($0) }, "freeReason": optional(q.freeReason) { .string($0) },
                "freeNextAt": optional(q.freeNextAt) { .integer($0) }, "disclaimer": .string(q.disclaimer),
            ]))
    }

    static func page(_ p: WalletCheckPage) -> JSONValue {
        .object(
            JSONObject([
                "items": .array(
                    p.items.map {
                        .object(
                            JSONObject([
                                "id": .string($0.id), "chain": .string($0.chain.rawValue), "address": .string($0.address),
                                "depth": .string($0.depth.rawValue), "requestedDepth": .string($0.requestedDepth.rawValue),
                                "score": optional($0.score) { .integer(Int64($0)) }, "band": optional($0.band) { .string($0) },
                                "credits": .integer($0.credits), "free": .bool($0.free), "cached": .bool($0.cached),
                                "shared": .bool($0.shared), "status": .string($0.status),
                                "checkedAt": optional($0.checkedAt) { .integer($0) }, "createdAt": .integer($0.createdAt),
                            ]))
                    }), "nextCursor": optional(p.nextCursor) { .string($0) },
            ]))
    }

    static func balances(_ list: [Balance]) -> JSONValue {
        .array(
            list.map { b in
                .object(
                    JSONObject([
                        "chain": optional(b.chain) { .string($0) }, "token": optional(b.token) { .string($0) },
                        "symbol": .string(b.symbol), "raw": .string(b.raw), "amount": optional(b.amount) { .string($0) },
                        "decimals": optional(b.decimals) { .integer(Int64($0)) }, "reserved": .string(b.reserved),
                        "available": .string(b.available), "reservedKnown": .bool(b.reservedKnown), "held": .string(b.held),
                    ]))
            })
    }

    static func holdArg(_ value: JSONValue) -> TransferHold? {
        WithdrawalHold.parse(value)
    }

    /// Calls the method a case names with its arguments, as JSON.
    static func call(_ client: VarnirClient, _ c: JSONValue) async throws -> JSONValue {
        let args = c["args"].arrayValue ?? []
        let a0 = args.first ?? .null
        switch c["method"].stringValue! {
        case "getBalances":
            return balances(try await client.getBalances())
        case "transferOnLedger":
            return transfer(
                try await client.transferOnLedger(
                    chain: a0["chain"].stringValue!, toIdentity: Script.restore(a0["to"].stringValue!),
                    amount: a0["amount"].stringValue!))
        case "send":
            return transfer(
                try await client.send(chain: a0["chain"].stringValue!, to: a0["to"].stringValue!, amount: a0["amount"].stringValue!))
        case "getTransferHold":
            return hold(try await client.getTransferHold(a0.stringValue!))
        case "getWithdrawalHoldSetting":
            let s = try await client.getWithdrawalHoldSetting()
            return .object(
                JSONObject([
                    "enabled": .bool(s.enabled), "disableAt": optional(s.disableAt) { .string($0) },
                    "configured": .bool(s.configured), "known": .array(s.known.map { .string($0) }),
                ]))
        case "speedUpTransfer":
            let r = try await client.speedUpTransfer(a0.stringValue!, code: args[1].stringValue!)
            return .object(
                JSONObject([
                    "umid": .string(r.umid), "released": .bool(r.released), "attemptsLeft": .integer(Int64(r.attemptsLeft)),
                ]))
        case "cancelHeldTransfer":
            return .object(JSONObject(["umid": .string(try await client.cancelHeldTransfer(a0.stringValue!))]))
        case "setWithdrawalHold":
            let r = try await client.setWithdrawalHold(a0.boolValue!)
            return .object(JSONObject(["umid": .string(r.umid), "effectiveAt": .string(r.effectiveAt)]))
        case "learnKnownAddresses":
            let umids = (args.count > 1 ? args[1]["ledgerTransferUmids"].arrayValue ?? [] : []).compactMap(\.stringValue)
            let r = try await client.learnKnownAddresses(
                (a0.arrayValue ?? []).compactMap(\.stringValue), ledgerTransferUmids: umids)
            return .object(
                JSONObject([
                    "umid": .string(r.umid), "umids": .array(r.umids.map { .string($0) }), "added": .integer(Int64(r.added)),
                ]))
        case "waitForTransfer":
            let interval = (jsonNumber(args[1]["intervalMs"]) ?? 2000) / 1000
            if let umid = a0.stringValue { return try await client.waitForTransfer(umid, interval: interval) }
            return try await client.waitForTransfer(
                a0["umid"].stringValue!, hold: holdArg(a0["hold"]), interval: interval)
        case "quoteWalletCheck":
            return quote(try await client.quoteWalletCheck())
        case "listWalletChecks":
            return page(try await client.listWalletChecks(limit: Int(a0["limit"].intValue ?? 20)))
        case "getWalletCheck":
            let result = try await client.getWalletCheck(a0.stringValue!)
            XCTAssertNil(result, "only the 'none' case is recorded")
            return .null
        case "shareWalletCheck":
            let s = try await client.shareWalletCheck(a0.stringValue!)
            return .object(
                JSONObject([
                    "id": .string(s.id), "token": .string(s.token), "url": .string(s.url), "sharedAt": .integer(s.sharedAt),
                ]))
        case "revokeWalletCheckShare":
            try await client.revokeWalletCheckShare(a0.stringValue!)
            return .null
        case "leaveTenant":
            let r = try await client.leaveTenant(tenantId: a0["tenantId"].stringValue)
            return .object(JSONObject(["umid": optional(r.umid) { .string($0) }, "alreadyLeft": .bool(r.alreadyLeft)]))
        default:
            XCTFail("results.json names \(c["method"].stringValue!), which nothing here drives")
            return .null
        }
    }

    /// Object key order is not part of a RESULT (it is of a signed body), so
    /// results compare as unordered JSON.
    static func same(_ a: JSONValue, _ b: JSONValue) -> Bool {
        switch (a, b) {
        case (.object(let x), .object(let y)):
            guard x.count == y.count else { return false }
            let ys = Dictionary(y.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
            return x.allSatisfy { key, value in ys[key].map { same(value, $0) } ?? false }
        case (.array(let x), .array(let y)):
            return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        default:
            if let p = jsonNumber(a), let q = jsonNumber(b) { return p == q }
            return a == b
        }
    }

    func testEveryResultIsWhatTheReferenceReturned() async throws {
        let file = try vectors("results.json")
        let cases = try XCTUnwrap(file["cases"].arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 58, "results.json loaded but short")
        for c in cases {
            let name = c["name"].stringValue!
            let script = Script(c)
            let client = try Self.client(c, script: script)
            let expectedError = c["error"]
            do {
                let result = try await Self.call(client, c)
                let got = try JSONValue.parse(Script.substitute(try result.canonicalString))
                XCTAssertTrue(expectedError.isNull, "\(name): resolved, the reference threw \(expectedError)")
                let gotText = try got.canonicalString
                let wantText = try c["result"].canonicalString
                XCTAssertTrue(Self.same(got, c["result"]), "\(name): returned \(gotText), the reference returned \(wantText)")
            } catch let error as VarnirError {
                XCTAssertFalse(expectedError.isNull, "\(name): threw \(error), the reference resolved")
                XCTAssertEqual(error.code.rawValue, expectedError["code"].stringValue, "\(name): \(error.message)")
                if let retry = expectedError["retry"].stringValue { XCTAssertEqual(error.retry, retry, name) }
                if let serverCode = expectedError["serverCode"].stringValue {
                    XCTAssertEqual(error.serverCode, serverCode, name)
                }
                if let status = expectedError["status"].intValue { XCTAssertEqual(error.status.map(Int64.init), status, name) }
                if let after = expectedError["retryAfterMs"].intValue { XCTAssertEqual(error.retryAfterMs, after, name) }
                if let reasons = expectedError["reasons"].arrayValue {
                    XCTAssertEqual(error.reasons, reasons.compactMap(\.stringValue), name)
                }
            }
            let expected = (c["requests"].arrayValue ?? []).map { r in
                Seen(
                    verb: r["verb"].stringValue!, base: r["base"].stringValue!, path: r["path"].stringValue!,
                    body: r["body"].isNull ? nil : try? r["body"].canonicalString)
            }
            // The own-stream node read (tag-free fees, B7) is recorded and answered like any request: the
            // reference's recorder records it, and this script's exchange gives no answer for it.
            let seen = script.seen
            XCTAssertEqual(
                seen.count, expected.count,
                "\(name): \(seen.count) requests, the reference made \(expected.count): \(seen)")
            for (index, (got, want)) in zip(seen, expected).enumerated() {
                XCTAssertEqual(got, want, "\(name): request \(index)")
            }
        }
    }
}

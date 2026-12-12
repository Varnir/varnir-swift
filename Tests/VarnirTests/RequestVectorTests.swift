import Foundation
import XCTest

@testable import Varnir

/// What each client method SENDS, pinned to the recorded vectors.
///
/// `core.json` pins what this SDK computes, not what goes on the wire - and
/// two ports once shipped `getBalances` against an endpoint that does not
/// exist, with passing tests, because nothing looked at the path. So this
/// drives every method through a fake transport that records the REQUEST -
/// verb, base, path, body and header names - and asserts it against
/// `requests.json`, recorded from the TypeScript reference client. The body is
/// compared as BYTES after the recorder's own normalisation, so field order
/// inside `$tx` - the signed message - is part of what is checked.
///
/// The file is iterated rather than a hand-written list: a recorded method
/// nobody drove is a failing test here, not silence.
final class RequestVectorTests: XCTestCase {
    /// The recorder's own fixtures. The identities have to match it exactly:
    /// they are substituted back out of the captured path and body.
    static let identity = "3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d256"
    static let other = "9a1d4c0f7b23e8d6a5c4b3920e1f8d7c6b5a49382716f0e9d8c7b6a5948372f1"
    static let privateKey = "0xe01fea8a48e2854fdd0255c12b1d704967d9401f11c3f4980006ced8977574dc"
    static let publicKey = "0x02a1633cafcc01ebfb6d78e39f687a1f0995c62fc95f51ead10a02ee0be551b5dc"
    static let address = "TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH"
    static let varnirAddress = "TLa2f6VPqDgRE67v1736s7bJ8Ray5wYjU7"
    static let chain = "niles"
    static let orderExpire: Int64 = 1_800_000_000_000
    static let speedUmid = "c0ffee0000000000000000000000000000000000000000000000000000000000"
    /// This key's own on-wire public key - the authority a confirm checks.
    static let ownWireKey = "0x02a7451395735369f2ecdfc829c0f774e88ef1303dfe5b2f04dbaab30a535dfdd6"

    /// The testnet deployment the recorder ran against.
    static let namespace = "varnir"
    static let cryptoTransfer = "088067b4445fe980865ae3c7fcf20564580abe0ca3f08bf123719c4a75611d1f"
    static let keysContract = "b6270b7200a7deefdd568a2cb174f5658af5756b021adc67a6dd7e958e8994c1"
    static let swap = "0a1bfa700f4d0798442c985c6b677a2819e3c67250fda438bca377c4fb7dff29"
    static let assignOwner = "fd9e832e1169d5fb1aa7a591cdbd8bb74dff7addde4e26176bf21f6569ef8e64"
    static let tokenRegistry = "cfc6d4133fbe5ea99762c7b8dd9925074b158bf3ad24dc88cd2c5113f2dc02c0"
    static let recoveryContract = "23e033bbba208de4a7ce51f27a23ee299909847ff0f5f4f4eb5445c379f2ce79"
    static let plansContract = "76f193e869e21934868647c20411a7bf168eda74da82e4635e677e479ec35420"
    static let plansConfig = "838429b38548b2847e0cc8e2f574c7cff0ef3af065e9289dc928851384dc08ab"
    static let tenantsContract = String(repeating: "d", count: 64)
    static let tenantMaster = String(repeating: "e", count: 64)
    static let checkId = "0123456789abcdef0123456789abcdef"
    /// `useApiKey`'s separate key: `0x11..11`, as the recorder's.
    static let apiPrivateKey = "0x" + String(repeating: "11", count: 32)

    /// Committed, with no streams created - so no proposal read follows.
    static let committed =
        #"{"$summary":{"total":4,"vote":4,"commit":1,"errors":[]},"$streams":{"new":[]},"$umid":"UMID1"}"#
    /// Refused. Used where the recorder's own stub threw before the method
    /// could do anything further.
    static let rejected = #"{"$summary":{"total":4,"vote":0,"commit":0,"errors":["Balance Too Low"]}}"#

    /// Vectors with no test case here, each with the reason.
    static let notDriven: [String: String] = [:]


    // MARK: - Harness

    struct Seen: Equatable, CustomStringConvertible {
        var verb: String
        var base: String
        var path: String
        var body: String?
        /// Names only. The values carry signatures and timestamps.
        var headers: [String]
        /// The useApiKey / useOwnKey vectors only: which key the
        /// X-Varnir-Api-Key header names, `{ownKey}` or `{apiKey}`.
        var apiKeyHeader: String? = nil

        var description: String { "\(verb) \(base) \(path) \(body ?? "-") \(headers) \(apiKeyHeader ?? "")" }
    }

    static func makeClient(
        _ reply: @escaping @Sendable (Request) throws -> Response, configure: (inout VarnirClient.Options) -> Void = { _ in }
    ) throws -> (VarnirClient, FakeTransport) {
        // The recorder refused every request, so the order book's first
        // read (`/book/orders`) always failed over to `/orders`: so here.
        let transport = FakeTransport { request in
            if request.path == "/book/orders" { throw VarnirError.unreachable("recorded") }
            return try reply(request)
        }
        var options = VarnirClient.Options(identity: identity, privateKey: privateKey)
        options.gateways = ["https://gateway.test"]
        // The vector sweep: an on-ledger transfer first reads this identity's own stream from the ledger nodes
        // (tag-free fees, B7), as the reference's default client does.
        if vectorSweep { options.ledgerNodes = (1...4).map { "https://node\($0)-testnet.varnir.site" } }
        options.apiBaseURL = "https://api.test"
        options.namespace = namespace
        options.transferContract = cryptoTransfer
        options.keysContract = keysContract
        options.swapContract = swap
        options.assignOwnerContract = assignOwner
        options.tokenRegistryStream = tokenRegistry
        options.recoveryContract = recoveryContract
        options.plansContract = plansContract
        options.plansConfig = plansConfig
        // Quiet, as the recorder silenced console.warn; tests that read the
        // warnings set their own.
        options.advisoryWarning = { _ in }
        options.transport = transport
        configure(&options)
        return (try VarnirClient(options), transport)
    }

    static func substitute(_ text: String) -> String {
        text.replacingOccurrences(of: identity, with: "{identity}").replacingOccurrences(of: other, with: "{other}")
    }

    /// Replaces the parts of a body that change every run, exactly as
    /// `generate-requests.ts` does. Everything it does NOT touch - names,
    /// ORDER, and which fields are present at all - is the contract.
    static func normalise(_ value: JSONValue, key: String? = nil) -> JSONValue {
        switch key {
        case "$sigs":
            if let sigs = value.objectValue {
                var out = JSONObject()
                for name in sigs.keys { out[name] = "{sig}" }
                return .object(out)
            }
        case "$expire", "expire", "expireMs": return "{expire}"
        case "salt": return "{salt}"
        case "sig": return "{sig}"
        case "orderHash": return "{orderHash}"
        default: break
        }
        switch value {
        case .array(let items): return .array(items.map { normalise($0) })
        case .object(let object):
            var out = JSONObject()
            for (name, member) in object { out[name] = normalise(member, key: name) }
            return .object(out)
        default: return value
        }
    }

    static func seen(_ request: Request) throws -> Seen {
        // Identities are substituted in the RAW TEXT before parsing, as the
        // recorder does - one of them is a `$sigs` KEY.
        let body = try request.body.map { try normalise(JSONValue.parse(substitute($0))).canonicalString }
        let key = header(request, "X-Varnir-Api-Key")
        let apiKey = try Keys.publicKey(forPrivateKey: apiPrivateKey)
        // A node read names its own User-Agent on purpose (Cloudflare refuses a default agent); the reference's fetch
        // adds its agent itself and spells the other two `Accept`, `Content-Type`.
        let names = request.path == "/a/stream"
            ? request.headers.map(\.name).filter { $0.lowercased() != "user-agent" }.map {
                ["accept": "Accept", "content-type": "Content-Type"][$0.lowercased()] ?? $0
            }
            : request.headers.map(\.name)
        return Seen(
            verb: request.verb.rawValue, base: request.base.rawValue, path: substitute(request.path), body: body,
            headers: names.sorted(),
            apiKeyHeader: key.map { $0 == ownWireKey ? "{ownKey}" : $0 == apiKey ? "{apiKey}" : $0 })
    }

    /// The captured requests as the recorder kept them: deduplicated, in
    /// order of first appearance (it records WHAT is requested; a method that
    /// reads one stream twice shows it once).
    static func deduplicated(_ requests: [Request]) throws -> [Seen] {
        var out: [Seen] = []
        for seen in try requests.map(Self.seen) where !out.contains(seen) { out.append(seen) }
        return out
    }

    /// The vectors, grouped by method, in file order.
    static func expectations() throws -> [(String, [Seen])] {
        let file = try vectors("requests.json")
        let entries = try XCTUnwrap(file["requests"].arrayValue)
        XCTAssertFalse(entries.isEmpty, "vectors loaded but empty")
        var order: [String] = []
        var grouped: [String: [Seen]] = [:]
        for entry in entries {
            let method = entry["method"].stringValue!
            let body = entry["body"]
            let seen = Seen(
                verb: entry["verb"].stringValue!, base: entry["base"].stringValue!, path: entry["path"].stringValue!,
                body: try body.isNull ? nil : body.canonicalString,
                headers: (entry["headers"].arrayValue ?? []).compactMap(\.stringValue),
                apiKeyHeader: entry["apiKeyHeader"].stringValue)
            if grouped[method] == nil { order.append(method) }
            grouped[method, default: []].append(seen)
        }
        return order.map { ($0, grouped[$0]!) }
    }

    /// The advisory order-book read some writes make first, then the write's
    /// own answer.
    static func bookThen(_ body: String) -> @Sendable (Request) -> Response {
        { $0.path == "/orders" ? ok("[]") : ok(body) }
    }

    static func lookup(_ lookup: Response, else other: String = committed) -> @Sendable (Request) -> Response {
        { request in
            if request.path.hasPrefix("/wallets/by-address/") { return lookup }
            if request.path == "/orders" { return ok("[]") }
            return ok(other)
        }
    }

    static let notFound = Response(status: 404, body: #"{"error":"not found"}"#)

    static func swapLeg(_ identity: String) -> SwapLeg { SwapLeg(identity: identity, chain: chain, amount: "1.5") }

    static func ownOrder(_ client: VarnirClient) async throws -> SignedOrder {
        try await client.createOrder(
            give: OrderLeg(chain: chain, amount: "1.5"), want: OrderLeg(chain: chain, amount: "1.5"),
            expireMs: orderExpire)
    }

    /// The same order under the OTHER identity, built by the same code the
    /// vector pins; its signature and hash are normalised away anyway.
    static func counterOrder() -> SignedOrder {
        let leg = Leg(network: "TRX-NILE", token: "#native", amount: "1500000")
        let raw = Transactions.order(
            maker: other, give: leg, want: leg, expireMs: orderExpire, salt: "0f", namespace: namespace,
            contract: swap)
        return SignedOrder(
            order: Order(maker: other, give: leg, want: leg, expire: orderExpire, raw: raw), sig: "COUNTERSIG",
            orderHash: "COUNTERHASH")
    }

    /// Answers a confirm's three reads as generate-requests.ts does for
    /// `confirmTransfer.heldTransfer`; `withRecipient` false is a proposal
    /// raised before the ledger stored one.
    static func heldTransferReply(withRecipient: Bool) -> @Sendable (Request) -> Response {
        { request in
            let recipient =
                withRecipient
                ? #""recipient":{"stream":"\#(other)","wallet":"WALLETSTREAM1","toAddress":"TLa2f6VPqDgRE67v1736s7bJ8Ray5wYjU7"},"#
                : ""
            if request.path == "/console/stream/PROPXFER" {
                return ok(
                    ##"{"requiresTreasury":true,"umid":"UMIDRAISE","entry":"transfer","request":{"$stream":"\##(identity)","network":"TRX-NILE","token":"#native","amount":"1500000"},\##(recipient)"proposedBy":"\##(String(repeating: "f", count: 64))","expiresAt":"2099-01-01T00:00:00.000Z"}"##
                )
            }
            if request.path == "/console/stream/\(identity)%3Astream" {
                return ok(
                    #"{"authorities":[{"public":"\#(ownWireKey)","type":"secp256k1","stake":80,"label":"treasury"}]}"#)
            }
            if request.path == "/console/stream/\(identity)" { return ok(#"{"restrictions":{}}"#) }
            return ok(#"{"$summary":{"commit":1,"errors":[]},"$umid":"UMID-TEST"}"#)
        }
    }

    // MARK: - Driving every method

    /// One method's captured requests, in the order it issued them. Nil for a
    /// method this does not know how to drive.
    static func drive(_ method: String) async throws -> [Request]? {
        let leg = OrderLeg(chain: chain, amount: "1.5")
        switch method {
        case "getIdentityStream":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.getIdentityStream()
            return t.captured
        case "identityExists":
            let (client, t) = try makeClient { _ in ok(#"{"exists":true}"#) }
            let exists = await client.identityExists()
            XCTAssertTrue(exists)
            return t.captured
        case "listTokens":
            let (client, t) = try makeClient { _ in ok(#"{"tokens":{}}"#) }
            _ = try? await client.listTokens()
            return t.captured
        case "getToken":
            let (client, t) = try makeClient { _ in ok(#"{"tokens":{}}"#) }
            _ = try? await client.getToken(network: "TRX-NILE", address: "0xabc")
            return t.captured
        case "listTransactions":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.listTransactions()
            return t.captured
        case "getTransfer":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = await client.getTransfer("UMID123")
            return t.captured
        case "getTransferProposal":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.getTransferProposal("PROP123")
            return t.captured
        case "listPendingApprovals":
            // No `pendingTreasury`, so nothing is followed up.
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.listPendingApprovals()
            return t.captured
        case "listLedgerKeys":
            let (client, t) = try makeClient { $0.path.contains("%3Astream") ? ok(#"{"authorities":[]}"#) : ok("{}") }
            _ = try? await client.listLedgerKeys()
            return t.captured
        case "getOrderBook":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.getOrderBook()
            return t.captured
        case "getDeposit":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.getDeposit(chain: chain, txHash: "TXHASH123")
            return t.captured
        case "getBalances":
            // Refused at the stream read, as recorded; results.json pins the rest.
            let (client, t) = try makeClient { _ in throw VarnirError.unreachable("recorded") }
            _ = try? await client.getBalances()
            return t.captured
        case "listWallets":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.listWallets()
            return t.captured
        case "getWallet":
            // A wallet on the chain already exists: one read, no claim.
            let (client, t) = try makeClient { _ in
                ok(#"[{"id":"W1","address":"TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH","network":"niles","key_method":"standard"}]"#)
            }
            _ = try? await client.getWallet(chain: chain)
            return t.captured
        case "getWalletL1Balances":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.getWalletL1Balances(chain: chain)
            return t.captured
        case "listInvoices":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.listInvoices()
            return t.captured
        case "getInvoice":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.getInvoice("INV123")
            return t.captured
        case "getWebhookSettings":
            let (client, t) = try makeClient { _ in ok(#"{"callback_url":null,"secret":null}"#) }
            _ = try? await client.getWebhookSettings()
            return t.captured
        case "send.toIdentity":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.send(chain: chain, to: other, amount: "1.5")
            return t.captured
        case "send.toExternalAddress":
            // The lookup answers 404: not a Varnir address, so L1.
            let (client, t) = try makeClient(lookup(notFound))
            _ = try? await client.send(chain: chain, to: address, amount: "1.5")
            return t.captured
        case "send.toVarnirAddress":
            let (client, t) = try makeClient(lookup(ok(#"{"id":"WALLETSTREAM1","owner":"\#(other)"}"#)))
            _ = try? await client.send(chain: chain, to: varnirAddress, amount: "1.5")
            return t.captured
        case "send.settlementL1":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.send(chain: chain, to: varnirAddress, amount: "1.5", settlement: .l1)
            return t.captured
        case "transferOnLedger":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.transferOnLedger(chain: chain, toIdentity: other, amount: "1.5")
            return t.captured
        case "send.toIdentity.ref":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.send(chain: chain, to: other, amount: "1.5", ref: "inv-42")
            return t.captured
        case "send.toIdentity.repeat":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.send(chain: chain, to: other, amount: "1.5", ref: "inv-42", repeat: true)
            return t.captured
        case "send.toExternalAddress.ref":
            let (client, t) = try makeClient(lookup(notFound))
            _ = try? await client.send(chain: chain, to: address, amount: "1.5", ref: "inv-42")
            return t.captured
        case "send.toExternalAddress.speed":
            // The withdrawal's `$tx` is identical to send.toExternalAddress -
            // the speed is never signed into it - and the signed speed POST
            // that follows is pinned too.
            let (client, t) = try makeClient { request in
                if request.path.hasPrefix("/wallets/by-address/") { return notFound }
                if request.path == "/orders" { return ok("[]") }
                if request.path == "/api/withdrawals/speed" { return ok(#"{"ok":true,"recorded":true}"#) }
                return ok(#"{"$summary":{"commit":1},"$streams":{"new":[],"updated":[]},"$umid":"\#(speedUmid)"}"#)
            }
            client.withdrawalSpeedRetryDelay = 0
            _ = try? await client.send(chain: chain, to: address, amount: "1.5", speed: .instant)
            return t.captured
        case "transferOnLedger.ref":
            let (client, t) = try makeClient(bookThen(committed))
            _ = try? await client.transferOnLedger(chain: chain, toIdentity: other, amount: "1.5", ref: "inv-42")
            return t.captured
        case "addKey":
            let (client, t) = try makeClient { _ in ok(committed) }
            _ = try? await client.addKey(publicKey: publicKey, role: .proposer)
            return t.captured
        case "removeKey":
            let (client, t) = try makeClient { _ in ok(committed) }
            _ = try? await client.removeKey(publicKey: publicKey)
            return t.captured
        case "setApprovalThreshold":
            let (client, t) = try makeClient { _ in ok(committed) }
            _ = try? await client.setApprovalThreshold("1000000")
            return t.captured
        case "confirmTransfer":
            // Not a proposal, so this stops at the read.
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.confirmTransfer("PROP123")
            return t.captured
        case "confirmTransfer.heldTransfer":
            // A held ON-LEDGER transfer, this key at stake 80: the confirm
            // must name the stored recipient on $o.to.
            let (client, t) = try makeClient(heldTransferReply(withRecipient: true))
            _ = try await client.confirmTransfer("PROPXFER")
            return t.captured
        case "voidTransfer":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.voidTransfer("PROP123")
            return t.captured
        case "createWallet":
            // The pool is empty, so no AssignOwner is built.
            let (client, t) = try makeClient { _ in ok(#"{"error":"no wallets left"}"#) }
            _ = try? await client.createWallet(chain: chain)
            return t.captured
        case "createOrder":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.createOrder(give: leg, want: leg, expireMs: orderExpire)
            return t.captured
        case "postOrder":
            let (client, t) = try makeClient { $0.path == "/orders" ? ok("[]") : ok(#"{"status":"ok"}"#) }
            let order = try await ownOrder(client)
            // `createOrder`'s own advisory book read is its own vector.
            t.clear()
            _ = try? await client.postOrder(order)
            return t.captured
        case "fillOrder":
            let (client, t) = try makeClient { _ in ok(committed) }
            _ = try? await client.fillOrder(counterOrder())
            return t.captured
        case "matchOrders":
            let (client, t) = try makeClient(bookThen(committed))
            let mine = try await ownOrder(client)
            t.clear()
            _ = try? await client.matchOrders(mine, counterOrder())
            return t.captured
        case "marketOrder":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.marketOrder(give: leg, wantNetwork: "TRX-NILE")
            return t.captured
        case "cancelOrder":
            // REFUSED here, as the recorder's stub refused it; the prune a
            // committed cancel makes is asserted on its own below.
            let (client, t) = try makeClient { _ in ok(rejected) }
            _ = try? await client.cancelOrder("HASH1")
            return t.captured
        case "pruneOrder":
            let (client, t) = try makeClient { _ in ok("{}") }
            await client.pruneOrder("HASH1")
            return t.captured
        case "buildSwap":
            let (client, t) = try makeClient { _ in ok("[]") }
            _ = try? await client.buildSwap(maker: swapLeg(identity), taker: swapLeg(other))
            return t.captured
        case "submitSwap":
            let (client, t) = try makeClient(bookThen(committed))
            var swapTx = try await client.buildSwap(maker: swapLeg(identity), taker: swapLeg(other))
            t.clear()
            try client.signSwap(&swapTx)
            _ = try? await client.submitSwap(swapTx)
            return t.captured
        case "createInvoice":
            let (client, t) = try makeClient { _ in ok(#"{"id":"INV1","url":"/pay/INV1"}"#) }
            _ = try? await client.createScannerInvoice(NewInvoice(walletIds: [address], name: "Invoice 1", amount: "1.5"))
            return t.captured
        case "setWebhookUrl":
            let (client, t) = try makeClient { _ in
                ok(#"{"callback_url":"https://example.test/hook","secret":null}"#)
            }
            _ = try? await client.setWebhookURL("https://example.test/hook")
            return t.captured
        case "deleteWebhookUrl":
            let (client, t) = try makeClient { _ in ok("{}") }
            _ = try? await client.deleteWebhookURL()
            return t.captured
        default:
            return try await driveWave1(method)
        }
    }

    /// The order-proposal methods' reads, as generate-requests.ts answers
    /// them: the proposal, and this key at stake 80 (a treasury key).
    static func orderProposalReply(_ request: Request) -> Response {
        if request.path == "/console/stream/PROPORDER" {
            return ok(
                ##"{"kind":"swap-order","umid":"UMIDPROPOSE","identity":"\##(identity)","order":{"maker":"\##(identity)","give":{"network":"TRX-NILE","token":"#native","amount":"1500000"},"want":{"network":"TRX-NILE","token":"#native","amount":"1500000"},"expire":1800000000000,"salt":"aa"},"sig":"SIG","orderHash":"ORDERHASH","proposedBy":"\##(String(repeating: "f", count: 64))","at":"2026-01-01T00:00:00.000Z","expiresAt":"2099-01-01T00:00:00.000Z"}"##
            )
        }
        if request.path == "/console/stream/\(identity)%3Astream" {
            return ok(#"{"authorities":[{"public":"\#(ownWireKey)","type":"secp256k1","stake":80,"label":"treasury"}]}"#)
        }
        if request.path == "/console/stream/\(identity)" { return ok(#"{"restrictions":{}}"#) }
        return ok(rejected)
    }

    static let ownerMeta = #"{"authorities":[{"public":"\#(ownWireKey)","type":"secp256k1","stake":100,"label":"owner"}]}"#
    static let holdL1Doc =
        #"{"toAddress":"TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH","wallet":"WALLETSTREAM1","hold":{"id":"HOLDL1","kind":"l1","reason":"new-address","state":"held","until":"2099-01-01T00:00:00.000Z","failedAttempts":1}}"#
    static let holdL2Doc =
        #"{"to":"\#(other)","hold":{"id":"HOLDL2","kind":"l2","reason":"new-address","state":"held","until":"2099-01-01T00:00:00.000Z","failedAttempts":0}}"#

    /// Answers `scripted` GETs by path; every other request is refused, as
    /// the recorder refused it.
    static func scripted(_ reads: [String: String]) -> @Sendable (Request) throws -> Response {
        { request in
            if request.verb == .get, let body = reads[request.path] { return ok(body) }
            throw VarnirError.unreachable("recorded")
        }
    }

    /// SDK parity wave 1: the methods recorded ahead of their port.
    static func driveWave1(_ method: String) async throws -> [Request]? {
        let leg = OrderLeg(chain: chain, amount: "1.5")
        let refused: @Sendable (Request) throws -> Response = { _ in throw VarnirError.unreachable("recorded") }
        let meta = "/console/stream/\(identity)%3Astream"
        let state = "/console/stream/\(identity)"
        switch method {
        case "getOrderProposal":
            let (client, t) = try makeClient(refused)
            _ = try? await client.getOrderProposal("PROPORDER")
            return t.captured
        case "listPendingOrderApprovals":
            let (client, t) = try makeClient(refused)
            _ = try? await client.listPendingOrderApprovals()
            return t.captured
        case "proposeOrder":
            let (client, t) = try makeClient(refused)
            _ = try? await client.proposeOrder(give: leg, want: leg, expireMs: orderExpire)
            return t.captured
        case "approveOrder":
            let (client, t) = try makeClient { Self.orderProposalReply($0) }
            _ = try? await client.approveOrder("PROPORDER")
            return t.captured
        case "voidOrderProposal":
            let (client, t) = try makeClient { Self.orderProposalReply($0) }
            _ = try? await client.voidOrderProposal("PROPORDER")
            return t.captured
        case "releaseOrderHold":
            let (client, t) = try makeClient(refused)
            _ = try? await client.releaseOrderHold("HASH1")
            return t.captured
        case "placeOrder":
            let (client, t) = try makeClient(refused)
            _ = try? await client.placeOrder(give: leg, want: leg, expireMs: orderExpire)
            return t.captured
        case "getTransferHold":
            let (client, t) = try makeClient(refused)
            _ = try? await client.getTransferHold("HOLDL1")
            return t.captured
        case "getWithdrawalHoldSetting":
            let (client, t) = try makeClient(refused)
            _ = try? await client.getWithdrawalHoldSetting()
            return t.captured
        case "speedUpTransfer.l1":
            let (client, t) = try makeClient(
                scripted([meta: ownerMeta, state: #"{"restrictions":{}}"#, "/console/stream/HOLDL1": holdL1Doc]))
            _ = try? await client.speedUpTransfer("HOLDL1", code: "abcd-efgh-jkmn-pqrs")
            return t.captured
        case "speedUpTransfer.l2":
            let (client, t) = try makeClient(
                scripted([meta: ownerMeta, state: #"{"restrictions":{}}"#, "/console/stream/HOLDL2": holdL2Doc]))
            _ = try? await client.speedUpTransfer("HOLDL2", code: "abcd-efgh-jkmn-pqrs")
            return t.captured
        case "cancelHeldTransfer":
            let (client, t) = try makeClient(scripted(["/console/stream/HOLDL1": holdL1Doc]))
            _ = try? await client.cancelHeldTransfer("HOLDL1")
            return t.captured
        case "setWithdrawalHold.on":
            let (client, t) = try makeClient(refused)
            _ = try? await client.setWithdrawalHold(true)
            return t.captured
        case "setWithdrawalHold.off":
            let (client, t) = try makeClient(scripted([meta: ownerMeta, state: #"{"restrictions":{}}"#]))
            _ = try? await client.setWithdrawalHold(false)
            return t.captured
        case "learnKnownAddresses":
            let (client, t) = try makeClient(refused)
            _ = try? await client.learnKnownAddresses(
                [String(repeating: "AA", count: 32), String(repeating: "bb", count: 32), String(repeating: "aa", count: 32)],
                ledgerTransferUmids: [String(repeating: "cc", count: 32)])
            return t.captured
        case "learnKnownAddresses.signOnly":
            let (client, t) = try makeClient(refused)
            _ = try? await client.learnKnownAddresses([String(repeating: "bb", count: 32)])
            return t.captured
        case "quoteWalletCheck":
            let (client, t) = try makeClient(refused)
            _ = try? await client.quoteWalletCheck()
            return t.captured
        case "quoteWalletCheck.deep":
            let (client, t) = try makeClient(refused)
            _ = try? await client.quoteWalletCheck(depth: .deep, size: .medium, multisig: true, premium: true)
            return t.captured
        case "listWalletChecks":
            let (client, t) = try makeClient(refused)
            _ = try? await client.listWalletChecks()
            return t.captured
        case "listWalletChecks.cursor":
            let (client, t) = try makeClient(refused)
            _ = try? await client.listWalletChecks(limit: 5, cursor: "1700000000000.\(checkId)")
            return t.captured
        case "getWalletCheck":
            let (client, t) = try makeClient(refused)
            _ = try? await client.getWalletCheck(checkId)
            return t.captured
        case "shareWalletCheck":
            let (client, t) = try makeClient(refused)
            _ = try? await client.shareWalletCheck(checkId)
            return t.captured
        case "revokeWalletCheckShare":
            let (client, t) = try makeClient(refused)
            _ = try? await client.revokeWalletCheckShare(checkId)
            return t.captured
        case "checkWallet":
            // Refused at the quote, so only it is recorded (NOT PINNED past it).
            let (client, t) = try makeClient(refused)
            _ = try? await client.checkWallet(address: address)
            return t.captured
        case "leaveTenant", "leaveTenant.tenantId":
            let (client, t) = try makeClient(refused) { $0.tenantsContract = tenantsContract }
            _ = try? await client.leaveTenant(tenantId: method == "leaveTenant" ? nil : tenantMaster)
            return t.captured
        case "addKey.offledger":
            let (client, t) = try makeClient(refused)
            _ = try? await client.addKey(
                publicKey: publicKey, role: .offledger, scopes: ["invoices:create", "webhooks:manage"])
            return t.captured
        case "addKey.offledger.noScopes":
            let (client, t) = try makeClient(refused)
            _ = try? await client.addKey(publicKey: publicKey, role: .offledger)
            return t.captured
        case "addKey.proposer.policy":
            let (client, t) = try makeClient(refused)
            let policy = SpendPolicy(
                coSignOver: "5000000",
                rules: [("TRX-NILE:#native", AssetRule(perTxMax: "1000000", periodCap: "9000000", windowMs: 86_400_000))],
                recipients: [other], assetsAllowlisted: true)
            _ = try? await client.addKey(publicKey: publicKey, role: .proposer, policy: policy)
            return t.captured
        case "addKey.verifier":
            let (client, t) = try makeClient(refused)
            _ = try? await client.addKey(publicKey: publicKey, role: .verifier)
            return t.captured
        case "addKey.dual.perAsset":
            let (client, t) = try makeClient(refused)
            _ = try? await client.addKey(
                publicKey: publicKey, role: .dual, approvalThreshold: .perAsset([("TRX-NILE.#native", "0")]))
            return t.captured
        case "addKey.readonly.scopes":
            let (client, t) = try makeClient(refused)
            _ = try? await client.addKey(
                publicKey: publicKey, role: .readonly, keyType: .secp256k1, scopes: ["webhooks:manage"])
            return t.captured
        case "useApiKey.setWebhookUrl", "useApiKey.quoteWalletCheck", "useOwnKey.setWebhookUrl":
            let (client, t) = try makeClient(refused)
            try client.useApiKey(privateKey: apiPrivateKey, publicKey: try Keys.publicKey(forPrivateKey: apiPrivateKey))
            if method == "useOwnKey.setWebhookUrl" { client.useOwnKey() }
            if method == "useApiKey.quoteWalletCheck" {
                _ = try? await client.quoteWalletCheck()
            } else {
                _ = try? await client.setWebhookURL("https://example.test/hook")
            }
            return t.captured
        default:
            return nil
        }
    }

    // MARK: - Tests

    /// What is wrong with a guard list: an entry `requests.json` does not
    /// record, or one this file in fact drives. Either is a stale exemption
    /// that would hide a method from the comparison below.
    static func staleGuardEntries(_ guardList: [String: String], recorded: Set<String>) async throws -> [String] {
        var problems: [String] = []
        for method in guardList.keys.sorted() {
            if !recorded.contains(method) {
                problems.append("\(method) is on the guard list but requests.json does not record it")
            } else if try await drive(method) != nil {
                problems.append("\(method) is on the guard list but is driven here: remove it from the list")
            }
        }
        return problems
    }

    func testTheGuardListHasNoStaleEntries() async throws {
        let recorded = Set(try Self.expectations().map(\.0))
        let problems = try await Self.staleGuardEntries(Self.notDriven, recorded: recorded)
        XCTAssertEqual(problems, [], problems.joined(separator: "; "))
    }

    /// The guard can fail: an unknown method and a driven one are both caught.
    func testTheGuardCatchesAnUnknownAndADrivenEntry() async throws {
        let recorded = Set(try Self.expectations().map(\.0))
        let problems = try await Self.staleGuardEntries(
            ["noSuchMethod": "stale", "getOrderBook": "stale"], recorded: recorded)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertTrue(problems.first?.hasPrefix("getOrderBook is on the guard list but is driven here") ?? false)
        XCTAssertTrue(problems.last?.hasPrefix("noSuchMethod is on the guard list but requests.json does not") ?? false)
    }

    /// Set while the vector sweep drives every method: its clients get the ledger nodes the reference reads.
    nonisolated(unsafe) static var vectorSweep = false

    func testEveryMethodSendsWhatTheReferenceSent() async throws {
        Self.vectorSweep = true
        defer { Self.vectorSweep = false }
        let all = try Self.expectations()
        XCTAssertGreaterThan(all.count, 30, "only \(all.count) methods in requests.json")
        XCTAssertTrue(all.contains { $0.0 == "send.toVarnirAddress" })
        for (method, expected) in all {
            if let reason = Self.notDriven[method] {
                print("skipping \(method): \(reason)")
                continue
            }
            guard let requests = try await Self.drive(method) else {
                XCTFail("\(method) is in requests.json but nothing here drives it")
                continue
            }
            var actual = try Self.deduplicated(requests)
            // Only the useApiKey / useOwnKey vectors record which key signed.
            if !method.hasPrefix("useApiKey.") && !method.hasPrefix("useOwnKey.") {
                for index in actual.indices { actual[index].apiKeyHeader = nil }
            }
            XCTAssertEqual(
                actual.count, expected.count,
                "\(method) issued \(actual.count) requests, the reference issued \(expected.count): \(actual)")
            for (index, (got, want)) in zip(actual, expected).enumerated() {
                XCTAssertEqual(got, want, "\(method) request \(index) is not what the reference sent")
            }
        }
    }

    func testALegacyTransferProposalIsRefusedBeforeSending() async throws {
        let (client, t) = try Self.makeClient(Self.heldTransferReply(withRecipient: false))
        let error = await assertThrowsVarnir(try await client.confirmTransfer("PROPXFER"))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(error?.message.contains("proposal predates recipient storage; void and resubmit") ?? false)
        XCTAssertTrue(t.captured.allSatisfy { $0.verb != .post }, "nothing may be submitted for a legacy proposal")
    }

    /// A cancel that COMMITS also tells every gateway to drop the order now.
    func testACommittedCancelAlsoPrunesTheBook() async throws {
        let (client, t) = try Self.makeClient { _ in ok(Self.committed) }
        _ = try await client.cancelOrder("HASH1")
        XCTAssertEqual(t.captured.map(\.path), ["/", "/order/prune"])
    }

    /// `signSwap` is local and sends nothing, which makes it the step that
    /// gets skipped - and an unsigned swap goes out with an empty `$sigs`.
    func testAnUnsignedSwapIsRefusedBeforeItIsSent() async throws {
        let (client, t) = try Self.makeClient { _ in ok("[]") }
        let swapTx = try await client.buildSwap(maker: Self.swapLeg(Self.identity), taker: Self.swapLeg(Self.other))
        t.clear()
        let error = await assertThrowsVarnir(try await client.submitSwap(swapTx))
        XCTAssertTrue(error?.message.contains("no signatures") ?? false)
        XCTAssertTrue(t.captured.isEmpty, "an unsigned swap reached the network")
    }

    /// The phantom-order guard: one open order of this identity's own commits
    /// 1.5 TRX of a 2 TRX balance, so a second 1.5 TRX send is refused.
    func testASendThatWouldStrandYourOwnOpenOrderIsRefused() async throws {
        let book =
            ##"[{"order":{"maker":"\##(Self.identity)","give":{"network":"TRX-NILE","token":"#native","amount":"1500000"},"want":{"network":"TRX-NILE","token":"#native","amount":"1500000"},"expire":1800000000000,"salt":"0f","domain":{"namespace":"varnir","contract":"\##(Self.swap)"}},"sig":"S","orderHash":"H","receivedAt":1}]"##
        let (client, t) = try Self.makeClient { request in
            request.path == "/orders" ? ok(book) : ok(##"{"layer2":{"TRX-NILE":{"#native":{"balance":"2000000"}}}}"##)
        }
        let error = await assertThrowsVarnir(
            try await client.send(chain: Self.chain, to: Self.address, amount: "1.5", settlement: .l1))
        XCTAssertEqual(error?.code, .insufficientBalance, error?.message ?? "")
        XCTAssertFalse(t.captured.map(\.path).contains("/"), "the transfer was submitted anyway")
    }

    func testARefOutsideOneTo256CharactersRefusesBeforeAnyRequest() async throws {
        let (client, t) = try Self.makeClient { _ in ok(Self.committed) }
        let long = String(repeating: "x", count: 257)
        var error = await assertThrowsVarnir(try await client.send(chain: Self.chain, to: Self.other, amount: "1.5", ref: long))
        XCTAssertEqual(error?.code, .validation)
        error = await assertThrowsVarnir(
            try await client.transferOnLedger(chain: Self.chain, toIdentity: Self.other, amount: "1.5", ref: ""))
        XCTAssertEqual(error?.code, .validation)
        XCTAssertTrue(t.captured.isEmpty, "ref validation must fail before any request is issued")
    }

    /// Onboarding is not in `requests.json` - the recorder was already
    /// onboarded - so the three things unlike every other write are pinned
    /// here: `$selfsign`, `$sigs` keyed by the literal `"otk"`, and no
    /// `$entry`.
    func testOnboardingSendsASelfSignedTransactionForTheComputedIdentity() async throws {
        let key = try Keys.generateKey()
        let identity = try Keys.computeIdentity(key.publicKey)
        let onWire = try Keys.onWirePublicKey(key.publicKey).publicKey
        let transport = FakeTransport { request in
            request.path.hasSuffix("/exists")
                ? ok(#"{"exists":false}"#)
                : ok(#"{"$summary":{"commit":1,"errors":[]},"$streams":{"new":[{"id":"\#(identity)"}]},"$umid":"U1"}"#)
        }
        var options = VarnirClient.Options(identity: "", privateKey: key.privateKey)
        options.gateways = ["https://gateway.test"]
        options.onboardContract = "79bfad7705d57b81e4e15cbce425686d97e240972e5d319058c675685bc4dc98"
        options.transport = transport
        let client = try await VarnirClient.onboard(options)
        XCTAssertEqual(client.identity, identity, "the client is bound to the computed identity")

        let requests = transport.captured
        XCTAssertEqual(requests.map(\.path), ["/identity/\(identity)/exists", "/"])
        let body = try JSONValue.parse(try XCTUnwrap(requests.last?.body))
        XCTAssertEqual(body["$selfsign"], .bool(true))
        XCTAssertEqual(body["$sigs"].objectValue?.keys, ["otk"], "$sigs is keyed by the literal otk")
        XCTAssertFalse(body["$tx"].objectValue?.contains("$entry") ?? true, "onboard must omit $entry entirely")
        XCTAssertEqual(body["$tx"]["$i"]["otk"]["publicKey"].stringValue, onWire)
        XCTAssertEqual(body["$tx"]["$i"]["otk"]["type"].stringValue, "falcon-512", "the default key type")
        XCTAssertTrue(
            Signing.verifyPayload(body["$tx"], signature: body["$sigs"]["otk"].stringValue!, publicKey: key.publicKey),
            "the onboard signature verifies over $tx with the key it onboards")
    }

    /// Idempotent: an identity already on the ledger submits nothing at all.
    func testOnboardingAnExistingIdentitySubmitsNothing() async throws {
        let key = try Keys.generateKey(.secp256k1)
        let transport = FakeTransport { _ in ok(#"{"exists":true}"#) }
        var options = VarnirClient.Options(identity: "", privateKey: key.privateKey)
        options.gateways = ["https://gateway.test"]
        options.onboardContract = "79bfad77"
        options.transport = transport
        let client = try await VarnirClient.onboard(options)
        XCTAssertEqual(client.identity, try Keys.computeIdentity(key.publicKey))
        XCTAssertEqual(transport.captured.count, 1, "it asked, and then it stopped")
    }

    /// No API base URL must be said by name, not a 404 from a gateway.
    func testAnAPICallWithoutAnAPIBaseURLNamesTheOption() async throws {
        let (client, t) = try Self.makeClient({ _ in ok("[]") }) { $0.apiBaseURL = nil }
        let error = await assertThrowsVarnir(try await client.listInvoices())
        XCTAssertTrue(error?.message.contains("apiBaseURL") ?? false, error?.message ?? "")
        XCTAssertTrue(t.captured.isEmpty, "the request went out anyway")
    }

    /// Reading a `:volatile` document would put key-share material on the
    /// wire. Refused before anything is sent.
    func testAVolatileStreamIsNeverRead() async throws {
        let (client, t) = try Self.makeClient { _ in ok("{}") }
        let error = await assertThrowsVarnir(try await client.getTransferProposal("abc:volatile"))
        XCTAssertTrue(error?.message.contains("volatile") ?? false)
        XCTAssertTrue(t.captured.isEmpty, "a volatile read reached the network")
    }

    /// The registry stream is per-deployment; without one the option is
    /// named rather than some other deployment's registry read.
    func testListingTokensWithoutARegistryStreamNamesTheOption() async throws {
        let (client, t) = try Self.makeClient({ _ in ok("{}") }) { $0.tokenRegistryStream = nil }
        let error = await assertThrowsVarnir(try await client.listTokens())
        XCTAssertTrue(error?.message.contains("tokenRegistryStream") ?? false)
        XCTAssertTrue(t.captured.isEmpty)
    }

    /// A signed API request's signature covers route tag, timestamp and body,
    /// and verifies under this client's public key - and under no other tag.
    func testSignedAPIRequestsVerifyOverRouteTagTimestampAndBody() async throws {
        let (client, t) = try Self.makeClient { _ in ok(#"{"id":"INV1","url":"/pay/INV1"}"#) }
        let invoice = try await client.createScannerInvoice(
            NewInvoice(walletIds: ["W1"], name: "n", amount: "1", description: "d", reference: "r", callbackURL: "c"))
        XCTAssertEqual(invoice.url, "https://api.test/pay/INV1")
        let request = try XCTUnwrap(t.captured.first)
        let body = try XCTUnwrap(request.body)
        XCTAssertTrue(body.hasSuffix(#""currency":"native","description":"d","reference":"r","callbackUrl":"c"}"#), body)
        let timestamp = try XCTUnwrap(header(request, "X-Varnir-Timestamp"))
        let signature = try XCTUnwrap(header(request, "X-Varnir-Signature"))
        XCTAssertEqual(header(request, "X-Varnir-Api-Key"), Self.ownWireKey)
        XCTAssertTrue(Signing.verifyPayload("POST /api/invoices\n\(timestamp)\n\(body)", signature: signature, publicKey: Self.ownWireKey))
        XCTAssertFalse(Signing.verifyPayload("PUT /api/users/:id/webhook\n\(timestamp)\n\(body)", signature: signature, publicKey: Self.ownWireKey))
    }

    /// A reply for `createInvoice(newWallets:)`: a wallet per pool claim, a
    /// committed ledger answer for each AssignOwner, and the invoice.
    static let newWalletsReply: @Sendable (Request) throws -> Response = { request in
        if request.path.hasPrefix("/pregen-pool/claim/sep/") {
            return ok(#"{"id":"WSEP","address":"0x52908400098527886E0F7030069857D2E4169EE7","key_method":"standard"}"#)
        }
        if request.path.hasPrefix("/pregen-pool/claim/niles/") {
            return ok(#"{"id":"WNILE","address":"TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH","key_method":"standard"}"#)
        }
        if request.path == "/api/invoices" { return ok(#"{"id":"INV1","url":"/pay/INV1"}"#) }
        return ok(RequestVectorTests.committed)
    }

    /// One new wallet per distinct chain (by ledger code), then the invoice on
    /// exactly those wallets with `newWallets: true` as the last key.
    func testNewWalletsCreatesOneWalletPerChainAndMarksTheBody() async throws {
        let (client, t) = try Self.makeClient(Self.newWalletsReply)
        let invoice = try await client.createScannerInvoice(
            NewInvoice(
                newWallets: NewInvoiceWallets(chains: ["sep", "niles", "SEP"]), name: "Invoice 1", amount: "1.5",
                currency: "USDT"))
        let claims = t.captured.filter { $0.path.hasPrefix("/pregen-pool/claim/") }.map(\.path)
        XCTAssertEqual(claims.count, 2, "\(claims)")
        XCTAssertTrue(claims[0].hasPrefix("/pregen-pool/claim/sep/") && claims[0].hasSuffix("/standard?identity=\(Self.identity)"), claims[0])
        XCTAssertTrue(claims[1].hasPrefix("/pregen-pool/claim/niles/"), claims[1])
        // ONE AssignOwner for both wallets, in chain order.
        let assigns = t.captured.filter { $0.body?.contains("$tx") ?? false }
        XCTAssertEqual(assigns.count, 1, "one AssignOwner for every wallet")
        let tx = try JSONValue.parse(try XCTUnwrap(assigns.first?.body))["$tx"]
        XCTAssertEqual(try tx["$o"].canonicalString, #"{"wallet":{"$stream":"WSEP"},"wallet2":{"$stream":"WNILE"}}"#)
        XCTAssertEqual(try tx["$i"].canonicalString, #"{"owner":{"$stream":"\#(Self.identity)","personal":true}}"#)
        let last = try XCTUnwrap(t.captured.last)
        XCTAssertEqual(last.path, "/api/invoices")
        XCTAssertEqual(
            last.body,
            #"{"owner":"\#(Self.identity)","walletIds":["WSEP","WNILE"],"name":"Invoice 1","amount":"1.5","currency":"USDT","newWallets":true}"#
        )
        XCTAssertEqual(invoice.wallets?.map(\.id), ["WSEP", "WNILE"])
    }

    /// A client whose AssignOwner answers are `refusals` in turn (nil
    /// commits; past the end, everything commits). Every claim hands out a
    /// fresh wallet, W1, W2... Returns the claim ids and each AssignOwner's
    /// `$tx` as sent.
    static func refusingAssigns(_ refusals: [String?]) throws -> (VarnirClient, ClaimsAndAssigns) {
        let seen = ClaimsAndAssigns()
        let (client, _) = try makeClient { request in
            if request.path.hasPrefix("/pregen-pool/claim/") {
                let id = seen.claim()
                return ok(#"{"id":"\#(id)","address":"TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH","key_method":"standard"}"#)
            }
            if let body = request.body, body.contains("$tx") {
                let index = seen.assign(try JSONValue.parse(body)["$tx"])
                if index < refusals.count, let refusal = refusals[index] {
                    return ok(#"{"$summary":{"total":4,"vote":0,"commit":0,"errors":["\#(refusal)"]}}"#)
                }
                return ok(RequestVectorTests.committed)
            }
            return try Self.newWalletsReply(request)
        }
        return (client, seen)
    }

    /// "Key already assigned": a parallel caller took a claimed wallet first.
    /// EVERY wallet is claimed afresh and the one AssignOwner re-sent.
    func testKeyAlreadyAssignedIsRetriedWithFreshClaims() async throws {
        let (client, seen) = try Self.refusingAssigns(["Key already assigned"])
        let invoice = try await client.createScannerInvoice(
            NewInvoice(
                newWallets: NewInvoiceWallets(chains: ["sep", "niles"]), name: "Invoice 1", amount: "1.5",
                currency: "USDT"))
        XCTAssertEqual(seen.claims, ["W1", "W2", "W3", "W4"])
        XCTAssertEqual(seen.assigns.count, 2)
        XCTAssertEqual(try seen.assigns[0]["$o"].canonicalString, #"{"wallet":{"$stream":"W1"},"wallet2":{"$stream":"W2"}}"#)
        XCTAssertEqual(try seen.assigns[1]["$o"].canonicalString, #"{"wallet":{"$stream":"W3"},"wallet2":{"$stream":"W4"}}"#)
        XCTAssertEqual(invoice.wallets?.map(\.id), ["W3", "W4"])
        XCTAssertEqual(invoice.wallets?.map(\.chain), ["sep", "niles"])
    }

    /// The third "Key already assigned" is surfaced: three AssignOwners, and
    /// no invoice.
    func testThreeKeyAlreadyAssignedRefusalsGiveUp() async throws {
        let (client, seen) = try Self.refusingAssigns([
            "Key already assigned", "key already assigned", "KEY ALREADY ASSIGNED: W5",
        ])
        let error = await assertThrowsVarnir(
            try await client.createScannerInvoice(
                NewInvoice(newWallets: NewInvoiceWallets(chains: ["niles"]), name: "Invoice 1", amount: "1.5")))
        XCTAssertEqual(error?.message, "KEY ALREADY ASSIGNED: W5")
        XCTAssertEqual(seen.assigns.count, 3)
        XCTAssertEqual(seen.claims, ["W1", "W2", "W3"])
    }

    /// Any other AssignOwner refusal is surfaced at once, never retried.
    func testAnotherAssignOwnerRefusalIsNotRetried() async throws {
        let (client, seen) = try Self.refusingAssigns(["Input Signature Incorrect"])
        let error = await assertThrowsVarnir(
            try await client.createScannerInvoice(
                NewInvoice(newWallets: NewInvoiceWallets(chains: ["niles"]), name: "Invoice 1", amount: "1.5")))
        XCTAssertEqual(error?.message, "Input Signature Incorrect")
        XCTAssertEqual(seen.assigns.count, 1)
        XCTAssertEqual(seen.claims, ["W1"])
    }

    /// A plan refusal from the first gateway ends the claim there: the next
    /// gateway's free wallet is not taken, and nothing is signed.
    func testCreateWalletStopsAtTheFirstGatewayOnAPlanRefusal() async throws {
        let refusal = "The Free plan allows 1 Standard wallet on SEP."
        let inner = FakeTransport { _ in ok(RequestVectorTests.committed) }
        let (client, _) = try Self.makeClient({ _ in ok("{}") }) {
            $0.transport = TwoClaimAnswers(
                inner: inner,
                answers: [
                    #"{"code":"plan_limit","over":true,"error":"\#(refusal)"}"#,
                    #"{"id":"W2","address":"TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH","key_method":"standard"}"#,
                ])
        }
        let error = await assertThrowsVarnir(try await client.createWallet(chain: "niles"))
        XCTAssertEqual(error?.code, .planLimit)
        XCTAssertEqual(error?.message, refusal)
        XCTAssertTrue(inner.captured.isEmpty, "nothing signed or submitted")
    }

    /// A wallet the API has not indexed yet is refused; the same POST is
    /// re-signed and sent again, and the invoice comes back.
    func testNewWalletsRetryAnInvoiceRefusedForAnUnindexedWallet() async throws {
        let posts = Counter()
        let (client, t) = try Self.makeClient { request in
            if request.path == "/api/invoices" && posts.next() == 1 {
                return Response(status: 400, body: #"{"error":"Every wallet must belong to this identity."}"#)
            }
            return try Self.newWalletsReply(request)
        }
        client.invoiceWalletRetryDelay = 0
        let invoice = try await client.createScannerInvoice(
            NewInvoice(newWallets: NewInvoiceWallets(chains: ["niles"]), name: "Invoice 1", amount: "1.5"))
        let sent = t.captured.filter { $0.path == "/api/invoices" }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].body, sent[1].body)
        XCTAssertEqual(invoice.id, "INV1")
        XCTAssertEqual(invoice.wallets?.map(\.id), ["WNILE"])
    }

    /// Existing wallets: the same refusal is surfaced at once, never retried.
    func testExistingWalletsAreNeverRetried() async throws {
        let (client, t) = try Self.makeClient { _ in
            Response(status: 400, body: #"{"error":"Every wallet must belong to this identity."}"#)
        }
        _ = await assertThrowsVarnir(
            try await client.createScannerInvoice(NewInvoice(walletIds: ["W1"], name: "Invoice 1", amount: "1.5")))
        XCTAssertEqual(t.captured.count, 1)
    }

    /// Existing wallets: no `newWallets` key, and no wallets on the result.
    func testExistingWalletsSendNoNewWalletsKey() async throws {
        let (client, t) = try Self.makeClient(Self.newWalletsReply)
        let invoice = try await client.createScannerInvoice(NewInvoice(walletIds: ["W1"], name: "Invoice 1", amount: "1.5"))
        XCTAssertEqual(t.captured.count, 1)
        XCTAssertEqual(
            t.captured.first?.body,
            #"{"owner":"\#(Self.identity)","walletIds":["W1"],"name":"Invoice 1","amount":"1.5","currency":"native"}"#)
        XCTAssertNil(invoice.wallets)
    }

    /// A native coin belongs to one network: two chains are refused before
    /// any wallet is claimed - as are both kinds of wallet at once, or none.
    func testNewWalletsRefusalsComeBeforeAnyWalletIsCreated() async throws {
        let (client, t) = try Self.makeClient(Self.newWalletsReply)
        let native = await assertThrowsVarnir(
            try await client.createScannerInvoice(
                NewInvoice(newWallets: NewInvoiceWallets(chains: ["sep", "niles"]), name: "n", amount: "1")))
        XCTAssertEqual(native?.code, .validation)
        XCTAssertTrue(native?.message.contains("A native-coin invoice belongs to one network") ?? false)
        var both = NewInvoice(walletIds: ["W1"], name: "n", amount: "1")
        both.newWallets = NewInvoiceWallets(chains: ["niles"])
        let bothError = await assertThrowsVarnir(try await client.createScannerInvoice(both))
        XCTAssertEqual(bothError?.message, "Give either wallets or newWallets, not both.")
        let empty = await assertThrowsVarnir(
            try await client.createScannerInvoice(NewInvoice(newWallets: NewInvoiceWallets(chains: []), name: "n", amount: "1")))
        XCTAssertEqual(empty?.code, .validation)
        XCTAssertTrue(t.captured.isEmpty, "a wallet was claimed anyway")
    }

    /// A scope refusal from the API is classified, not a generic failure.
    func testAnAPIRefusalIsClassified() async throws {
        let (client, _) = try Self.makeClient { _ in
            Response(status: 403, body: #"{"error":"This key does not have the 'invoices:create' permission."}"#)
        }
        let error = await assertThrowsVarnir(try await client.listInvoices())
        XCTAssertEqual(error?.code, .scopeDenied, error?.message ?? "")
    }
}

/// A thread-safe call counter for a `@Sendable` reply closure.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    /// The count so far, without counting.
    var peek: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The pool claims and AssignOwner transactions a reply closure has seen.
final class ClaimsAndAssigns: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed: [String] = []
    private var assigned: [JSONValue] = []

    var claims: [String] {
        lock.lock()
        defer { lock.unlock() }
        return claimed
    }

    var assigns: [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return assigned
    }

    /// Records a claim and returns the fresh wallet id it hands out.
    func claim() -> String {
        lock.lock()
        defer { lock.unlock() }
        claimed.append("W\(claimed.count + 1)")
        return claimed[claimed.count - 1]
    }

    /// Records an AssignOwner's `$tx` and returns its 0-based index.
    func assign(_ tx: JSONValue) -> Int {
        lock.lock()
        defer { lock.unlock() }
        assigned.append(tx)
        return assigned.count - 1
    }
}

/// Two gateways' answers to a pool claim, in order; everything else goes to
/// `inner`.
struct TwoClaimAnswers: Transport {
    let inner: FakeTransport
    let answers: [String]

    func send(_ request: Request) async throws -> Response { try await inner.send(request) }

    func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] {
        answers.map { .success(ok($0)) }
    }
}

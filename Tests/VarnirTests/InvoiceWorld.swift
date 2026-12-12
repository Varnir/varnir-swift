import Foundation
import XCTest

@testable import Varnir

let invID = "3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d256"
let invKey = "0xe01fea8a48e2854fdd0255c12b1d704967d9401f11c3f4980006ced8977574dc"
let W1 = String(repeating: "a1", count: 32)
let W2 = String(repeating: "b2", count: 32)
let W3 = String(repeating: "c3", count: 32)
let INVOICES = testnetInvoicesContract
let OTHER_CONTRACT = String(repeating: "ab", count: 32)
let ASSIGN = String(repeating: "5a", count: 32)
let REGISTRY = "cfc6d413" + String(repeating: "0", count: 56)
let USDT = "9b28202c90af764ffa36279857a6d7cd928bb06c"
let TBNB_USDT = "4ea636f3ba863577dcced852b749f618951f2cca"
let AMOY_USDC = "41e94eb019c0762f9bfcf9fb1e58725bfb0e7582"
let FOREIGN = String(repeating: "f0", count: 32)

func listed(_ wid: String, chain: String = "niles", address: String? = nil) -> (id: String, address: String, network: String) {
    (wid, address ?? "addr-\(wid.prefix(2))", chain)
}

func walletDoc(_ wid: String, _ extra: [(String, JSONValue)] = []) -> JSONObject {
    var doc = JSONObject([("owner", .string(invID)), ("network", "niles"), ("address", .string("addr-\(wid.prefix(2))"))])
    for (key, value) in extra { doc[key] = value }
    return doc
}

/// The fake world a ledger-invoice test runs in, at the client's real seams:
/// the gateway (wallet list, pool claims), the ledger nodes (`POST /a/stream`),
/// the submit, and the scanner. FAITHFUL, as the plan requires: each claim is
/// a NEW wallet id, a switch keeps a claimed wallet out of the list, the
/// contract's own INVOICE_AMOUNT_TAKEN and INVOICE_WALLET_FULL are enforced
/// on commit, every read returns a fresh copy, and a commit is applied only
/// when the fake ledger commits. Signing is real. The umid is the ledger's
/// (build 51103 or more): sha256 of the `$tx` bytes as sent, and the engine's
/// own duplicate check refuses the same signed `$tx` again ("Transaction
/// Exists"), before any contract runs.
///
/// A tenancy (member-signed) create enters at a node (`POST /`), the same
/// ledger behind it.
final class InvoiceWorld: Transport, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    var streams: [String: JSONObject] = [:]
    var wallets: [(id: String, address: String, network: String)] = []
    /// Every invoice envelope submitted (not AssignOwner).
    var sent: [JSONValue] = []
    /// One ledger refusal per submit, then commits.
    var refusals: [String] = []
    var refusalsAfterTransportFailure = false
    /// Commit the create, then lose the reply (a transport failure).
    var loseReply = 0
    var noUmid = false
    /// Commit, then answer with this refusal (another node refusing our own commit).
    var commitThen: String?
    var commitThenAfter = false
    var unreadable: Set<String> = []
    var listLag = false
    var lagOwner: [String: Int] = [:]
    var reads: [String] = []
    var nodeRequests = 0
    var gatewayStreamReads = 0
    var claimIds = [W3, String(repeating: "c4", count: 32), String(repeating: "c5", count: 32)]
    var claimed: [String] = []
    /// The address the claim ANSWER names (default the ledger's).
    var claimAnswerAddress: ((String) -> String)?
    /// The ledger document AssignOwner leaves (default `walletDoc`).
    var assignedDoc: ((String) -> JSONObject)?
    var api: [JSONValue] = []
    var apiRefusals: [String] = []
    var apiResponse = #"{"id":"x","url":"/pay/x"}"#
    /// Runs before an invoice submit is processed (may mutate the world).
    var beforeSubmit: ((JSONValue) -> Void)?
    /// Replaces the invoice submit entirely.
    var submitOverride: ((JSONValue) throws -> (String, Bool))?
    var gatewayRegistry: JSONValue?
    /// The identity's authorities, as the gateway's `:stream` meta read serves them (nil: it knows no keys). With it set
    /// the gateway also serves this identity's own stream document.
    var authorities: JSONValue?
    var clock: () -> Int64 = { nowMs() }
    /// Every committed transaction's umid, in order.
    var committed: [String] = []
    /// Creates sent through a node (`POST /`), not the submit seam.
    var nodeSubmits = 0

    /// The umid of the n-th committed transaction (1-based).
    func umid(_ n: Int) -> String { committed[n - 1] }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func tx(_ i: Int = -1) -> JSONValue { sent[i < 0 ? sent.count + i : i]["$tx"] }
    var sentWallets: [String] { sent.map { $0["$tx"]["$o"]["wallet"]["$stream"].stringValue ?? "" } }
    var sentAmounts: [String] { sent.map { $0["$tx"]["$i"]["owner"]["invoice"]["amount"].stringValue ?? "" } }

    func openIndex(_ wid: String) -> JSONObject { streams[wid]?["openInvoices"]?.objectValue ?? JSONObject() }

    func setOpen(_ wid: String, _ key: String, invoiceId: String, expires: Int64) {
        var doc = streams[wid] ?? walletDoc(wid)
        var index = doc["openInvoices"]?.objectValue ?? JSONObject()
        index[key] = .object(JSONObject([("invoiceId", .string(invoiceId)), ("expires", .integer(expires))]))
        doc["openInvoices"] = .object(index)
        streams[wid] = doc
    }

    func removeOpen(_ wid: String, _ key: String) {
        guard var doc = streams[wid], var index = doc["openInvoices"]?.objectValue else { return }
        index[key] = nil
        doc["openInvoices"] = .object(index)
        streams[wid] = doc
    }

    func set(_ id: String, _ key: String, _ value: JSONValue) {
        var doc = streams[id] ?? JSONObject()
        doc[key] = value
        streams[id] = doc
    }

    /// An open invoice of ANOTHER identity at `amount` on the wallet.
    func foreignOpen(_ wid: String, _ amount: String, expires: Int64? = nil) {
        let exp = expires ?? clock() + 3_600_000
        let iid = FOREIGN + amount
        setOpen(wid, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: amount), invoiceId: iid, expires: exp)
        streams[iid] = JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(String(repeating: "e", count: 64))),
            ("wallet", .string(wid)), ("network", "TRX-NILE"), ("token", "#native"), ("amount", .string(amount)),
            ("expires", .integer(exp)),
        ])
    }

    /// Open native entries for `amounts` with no invoice streams behind them.
    func open(_ wid: String, _ amounts: [String], expires: Int64? = nil) {
        let exp = expires ?? clock() + 3_600_000
        streams[wid] = walletDoc(wid)
        for a in amounts {
            setOpen(wid, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: a), invoiceId: "i" + a, expires: exp)
        }
    }

    // MARK: - Transport

    func send(_ request: Request) async throws -> Response {
        try locked {
            if request.base == .api {
                guard request.path == "/api/invoices" else { return Response(status: 404, body: "{}") }
                if !apiRefusals.isEmpty {
                    let message = apiRefusals.removeFirst()
                    return Response(status: 400, body: try JSONValue.object(JSONObject([("error", .string(message))])).canonicalString)
                }
                api.append(try JSONValue.parse(request.body ?? "null"))
                return ok(apiResponse)
            }
            if request.path == "/users/\(invID)/wallets" {
                let rows = wallets.map { w in
                    JSONValue.object(
                        JSONObject([
                            ("id", .string(w.id)), ("address", .string(w.address)), ("network", .string(w.network)),
                            ("key_method", "standard"),
                        ]))
                }
                return ok(try JSONValue.array(rows).canonicalString)
            }
            if request.path.hasPrefix("/pregen-pool/claim/") {
                let chain = String(request.path.dropFirst("/pregen-pool/claim/".count).split(separator: "/")[0])
                let wid = claimIds[claimed.count]
                claimed.append(chain)
                let address = claimAnswerAddress?(wid) ?? "addr-\(wid.prefix(2))"
                if !listLag { wallets.append((wid, address, chain)) }
                return ok(#"{"id":"\#(wid)","address":"\#(address)","key_method":"standard"}"#)
            }
            if let authorities, request.path.hasPrefix("/console/stream/") {
                // The identity's keys: the `:stream` meta, then its own stream document (the restrictions).
                if request.path.hasSuffix("\(invID)%3Astream") || request.path.hasSuffix("\(invID):stream") {
                    return ok(try JSONValue.object(JSONObject([("authorities", authorities)])).canonicalString)
                }
                if request.path.hasSuffix("/console/stream/\(invID)"), let own = streams[invID] {
                    return ok(try JSONValue.object(own).canonicalString)
                }
            }
            if request.path.hasPrefix("/console/stream/") {
                gatewayStreamReads += 1
                if let gatewayRegistry { return ok(try gatewayRegistry.canonicalString) }
                return Response(status: 404, body: "{}")
            }
            return Response(status: 404, body: "{}")
        }
    }

    func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        if request.path == "/" {
            nodeSubmits += 1
            let (body, _) = try await submit(request.body ?? "{}")
            return ok(body)
        }
        return try locked {
            nodeRequests += 1
            let ids = (try JSONValue.parse(request.body ?? "{}"))["$streams"].arrayValue?.compactMap(\.stringValue) ?? []
            var out: [JSONValue] = []
            for id in ids where !id.hasSuffix(":stream") {
                reads.append(id)
                if unreadable.contains(id) {
                    out.append(.object(JSONObject([("_id", .string(id)), ("locked", true)])))
                    continue
                }
                guard var doc = streams[id] else { continue }
                if let lag = lagOwner[id], lag > 0 {
                    lagOwner[id] = lag - 1
                    doc["owner"] = nil
                }
                var withId = JSONObject([("_id", .string(id)), ("_rev", "1-a")])
                for (key, value) in doc.entries { withId[key] = value }
                out.append(.object(withId))
            }
            return ok(try JSONValue.array(out).canonicalString)
        }
    }

    func submit(_ body: String) async throws -> (body: String, hadTransportFailure: Bool) {
        let envelope = try JSONValue.parse(body)
        let tx = envelope["$tx"]
        // The `$tx` bytes as sent: the parser keeps key order, so re-emitting reproduces them.
        let umid = Primitives.sha256Hex(try tx.canonicalString)
        if tx["$contract"].stringValue?.hasPrefix(ASSIGN) == true {
            return locked {
                for (_, stream) in tx["$o"].objectValue?.entries ?? [] {
                    let wid = stream["$stream"].stringValue!
                    streams[wid] = assignedDoc?(wid) ?? streams[wid] ?? walletDoc(wid)
                }
                return (#"{"$umid":"assign","$summary":{"commit":1},"$streams":{"new":[]}}"#, false)
            }
        }
        return try locked { () throws -> (String, Bool) in
            sent.append(envelope)
            beforeSubmit?(tx)
            if let submitOverride { return try submitOverride(tx) }
            if !refusals.isEmpty { return (reject(refusals.removeFirst()), refusalsAfterTransportFailure) }
            if committed.contains(umid) { return (reject("Transaction Exists : \(umid)"), false) }
            if let refusal = enforce(tx) { return (reject(refusal), false) }
            committed.append(umid)
            commit(tx, umid)
            if let message = commitThen {
                commitThen = nil
                return (reject(message), commitThenAfter)
            }
            if loseReply > 0 {
                loseReply -= 1
                throw VarnirError.unreachable("no node answered")
            }
            if noUmid { return (#"{"$summary":{"vote":3,"commit":1}}"#, false) }
            return (#"{"$umid":"\#(umid)","$summary":{"vote":3,"commit":1},"$streams":{"new":[]}}"#, false)
        }
    }

    func reject(_ message: String) -> String {
        (try? JSONValue.object(
            JSONObject([("$summary", .object(JSONObject([("commit", 0), ("errors", .array([.string(message)]))])))]))
            .canonicalString) ?? "{}"
    }

    /// The contract's own refusals, so a test cannot sign what the ledger would refuse.
    private func enforce(_ tx: JSONValue) -> String? {
        guard tx["$entry"].stringValue == "create" else { return nil }
        let wid = tx["$o"]["wallet"]["$stream"].stringValue!
        let inv = tx["$i"]["owner"]["invoice"]
        let now = clock()
        let open = openIndex(wid).entries.filter { ($0.value["expires"].intValue ?? 0) > now }.map(\.key)
        func key(_ amount: String) -> String {
            Invoices.indexKey(network: inv["network"].stringValue!, token: inv["token"].stringValue, amount: amount)
        }
        if open.contains(key(inv["amount"].stringValue!)) {
            var next = BigUInt(inv["amount"].stringValue!)! + BigUInt(1)
            while open.contains(key(next.description)) { next = next + BigUInt(1) }
            return "Invoices - INVOICE_AMOUNT_TAKEN \(next): an open invoice on this wallet already asks for \(inv["amount"].stringValue!)"
        }
        if open.count >= 20 { return "Invoices - INVOICE_WALLET_FULL: this wallet already has 20 open invoices" }
        return nil
    }

    /// What the ledger does with a committed create: the wallet's entry and the invoice stream.
    func commit(_ tx: JSONValue, _ umid: String) {
        guard tx["$entry"].stringValue == "create" else { return }
        let wid = tx["$o"]["wallet"]["$stream"].stringValue!
        let inv = tx["$i"]["owner"]["invoice"]
        let iid = Invoices.id(ofUmid: umid)
        setOpen(
            wid, Invoices.indexKey(network: inv["network"].stringValue!, token: inv["token"].stringValue, amount: inv["amount"].stringValue!),
            invoiceId: iid, expires: inv["expires"].intValue!)
        var doc = JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(invID)), ("wallet", .string(wid)),
            ("umid", .string(umid)),
        ])
        for (key, value) in inv.objectValue!.entries { doc[key] = value }
        streams[iid] = doc
    }

    // MARK: - The client

    func client(_ configure: (inout VarnirClient.Options) -> Void = { _ in }) throws -> VarnirClient {
        var options = VarnirClient.Options(identity: invID, privateKey: invKey)
        options.gateways = ["https://gateway.test"]
        options.apiBaseURL = "https://scanner.varnir.site"
        options.assignOwnerContract = ASSIGN
        options.invoicesContract = INVOICES
        options.tokenRegistryStream = REGISTRY
        options.ledgerNodes = ["https://node1.test"]
        options.advisoryWarning = { _ in }
        options.transport = self
        configure(&options)
        let client = try VarnirClient(options)
        client.invoiceRegisterRetryDelay = 0
        client.createdStreamRetryDelays = [0, 0, 0, 0, 0]
        return client
    }

    func registry(_ entries: [(network: String, address: String, meta: JSONValue)]) {
        var tokens = JSONObject()
        for (network, address, meta) in entries {
            var forNetwork = tokens[network]?.objectValue ?? JSONObject()
            forNetwork[address] = meta
            tokens[network] = .object(forNetwork)
        }
        streams[REGISTRY] = JSONObject([("tokens", .object(tokens))])
    }
}

func usdt(_ extra: [(String, JSONValue)] = []) -> (network: String, address: String, meta: JSONValue) {
    var meta = JSONObject([("symbol", "USDT"), ("decimals", 6), ("enabled", true)])
    for (key, value) in extra { meta[key] = value }
    return ("TRX-NILE", USDT, .object(meta))
}

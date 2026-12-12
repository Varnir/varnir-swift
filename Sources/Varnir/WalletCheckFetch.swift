import Crypto
import Foundation

// The wallet check's chain read: TronGrid, keyless, from THIS host, paced
// under TronGrid's keyless limit - the reference's `wallet-check-fetch.ts`,
// rule for rule. It builds the upload the backend scores; the backend
// spot-checks it against the chain, so this reads honestly or the check is
// refused.
//
// NOT PINNED: no vector drives TronGrid. Transcribed from the reference.

/// One GET of a TronGrid (or proxy) URL: the status, and the body when it
/// parsed as JSON. `status` 0 is a network failure. Throwing
/// `CancellationError` cancels the read.
public typealias WalletCheckFetch = @Sendable (_ url: String) async throws -> (status: Int, body: JSONValue?)

/// Where the read has got to.
public struct WalletCheckReadProgress: Equatable, Sendable {
    /// `account`, `transfers`, `before-window`, `txs` or `counterparties`.
    public let phase: String
    public let requests: Int
    public let page: Int
}

/// Pacing and page caps; the defaults suit TronGrid's keyless limit.
public struct WalletCheckFetchOptions: Equatable, Sendable {
    public var maxRps: Double = 3
    public var startRps: Double = 1
    public var minRps: Double = 1
    public var rpsMarginMs: Double = 50
    public var budgetMs: [WalletCheckDepth: Int64] = [.basic: 20_000, .deep: 60_000]
    public var windowDays: [WalletCheckDepth: Int64] = [.basic: 30, .deep: 90]
    public var transferPages: [WalletCheckDepth: Int] = [.basic: 10, .deep: 100]
    public var txPages: [WalletCheckDepth: Int] = [.basic: 3, .deep: 20]
    public var pageSize = 200
    public var maxRetries = 3
    public var backoffMs: Double = 2_500
    public var counterparties: [WalletCheckDepth: Int] = [.basic: 5, .deep: 20]
    public var sliceCounterparties = 5

    public init() {}
}

enum WalletCheckTron {
    static func base(_ chain: WalletCheckChain) -> String {
        chain == .tron ? "https://api.trongrid.io" : "https://nile.trongrid.io"
    }

    /// USDT's TRC-20 contract per chain.
    static func usdt(_ chain: WalletCheckChain) -> String {
        chain == .tron ? "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t" : "TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf"
    }
}

private let day: Int64 = 86_400_000
private let scoreWindowMs: Int64 = 30 * day
private let base58Alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")

/// A TRON hex address (`41` + 40 hex) in base58check.
func tronHexToBase58(_ hex: String) -> String? {
    guard wholeMatch("^41[0-9a-fA-F]{40}$", hex), let bytes = Primitives.unhex(hex) else { return nil }
    let payload = [UInt8](bytes)
    let check = Array(Primitives.sha256(Primitives.sha256(Data(payload))).prefix(4))
    let data = payload + check
    var digits: [Int] = []
    for byte in data {
        var carry = Int(byte)
        for i in 0..<digits.count {
            carry += digits[i] << 8
            digits[i] = carry % 58
            carry /= 58
        }
        while carry > 0 {
            digits.append(carry % 58)
            carry /= 58
        }
    }
    let zeros = data.prefix { $0 == 0 }.count
    return String(repeating: "1", count: zeros) + String(digits.reversed().map { base58Alphabet[$0] })
}

private func toTron(_ value: JSONValue) -> String? {
    guard let s = value.stringValue else { return nil }
    if isTronAddress(s) { return s }
    return tronHexToBase58(s)
}

/// A non-negative integer as a decimal string, from a safe integer or a plain digit string.
private func digits(_ value: JSONValue) -> String? {
    if let n = jsonNumber(value), n.rounded() == n, n >= 0, n <= 9_007_199_254_740_991 { return String(Int64(n)) }
    if let s = value.stringValue, wholeMatch("^(0|[1-9][0-9]{0,39})$", s) { return s }
    return nil
}

private func safeInt(_ value: JSONValue) -> Int64? {
    guard let n = jsonNumber(value), n.rounded() == n, abs(n) <= 9_007_199_254_740_991 else { return nil }
    return Int64(n)
}

/// Whether the account has a multi-key owner or active permission.
func isMultiKeyAccount(_ account: JSONValue) -> Bool {
    (account["owner"]["keys"].arrayValue?.count ?? 0) > 1
        || (account["active"].arrayValue ?? []).contains { ($0["keys"].arrayValue?.count ?? 0) > 1 }
}

/// The default TronGrid read: one GET through this SDK's HTTP stack.
let defaultWalletCheckFetch: WalletCheckFetch = { url in
    guard let parts = URLComponents(string: url), let scheme = parts.scheme, let host = parts.host else {
        return (0, nil)
    }
    let origin = "\(scheme)://\(host)\(parts.port.map { ":\($0)" } ?? "")"
    let path = parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?\($0)" } ?? "")
    try Task.checkCancellation()
    let transport = HTTPTransport(gateways: [origin], timeout: 20)
    guard case .success(let response)? = await transport.sendAll(.get(.gateway, path)).first else { return (0, nil) }
    return (response.status, response.isSuccess ? try? JSONValue.parse(response.body) : nil)
}

/// The read ran past its time budget.
private struct OutOfTime: Error {}

extension VarnirClient {
    /// Reads `address`'s recent history from TronGrid into the upload the
    /// backend scores: the account, USDT transfers in the window, the newest
    /// one before it, outgoing transactions, and the top counterparties.
    func fetchTronUpload(
        address: String, depth: WalletCheckDepth, chain: WalletCheckChain, fetch: @escaping WalletCheckFetch,
        options opt: WalletCheckFetchOptions, onProgress: (@Sendable (WalletCheckReadProgress) -> Void)?
    ) async throws -> JSONObject {
        guard isTronAddress(address) else { throw VarnirError.validation("Not a TRON address.") }
        let base = WalletCheckTron.base(chain)
        let usdt = WalletCheckTron.usdt(chain)
        let started = nowMs()
        let deadline = started + (opt.budgetMs[depth] ?? 20_000)
        let to = started
        let from = to - (opt.windowDays[depth] ?? 30) * day
        var starts: [Int64] = []
        var requests = 0
        var rate = min(opt.startRps, opt.maxRps)
        var partial = false
        var truncated = false

        func sleep(_ ms: Double) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, ms) * 1e6)) }

        func pace() async throws {
            while true {
                try Task.checkCancellation()
                let t = nowMs()
                if t >= deadline { throw OutOfTime() }
                let recent = starts.filter { Double($0) > Double(t) - 1000 - opt.rpsMarginMs }
                let gap = 1000 / rate + opt.rpsMarginMs
                let waitWindow =
                    Double(recent.count) < opt.maxRps
                    ? 0 : Double(recent[recent.count - Int(opt.maxRps)]) + 1000 + opt.rpsMarginMs - Double(t)
                let waitGap = starts.last.map { Double($0) + gap - Double(t) } ?? 0
                let wait = max(waitWindow, waitGap)
                if wait <= 0 {
                    starts.append(t)
                    return
                }
                if Double(t) + wait >= Double(deadline) { throw OutOfTime() }
                try await sleep(max(1, wait.rounded(.up)))
            }
        }

        func get(_ url: String, _ phase: String, _ page: Int) async throws -> JSONValue? {
            var attempt = 0
            while true {
                try await pace()
                var status = 0
                var body: JSONValue?
                do {
                    (status, body) = try await fetch(url)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    status = 0  // a network error: retried
                }
                requests += 1
                onProgress?(WalletCheckReadProgress(phase: phase, requests: requests, page: page))
                try Task.checkCancellation()
                if (200..<300).contains(status) { return body?.isObject == true ? body : nil }
                if status == 429 || status == 403 { rate = max(opt.minRps, rate / 2) }
                let retryable = status == 0 || status == 429 || status == 403 || status >= 500
                if !retryable || attempt >= opt.maxRetries { return nil }
                let wait = opt.backoffMs * pow(2, Double(attempt))
                if Double(nowMs()) + wait >= Double(deadline) { throw OutOfTime() }
                try await sleep(wait)
                attempt += 1
            }
        }

        func sameHost(_ next: JSONValue) -> String? {
            guard let text = next.stringValue, let n = URLComponents(string: text), let b = URLComponents(string: base),
                n.scheme == b.scheme, n.host == b.host, n.port == b.port
            else { return nil }
            return text
        }

        let accountBody: JSONValue?
        do {
            accountBody = try await get("\(base)/v1/accounts/\(address)", "account", 1)
        } catch is OutOfTime {
            throw VarnirError.validation("Couldn't read the account in time.")
        }
        guard let accountData = accountBody?["data"].arrayValue else {
            throw VarnirError.validation("Couldn't read the account from TronGrid.")
        }
        var account = normaliseAccount(accountData.first ?? .null, address: address, usdt: usdt)
        var transfers: [JSONObject] = []
        var outgoing: [JSONObject] = []
        var counterparties = JSONObject()

        do {
            var url: String? =
                "\(base)/v1/accounts/\(address)/transactions/trc20?limit=\(opt.pageSize)&contract_address=\(usdt)&min_timestamp=\(from)"
            var seen = Set<String>()
            var page = 1
            while let current = url {
                if page > (opt.transferPages[depth] ?? 10) {
                    truncated = true
                    break
                }
                guard let body = try await get(current, "transfers", page), let rows = body["data"].arrayValue else {
                    partial = true
                    break
                }
                for row in rows {
                    guard let t = normaliseTransfer(row, address: address, from: from, to: to) else { continue }
                    let key = ["txid", "token", "from", "to", "amount"].map { t[$0]?.stringValue ?? "" }.joined(separator: "|")
                    if seen.contains(key) { continue }
                    seen.insert(key)
                    transfers.append(t)
                }
                let next = body["meta"]["links"]["next"]
                if next.isNull && !(body["meta"]["links"].objectValue?.contains("next") ?? false) {
                    url = nil
                } else if let same = sameHost(next) {
                    url = same
                } else {
                    partial = true
                    url = nil
                }
                page += 1
            }

            let before = try await get(
                "\(base)/v1/accounts/\(address)/transactions/trc20?limit=1&contract_address=\(usdt)&max_timestamp=\(from - 1)",
                "before-window", 1)
            if let rows = before?["data"].arrayValue {
                let ts = rows.first.flatMap { $0.isObject ? safeInt($0["block_timestamp"]) : nil }
                account["last_before_window"] = ts.map { $0 < from ? .integer($0) : .null } ?? .null
            } else {
                partial = true
            }

            url = "\(base)/v1/accounts/\(address)/transactions?only_from=true&limit=\(opt.pageSize)&min_timestamp=\(from)"
            var seenTx = Set<String>()
            page = 1
            while let current = url {
                if page > (opt.txPages[depth] ?? 3) {
                    truncated = true
                    break
                }
                guard let body = try await get(current, "txs", page), let rows = body["data"].arrayValue else {
                    partial = true
                    break
                }
                for row in rows {
                    guard let t = normaliseTx(row, address: address, from: from, to: to),
                        let txid = t["txid"]?.stringValue, !seenTx.contains(txid)
                    else { continue }
                    seenTx.insert(txid)
                    outgoing.append(t)
                }
                let next = body["meta"]["links"]["next"]
                if next.isNull && !(body["meta"]["links"].objectValue?.contains("next") ?? false) {
                    url = nil
                } else if let same = sameHost(next) {
                    url = same
                } else {
                    partial = true
                    url = nil
                }
                page += 1
            }

            transfers.sort { (safeInt($0["ts"] ?? .null) ?? 0) > (safeInt($1["ts"] ?? .null) ?? 0) }
            for cp in pickCounterparties(transfers, address: address, to: to, depth: depth, opt: opt) {
                guard let body = try await get("\(base)/v1/accounts/\(cp)", "counterparties", 1),
                    let rows = body["data"].arrayValue
                else {
                    partial = true
                    continue
                }
                let a = rows.first ?? .null
                let ct = a.isObject ? safeInt(a["create_time"]) : nil
                counterparties[cp] = .object(
                    JSONObject([
                        "activated": .bool(a.isObject),
                        "create_time": ct.map { $0 > 0 && $0 <= to ? .integer($0) : .null } ?? .null,
                    ]))
            }
        } catch is OutOfTime {
            partial = true
        }

        transfers.sort { (safeInt($0["ts"] ?? .null) ?? 0) > (safeInt($1["ts"] ?? .null) ?? 0) }
        outgoing.sort { (safeInt($0["ts"] ?? .null) ?? 0) > (safeInt($1["ts"] ?? .null) ?? 0) }
        return JSONObject([
            "v": .integer(1), "chain": .string(chain.rawValue), "address": .string(address),
            "depth": .string(depth.rawValue), "fetched_at": .integer(nowMs()),
            "window": .object(JSONObject(["from": .integer(from), "to": .integer(to)])),
            "account": .object(account), "transfers": .array(transfers.map { .object($0) }),
            "outgoing_txs": .array(outgoing.map { .object($0) }), "counterparties": .object(counterparties),
            "truncated": .bool(truncated), "partial": .bool(partial),
        ])
    }
}

private func topCounterparties(_ rows: [JSONObject], address: String, _ n: Int) -> [String] {
    var counts: [(String, Int)] = []
    for t in rows {
        let fromAddress = t["from"]?.stringValue ?? ""
        let cp = fromAddress == address ? (t["to"]?.stringValue ?? "") : fromAddress
        if cp == address { continue }
        if let index = counts.firstIndex(where: { $0.0 == cp }) { counts[index].1 += 1 } else { counts.append((cp, 1)) }
    }
    return counts.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(n).map(\.0)
}

private func pickCounterparties(
    _ transfers: [JSONObject], address: String, to: Int64, depth: WalletCheckDepth, opt: WalletCheckFetchOptions
) -> [String] {
    let sliceFrom = to - scoreWindowMs
    var out = topCounterparties(
        transfers.filter { (safeInt($0["ts"] ?? .null) ?? 0) >= sliceFrom }, address: address, opt.sliceCounterparties)
    if depth == .deep {
        for cp in topCounterparties(transfers, address: address, opt.counterparties[.deep] ?? 20) where !out.contains(cp) {
            out.append(cp)
        }
    }
    return Array(out.prefix(max(opt.sliceCounterparties, opt.counterparties[depth] ?? 5)))
}

private func normalisePermission(_ v: JSONValue, id: Int64) -> JSONObject? {
    guard v.isObject, let rawKeys = v["keys"].arrayValue else { return nil }
    let keys: [JSONValue] = rawKeys.compactMap { k in
        guard k.isObject, let address = toTron(k["address"]), let weight = safeInt(k["weight"]), weight >= 1 else {
            return nil
        }
        return .object(JSONObject(["address": .string(address), "weight": .integer(weight)]))
    }
    guard !keys.isEmpty else { return nil }
    let threshold = safeInt(v["threshold"]).flatMap { $0 >= 1 ? $0 : nil } ?? 1
    return JSONObject([
        "id": .integer(safeInt(v["id"]) ?? id), "threshold": .integer(threshold), "keys": .array(Array(keys.prefix(5))),
    ])
}

private func normaliseAccount(_ a: JSONValue, address: String, usdt: String) -> JSONObject {
    guard a.isObject else {
        return JSONObject([
            "activated": false, "create_time": .null, "balance_sun": "0", "usdt_balance": "0", "owner": .null,
            "active": .array([]), "last_before_window": .null,
        ])
    }
    func selfPermission(_ id: Int64) -> JSONObject {
        JSONObject([
            "id": .integer(id), "threshold": .integer(1),
            "keys": .array([.object(JSONObject(["address": .string(address), "weight": .integer(1)]))]),
        ])
    }
    let owner = normalisePermission(a["owner_permission"], id: 0) ?? selfPermission(0)
    let active = (a["active_permission"].arrayValue ?? []).enumerated()
        .compactMap { normalisePermission($0.element, id: Int64(2 + $0.offset)) }.prefix(8)
    var usdtBalance = "0"
    for entry in a["trc20"].arrayValue ?? [] where entry.isObject && entry.objectValue!.contains(usdt) {
        usdtBalance = digits(entry[usdt]) ?? "0"
    }
    let ct = safeInt(a["create_time"])
    return JSONObject([
        "activated": true, "create_time": ct.map { $0 > 0 ? .integer($0) : .null } ?? .null,
        "balance_sun": .string(digits(a["balance"]) ?? "0"), "usdt_balance": .string(usdtBalance),
        "owner": .object(owner),
        "active": .array(active.isEmpty ? [.object(selfPermission(2))] : active.map { .object($0) }),
        "last_before_window": .null,
    ])
}

private func normaliseTransfer(_ row: JSONValue, address: String, from: Int64, to: Int64) -> JSONObject? {
    guard row.isObject, row["type"].stringValue == "Transfer" else { return nil }
    let txid = row["transaction_id"].stringValue?.lowercased() ?? ""
    guard wholeMatch("^[0-9a-f]{64}$", txid), let ts = safeInt(row["block_timestamp"]), ts >= from, ts <= to,
        row["token_info"].isObject, let token = toTron(row["token_info"]["address"]), let f = toTron(row["from"]),
        let t = toTron(row["to"]), let amount = digits(row["value"]), f == address || t == address
    else { return nil }
    return JSONObject([
        "txid": .string(txid), "ts": .integer(ts), "token": .string(token), "from": .string(f), "to": .string(t),
        "amount": .string(amount),
    ])
}

private func normaliseTx(_ row: JSONValue, address: String, from: Int64, to: Int64) -> JSONObject? {
    guard row.isObject, row["raw_data"].isObject, let contracts = row["raw_data"]["contract"].arrayValue else {
        return nil
    }
    let c = contracts.first ?? .null
    guard c.isObject, let type = c["type"].stringValue, wholeMatch("^[A-Za-z]{1,64}$", type) else { return nil }
    let value = c["parameter"]["value"].isObject ? c["parameter"]["value"] : JSONValue.object(JSONObject())
    let txid = row["txID"].stringValue?.lowercased() ?? ""
    guard wholeMatch("^[0-9a-f]{64}$", txid), let ts = safeInt(row["block_timestamp"]), ts >= from, ts <= to,
        toTron(value["owner_address"]) == address
    else { return nil }
    let dest =
        type == "TransferContract"
        ? toTron(value["to_address"]) : type == "TriggerSmartContract" ? toTron(value["contract_address"]) : nil
    let signatures = (row["signature"].arrayValue ?? []).compactMap(\.stringValue)
        .filter { wholeMatch("^[0-9a-fA-F]{130}$", $0) }.map { $0.lowercased() }.prefix(5)
    let ret = row["ret"][0].isObject ? row["ret"][0]["contractRet"] : .null
    return JSONObject([
        "txid": .string(txid), "ts": .integer(ts), "type": .string(type), "from": .string(address),
        "to": dest.map { .string($0) } ?? .null,
        "amount_sun": type == "TransferContract" ? (digits(value["amount"]).map { .string($0) } ?? .null) : .null,
        "ok": .bool(ret.stringValue == "SUCCESS"), "signatures": .array(signatures.map { .string($0) }),
    ])
}

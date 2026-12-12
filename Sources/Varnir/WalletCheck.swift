import Foundation

// Wallet check ("Check this wallet"): `checkWallet` and its companions, the
// typed results, the typed errors, and strict parsing of every answer - the
// reference's `wallet-check.ts`. Spec:
// the check-wallet design; wire contract:
// https://docs.varnir.site/sdk/wallet-check.
//
// The flow: validate -> quote (owner-signed GET /api/check/quote) -> maxPrice
// guard -> read the chain from THIS host (WalletCheckFetch.swift; the signed
// /api/check/chain proxy when TronGrid rate-limits) -> a Deep dive is quoted
// again at the size the read found -> maxPrice guard -> sign and submit the
// Varnir.Plans holdService hold with the identity's own key (skipped while
// the check is free) -> POST /api/check -> the typed result.
//
// The ref is the idempotency key: a call that failed after the quote is
// retried by passing its `ref` back, and is never charged twice. The score is
// never computed here; the backend computes it, and this checks only that the
// answer agrees with itself.
//
// EVERY request is signed with the identity's OWN onboarding key, never a key
// `useApiKey` attached: the hold is a Varnir.Plans owner entry.

/// Shown under every score, verbatim (spec section 12.2).
public let walletCheckDisclaimer =
    "The Safety Score is an internal indicator, not a regulated risk rating or financial advice. "
    + "It is worked out automatically from public blockchain data that your device read, and it can be "
    + "incomplete or wrong. Check for yourself before you send money."

public enum WalletCheckChain: String, Sendable { case tron, tronNile = "tron-nile" }
public enum WalletCheckDepth: String, Sendable { case basic, deep }
/// A Deep dive's price size by transfers found: up to 1,000 small, 5,000 medium, else large.
public enum WalletCheckSize: String, Sendable { case small, medium, large }

/// What a `WalletCheckError`-coded `VarnirError.retry` says to do.
public enum WalletCheckRetry: String, Sendable {
    /// Retry `checkWallet(ref: error.ref)`; never charges twice.
    case sameRef = "same-ref"
    /// Start again without a ref (nothing was charged).
    case newQuote = "new-quote"
    /// Wait (`retryAfterMs` when known), then retry.
    case later
    /// Not retryable as is.
    case never
}

/// A price for one check, and the ref to sign into its hold.
public struct WalletCheckQuote: Equatable, Sendable {
    public let depth: WalletCheckDepth
    public let size: WalletCheckSize
    public let multisig: Bool
    public let premium: Bool
    /// Always `"check"`.
    public let service: String
    /// The Varnir.Plans price keys, in the order the hold signs them.
    public let priceKeys: [String]
    public let breakdown: [(key: String, credits: Int64)]
    /// Credits.
    public let price: Int64
    /// The most one check may cost.
    public let cap: Int64
    /// The idempotency key.
    public let ref: String
    /// The latest ms the hold may be placed.
    public let notAfter: Int64
    public let holdMs: Int64
    /// Whether this check would be free (no hold); nil when unknown.
    public let freeEligible: Bool?
    public let freeReason: String?
    public let freeNextAt: Int64?
    public let disclaimer: String

    public static func == (lhs: WalletCheckQuote, rhs: WalletCheckQuote) -> Bool {
        lhs.depth == rhs.depth && lhs.size == rhs.size && lhs.multisig == rhs.multisig && lhs.premium == rhs.premium
            && lhs.priceKeys == rhs.priceKeys && lhs.breakdown.map(\.key) == rhs.breakdown.map(\.key)
            && lhs.breakdown.map(\.credits) == rhs.breakdown.map(\.credits) && lhs.price == rhs.price
            && lhs.cap == rhs.cap && lhs.ref == rhs.ref && lhs.notAfter == rhs.notAfter && lhs.holdMs == rhs.holdMs
            && lhs.freeEligible == rhs.freeEligible && lhs.freeReason == rhs.freeReason
            && lhs.freeNextAt == rhs.freeNextAt && lhs.disclaimer == rhs.disclaimer
    }
}

/// One wallet check's result. `score` (0-100, nil without enough history)
/// is an internal indicator, NOT a regulated risk rating or financial
/// advice: show `disclaimer` wherever it is shown.
public struct WalletCheckResult: Equatable, Sendable {
    /// The report id (32 hex).
    public let id: String
    /// The report the backend wrote (spec section 12.1), as sent.
    public let report: JSONValue
    public let score: Int?
    /// established, normal, unusual, caution, or nil.
    public let band: String?
    public let cached: Bool
    public let older: Bool
    public let checkedAt: Int64?
    public let depth: WalletCheckDepth
    public let requestedDepth: WalletCheckDepth
    /// Credits charged (0 when free).
    public let price: Int64
    public let charged: Bool
    public let free: Bool
    public let chargePending: Bool
    /// The spot checks against the chain all passed (current balance, newest
    /// transfer and permissions; older history is as this host read it).
    public let verified: Bool
    public let verificationNote: String?
    public let disclaimer: String
    /// The ref this check ran under. Nil on `getWalletCheck`.
    public let ref: String?
    /// `getWalletCheck` only: whether a share link is on.
    public let shared: Bool?
}

public struct WalletCheckSummary: Equatable, Sendable {
    public let id: String
    public let chain: WalletCheckChain
    public let address: String
    public let depth: WalletCheckDepth
    public let requestedDepth: WalletCheckDepth
    public let score: Int?
    public let band: String?
    public let credits: Int64
    public let free: Bool
    public let cached: Bool
    public let shared: Bool
    /// `charged`, `free` or `charge_pending`.
    public let status: String
    public let checkedAt: Int64?
    public let createdAt: Int64
}

public struct WalletCheckPage: Equatable, Sendable {
    public let items: [WalletCheckSummary]
    /// Pass back as `cursor` for the next page; nil on the last.
    public let nextCursor: String?
}

public struct WalletCheckShare: Equatable, Sendable {
    public let id: String
    /// Shown once: only its hash is stored. A new share replaces the old link.
    public let token: String
    public let url: String
    public let sharedAt: Int64
}

/// Where a check has got to, for `onProgress`.
public enum CheckWalletProgress: Sendable {
    case quote
    case read(WalletCheckReadProgress)
    case hold(ref: String, credits: Int64)
    case check(ref: String)
}

/// `checkWallet` was cancelled (its Task was). Before the hold nothing was
/// charged; after it, `ref` resumes the same check.
public struct WalletCheckCancelled: Error, Equatable, Sendable {
    public let ref: String?
}

// MARK: - Errors

extension VarnirError {
    /// A wallet-check error: a stable `code` plus the guidance a caller acts on.
    static func walletCheck(
        _ code: ErrorCode, _ message: String, retry: WalletCheckRetry = .never, status: Int? = nil,
        serverCode: String? = nil, ref: String? = nil, retryAfterMs: Int64? = nil, reasons: [String]? = nil
    ) -> VarnirError {
        var error = VarnirError(code: code, message: message)
        error.retry = retry.rawValue
        error.status = status
        error.serverCode = serverCode
        error.checkRef = ref
        error.retryAfterMs = retryAfterMs
        error.reasons = reasons
        // Retryable here means "with the same ref, or after the wait": the
        // ref makes the resend safe.
        error.retryable = retry == .sameRef || retry == .later
        return error
    }
}

func walletCheckMalformed(_ what: String, ref: String? = nil) -> VarnirError {
    .walletCheck(
        .checkUnavailable, "The server answered \(what) in an unexpected shape.", retry: .sameRef,
        serverCode: "malformed_response", ref: ref)
}

/// The typed error for a backend refusal (`walletCheckFailure`).
func walletCheckFailure(status: Int, body: JSONValue, ref: String? = nil, retryAfterMs: Int64? = nil) -> VarnirError {
    let code = body["error"].stringValue ?? "unknown"
    let message = body["message"].stringValue ?? body["error"].stringValue ?? "The check service answered HTTP \(status)."
    func make(_ errorCode: ErrorCode, _ retry: WalletCheckRetry, reasons: [String]? = nil) -> VarnirError {
        .walletCheck(
            errorCode, message, retry: retry, status: status, serverCode: code, ref: ref, retryAfterMs: retryAfterMs,
            reasons: reasons)
    }
    if status == 429 { return make(.rateLimited, ref != nil ? .sameRef : .later) }
    switch code {
    case "paused": return make(.checkNotEnabled, .later)
    case "not_enabled", "not_allowed", "plan_not_allowed": return make(.checkNotEnabled, .never)
    case "busy": return make(.checkUnavailable, .later)
    case "quote_expired", "hold_expired", "hold_settled", "ref_used", "bad_ref": return make(.quoteExpired, .newQuote)
    case "hold_missing": return make(.holdRejected, .sameRef)
    case "hold_mismatch", "payment_failed": return make(.holdRejected, .newQuote)
    case "invalid_upload", "data_mismatch", "too_large":
        let list = body["reasons"].arrayValue ?? body["errors"].arrayValue ?? []
        return make(.uploadRejected, .newQuote, reasons: Array(list.compactMap(\.stringValue).prefix(10)))
    case "in_progress": return make(.checkUnavailable, .sameRef)
    default: break
    }
    if status == 400 || code == "bad_price" { return VarnirError(code: .validation, message: message) }
    if status == 401 { return VarnirError(code: .notOwner, message: message) }
    if status == 404 { return VarnirError(code: .notFound, message: message) }
    if status == 409 && code == "not_shareable" { return VarnirError(code: .validation, message: message) }
    return make(.checkUnavailable, .sameRef)
}

/// The typed error for a Varnir.Plans holdService refusal (or a ledger outage).
func walletCheckHoldFailure(_ error: Error, ref: String) -> Error {
    guard let error = error as? VarnirError else { return error }
    if error.code == .nodeUnreachable {
        // The hold may or may not have landed; the same ref is a no-op if it did.
        return VarnirError.walletCheck(.checkUnavailable, error.message, retry: .sameRef, serverCode: "ledger", ref: ref)
    }
    let m = error.message.lowercased()
    func make(_ code: ErrorCode, _ retry: WalletCheckRetry) -> VarnirError {
        .walletCheck(code, error.message, retry: retry, serverCode: "ledger", ref: ref)
    }
    if m.contains("not enough credits") { return make(.insufficientCredits, .never) }
    if m.contains("is switched off") || m.contains("is not open to the") { return make(.checkNotEnabled, .never) }
    if m.contains("hold request expired") || m.contains("too far ahead") || m.contains("do not match the current price") {
        return make(.quoteExpired, .newQuote)
    }
    if m.contains("holds may be open at once") { return make(.rateLimited, .later) }
    return make(.holdRejected, .newQuote)
}

// MARK: - Strict parsing

private let checkRefPattern =
    #"^c1\.([bd])([sml])([01])([01])\.([0-9a-z]{1,11})\.([A-Za-z0-9_-]{22})\.([A-Za-z0-9_-]{22})$"#
private let checkCursorPattern = #"^[0-9]{1,16}\.[0-9a-f]{32}$"#
private let priceKeyPattern = #"^check\.[a-z0-9.]{1,40}$"#
private let maxSafeInteger = Double(9_007_199_254_740_991)

/// A non-negative safe integer (`isCount`).
private func count(_ value: JSONValue) -> Int64? {
    guard let n = jsonNumber(value), n.rounded() == n, n >= 0, n <= maxSafeInteger else { return nil }
    return Int64(n)
}

/// A positive safe integer (`isMs`).
private func ms(_ value: JSONValue) -> Int64? {
    guard let n = count(value), n > 0 else { return nil }
    return n
}

/// A string no longer than `max` UTF-16 units (`isStr`).
private func str(_ value: JSONValue, max: Int = 2000) -> String? {
    guard let s = value.stringValue, s.utf16.count <= max else { return nil }
    return s
}

private func score(_ value: JSONValue) -> Int? {
    guard let n = jsonNumber(value), n.rounded() == n, n >= 0, n <= 100 else { return nil }
    return Int(n)
}

private func isBand(_ value: JSONValue) -> Bool {
    guard let s = value.stringValue else { return false }
    return wholeMatch("^[a-z][a-z-]{0,31}$", s)
}

/// `isNullable(v, test)`: null, or passes.
private func nullable(_ value: JSONValue, _ test: (JSONValue) -> Bool) -> Bool { value.isNull || test(value) }

private func isBool(_ value: JSONValue) -> Bool { value.boolValue != nil }

/// What a backend-issued ref prices, from its public part, or nil.
public func parseCheckRef(_ ref: String) -> (
    depth: WalletCheckDepth, size: WalletCheckSize, multisig: Bool, premium: Bool, notAfter: Int64
)? {
    guard let m = firstMatch(checkRefPattern, in: ref), let notAfter = Int64(m[5], radix: 36),
        Double(notAfter) <= maxSafeInteger
    else { return nil }
    let size: WalletCheckSize = m[2] == "s" ? .small : m[2] == "m" ? .medium : .large
    return (m[1] == "b" ? .basic : .deep, size, m[3] == "1", m[4] == "1", notAfter)
}

/// Whether a value is a TRON address (base58check, 21 bytes, version 0x41).
public func isTronAddress(_ address: String) -> Bool {
    guard address.utf8.count == 34, address.hasPrefix("T"), let payload = try? Bitcoin.base58checkDecode(address) else {
        return false
    }
    return payload.count == 21 && payload[0] == 0x41
}

typealias QuoteAsk = (depth: WalletCheckDepth, size: WalletCheckSize, multisig: Bool, premium: Bool)

func parseWalletCheckQuote(_ b: JSONValue, asked: QuoteAsk) throws -> WalletCheckQuote {
    let bad = walletCheckMalformed("the quote")
    guard b.isObject, b["depth"].stringValue == asked.depth.rawValue, b["size"].stringValue == asked.size.rawValue,
        b["multisig"].boolValue == asked.multisig, b["premium"].boolValue == asked.premium,
        b["service"].stringValue == "check", let keyValues = b["priceKeys"].arrayValue,
        (1...8).contains(keyValues.count)
    else { throw bad }
    let priceKeys = keyValues.compactMap(\.stringValue)
    guard priceKeys.count == keyValues.count, priceKeys.allSatisfy({ wholeMatch(priceKeyPattern, $0) }),
        let rows = b["breakdown"].arrayValue, rows.count == priceKeys.count
    else { throw bad }
    var breakdown: [(key: String, credits: Int64)] = []
    for (index, row) in rows.enumerated() {
        guard row.isObject, row["key"].stringValue == priceKeys[index], let credits = count(row["credits"]) else {
            throw bad
        }
        breakdown.append((priceKeys[index], credits))
    }
    guard let price = count(b["price"]), price >= 1, breakdown.reduce(0, { $0 + $1.credits }) == price,
        let cap = count(b["cap"]), price <= cap, let ref = b["ref"].stringValue, wholeMatch(checkRefPattern, ref),
        let notAfter = ms(b["notAfter"]), let holdMs = ms(b["holdMs"]), nullable(b["freeEligible"], isBool),
        nullable(b["freeReason"], { str($0, max: 32) != nil }), nullable(b["freeNextAt"], { ms($0) != nil }),
        let disclaimer = str(b["disclaimer"]), !disclaimer.isEmpty
    else { throw bad }
    // The ref must price what the quote says it prices.
    guard let parsed = parseCheckRef(ref), parsed.depth == asked.depth, parsed.size == asked.size,
        parsed.multisig == asked.multisig, parsed.premium == asked.premium
    else { throw bad }
    if asked.depth == .basic && priceKeys != ["check.basic"] { throw bad }
    if asked.depth == .deep && priceKeys[0] != "check.deep.\(asked.size.rawValue.prefix(1))" { throw bad }
    return WalletCheckQuote(
        depth: asked.depth, size: asked.size, multisig: asked.multisig, premium: asked.premium, service: "check",
        priceKeys: priceKeys, breakdown: breakdown, price: price, cap: cap, ref: ref, notAfter: notAfter,
        holdMs: holdMs, freeEligible: b["freeEligible"].boolValue, freeReason: b["freeReason"].stringValue,
        freeNextAt: ms(b["freeNextAt"]), disclaimer: disclaimer)
}

private func isReport(_ r: JSONValue) -> Bool {
    let s = r["score"]
    let w = r["writer"]
    let v = r["verification"]
    guard r.isObject, jsonNumber(r["v"]) == 1, WalletCheckChain(rawValue: r["chain"].stringValue ?? "") != nil,
        isTronAddress(r["address"].stringValue ?? ""), WalletCheckDepth(rawValue: r["depth"].stringValue ?? "") != nil,
        ms(r["generatedAt"]) != nil, count(r["engineVersion"]) != nil, s.isObject, nullable(s["value"], { score($0) != nil }),
        s["band"].isNull || (s["band"].isObject && isBand(s["band"]["id"])), s["signals"].arrayValue != nil,
        s["top3"].arrayValue != nil, w.isObject, w["walletType"].isObject, str(w["headline"], max: 400) != nil,
        w["facts"].arrayValue != nil, w["patterns"].arrayValue != nil, w["changes"].arrayValue != nil,
        w["caveats"].arrayValue != nil, v.isObject, count(v["spotChecks"]) != nil, count(v["passed"]) != nil,
        isBool(v["verified"]), let disclaimer = str(r["disclaimer"]), !disclaimer.isEmpty
    else { return false }
    return true
}

/// A check answer (POST /api/check, GET /api/check/report/:id).
func parseWalletCheckResult(_ b: JSONValue, address: String? = nil, ref: String? = nil, owner: Bool = false) throws
    -> WalletCheckResult
{
    let bad = walletCheckMalformed("the check", ref: ref)
    guard b.isObject, let id = b["id"].stringValue, wholeMatch("^[0-9a-f]{32}$", id), isReport(b["report"]),
        nullable(b["score"], { score($0) != nil }), nullable(b["band"], isBand), let cached = b["cached"].boolValue,
        let older = b["older"].boolValue, nullable(b["checkedAt"], { ms($0) != nil }),
        let depth = WalletCheckDepth(rawValue: b["depth"].stringValue ?? ""),
        let requestedDepth = WalletCheckDepth(rawValue: b["requestedDepth"].stringValue ?? ""),
        let price = count(b["price"]), let charged = b["charged"].boolValue, let free = b["free"].boolValue,
        let chargePending = b["chargePending"].boolValue, let verified = b["verified"].boolValue,
        b["verificationNote"].isNull || str(b["verificationNote"], max: 400) != nil,
        b.objectValue?.contains("share") == true, b["share"].isNull, let disclaimer = str(b["disclaimer"]),
        !disclaimer.isEmpty, !owner || isBool(b["shared"])
    else { throw bad }
    let report = b["report"]
    // The answer must agree with itself, and be about this address.
    let reportBand = report["score"]["band"]["id"]
    guard report["score"]["value"] == b["score"], (reportBand.isNull ? JSONValue.null : reportBand) == b["band"],
        report["depth"] == b["depth"]
    else { throw bad }
    if let address, report["address"].stringValue != address { throw bad }
    if (free && price != 0) || (charged && free) { throw bad }
    return WalletCheckResult(
        id: id, report: report, score: score(b["score"]), band: b["band"].stringValue, cached: cached, older: older,
        checkedAt: ms(b["checkedAt"]), depth: depth, requestedDepth: requestedDepth, price: price, charged: charged,
        free: free, chargePending: chargePending, verified: verified, verificationNote: b["verificationNote"].stringValue,
        disclaimer: disclaimer, ref: ref, shared: owner ? b["shared"].boolValue : nil)
}

func parseWalletCheckPage(_ body: JSONValue, limit: Int) throws -> WalletCheckPage {
    let bad = walletCheckMalformed("the list")
    guard body.isObject, let rows = body["items"].arrayValue, rows.count <= limit,
        nullable(body["nextCursor"], { wholeMatch(checkCursorPattern, $0.stringValue ?? "") && $0.isString })
    else { throw bad }
    let items = try rows.map { it -> WalletCheckSummary in
        guard it.isObject, let id = it["id"].stringValue, wholeMatch("^[0-9a-f]{32}$", id),
            let chain = WalletCheckChain(rawValue: it["chain"].stringValue ?? ""),
            let address = it["address"].stringValue, isTronAddress(address),
            let depth = WalletCheckDepth(rawValue: it["depth"].stringValue ?? ""),
            let requestedDepth = WalletCheckDepth(rawValue: it["requestedDepth"].stringValue ?? ""),
            nullable(it["score"], { score($0) != nil }), nullable(it["band"], isBand), let credits = count(it["credits"]),
            let free = it["free"].boolValue, let cached = it["cached"].boolValue, let shared = it["shared"].boolValue,
            let status = it["status"].stringValue, ["charged", "free", "charge_pending"].contains(status),
            nullable(it["checkedAt"], { ms($0) != nil }), let createdAt = ms(it["createdAt"])
        else { throw bad }
        return WalletCheckSummary(
            id: id, chain: chain, address: address, depth: depth, requestedDepth: requestedDepth, score: score(it["score"]),
            band: it["band"].stringValue, credits: credits, free: free, cached: cached, shared: shared, status: status,
            checkedAt: ms(it["checkedAt"]), createdAt: createdAt)
    }
    return WalletCheckPage(items: items, nextCursor: body["nextCursor"].stringValue)
}

func parseWalletCheckShare(_ body: JSONValue, id: String) throws -> WalletCheckShare {
    guard body.isObject, body["id"].stringValue == id, let token = body["token"].stringValue,
        wholeMatch("^[A-Za-z0-9_-]{43}$", token), let url = str(body["url"], max: 512), wholeMatch("^https?://", url),
        let sharedAt = ms(body["sharedAt"])
    else { throw walletCheckMalformed("the share link") }
    return WalletCheckShare(id: id, token: token, url: url, sharedAt: sharedAt)
}

/// `URLSearchParams.toString()`: application/x-www-form-urlencoded.
func formEncode(_ pairs: [(String, String)]) -> String {
    let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._".utf8)
    func encode(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            if safe.contains(byte) {
                out.append(Character(Unicode.Scalar(byte)))
            } else if byte == 0x20 {
                out.append("+")
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }
    return pairs.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
}

// MARK: - The client methods

extension VarnirClient {
    /// One call to the check API, signed with the identity's own key over
    /// `"<METHOD> <path with query>"`. A network failure is CHECK_UNAVAILABLE
    /// carrying `ref`; any status is an answer.
    func checkAPI(_ verb: Verb, _ path: String, body: String? = nil, ref: String? = nil) async throws -> (
        status: Int, body: JSONValue, retryAfterMs: Int64?
    ) {
        try requireAPIBaseURL("the wallet check")
        let request = try apiSignedRequest(verb, path, routeTag: "\(verb.rawValue) \(path)", body: body, ownKey: true)
        try Task.checkCancellation()
        switch await transport.sendAll(request).first {
        case .success(let response)?:
            let parsed = (try? JSONValue.parse(response.body)) ?? .null
            let retryAfter = response.headers["retry-after"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            let retryAfterMs = retryAfter.flatMap { $0.isFinite && $0 > 0 ? Int64($0 * 1000) : nil }
            return (response.status, parsed, retryAfterMs)
        case .failure(let error)?:
            if Task.isCancelled { throw WalletCheckCancelled(ref: ref) }
            throw VarnirError.walletCheck(
                .checkUnavailable, "Couldn't reach the check service: \(error.message)", retry: .sameRef,
                serverCode: "network", ref: ref)
        case nil:
            throw VarnirError.walletCheck(
                .checkUnavailable, "Couldn't reach the check service.", retry: .sameRef, serverCode: "network", ref: ref)
        }
    }

    /// The price of a check and its ref, without reading the chain or
    /// holding anything. Owner-signed, so it says whether the check would be
    /// free. `size`, `multisig` and `premium` are Deep dive options.
    public func quoteWalletCheck(
        depth: WalletCheckDepth = .basic, size: WalletCheckSize = .small, multisig: Bool = false, premium: Bool = false
    ) async throws -> WalletCheckQuote {
        try await quoteWalletCheck((depth, size, multisig, premium))
    }

    func quoteWalletCheck(_ asked: QuoteAsk) async throws -> WalletCheckQuote {
        if asked.depth == .basic && (asked.multisig || asked.premium || asked.size != .small) {
            throw VarnirError.validation("Size, signer recovery and the premium model are Deep dive options.")
        }
        var query = [("depth", asked.depth.rawValue)]
        if asked.depth == .deep {
            query += [("size", asked.size.rawValue), ("multisig", asked.multisig ? "1" : "0"), ("premium", asked.premium ? "1" : "0")]
        }
        query.append(("identity", identity))
        let answer = try await checkAPI(.get, "/api/check/quote?\(formEncode(query))")
        if answer.status != 200 {
            throw walletCheckFailure(status: answer.status, body: answer.body, retryAfterMs: answer.retryAfterMs)
        }
        return try parseWalletCheckQuote(answer.body, asked: asked)
    }

    /// "My checks", newest first, without report bodies. `limit` 1 to 50.
    public func listWalletChecks(limit: Int = 20, cursor: String? = nil) async throws -> WalletCheckPage {
        if !(1...50).contains(limit) { throw VarnirError.validation("listWalletChecks: limit must be 1 to 50.") }
        if let cursor, !wholeMatch(checkCursorPattern, cursor) {
            throw VarnirError.validation("listWalletChecks: cursor must be a nextCursor from an earlier page.")
        }
        var query = [("identity", identity), ("limit", String(limit))]
        if let cursor { query.append(("cursor", cursor)) }
        let answer = try await checkAPI(.get, "/api/check/reports?\(formEncode(query))")
        if answer.status != 200 {
            throw walletCheckFailure(status: answer.status, body: answer.body, retryAfterMs: answer.retryAfterMs)
        }
        return try parseWalletCheckPage(answer.body, limit: limit)
    }

    private static func requireCheckId(_ id: String, _ method: String) throws {
        if !wholeMatch("^[0-9a-f]{32}$", id) { throw VarnirError.validation("\(method): id must be a check id (32 hex).") }
    }

    /// One of this identity's checks with its report, or nil when there is
    /// none (another identity's check is nil too).
    public func getWalletCheck(_ id: String) async throws -> WalletCheckResult? {
        try Self.requireCheckId(id, "getWalletCheck")
        let answer = try await checkAPI(.get, "/api/check/report/\(id)?\(formEncode([("identity", identity)]))")
        if answer.status == 404 { return nil }
        if answer.status != 200 {
            throw walletCheckFailure(status: answer.status, body: answer.body, retryAfterMs: answer.retryAfterMs)
        }
        let result = try parseWalletCheckResult(answer.body, owner: true)
        if result.id != id { throw walletCheckMalformed("the check") }
        return result
    }

    /// Turns a check's share link on (a new link replaces the old). The
    /// token is returned once. Only verified, complete reports can be shared.
    public func shareWalletCheck(_ id: String) async throws -> WalletCheckShare {
        try Self.requireCheckId(id, "shareWalletCheck")
        let body = try JSONObject(["owner": .string(identity)]).canonicalString
        let answer = try await checkAPI(.post, "/api/check/report/\(id)/share", body: body)
        if answer.status != 200 {
            throw walletCheckFailure(status: answer.status, body: answer.body, retryAfterMs: answer.retryAfterMs)
        }
        return try parseWalletCheckShare(answer.body, id: id)
    }

    /// Turns a check's share link off.
    public func revokeWalletCheckShare(_ id: String) async throws {
        try Self.requireCheckId(id, "revokeWalletCheckShare")
        let answer = try await checkAPI(.delete, "/api/check/report/\(id)/share?\(formEncode([("identity", identity)]))")
        if answer.status != 200 {
            throw walletCheckFailure(status: answer.status, body: answer.body, retryAfterMs: answer.retryAfterMs)
        }
        if answer.body["id"].stringValue != id || answer.body["shared"] != .bool(false) {
            throw walletCheckMalformed("the share change")
        }
    }

    /// Checks a TRON wallet before you pay it: reads its recent history from
    /// THIS host (TronGrid, keyless and paced; the scanner's signed proxy
    /// when TronGrid rate-limits), pays with a Varnir.Plans credit hold
    /// signed by this identity's own key, and returns the report the backend
    /// writes, with its Safety Score.
    ///
    /// IDEMPOTENT BY `ref`: every error after the quote carries
    /// `VarnirError.checkRef`; `checkWallet(address:, ref:)` resumes that
    /// same check and never charges twice. `maxPrice` refuses
    /// (`PRICE_TOO_HIGH`) before the chain is read, and again before the
    /// hold. Cancelling the calling Task throws `WalletCheckCancelled`.
    /// Needs `plansContract` and `plansConfig` (`CHECK_NOT_ENABLED` otherwise).
    ///
    /// NOT PINNED past its first request (the quote): the TronGrid read and
    /// its proxy fallback, the Deep re-quote, the hold transaction, the POST
    /// and its `hold_missing` retries are transcribed from the reference.
    public func checkWallet(
        address: String, chain: WalletCheckChain = .tron, depth: WalletCheckDepth? = nil, premium: Bool? = nil,
        refresh: Bool? = nil, maxPrice: Int64? = nil, ref: String? = nil,
        fetch: WalletCheckFetch? = nil, fetchOptions: WalletCheckFetchOptions = WalletCheckFetchOptions(),
        onProgress: (@Sendable (CheckWalletProgress) -> Void)? = nil
    ) async throws -> WalletCheckResult {
        if Task.isCancelled { throw WalletCheckCancelled(ref: nil) }
        guard let plans = plansContract, isHex64Lower(plans), let config = plansConfig, isHex64Lower(config) else {
            throw VarnirError.walletCheck(
                .checkNotEnabled,
                "Wallet checks are not set up for this network: plansContract and plansConfig (Varnir.Plans and its "
                    + "config stream) are needed.")
        }
        func fail(_ message: String) -> VarnirError { .validation("checkWallet: \(message)") }
        if !isTronAddress(address) { throw fail("address must be a TRON address (base58check, starts with T).") }
        if let maxPrice, maxPrice < 1 { throw fail("maxPrice must be a whole number of credits, 1 or more.") }
        let fromRef = try ref.map { text -> (depth: WalletCheckDepth, size: WalletCheckSize, multisig: Bool, premium: Bool, notAfter: Int64) in
            guard let parsed = parseCheckRef(text) else {
                throw fail("ref must be the ref of an earlier check (err.ref or result.ref).")
            }
            if let depth, parsed.depth != depth {
                throw fail("ref was quoted for a \(parsed.depth.rawValue) check, not \(depth.rawValue).")
            }
            if let premium, parsed.premium != premium { throw fail("ref was quoted with a different premium option.") }
            return parsed
        }
        if premium == true && (depth ?? .basic) != .deep { throw fail("premium is a Deep dive option.") }

        let depth = fromRef?.depth ?? depth ?? .basic
        let premium = fromRef?.premium ?? premium ?? false
        func checkCancelled(_ ref: String?) throws { if Task.isCancelled { throw WalletCheckCancelled(ref: ref) } }
        func guardPrice(_ price: Int64, _ ref: String?) throws {
            if let maxPrice, price > maxPrice {
                throw VarnirError.walletCheck(
                    .priceTooHigh, "This check costs \(price) credits, above your maxPrice of \(maxPrice). Nothing was charged.",
                    ref: ref)
            }
        }

        // 1. Quote. A retry prices its own ref's request; a new Deep dive
        //    guesses small and single-key first.
        onProgress?(.quote)
        var quote = try await quoteWalletCheck(
            fromRef.map { ($0.depth, $0.size, $0.multisig, $0.premium) } ?? (depth, .small, false, premium))
        if fromRef == nil && quote.freeEligible != true { try guardPrice(quote.price, nil) }
        try checkCancelled(nil)

        // 2. Read the chain from this host.
        let upload: JSONObject
        do {
            upload = try await fetchTronUpload(
                address: address, depth: depth, chain: chain,
                fetch: withProxyFallback(fetch ?? defaultWalletCheckFetch, chain: chain), options: fetchOptions,
                onProgress: onProgress.map { report in { @Sendable progress in report(.read(progress)) } })
        } catch is WalletCheckCancelled {
            throw WalletCheckCancelled(ref: ref)
        } catch is CancellationError {
            throw WalletCheckCancelled(ref: ref)
        } catch {
            throw VarnirError.walletCheck(
                .checkUnavailable, (error as? VarnirError)?.message ?? "\(error)", retry: .sameRef,
                serverCode: "chain_read", ref: ref)
        }
        try checkCancelled(ref)

        // 3. A new Deep dive is priced by what the read found.
        if fromRef == nil && depth == .deep {
            let size = walletCheckSize(transfers: upload["transfers"]?.arrayValue?.count ?? 0)
            let multisig = isMultiKeyAccount(upload["account"] ?? .null)
            if size != quote.size || multisig != quote.multisig {
                quote = try await quoteWalletCheck((depth, size, multisig, premium))
            }
        }
        let theRef = ref ?? quote.ref
        let notAfter = fromRef?.notAfter ?? quote.notAfter

        var held = false
        func hold() async throws {
            try guardPrice(quote.price, theRef)
            try checkCancelled(theRef)
            onProgress?(.hold(ref: theRef, credits: quote.price))
            do {
                _ = try await submitCheckHold(
                    plans: plans, config: config, priceKeys: quote.priceKeys, credits: quote.price, ref: theRef,
                    notAfter: notAfter)
            } catch {
                // A retry whose ref was already captured or released: the
                // run's stored answer (or its refusal) is the backend's.
                let settled =
                    fromRef != nil
                    && ((error as? VarnirError)?.message.range(of: "was already settled", options: .caseInsensitive) != nil)
                if !settled { throw walletCheckHoldFailure(error, ref: theRef) }
            }
            held = true
        }

        // 4. The hold (skipped while free; a retry posts first).
        if fromRef == nil && quote.freeEligible != true { try await hold() }

        // 5. Run. A missing hold is placed once; a just-placed hold may take
        //    a moment to reach the backend's ledger read.
        var payload = JSONObject([
            "owner": .string(identity), "depth": .string(depth.rawValue), "ref": .string(theRef),
            "upload": .object(upload),
        ])
        if let refresh { payload["refresh"] = .bool(refresh) }
        let body = try payload.canonicalString
        var attempt = 0
        while true {
            try checkCancelled(theRef)
            onProgress?(.check(ref: theRef))
            let answer = try await checkAPI(.post, "/api/check", body: body, ref: theRef)
            if answer.status == 200 || answer.status == 202 {
                let result = try parseWalletCheckResult(answer.body, address: address, ref: theRef)
                if answer.status == 202 || result.chargePending {
                    var error = VarnirError.walletCheck(
                        .chargePending,
                        "The check \(result.id) is done, but the charge is still being taken. Retry with the same ref.",
                        retry: .sameRef, status: answer.status, ref: theRef)
                    error.walletCheckResult = result
                    throw error
                }
                return result
            }
            let missing = answer.status == 409 && answer.body["error"].stringValue == "hold_missing"
            if missing && !held {
                try await hold()
                attempt += 1
                continue
            }
            if missing && attempt < 3 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(walletCheckRetryDelay * Double(attempt + 1) * 1e9))
                } catch {
                    throw WalletCheckCancelled(ref: theRef)
                }
                attempt += 1
                continue
            }
            throw walletCheckFailure(status: answer.status, body: answer.body, ref: theRef, retryAfterMs: answer.retryAfterMs)
        }
    }

    /// The Varnir.Plans `holdService` transaction: exactly what its
    /// `runHoldService` reads off `$i.owner`, `$o` empty, the config on `$r`.
    private func submitCheckHold(
        plans: String, config: String, priceKeys: [String], credits: Int64, ref: String, notAfter: Int64
    ) async throws -> String {
        let owner = JSONObject([
            "$stream": .string(identity), "service": "check", "priceKeys": .array(priceKeys.map { .string($0) }),
            "credits": .integer(credits), "ref": .string(ref), "notAfter": .integer(notAfter),
        ])
        let tx = JSONObject([
            "$contract": .string(Self.contractRef(plans)), "$namespace": .string(namespace), "$entry": "holdService",
            "$i": .object(JSONObject(["owner": .object(owner)])), "$o": .object(JSONObject()),
            "$r": .object(JSONObject(["config": .string(config)])), "$expire": .integer(expire()),
        ])
        let receipt = try await submit(tx, sigKey: identity)
        if receipt.umid.isEmpty {
            throw VarnirError.validation("The ledger accepted the credit hold but returned no transaction id.")
        }
        return receipt.umid
    }

    /// Wraps the TronGrid fetch: on a 429/403 or a network error from
    /// TronGrid, this and every later read go through the backend's signed
    /// proxy (`GET /api/check/chain/...`), whose next-page links are turned
    /// back into TronGrid ones so the reader's same-host rule still holds.
    func withProxyFallback(_ direct: @escaping WalletCheckFetch, chain: WalletCheckChain) -> WalletCheckFetch {
        let base = WalletCheckTron.base(chain)
        let viaProxy = ProxySwitch()
        let proxy: WalletCheckFetch = { [self] url in
            guard let parts = URLComponents(string: url) else { return (0, nil) }
            var query = (parts.percentEncodedQuery ?? "").split(separator: "&").map { pair -> (String, String) in
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let decode = { (s: Substring) in
                    String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(s)
                }
                return (decode(kv[0]), kv.count > 1 ? decode(kv[1]) : "")
            }
            query.removeAll { $0.0 == "identity" }
            query.append(("identity", identity))
            if chain != .tron {
                query.removeAll { $0.0 == "chain" }
                query.append(("chain", chain.rawValue))
            }
            let path = "/api/check/chain\(parts.percentEncodedPath)?\(formEncode(query))"
            let request = try apiSignedRequest(.get, path, routeTag: "GET \(path)", body: nil, ownKey: true)
            guard case .success(let response)? = await transport.sendAll(request).first else { return (0, nil) }
            guard response.isSuccess else { return (response.status, nil) }
            guard var body = (try? JSONValue.parse(response.body)) else { return (response.status, .null) }
            if let next = body["meta"]["links"]["next"].stringValue, var object = body.objectValue {
                var meta = object["meta"]!.objectValue!
                var links = meta["links"]!.objectValue!
                let prefix = "/api/check/chain/"
                if var n = URLComponents(string: next), n.percentEncodedPath.hasPrefix(prefix) {
                    n.queryItems = n.queryItems?.filter { $0.name != "chain" && $0.name != "identity" }
                    let search = (n.percentEncodedQuery ?? "").isEmpty ? "" : "?\(n.percentEncodedQuery!)"
                    links["next"] = .string("\(base)/\(n.percentEncodedPath.dropFirst(prefix.count))\(search)")
                } else {
                    links = JSONObject(links.entries.filter { $0.key != "next" }.map { ($0.key, $0.value) })
                }
                meta["links"] = .object(links)
                object["meta"] = .object(meta)
                body = .object(object)
            }
            return (response.status, body)
        }
        return { url in
            if !viaProxy.on {
                do {
                    let answer = try await direct(url)
                    if answer.status != 429 && answer.status != 403 { return answer }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A network error from TronGrid: the proxy from here on.
                }
                viaProxy.on = true
            }
            return try await proxy(url)
        }
    }
}

/// The proxy switch, flipped once and kept for every later read.
private final class ProxySwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var on: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}

func isHex64Lower(_ s: String) -> Bool {
    s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

/// A Deep dive's price size for the transfers the read found.
func walletCheckSize(transfers n: Int) -> WalletCheckSize { n <= 1_000 ? .small : n <= 5_000 ? .medium : .large }

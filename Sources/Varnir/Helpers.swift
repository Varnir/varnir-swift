import Foundation

// Deterministic helpers every Varnir client shares, ported from the
// reference's own modules (named on each) and pinned by `core.json`. Pure:
// no I/O, no clock unless one is passed in.

// MARK: - Signed messages (signed-message.ts)

/// Off-ledger signed messages: a person signs a short text with one of their
/// identity's keys to prove they hold it. Modelled on EIP-191's
/// `personal_sign`, with Varnir's name in the prefix, so nothing signed here
/// can ever also parse as a ledger transaction or an API request.
public enum SignedMessage {
    public static let prefix = "\u{19}Varnir Signed Message:\n"
    /// A message is read before it is signed; this keeps it readable, and bounded.
    public static let maxBytes = 2048

    /// The exact text a signed message's signature covers: the prefix, the
    /// message's UTF-8 BYTE length, the message.
    public static func text(_ message: String) -> String { "\(prefix)\(message.utf8.count)\(message)" }

    /// Why a message cannot be signed, or nil when it can.
    public static func problem(_ message: String) -> String? {
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a message to sign." }
        if message.utf8.count > maxBytes { return "A signed message can be at most \(maxBytes) bytes." }
        return nil
    }

    /// Signs `message` as a Varnir signed message, with any key type an
    /// identity can hold. Returns the base64 signature.
    public static func sign(_ message: String, privateKey: String) throws -> String {
        if let problem = problem(message) { throw VarnirError.validation(problem) }
        return try Signing.signPayload(text(message), privateKey: privateKey)
    }

    /// True when `signature` is a Varnir signed-message signature over
    /// `message` by `publicKey` (0x-hex, or `<type>:<base64>`). Never throws.
    /// It says the key signed the message; which identity holds the key is a
    /// ledger question.
    public static func verify(_ message: String, signature: String, publicKey: String) -> Bool {
        if problem(message) != nil { return false }
        return Signing.verifyPayload(
            text(message), signature: signature.trimmingCharacters(in: .whitespacesAndNewlines),
            publicKey: publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - Address poisoning (address-lookalike.ts)

/// How closely a destination resembles an address the user already pays.
public struct Lookalike: Equatable, Sendable {
    public enum Level: String, Sendable {
        /// The first 3 and last 4 characters match: stop and confirm.
        case strong
        /// The first 2 and last 2, or 6 at one end alone: a banner.
        case weak
    }

    /// The trusted address (as given) the candidate resembles.
    public let of: String
    public let level: Level
    /// How many leading and trailing characters of the compared part match.
    public let start: Int
    public let end: Int
}

public enum AddressLookalike {
    public static let strongStart = 3
    public static let strongEnd = 4
    public static let weakStart = 2
    public static let weakEnd = 2
    /// Matching characters at one end alone that make a weak lookalike.
    public static let oneEnd = 6

    private static let base58 = "[1-9A-HJ-NP-Za-km-z]"

    /// The part of an address that is compared, normalised, tagged with its
    /// kind so different kinds never meet. Nil for anything not compared.
    static func comparablePart(_ network: String, _ address: String) -> (kind: String, part: String, full: String)? {
        guard let family = Networks.family(network) else { return nil }
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        switch family {
        case "evm":
            guard wholeMatch("^0x[0-9a-fA-F]{40}$", a) else { return nil }
            return ("evm", String(a.dropFirst(2)).lowercased(), a.lowercased())
        case "tron":
            guard wholeMatch("^T\(base58){33}$", a) else { return nil }
            return ("tron", String(a.dropFirst()), a)
        case "bitcoin":
            // bech32 / bech32m: one case only; drop hrp + `1` + the witness-version letter.
            if wholeMatch("^(?:bc|tb|bcrt)1[a-z0-9]{10,}$", a, caseInsensitive: true),
                a == a.lowercased() || a == a.uppercased()
            {
                let lower = a.lowercased()
                let hrp = lower.hasPrefix("bcrt") ? 4 : 2
                return ("bech32", String(lower.dropFirst(hrp + 2)), lower)
            }
            // Legacy base58: drop the version character; case matters.
            guard wholeMatch("^[123mn]\(base58){25,34}$", a) else { return nil }
            return ("base58", String(a.dropFirst()), a)
        default:
            return nil
        }
    }

    /// True when both are the same address on this network.
    public static func sameAddress(network: String, _ a: String, _ b: String) -> Bool {
        guard let x = comparablePart(network, a), let y = comparablePart(network, b) else { return false }
        return x.kind == y.kind && x.full == y.full
    }

    /// The trusted address `candidate` most resembles, or nil. `trusted` is
    /// every address for THIS network the user has PAID or SAVED - never an
    /// inbound-only sender, which is exactly where an attacker's dust address
    /// lives. Validate `candidate` first: an unparseable one also gives nil.
    public static func find(network: String, candidate: String, trusted: [String]) -> Lookalike? {
        guard let c = comparablePart(network, candidate) else { return nil }
        // Base58 kinds are matched ignoring case at the ends; equality stays exact.
        let folded = c.kind == "tron" || c.kind == "base58"
        let cPart = Array(folded ? c.part.lowercased() : c.part)
        var best: Lookalike?
        var bestScore = -1
        for k in trusted {
            guard let p = comparablePart(network, k), p.kind == c.kind else { continue }
            if p.full == c.full { return nil }
            let pPart = Array(folded ? p.part.lowercased() : p.part)
            if pPart == cPart {
                let score = 2000 + cPart.count
                if score > bestScore {
                    bestScore = score
                    best = Lookalike(of: k, level: .strong, start: cPart.count, end: 0)
                }
                continue
            }
            var start = 0
            while start < min(cPart.count, pPart.count) && cPart[start] == pPart[start] { start += 1 }
            let limit = min(cPart.count, pPart.count) - start
            var end = 0
            while end < limit && cPart[cPart.count - 1 - end] == pPart[pPart.count - 1 - end] { end += 1 }
            let level: Lookalike.Level?
            if start >= strongStart && end >= strongEnd {
                level = .strong
            } else if (start >= weakStart && end >= weakEnd) || start >= oneEnd || end >= oneEnd {
                level = .weak
            } else {
                level = nil
            }
            guard let level else { continue }
            let score = (level == .strong ? 1000 : 0) + start + end
            if score > bestScore {
                bestScore = score
                best = Lookalike(of: k, level: level, start: start, end: end)
            }
        }
        return best
    }
}

func wholeMatch(_ pattern: String, _ text: String, caseInsensitive: Bool = false) -> Bool {
    guard
        let regex = try? NSRegularExpression(
            pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    else { return false }
    return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
}

// MARK: - Payout status (payout-status.ts)

/// A transaction's status in words - the ONE place it is turned into words,
/// so a payout can never read "Confirmed" in one place and "Failed" in another.
public struct PayoutStatusView: Equatable, Sendable {
    public enum Tone: String, Sendable { case pending, confirmed, failed, held, cancelled }
    public let tone: Tone
    public let label: String
    /// One plain sentence for a detail page, or nil when the label says it all.
    public let detail: String?
    /// Nothing about it will change any more: stop polling.
    public let final: Bool
}

public enum PayoutStatus {
    public static let failedRefundedLabel = "Failed \u{2014} refunded"
    /// The label of a payout the network refused, waiting out its refund delay.
    public static let awaitingRefundLabel = "Awaiting refund"
    static let refused =
        "The network refused this send to the recipient address (for example, a contract that does not accept coin sends)"

    /// `status` is the row's own (`pending`, `confirmed`, `failed`); `outcome`
    /// a withdrawal's recorded outcome (`sent`, `failed-on-chain`,
    /// `failed-before-inclusion`); `kind` `"withdrawal"` makes a bare failure
    /// read as refunded; `hold` the new-recipient hold's state, if any;
    /// `refundAt` set when the network refused the payout at the gas
    /// estimate: when it is refunded, as the reader should see it.
    public static func view(
        status: String, outcome: String? = nil, kind: String? = nil, hold: String? = nil, refundAt: String? = nil
    ) -> PayoutStatusView {
        if hold == "held" {
            return PayoutStatusView(
                tone: .held, label: "Held",
                detail: "The first payment to a new recipient waits 24 hours. Nothing has been sent yet.", final: false)
        }
        if hold == "cancelled" {
            return PayoutStatusView(
                tone: .cancelled, label: "Cancelled", detail: "Cancelled while held. Nothing was sent.", final: true)
        }
        if let at = refundAt, !at.isEmpty {
            if outcome == "failed-on-chain" || outcome == "failed-before-inclusion" || status == "failed" {
                return PayoutStatusView(
                    tone: .failed, label: failedRefundedLabel,
                    detail: refused + ", so the full amount was refunded to your balance and Varnir covered any "
                        + "network fee. Recorded on the ledger.", final: true)
            }
            if status == "confirmed" || outcome == "sent" {
                return PayoutStatusView(tone: .confirmed, label: "Confirmed", detail: nil, final: true)
            }
            return PayoutStatusView(
                tone: .held, label: awaitingRefundLabel,
                detail: refused + ". Varnir keeps re-checking it; if it is still refused at \(at), the full amount "
                    + "is refunded to your balance automatically.", final: false)
        }
        if outcome == "failed-on-chain" {
            return PayoutStatusView(
                tone: .failed, label: failedRefundedLabel,
                detail: "The payout was included on chain but failed. The full amount was refunded to your balance "
                    + "and Varnir covered the network fee. Recorded on the ledger.", final: true)
        }
        if outcome == "failed-before-inclusion" {
            return PayoutStatusView(
                tone: .failed, label: failedRefundedLabel,
                detail: "The payout never made it into a block (cancelled or expired). The full amount was refunded "
                    + "to your balance. Recorded on the ledger.", final: true)
        }
        if status == "failed" {
            return kind == "withdrawal"
                ? PayoutStatusView(
                    tone: .failed, label: failedRefundedLabel,
                    detail: "The payout failed and the full amount was refunded.", final: true)
                : PayoutStatusView(tone: .failed, label: "Failed", detail: nil, final: true)
        }
        if status == "confirmed" || outcome == "sent" {
            return PayoutStatusView(tone: .confirmed, label: "Confirmed", detail: nil, final: true)
        }
        return PayoutStatusView(tone: .pending, label: "Pending", detail: nil, final: false)
    }
}

// MARK: - Plan limits (@varnir/plan-limits)

/// A gateway's or the API's `plan_limit` refusal, with the neutral sentence
/// rebuilt locally rather than taken from the server.
public struct PlanLimitRefusal: Equatable, Sendable {
    /// `standardWallets`, `advancedWallets`, `pendingInvoices`, `openOrders` or `csvExport`.
    public let limit: String
    public let planId: String
    public let planName: String
    public let count: Int64
    public let cap: Int64
    public let network: String?
    /// The account's plan could not be read, so Free's limits stood in.
    public let stale: Bool
    /// The account is already PAST this wallet cap, not at it.
    public let over: Bool
    /// The plain sentence to show. Names the limit and the count, never a
    /// price or a plan to buy (App Store rule 3.1.1).
    public let error: String
}

public enum PlanLimits {
    public static let planNames = [
        "free": "Free", "lite": "Lite", "hobbyist": "Hobbyist", "trader": "Trader", "enterprise": "Enterprise",
    ]
    static let limitNames = ["standardWallets", "advancedWallets", "pendingInvoices", "openOrders", "csvExport"]

    /// A `plan_limit` refusal out of any parsed response body, or nil.
    public static func parse(_ body: JSONValue) -> PlanLimitRefusal? {
        guard body.isObject, body["code"].stringValue == "plan_limit",
            let limit = body["limit"].stringValue, limitNames.contains(limit),
            let planId = body["planId"].nonEmptyString, let count = jsonNumber(body["count"]),
            let cap = jsonNumber(body["cap"])
        else { return nil }
        let planName =
            body["planName"].nonEmptyString.map { String(decoding: Array($0.utf16.prefix(60)), as: UTF16.self) }
            ?? planNames[planId] ?? "current"
        let network = body["network"].nonEmptyString
        let stale = body["stale"] == .bool(true)
        let over = body["over"] == .bool(true)
        let message = self.message(
            limit: limit, planName: planName, count: Int64(count), cap: Int64(cap), network: network, stale: stale,
            over: over)
        return PlanLimitRefusal(
            limit: limit, planId: planId, planName: planName, count: Int64(count), cap: Int64(cap), network: network,
            stale: stale, over: over, error: message)
    }

    /// The plain sentence for a refusal (`planLimitMessage`).
    public static func message(
        limit: String, planName: String, count: Int64, cap: Int64, network: String?, stale: Bool, over: Bool
    ) -> String {
        if stale {
            return "This account's plan couldn't be checked just now, so the Free plan's limits were applied. Try "
                + "again shortly."
        }
        func plural(_ n: Int64, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
        let plan = "The \(planName) plan"
        let place = network.map { " on \($0.uppercased())" } ?? ""
        if over && (limit == "standardWallets" || limit == "advancedWallets") {
            let kind = limit == "standardWallets" ? "Standard" : "Advanced"
            return "\(plan) allows \(plural(cap, "\(kind) wallet", "\(kind) wallets"))\(place), and this account has "
                + "\(count). New wallets, invoices and orders are paused while it has more than that. Deposits and "
                + "withdrawals keep working."
        }
        switch limit {
        case "pendingInvoices":
            return "\(plan) allows \(plural(cap, "pending invoice", "pending invoices")), and this account has "
                + "\(count). An invoice stops counting once it is paid, cancelled or expired."
        case "openOrders":
            return "\(plan) allows \(plural(cap, "open order", "open orders")) on the book, and this account has "
                + "\(count). Cancel one, or wait for one to fill or expire."
        case "standardWallets":
            return "\(plan) allows \(plural(cap, "Standard wallet", "Standard wallets"))\(place), and this account has \(count)."
        case "advancedWallets":
            return cap == 0
                ? "Advanced (MPC-TSS) wallets are not included in the \(planName) plan."
                : "\(plan) allows \(plural(cap, "Advanced wallet", "Advanced wallets"))\(place), and this account has \(count)."
        default:
            return "CSV export is not included in the \(planName) plan."
        }
    }

    /// Which chain families have Advanced (MPC) wallets at all.
    static let advancedFamilies = ["evm": true, "tron": true, "solana": false, "bitcoin": true]
    /// Whether MPC is switched on per environment.
    static let mpcEnabled = ["testnet": true, "production": false]

    /// Whether Advanced (MPC) wallets are offered on `network` in
    /// `environment` (`"testnet"` or `"production"`). A network the registry
    /// does not know is refused.
    public static func advancedOfferedOn(_ network: String, environment: String) -> Bool {
        guard mpcEnabled[environment] == true, let family = Networks.family(network) else { return false }
        return advancedFamilies[family] == true
    }
}

// MARK: - Markets access (markets-access-message.ts)

public enum MarketsAccess {
    public static let joinPrefix = "Markets access: join\n"
    public static let leavePrefix = "Markets access: leave\n"

    /// The text a user signs (as a signed message) to join an operator's
    /// prediction markets, or to leave them. A join can never be replayed as
    /// a leave: the texts differ.
    public static func message(
        operator name: String, tenant: String, identity: String, nonce: String, at: Int64, leave: Bool = false
    ) -> String {
        let words =
            leave
            ? "\(leavePrefix)Leave \(name) markets: stop showing my activity on its scanner."
            : "\(joinPrefix)Join \(name) markets and show my activity on its scanner."
        return "\(words)\ntenant: \(tenant)\nidentity: \(identity)\nnonce: \(nonce)\ntime: \(at)"
    }
}

// MARK: - Tenant membership (tenant-membership.ts)

public enum TenantMembership {
    /// The tenant master id a membership record names (`tm.m`), or nil for
    /// an older record without one, a malformed value, or no record. Pass the
    /// `tm` field of an identity stream, not the whole stream.
    public static func masterOf(_ tm: JSONValue) -> String? {
        guard tm.isObject, let m = tm["m"].stringValue, m.utf8.count == 64,
            m.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return m
    }
}

// MARK: - Order approval (order-proposals.ts)

/// JavaScript's `BigInt(text)` for a decimal string: trimmed, empty is 0, an
/// optional sign. Nil where `BigInt` would throw.
func jsBigInt(_ text: String) -> (negative: Bool, magnitude: BigUInt)? {
    var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
    if body.isEmpty { return (false, .zero) }
    var negative = false
    if body.first == "-" || body.first == "+" {
        negative = body.first == "-"
        body = body.dropFirst()
    }
    guard let magnitude = BigUInt(String(body)) else { return nil }
    return (negative && !magnitude.isZero, magnitude)
}

public enum OrderApproval {
    /// Whether an order giving `give` needs a second key's approval before it
    /// can trade - Varnir.Swap's rule, as far as the client can judge it:
    ///  - a treasury identity (`hasTreasury`) and a non-owner key (stake
    ///    below 100), with the WHOLE give over `requiresTreasury` (a string,
    ///    or keyed `<network>.<token>`; "-1" never, "0" or missing always); or
    ///  - the key's own `coSignOver`, per asset first and then top-level,
    ///    armed at 0 and above, exceeded by the give.
    /// The contract stays the authority; this decides whether to propose.
    public static func needsApproval(state: JSONValue, keyStake: Int64, keyPolicy: JSONValue?, give: Leg) throws
        -> Bool
    {
        guard let amount = jsBigInt(give.amount), !amount.negative else {
            throw VarnirError.validation("orderNeedsApproval: the give amount \"\(give.amount)\" is not an integer")
        }
        if isTruthy(state["hasTreasury"]) && keyStake < 100 {
            let required = state["requiresTreasury"]
            let perAsset = required["\(give.network).\(give.token)"]
            let min: JSONValue = required.isString ? required : (perAsset.isNull ? "0" : perAsset)
            if min != .string("-1") {
                // An unreadable threshold always needs approval.
                guard let threshold = bigIntOf(min) else { return true }
                if threshold.magnitude.isZero || threshold.negative || threshold.magnitude < amount.magnitude {
                    return true
                }
            }
        }
        if let policy = keyPolicy, isTruthy(policy) {
            var rule: JSONValue = .null
            for (ruleKey, value) in policy["rules"].objectValue?.entries ?? [] {
                // The reference's `slice` around `indexOf(':')`, -1 included.
                let network: Substring
                let token: Substring
                if let sep = ruleKey.firstIndex(of: ":") {
                    network = ruleKey[..<sep]
                    token = ruleKey[ruleKey.index(after: sep)...]
                } else {
                    network = ruleKey.dropLast()
                    token = Substring(ruleKey)
                }
                if network.lowercased() == give.network.lowercased() && token.lowercased() == give.token.lowercased() {
                    rule = value
                    break
                }
            }
            let coSignOver = isTruthy(rule) && !rule["coSignOver"].isNull ? rule["coSignOver"] : policy["coSignOver"]
            // An unreadable threshold is the contract's to judge.
            if let threshold = bigIntOf(coSignOver), !threshold.negative, amount.magnitude > threshold.magnitude {
                return true
            }
        }
        return false
    }

    /// `BigInt(value)` for a string or an integer; nil where it would throw.
    private static func bigIntOf(_ value: JSONValue) -> (negative: Bool, magnitude: BigUInt)? {
        switch value {
        case .string(let text): return jsBigInt(text)
        case .integer(let n): return jsBigInt(String(n))
        case .number(let n) where n.rounded() == n && abs(n) < 9.2e18: return jsBigInt(String(Int64(n)))
        default: return nil
        }
    }
}

/// JavaScript truthiness, for a JSON value.
func isTruthy(_ value: JSONValue) -> Bool {
    switch value {
    case .null: return false
    case .bool(let b): return b
    case .string(let s): return !s.isEmpty
    case .integer(let n): return n != 0
    case .number(let n): return n != 0 && !n.isNaN
    default: return true
    }
}

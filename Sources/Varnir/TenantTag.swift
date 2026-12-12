import Foundation

// Tenant-tagged transfers (sub-tenancy spec section 4.5) and the pure
// functions they need: the port of the TypeScript reference's
// `tenant-tag.ts` (the tenant-tag and node-reads port spec,
// golden cases `tenant-tag.json`).
//
// The shard and fee functions mirror the `tenant-fee` block every fee-taking
// contract carries. THE LEDGER RECOMPUTES EVERY ONE OF THEM when it runs the
// transfer, so these exist to build the exact transaction it expects and to
// refuse early with a clear reason - a wrong read ends in a refusal or a fee
// no higher than the signed `maxFee`.

/// What a tagged transfer costs, in the transfer's own asset (smallest
/// units, whole-number strings).
public struct TenantQuote: Equatable, Sendable {
    /// The fee the tag carries as `maxFee`.
    public let fee: String
    /// `amount + fee`: what the sender is debited at most.
    public let total: String
    /// A sub-tenant's split: the parent's share and the sub-tenant's own.
    public let base: String?
    public let overlay: String?

    public init(fee: String, total: String, base: String? = nil, overlay: String? = nil) {
        self.fee = fee
        self.total = total
        self.base = base
        self.overlay = overlay
    }
}

/// The tenant part of a `SendResult` for a tagged transfer.
public struct TenantTransfer: Equatable, Sendable {
    /// The shard stream the fee was written to.
    public let shardId: String
    public let quote: TenantQuote
}

/// One operation's tenancy fee (`TenantTag.quoteMemberFee`), in the asset's
/// smallest unit: `fee`, and for a sub-tenancy the parent's `base` and the
/// sub's own `overlay`.
public struct TenantFee: Equatable, Sendable {
    public let fee: String
    public let base: String?
    public let overlay: String?

    public init(fee: String, base: String? = nil, overlay: String? = nil) {
        self.fee = fee
        self.base = base
        self.overlay = overlay
    }
}

/// What `quoteTenantFee` returns: the tenancy this identity sends under, its
/// shard, and the fee a ledger transfer (`transfer`) and an L1 withdrawal
/// (`withdrawal`) of the amount quoted would carry. The two fees differ.
public struct TenantFeeQuote: Equatable, Sendable {
    public let tenantId: String
    public let shardId: String
    public let transfer: TenantFee
    public let withdrawal: TenantFee
}

/// The `tenant` option of `transferOnLedger`: the master stream id (64
/// lower-case hex) of the tenant, or sub-tenant, this identity joined.
public struct TransferTenant: Equatable, Sendable {
    public var id: String
    public init(id: String) { self.id = id }
}

struct MembershipTransferInput {
    var cryptoTransferId: String
    var namespace: String
    var from: String
    var to: String
    /// The ledger network code (`SEP`), as `$i.owner.network`.
    var network: String
    /// `#native` or the normalised contract address.
    var token: String
    /// Raw smallest-unit amount, a whole-number string.
    var amount: String
    var tenantId: String
    var master: JSONValue
    /// The parent's master state, when `master` is a sub-tenant.
    var parent: JSONValue?
    /// The sender's own stream state (its `tm` record).
    var senderState: JSONValue
    /// `$expire`, ms since the epoch.
    var expire: Int64
    var now: Int64
    /// Extra `$i.owner` fields (`toAddress`, `ref`, `repeat`), after the tag.
    var ownerExtra: JSONObject = JSONObject()
    /// Extra `$o.to` fields (`wallet`), after `$stream`.
    var toExtra: JSONObject = JSONObject()
}

struct MembershipTransfer {
    /// The unsigned `$tx`.
    let tx: JSONObject
    let shardId: String
    let quote: TenantQuote
    /// The entry-node label: the tenant family root (the parent's id for a
    /// sub-tenant).
    let entryLabel: String
}

struct MemberWithdrawalInput {
    /// The plain withdrawal `$tx` (`$entry` "sign"); never changed.
    var tx: JSONObject
    var from: String
    /// Raw smallest-unit amount, a whole-number string.
    var amount: String
    var tenantId: String
    var master: JSONValue
    /// The parent's master state, when `master` is a sub-tenant.
    var parent: JSONValue?
    /// The sender's own stream state (its `tm` record).
    var senderState: JSONValue
    /// The caller's cap (`maxTenantFee`), signed as `maxFee` when given.
    var maxFee: String?
}

typealias MemberWithdrawal = MembershipTransfer

enum TenantTag {
    static let reservedBase = 256
    static let priorityShardsMax = 8
    /// The shard-copy epoch Varnir.Tenants writes and trusts.
    static let copyEpoch: Int64 = 1
    /// How long before a copy's lease ends a builder goes back to the master read.
    static let copyLeaseMarginMs: Int64 = 15 * 60_000

    private static let tenThousand = BigUInt(10_000)

    // MARK: - JavaScript-shaped reads

    private static let maxSafe: Int64 = 9_007_199_254_740_991

    /// `Number.isInteger`.
    static func isInteger(_ v: JSONValue) -> Bool { v.intValue != nil }

    /// `Number.isSafeInteger`.
    static func safeInteger(_ v: JSONValue) -> Int64? {
        guard let n = v.intValue, abs(n) <= maxSafe else { return nil }
        return n
    }

    /// JavaScript truthiness of a parsed JSON value.
    static func truthy(_ v: JSONValue) -> Bool {
        switch v {
        case .null: return false
        case .bool(let b): return b
        case .integer(let n): return n != 0
        case .number(let d): return d != 0 && !d.isNaN
        case .string(let s): return !s.isEmpty
        default: return true
        }
    }

    static func isHex64(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private static func isDigits(_ s: String) -> Bool {
        (1...40).contains(s.utf8.count) && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    private static func refuse(_ message: String) -> VarnirError { .validation(message) }

    /// `BigInt(value)` for the numbers a fee config holds: a whole number, or
    /// a string of digits. Anything else is what JavaScript's `BigInt` throws
    /// on, and arrives as a validation refusal.
    private static func big(_ v: JSONValue, _ what: String) throws -> BigUInt {
        switch v {
        case .integer(let n) where n >= 0: return BigUInt(UInt64(n))
        case .number(let d) where d >= 0 && d.rounded() == d && d < 9.0e15: return BigUInt(UInt64(d))
        case .string(let s):
            if let value = BigUInt(s), isDigitsOnly(s) { return value }
        default: break
        }
        throw refuse("\(what) is not a whole number")
    }

    private static func isDigitsOnly(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    // MARK: - Shards

    /// The first 8 hex chars of sha256(sender stream id), mod the shard count.
    static func shardIndex(_ sender: String, shards: Int) throws -> Int {
        guard shards >= 1 else { throw VarnirError.validation("shards must be a positive whole number") }
        let prefix = String(Primitives.sha256Hex(sender).prefix(8))
        return Int(UInt64(prefix, radix: 16)! % UInt64(shards))
    }

    /// sha256(tenantId + "tenant.shard." + index).
    static func shardStreamId(_ tenantId: String, _ index: Int) -> String {
        Primitives.sha256Hex(tenantId + "tenant.shard." + String(index))
    }

    /// The sender's reserved shard when `feeConfig.priority` names it, else
    /// `shardIndex`. Refuses a malformed priority map.
    static func shardIndexFor(_ sender: String, feeConfig: JSONValue) throws -> Int {
        let priority = feeConfig["priority"]
        if case .object(let members) = priority, members.contains(where: { $0.0 == sender }) {
            let value = priority[sender]
            guard let i = value.intValue, i >= reservedBase, i < reservedBase + priorityShardsMax else {
                throw VarnirError.validation("the tenant's priority shard map is malformed")
            }
            return Int(i)
        }
        guard let shards = feeConfig["shards"].intValue else {
            throw VarnirError.validation("shards must be a positive whole number")
        }
        return try shardIndex(sender, shards: Int(shards))
    }

    /// A shard count: a positive whole number, else 0 (the reference's rule
    /// for `shardsCreated` / `reservedCreated`).
    private static func counted(_ v: JSONValue) -> Int {
        guard let n = v.intValue, n > 0, n < Int64(Int32.max) else { return 0 }
        return Int(n)
    }

    /// Whether the master records that EVERY shard holds its current copy of
    /// the fee config, so a transfer can leave out `$r.tenant`.
    static func shardsSynced(_ master: JSONValue, now: Int64) -> Bool {
        guard let seq = safeInteger(master["copySeq"]), seq >= 1, let synced = master["copySynced"].arrayValue else {
            return false
        }
        if master["copyEpoch"].intValue != copyEpoch { return false }
        guard let validUntil = safeInteger(master["copyValidUntil"]), validUntil > now + copyLeaseMarginMs else {
            return false
        }
        let listed = Set(synced.compactMap { $0.intValue })
        let n = counted(master["shardsCreated"])
        let r = counted(master["reservedCreated"])
        // Checked index by index (no list built): a count past what `listed`
        // can hold fails at the first index it is missing.
        return n + r > 0 && (0..<n).allSatisfy { listed.contains(Int64($0)) }
            && (0..<r).allSatisfy { listed.contains(Int64(reservedBase + $0)) }
    }

    // MARK: - Fees

    struct Rate {
        var bps: BigUInt
        var flat: BigUInt
    }

    /// The rate for `op`, or nil when there is none (a fee of 0).
    private static func rate(_ rates: JSONValue, _ op: String) throws -> Rate? {
        let r = rates[op]
        guard truthy(r) else { return nil }
        guard r.isObject else { throw refuse("the fee rate for \(op) is malformed") }
        return Rate(bps: try big(r["bps"], "bps"), flat: try big(r["flat"], "flat"))
    }

    /// bps of the amount rounded down, plus the flat part.
    private static func fee(_ rate: Rate?, _ amount: String) throws -> BigUInt {
        guard isDigits(amount), let raw = BigUInt(amount) else {
            throw VarnirError.validation("amount must be a whole-number string")
        }
        guard let rate else { return .zero }
        return raw * rate.bps / tenThousand + rate.flat
    }

    static func quoteFee(_ feeConfig: JSONValue, op: String, amount: String) throws -> BigUInt {
        try fee(try rate(feeConfig["rates"], op), amount)
    }

    // MARK: - Tenant deposit fee (the tenant deposit-fee decision)

    /// The hard maximum of a deposit fee's percentage part, 3% (DEPOSIT_FEE_BPS_MAX in Varnir.Tenants).
    static let depositFeeBpsMax: Int64 = 300
    /// Varnir's ceiling bps on a tenant it has set none for: 1%, no asset caps.
    static let depositFeeCeilingDefaultBps: Int64 = 100

    /// A deposit-fee row value: a whole-number string of at most 30 digits.
    private static func rowDigits(_ v: JSONValue) -> String? {
        guard let s = v.stringValue, (1...30).contains(s.utf8.count), isDigitsOnly(s) else { return nil }
        return s
    }

    /// The key a rule row is looked up under (Varnir.Deposit `tdAssetKey`):
    /// "<network>:<token>", a hex token in lower case, no token "#native".
    private static func depositFeeKey(_ assetKey: String) -> String {
        guard let colon = assetKey.firstIndex(of: ":") else { return assetKey }
        var token = String(assetKey[assetKey.index(after: colon)...])
        if token.isEmpty { token = "#native" }
        var hex = Substring(token)
        if hex.hasPrefix("0x") { hex = hex.dropFirst(2) }
        let isHex = !hex.isEmpty && hex.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
        }
        return String(assetKey[..<colon]) + ":" + (isHex ? token.lowercased() : token)
    }

    /// A rule's row for `key` as (min, activation), or nil for none or a
    /// malformed one (Varnir.Deposit `tdRow`).
    private static func depositFeeRow(_ assets: JSONValue, _ key: String) -> (min: BigUInt, activation: BigUInt)? {
        guard assets.isObject else { return nil }
        let row = assets[key]
        guard row.isObject, let mn = rowDigits(row["min"]).flatMap({ BigUInt($0) }),
            let act = rowDigits(row["activation"]).flatMap({ BigUInt($0) })
        else { return nil }
        return (mn, act)
    }

    /// The fee on `a` under `bps` and a row (Varnir.Deposit `tdFee`).
    private static func depositFeeOn(_ bps: Int64, _ row: (min: BigUInt, activation: BigUInt)?, _ a: BigUInt, first: Bool) -> BigUInt {
        guard let row, a > .zero else { return .zero }
        var fee = max(a * BigUInt(UInt64(bps)) / tenThousand, row.min)
        if first { fee = fee + row.activation }
        return min(fee, a * BigUInt(5_000) / tenThousand)
    }

    /// `Number.isInteger(v) && v >= 0`, held at most at `Int64.max`, else nil.
    private static func wholeBps(_ v: JSONValue) -> Int64? {
        switch v {
        case .integer(let n) where n >= 0: return n
        case .number(let d) where d >= 0 && d.isFinite && d.rounded() == d: return d >= 9.2e18 ? Int64.max : Int64(d)
        default: return nil
        }
    }

    /// The tenant deposit fee on one credited amount under one rule (a fee
    /// config's `depositFee` or a wallet's `depositFeeRule`), in the asset's
    /// smallest unit: max(floor(amount x min(bps, 300) / 10000), min), plus
    /// the activation when `first`, never more than half the amount. A hex
    /// token in `assetKey` ("<network>:<token>") is looked up in lower case.
    /// No rule, a bps that is not a whole number >= 0, no row (or a malformed
    /// row) for the asset, or a zero amount: 0. Mirrors Varnir.Deposit
    /// `tdFee`; for what a deposit to a wallet is actually charged, use
    /// `depositFeeCharged`.
    static func quoteDepositFee(_ rule: JSONValue, assetKey: String, amount: String, first: Bool) throws -> BigUInt {
        guard isDigits(amount), let a = BigUInt(amount) else {
            throw VarnirError.validation("amount must be a whole-number string")
        }
        guard rule.isObject, let bps = wholeBps(rule["bps"]) else { return .zero }
        return depositFeeOn(min(bps, depositFeeBpsMax), depositFeeRow(rule["assets"], depositFeeKey(assetKey)), a, first: first)
    }

    /// What the ledger charges on one deposit of `amount` in `assetKey` to a
    /// tenant deposit wallet, from the wallet's stream state (`tenant`,
    /// `depositFeeRule`, `depositFeeActivated`), the tenant's current rule
    /// (`feeConfig.depositFee`) and Varnir's ceiling (the master's
    /// `depositFeeCeiling`; not an object is the 1% default, no asset caps).
    /// Mirrors Varnir.Deposit `tdRuleOf`, `tdAssetKey`, `tdRow`, `tdFee` and
    /// `tdTake`: the snapshot counts only on a wallet whose `tenant` is the
    /// snapshot's `tenantId`; the activation only when the snapshot row has
    /// one and the wallet has no `depositFeeActivated`; the fee is the lower
    /// of the snapshot's and the current rule's clamped to the ceiling (a
    /// malformed current row is no row). A second deposit to a new wallet in
    /// the same ledger transaction pays no activation: pass the wallet with
    /// `depositFeeActivated` set for it.
    static func depositFeeCharged(
        wallet: JSONValue, current: JSONValue, ceiling: JSONValue, assetKey: String, amount: String
    ) throws -> BigUInt {
        guard isDigits(amount), let a = BigUInt(amount) else {
            throw VarnirError.validation("amount must be a whole-number string")
        }
        guard wallet.isObject, let tenant = wallet["tenant"].stringValue, isHex64(tenant) else { return .zero }
        let r = wallet["depositFeeRule"]
        guard r.isObject, r["tenantId"].stringValue == tenant,
            let bps = wholeBps(r["bps"]), bps <= depositFeeBpsMax, r["assets"].isObject
        else { return .zero }
        let key = depositFeeKey(assetKey)
        guard let snapRow = depositFeeRow(r["assets"], key), a > .zero else { return .zero }
        let first = snapRow.activation > .zero && !truthy(wallet["depositFeeActivated"])
        let c: JSONValue = ceiling.isObject ? ceiling : .object([("bps", .integer(depositFeeCeilingDefaultBps)), ("assets", .object([]))])
        var curFee = BigUInt.zero
        if current.isObject, let curBps = wholeBps(current["bps"]), let ceilBps = wholeBps(c["bps"]),
            let curRow = depositFeeRow(current["assets"], key)
        {
            let capRow = depositFeeRow(c["assets"], key) ?? (min: .zero, activation: .zero)
            curFee = depositFeeOn(
                min(curBps, ceilBps, depositFeeBpsMax),
                (min: min(curRow.min, capRow.min), activation: min(curRow.activation, capRow.activation)), a, first: first)
        }
        return min(depositFeeOn(bps, snapRow, a, first: first), curFee)
    }

    /// The `depositFeeRule` snapshot a tenant deposit wallet carries, read
    /// from its stream state as `{tenantId, version, bps, assets}`, or nil when
    /// it is absent, not for the wallet's tenant (the wallet's `tenant` not a
    /// tenant id, or not the rule's `tenantId`: the ledger charges nothing
    /// then), or malformed: version not a whole number >= 0, bps not a whole
    /// number 0..300, assets not an object, or a row's min or activation not a
    /// whole-number string.
    static func parseDepositFeeRule(_ walletState: JSONValue) -> JSONValue? {
        let r = walletState["depositFeeRule"]
        guard r.isObject, let tenant = walletState["tenant"].stringValue, isHex64(tenant),
            let tenantId = r["tenantId"].stringValue, tenantId == tenant,
            let version = safeInteger(r["version"]), version >= 0,
            let bps = r["bps"].intValue, (0...depositFeeBpsMax).contains(bps),
            case .object(let rows) = r["assets"]
        else { return nil }
        var assets: [(String, JSONValue)] = []
        for (key, row) in rows {
            guard row.isObject, let lowMin = rowDigits(row["min"]), let activation = rowDigits(row["activation"]) else { return nil }
            assets.append((key, .object([("min", .string(lowMin)), ("activation", .string(activation))])))
        }
        return .object([("tenantId", .string(tenantId)), ("version", .integer(version)), ("bps", .integer(bps)), ("assets", .object(assets))])
    }

    /// A parent's rate for `op` scaled for one partner: bps and flat each by
    /// (10000 + adjust) / 10000, rounded down, the factor never below 0 and
    /// bps never above 10000.
    static func adjustedBase(_ rates: JSONValue, op: String, adjust: JSONValue) throws -> Rate? {
        guard let a = adjust.intValue, a >= -10_000, a <= 10_000 else {
            throw VarnirError.validation("the partner's baseAdjustBps is malformed")
        }
        guard let rate = try rate(rates, op) else { return nil }
        let factor = BigUInt(UInt64(max(0, 10_000 + a)))
        let bps = rate.bps * factor / tenThousand
        return Rate(bps: bps > tenThousand ? tenThousand : bps, flat: rate.flat * factor / tenThousand)
    }

    /// What a sender under a sub-tenant pays: `base` from the parent's rates
    /// adjusted by the sub's terms, `overlay` from the sub's own rates.
    static func quoteSplit(sub: JSONValue, parent: JSONValue, op: String, amount: String) throws
        -> (base: BigUInt, overlay: BigUInt, fee: BigUInt)
    {
        let terms = sub["feeConfig"]["terms"]
        // `terms.baseAdjustBps ?? 0`
        let adjust = terms["baseAdjustBps"].isNull ? JSONValue.integer(0) : terms["baseAdjustBps"]
        let base = try fee(try adjustedBase(parent["feeConfig"]["rates"], op: op, adjust: adjust), amount)
        let overlay = try quoteFee(sub["feeConfig"], op: op, amount: amount)
        return (base, overlay, base + overlay)
    }

    // MARK: - Membership

    /// How a tenant proves a sender belongs to it: absent is "live", as on
    /// the ledger. Returns true for `membership`.
    static func isMembershipSigning(_ master: JSONValue) throws -> Bool {
        let s = master["signing"]
        if s.isNull { return false }
        guard s.isObject, let mode = s["mode"].stringValue, mode == "live" || mode == "membership" else {
            throw VarnirError.validation("the tenant's signing mode is malformed")
        }
        return mode == "membership"
    }

    /// The hash `join` writes for `senderId` under `master`:
    /// sha256(tenantId|subId|senderId|"varnir.tenant.member"), a sub naming
    /// its parent and itself, a tenant naming itself and "".
    static func memberHash(_ master: JSONValue, senderId: String) -> String {
        let parentId = master["parentId"].stringValue
        let tenantId = parentId ?? master["tenantId"].stringValue ?? ""
        let subId = parentId != nil ? master["tenantId"].stringValue ?? "" : ""
        return Primitives.sha256Hex(tenantId + "|" + subId + "|" + senderId + "|varnir.tenant.member")
    }

    /// Why `senderState` holds no usable membership of `master`, or nil. The
    /// same checks as the ledger's, in its order: the record (its hash), then
    /// the tenant's `revokedBefore`. There is no membership lease
    /// (2026-11-30): `tm.expires` is not read. `at` is kept for callers.
    static func membershipProblem(_ master: JSONValue, senderId: String, senderState: JSONValue, at: Int64)
        -> VarnirError?
    {
        let tenant = master["tenantId"].stringValue ?? "undefined"
        let tm = senderState["tm"]
        guard tm.isObject, tm["h"].stringValue == memberHash(master, senderId: senderId) else {
            return VarnirError(
                code: .tenantNotMember,
                message: "This identity is not a member of tenant \(tenant): join it first (through the tenant's own app or gateway).")
        }
        let before = safeInteger(master["revokedBefore"]) ?? 0
        guard let issued = safeInteger(tm["issued"]), issued > before else {
            return VarnirError(
                code: .tenantNotMember,
                message: "This identity's membership of tenant \(tenant) was revoked: join again.")
        }
        return nil
    }

    // MARK: - The builder

    /// The unsigned tagged transfer a member signs in `membership` signing,
    /// shaped exactly as the tenant gateway's /v1/prepare builds it - KEY
    /// ORDER INCLUDED, since the signature covers the bytes: the tag
    /// `$i.owner.tenant = {id, version, [parentVersion,] maxFee}`, the
    /// sender's shard as an unsigned `$o.tenant`, `$r.tenant` unless every
    /// shard holds a current copy, and `$r.parent` for a sub-tenant.
    ///
    /// Throws `tenantNeedsGateway` for a `live` tenant, `tenantNotMember`
    /// (no record, another hash, or revoked; no lease) when the sender's `tm` would be refused, and
    /// `validation` / `notFound` / `contractRejected` as the reference does.
    /// The first failing check wins, in the reference's order.
    static func buildMembershipTransfer(_ input: MembershipTransferInput) throws -> MembershipTransfer {
        let now = input.now
        let master = input.master
        let tenantId = input.tenantId
        guard isHex64(tenantId) else {
            throw refuse("tenant.id must be the 64-character hex id of a tenant master")
        }
        guard isHex64(input.from), isHex64(input.to) else {
            throw refuse("from and to must be 64-character hex identity ids")
        }
        guard isDigits(input.amount), let amount = BigUInt(input.amount), amount >= BigUInt(1) else {
            throw refuse("amount must be a positive whole-number string")
        }
        guard master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == tenantId else {
            throw VarnirError(code: .notFound, message: "\(tenantId) is not a tenant stream")
        }
        if truthy(master["suspended"]) {
            throw VarnirError(
                code: .contractRejected, message: "This tenant is suspended: its tagged transfers are refused.")
        }
        let cfg = master["feeConfig"]
        guard let version = cfg["version"].intValue, cfg["shards"].intValue != nil else {
            throw refuse("The tenant has no usable fee config.")
        }
        guard try isMembershipSigning(master) else {
            throw VarnirError(
                code: .tenantNeedsGateway,
                message: "This tenant signs every transfer (signing live): its tenant key must sign the shard, so send through the tenant gateway (/v1/prepare and /v1/submit).")
        }

        let parentId = master["parentId"].stringValue
        let isSub = parentId != nil
        if !master["parentId"].isNull && !isSub { throw refuse("the tenant's parentId is malformed") }
        var parentVersion: Int64?
        if let parentId {
            guard let parent = input.parent, parent["kind"].stringValue == "varnir.tenant",
                parent["tenantId"].stringValue == parentId, truthy(parent["feeConfig"])
            else {
                throw VarnirError(code: .notFound, message: "The sub-tenant's parent master could not be read.")
            }
            if !parent["parentId"].isNull { throw refuse("A sub-tenant's parent cannot itself be a sub-tenant.") }
            if parent["suspended"] != .bool(false) {
                throw VarnirError(
                    code: .contractRejected,
                    message: "This sub-tenant's parent is suspended: its tagged transfers are refused.")
            }
            guard let v = parent["feeConfig"]["version"].intValue else { throw refuse("The parent has no usable fee config.") }
            parentVersion = v
        }

        // The ledger checks the lease at its own clock, at most at $expire:
        // refuse a lease that ends before then.
        if let problem = membershipProblem(
            master, senderId: input.from, senderState: input.senderState, at: max(now, input.expire))
        {
            throw problem
        }

        let split: (base: BigUInt, overlay: BigUInt, fee: BigUInt)?
        let feeAmount: BigUInt
        let index: Int
        // Every failure in here is a malformed config, and arrives as VALIDATION.
        if isSub, let parent = input.parent {
            split = try quoteSplit(sub: master, parent: parent, op: "transfer", amount: input.amount)
        } else {
            split = nil
        }
        feeAmount = try split?.fee ?? quoteFee(cfg, op: "transfer", amount: input.amount)
        index = try shardIndexFor(input.from, feeConfig: cfg)
        let shardId = shardStreamId(tenantId, index)
        let fee = feeAmount.description

        var tag = JSONObject(["id": .string(tenantId), "version": .integer(version)])
        if let parentVersion { tag["parentVersion"] = .integer(parentVersion) }
        tag["maxFee"] = .string(fee)

        var owner = JSONObject([
            "$stream": .string(input.from), "network": .string(input.network), "token": .string(input.token),
            "amount": .string(input.amount), "tenant": .object(tag),
        ])
        for (key, value) in input.ownerExtra.entries { owner[key] = value }
        var to = JSONObject(["$stream": .string(input.to)])
        for (key, value) in input.toExtra.entries { to[key] = value }

        var tx = JSONObject([
            "$contract": .string(VarnirClient.contractRef(input.cryptoTransferId)),
            "$namespace": .string(input.namespace),
            "$entry": "transfer",
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$o": .object(JSONObject(["to": .object(to), "tenant": .object(JSONObject(["$stream": .string(shardId)]))])),
            "$r": .object(JSONObject(["tenant": .string(tenantId)])),
            "$expire": .integer(input.expire),
        ])
        if shardsSynced(master, now: now) { tx["$r"] = nil }
        if let parentId {
            // Re-set in place when it is still there; appended AFTER
            // `$expire` when it was dropped - the gateway's key order.
            var r = tx["$r"]?.objectValue ?? JSONObject()
            r["parent"] = .string(parentId)
            tx["$r"] = .object(r)
        }

        let total = (amount + feeAmount).description
        let quote =
            split.map {
                TenantQuote(fee: fee, total: total, base: $0.base.description, overlay: $0.overlay.description)
            } ?? TenantQuote(fee: fee, total: total)
        return MembershipTransfer(tx: tx, shardId: shardId, quote: quote, entryLabel: parentId ?? tenantId)
    }
}

// MARK: - Tag-free tenancy fees, client side (plan
// the tenancy-leave and tag-free-fees design B7; review
// M3/M4/R2 in the backlog). Mirrors chain-client tenant-tag.ts.

extension TenantTag {
    /// The ledger's refusals of a tagged transfer that mean tag-free fees are
    /// off: a self-added tag is then sent once more untagged.
    static let switchOffTagRefusals = [
        "a shard named without a tenant id needs tag-free fees",
        "a tenant-tagged transfer cannot be held for co-signing yet",
        "a key with a spending policy cannot send a tenant-tagged transfer",
        "this tenant is out of credits",
    ]

    /// The untagged retry's refusal once tag-free fees are on: the first
    /// refusal is then the one thrown.
    static let nameItsShard = "belongs to a tenancy: name its shard"

    /// The tenancy the sender's own membership record names (`tm.m`, 64
    /// lowercase hex), or nil.
    static func membershipTenancyId(_ senderState: JSONValue) -> String? {
        guard let m = senderState["tm"]["m"].stringValue, isHex64(m) else { return nil }
        return m
    }

    /// The tenancy whose shard a send with no caller-named tenancy must name,
    /// or nil to send untagged as before. Mirrors Varnir.CryptoTransfer's
    /// `tenantOfIdentity`: the record names `tm.m`; `master` is the tenant
    /// master there; `tm.h` hashes to it; `tm.issued` is after its
    /// `revokedBefore`; `suspended` is exactly false; a sub's `parent` is a
    /// tenant master at its `parentId` that is not suspended; and it signs in
    /// `membership` mode. Never names a tenancy the sender is not a member of.
    /// `.null` is absent.
    static func identityTenancy(senderId: String, senderState: JSONValue, master: JSONValue, parent: JSONValue) -> String? {
        guard let m = membershipTenancyId(senderState) else { return nil }
        let tm = senderState["tm"]
        guard master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == m else { return nil }
        guard tm["h"].stringValue == memberHash(master, senderId: senderId) else { return nil }
        let before = safeInteger(master["revokedBefore"]) ?? 0
        guard let issued = safeInteger(tm["issued"]), issued > before else { return nil }
        guard master["suspended"] == .bool(false) else { return nil }
        if let parentId = master["parentId"].stringValue {
            guard parent["kind"].stringValue == "varnir.tenant", parent["tenantId"].stringValue == parentId else { return nil }
            guard parent["suspended"] == .bool(false) else { return nil }
        }
        guard (try? isMembershipSigning(master)) == true else { return nil }
        return m
    }

    /// Whether a ledger refusal is one of `switchOffTagRefusals`.
    static func isSwitchOffTagRefusal(_ message: String) -> Bool {
        switchOffTagRefusals.contains { message.contains($0) }
    }

    /// R2: the shard a confirm of a co-sign proposal must name as
    /// `$o.tenant` (its tenancy fee is held in escrow), or nil.
    static func proposalEscrowShard(_ proposalDoc: JSONValue) -> String? {
        let e = proposalDoc["tenantFee"]
        guard e["state"].stringValue == "held", let shard = e["shard"].stringValue, isHex64(shard) else { return nil }
        return shard
    }

    /// The shape a member's self-tagged transfer is sent in (chain-client
    /// `feeBoundShape`), from the gateway-shape `tx` `buildMembershipTransfer`
    /// returns, the fee quoted at build time and the caller's OPTIONAL cap
    /// `maxFee` (smallest unit; optional by Adam's decision of 2026-11-30,
    /// HIGHLY RECOMMENDED: pass the fee the user was shown). The ledger: no
    /// cap, the send processes (refused if the fee is above 3% of the amount, and
    /// refused right after a fee rise until a cap is signed); fee <= cap, it
    /// processes; fee > cap, it fails.
    ///
    /// - A cap: the tagged form, `maxFee` = the cap (`id` and `$r.tenant`
    ///   kept). Below the quote, or not a whole-number string: validation,
    ///   nothing signed.
    /// - No cap: the tag-free form: no `id`, no `maxFee`, no `$r.tenant`
    ///   (`parentVersion` and `$r.parent` kept for a sub).
    static func feeBoundShape(_ tx: JSONObject, quoteFee: String, maxFee: String?) throws -> JSONObject {
        var out = tx
        var inputs = tx["$i"]?.objectValue ?? JSONObject()
        var owner = inputs["owner"]?.objectValue ?? JSONObject()
        var tag = owner["tenant"]?.objectValue ?? JSONObject()
        if let maxFee {
            guard maxFee.count <= 40, !maxFee.isEmpty, maxFee.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                throw VarnirError.validation("maxTenantFee must be a whole-number string in the asset's smallest unit")
            }
            if (BigUInt(quoteFee) ?? .zero) > (BigUInt(maxFee) ?? .zero) {
                throw VarnirError.validation(
                    "This identity's tenancy now charges a fee of \(quoteFee) on this transfer, above the \(maxFee) agreed. "
                        + "Nothing was signed; review the fee and send again.")
            }
            tag["maxFee"] = .string(maxFee)
        } else {
            tag["id"] = nil
            tag["maxFee"] = nil
            if var r = tx["$r"]?.objectValue {
                r["tenant"] = nil
                out["$r"] = r.isEmpty ? nil : .object(r)
            }
        }
        owner["tenant"] = .object(tag)
        inputs["owner"] = .object(owner)
        out["$i"] = .object(inputs)
        return out
    }

    /// The fee `op` ("transfer" or "withdrawal") carries for `amount` under
    /// `master` (and `parent` for a sub-tenancy): `quoteSplit` for a sub,
    /// `quoteFee` otherwise (chain-client `quoteMemberFee`). Throws what those
    /// throw.
    static func quoteMemberFee(master: JSONValue, parent: JSONValue?, op: String, amount: String) throws -> TenantFee {
        if master["parentId"].stringValue != nil {
            let split = try quoteSplit(sub: master, parent: parent ?? .null, op: op, amount: amount)
            return TenantFee(fee: split.fee.description, base: split.base.description, overlay: split.overlay.description)
        }
        return TenantFee(fee: try quoteFee(master["feeConfig"], op: op, amount: amount).description)
    }

    /// W2, the member-paid L1 withdrawal (chain-client `buildMemberWithdrawal`;
    /// B6 of the tenancy-leave and tag-free-fees design).
    ///
    /// A copy of the plain withdrawal `tx` that names the member's shard
    /// UNSIGNED in `$o.tenant` and the fee bound `$i.owner.tenant = {version,
    /// [parentVersion,] [maxFee]}`: never an `id` and never `$r.tenant`. A
    /// sub-tenancy adds `parentVersion` and `$r.parent`. `$expire` stays last
    /// (key order is the signed bytes). Priced from `rates.withdrawal`.
    ///
    /// Throws `validation` (a bad id or amount, an unusable fee config, a cap
    /// that is not a whole-number string or is below the fee quoted now),
    /// `notFound` (not a tenant master, or a sub's parent unreadable),
    /// `tenantNeedsGateway` (`live` signing), `tenantNotMember`. The first
    /// failing check wins, in the reference's order.
    static func buildMemberWithdrawal(_ input: MemberWithdrawalInput) throws -> MemberWithdrawal {
        let master = input.master
        let tenantId = input.tenantId
        guard isHex64(tenantId) else {
            throw refuse("the tenancy id must be the 64-character hex id of a tenant master")
        }
        guard isDigits(input.amount), let amount = BigUInt(input.amount), amount >= BigUInt(1) else {
            throw refuse("amount must be a positive whole-number string")
        }
        guard master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == tenantId else {
            throw VarnirError(code: .notFound, message: "\(tenantId) is not a tenant stream")
        }
        let cfg = master["feeConfig"]
        guard let version = cfg["version"].intValue, cfg["shards"].intValue != nil else {
            throw refuse("The tenant has no usable fee config.")
        }
        guard try isMembershipSigning(master) else {
            throw VarnirError(
                code: .tenantNeedsGateway,
                message: "This tenant signs every operation (signing live): withdraw through the tenant gateway.")
        }
        let parentId = master["parentId"].stringValue
        var parentVersion: Int64?
        if let parentId {
            guard let parent = input.parent, parent["kind"].stringValue == "varnir.tenant",
                parent["tenantId"].stringValue == parentId, truthy(parent["feeConfig"]),
                let v = parent["feeConfig"]["version"].intValue
            else {
                throw VarnirError(code: .notFound, message: "The sub-tenant's parent master could not be read.")
            }
            parentVersion = v
        }
        if let problem = membershipProblem(master, senderId: input.from, senderState: input.senderState, at: nowMs()) {
            throw problem
        }
        // Every failure in here is a malformed config, and arrives as VALIDATION.
        let quoted = try quoteMemberFee(master: master, parent: input.parent, op: "withdrawal", amount: input.amount)
        let index = try shardIndexFor(input.from, feeConfig: cfg)
        if let maxFee = input.maxFee {
            guard isDigits(maxFee), let cap = BigUInt(maxFee) else {
                throw refuse("maxTenantFee must be a whole-number string in the asset's smallest unit")
            }
            if (BigUInt(quoted.fee) ?? .zero) > cap {
                throw refuse(
                    "This identity's tenancy now charges a fee of \(quoted.fee) on this withdrawal, above the \(maxFee) "
                        + "agreed. Nothing was signed; review the fee and send again.")
            }
        }
        let shardId = shardStreamId(tenantId, index)

        var out = input.tx
        var inputs = out["$i"]?.objectValue ?? JSONObject()
        var owner = inputs["owner"]?.objectValue ?? JSONObject()
        var tag = JSONObject(["version": .integer(version)])
        if let parentVersion { tag["parentVersion"] = .integer(parentVersion) }
        if let maxFee = input.maxFee { tag["maxFee"] = .string(maxFee) }
        owner["tenant"] = .object(tag)
        inputs["owner"] = .object(owner)
        out["$i"] = .object(inputs)
        var o = out["$o"]?.objectValue ?? JSONObject()
        o["tenant"] = .object(JSONObject(["$stream": .string(shardId)]))
        out["$o"] = .object(o)
        if var r = out["$r"]?.objectValue {
            r["tenant"] = nil
            out["$r"] = .object(r)
        }
        if let parentId {
            var r = out["$r"]?.objectValue ?? JSONObject()
            r["parent"] = .string(parentId)
            out["$r"] = .object(r)
        }
        if let expire = out["$expire"] {
            // Stamped when the plain body was built: moved back to the end, after `$o`.
            out["$expire"] = nil
            out["$expire"] = expire
        }
        let total = (amount + (BigUInt(quoted.fee) ?? .zero)).description
        let quote = TenantQuote(fee: quoted.fee, total: total, base: quoted.base, overlay: quoted.overlay)
        return MemberWithdrawal(tx: out, shardId: shardId, quote: quote, entryLabel: parentId ?? tenantId)
    }
}

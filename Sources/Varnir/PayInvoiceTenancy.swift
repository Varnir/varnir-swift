import Foundation

/// The tenancy side of paying a ledger invoice (`Varnir.CryptoTransfer` `payinvoice`; decisions
/// the tenancy invoice-payment decisions): which invoices name a shard, which shard is the creator's,
/// whether the tenancy can price the payment now, whether the payer pays as a member, and the approval refusals. Ported
/// from `invoice-tenancy.ts` and `ledger-invoices.ts` of `@varnir/chain-client`; pinned by the shared
/// `pay-invoice-tenancy.json` vectors.
enum PayInvoiceTenancy {
    /// A plain failure with the reference's exact message (`new Error(message)`).
    struct Failure: Error, Equatable {
        let message: String
    }

    // MARK: - JavaScript-shaped reads

    private static func isObjectLike(_ v: JSONValue) -> Bool { v.isObject || v.arrayValue != nil }

    // MARK: - Which invoices name a shard

    /// Whether `inv` (its `tenantId` not null) is a `tenancy` invoice that must name `$o.invoiceTenant`, or `malformed`
    /// (no fee terms or a bad tenancy id: the ledger pays it fee-free, naming no shard).
    static func invoiceTenancyOf(_ inv: JSONValue) -> String {
        let fees = inv["fees"]
        guard let tenantId = inv["tenantId"].stringValue, TenantTag.isHex64(tenantId), TenantTag.truthy(fees), isObjectLike(fees),
              TenantTag.truthy(fees["service"]), isObjectLike(fees["service"])
        else { return "malformed" }
        return "tenancy"
    }

    // MARK: - The creator's shard

    /// The fee config a shard's copy carries for `tenantId`, or nil.
    private static func copyFeeConfig(_ st: JSONValue, _ tenantId: String) -> JSONValue? {
        let copy = st["copy"]
        guard copy.isObject, copy["tenantId"].stringValue == tenantId else { return nil }
        let fc = copy["feeConfig"]
        return isObjectLike(fc) && TenantTag.truthy(fc) ? fc : nil
    }

    private static func isShardOf(_ st: JSONValue, _ tenantId: String, _ index: Int) -> Bool {
        st.isObject && st["kind"].stringValue == "varnir.tenant.shard" && st["tenantId"].stringValue == tenantId
            && st["index"].intValue == Int64(index)
    }

    /// From shard `index`, follows the shards' own copies until one places the creator on itself.
    private static func followCopies(
        _ tenantId: String, _ creator: String, _ start: Int, _ readStream: (String) async throws -> JSONValue?
    ) async throws -> (id: String, state: JSONValue) {
        var index = start
        var tried: [Int] = []
        while true {
            tried.append(index)
            let id = TenantTag.shardStreamId(tenantId, index)
            guard let st = try await readStream(id), isShardOf(st, tenantId, index) else {
                throw Failure(message: "the creator shard is not a shard of the tenancy")
            }
            guard let fc = copyFeeConfig(st, tenantId) else { return (id, st) }
            let next: Int
            do {
                next = try TenantTag.shardIndexFor(creator, feeConfig: fc)
            } catch {
                // The copy cannot place anyone: the contract reads it as malformed and pays fee-free from any shard.
                return (id, st)
            }
            if next == index { return (id, st) }
            if tried.contains(next) || tried.count >= 3 {
                throw Failure(message: "the tenancy's shard copies disagree on the creator's shard")
            }
            index = next
        }
    }

    /// The creator's shard of the invoice's tenancy, as the contract proves it (a copy of minigate's
    /// `invoiceCreatorShard`): the shard whose own copy's fee config places the creator on it. Starts from the master's
    /// fee config, then follows the shard's copy; when the master cannot be read or cannot place the creator, starts
    /// again from shard 0's copy. `readStream` returns nil for a stream that is absent.
    static func invoiceCreatorShard(
        tenantId: String, creator: String, readStream: (String) async throws -> JSONValue?
    ) async throws -> (id: String, state: JSONValue) {
        var first: Error
        do {
            guard let master = try await readStream(tenantId), master["kind"].stringValue == "varnir.tenant",
                master["tenantId"].stringValue == tenantId
            else { throw Failure(message: "not the tenant master") }
            return try await followCopies(
                tenantId, creator, try TenantTag.shardIndexFor(creator, feeConfig: master["feeConfig"]), readStream)
        } catch {
            first = error
        }
        let start: Int
        do {
            let s0 = try await readStream(TenantTag.shardStreamId(tenantId, 0))
            guard let s0, isShardOf(s0, tenantId, 0), let fc = copyFeeConfig(s0, tenantId) else { throw first }
            start = try TenantTag.shardIndexFor(creator, feeConfig: fc)
        } catch {
            throw first
        }
        return try await followCopies(tenantId, creator, start, readStream)
    }

    /// Why the contract would refuse a payment of an open invoice priced from shard state `st` as "retry later", or nil
    /// (`invoiceUnpriceable`): a usable fee config copy, and an `invoice.service` credit price of 1 to 1,000,000 unless
    /// the tenancy is off (suspended, a sub-tenant).
    static func invoiceUnpriceable(_ st: JSONValue, tenantId: String, nowMs: Int64) -> String? {
        let copy = st["copy"]
        guard copy.isObject else { return "the shard holds no fee config copy yet" }
        guard copy["epoch"].intValue == TenantTag.copyEpoch else {
            return "the shard's fee config copy is from another contract epoch"
        }
        guard let validUntil = TenantTag.safeInteger(copy["validUntil"]), nowMs <= validUntil else {
            return "the shard's fee config copy has lapsed"
        }
        let fc = copy["feeConfig"]
        guard copy["tenantId"].stringValue == tenantId, TenantTag.safeInteger(copy["seq"]) != nil, TenantTag.truthy(fc),
              isObjectLike(fc), fc["version"].intValue != nil
        else { return "the shard's fee config copy is malformed" }
        if copy["suspended"] != .bool(false) || copy["parentId"].isString { return nil }
        let prices = copy["creditPrices"]
        let cp = prices.isObject ? prices["invoice.service"] : JSONValue.null
        guard let price = cp.intValue, price >= 1, price <= 1_000_000 else { return "the tenancy has no invoice.service credit price" }
        return nil
    }

    // MARK: - The payer's tenancy

    /// What `payerTenancy` decided: a refusal, the tenancy the payment is tagged with, or a master to read.
    struct PayerTenancy: Equatable {
        var error: VarnirError?
        /// The tenancy to tag with, or nil for an untagged payer.
        var tenantId: String?
        /// True when the caller named the tenancy (its membership is checked when the payment is built).
        var named = false
        /// The master `tm.m` names, to read with agreed reads and pass back in.
        var lookup: String?
    }

    /// The payer's membership record (`tm`), or nil. No lease (2026-11-30): any record counts, as the ledger counts it;
    /// `tm.expires` is not read. `at` is kept for callers.
    private static func liveRecord(_ payerDoc: JSONValue?, at: Int64) -> JSONValue? {
        guard let payerDoc else { return nil }
        let tm = payerDoc["tm"]
        guard tm.isObject else { return nil }
        return tm
    }

    static func suspendedMessage(_ tenantId: String) -> String {
        "This identity's tenancy \(tenantId) is suspended, so a payment tagged with it is refused (revoked or suspended): leave the tenancy, or pay the invoice's address on L1. Nothing was signed."
    }

    /// Whether the payer pays as a tenancy member (decisions Q1, Q2): `payInvoicePayerTenancy`. `at` is max(now,
    /// `$expire`). `recordMaster` is the master `tm.m` names, read with agreed reads (`recordMasterRead` true with a nil
    /// value: the nodes agree it is absent); pass `recordMasterRead` false until the result asks for a `lookup`.
    static func payerTenancy(
        invoice: JSONValue, payer: String, payerDoc: JSONValue?, at: Int64, named: String?, recordMasterRead: Bool = false,
        recordMaster: JSONValue? = nil
    ) -> PayerTenancy {
        if let named { return PayerTenancy(tenantId: named, named: true) }
        guard let tm = liveRecord(payerDoc, at: at) else { return PayerTenancy() }
        let own = invoice["tenantId"].stringValue.flatMap { TenantTag.isHex64($0) ? $0 : nil }
        if let own, tm["h"].stringValue == TenantTag.memberHash(.object(JSONObject(["tenantId": .string(own)])), senderId: payer) {
            return PayerTenancy(tenantId: own)
        }
        func refuse(_ code: ErrorCode, _ message: String) -> PayerTenancy {
            PayerTenancy(error: VarnirError(code: code, message: message))
        }
        guard let m = TenantMembership.masterOf(tm) else {
            return refuse(
                .validation,
                "This identity belongs to a tenancy that its membership record does not name, and a member's payment carries its tenancy's tag: pass tenant: {id} naming that tenancy. Nothing was signed."
            )
        }
        guard recordMasterRead else { return PayerTenancy(lookup: m) }
        guard let master = recordMaster, master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == m else {
            return PayerTenancy()
        }
        if tm["h"].stringValue != TenantTag.memberHash(master, senderId: payer) {
            return refuse(
                .validation,
                m == own
                    ? "This identity's membership record names this invoice's tenancy but does not match it (it may be out of date): join the tenancy again, or pay the invoice's address on L1. Nothing was signed."
                    : "This identity's membership record names tenancy \(m) but does not match it (it may be out of date): join the tenancy again, or pay the invoice's address on L1. Nothing was signed."
            )
        }
        let revokedBefore = TenantTag.safeInteger(master["revokedBefore"]) ?? 0
        guard let issued = TenantTag.safeInteger(tm["issued"]), issued > revokedBefore else { return PayerTenancy() }
        if TenantTag.truthy(master["suspended"]) { return refuse(.contractRejected, suspendedMessage(m)) }
        let parent = master["parentId"].stringValue
        return refuse(
            .validation,
            "This identity belongs to tenancy \(m)\(parent.map { " (a sub-tenancy of \($0))" } ?? ""), not the invoice's, and a member's payment carries its own tenancy's tag: pass tenant: {id: '\(m)'} to pay as its member. Nothing was signed."
        )
    }

    /// The refusal for a caller that cannot name a tenancy or show a member's fee (`PayInvoiceMemberMode.refuse`): a
    /// payer with a live membership record at `at`, else nil.
    static func memberHereProblem(payerDoc: JSONValue?, at: Int64) -> VarnirError? {
        guard let tm = liveRecord(payerDoc, at: at) else { return nil }
        let m = TenantMembership.masterOf(tm)
        return VarnirError(
            code: .validation,
            message: "This identity belongs to \(m.map { "tenancy \($0)" } ?? "a tenancy"); paying invoices from the balance as a tenancy member is not available here yet. Pay the invoice's address on L1. Nothing was signed."
        )
    }

    // MARK: - Approvals (decision Q4)

    /// The signing key's stake and the hash its restrictions are kept under, as the approval check reads them.
    struct PayKey {
        var stake: Int64
        var hash: String?
        var policy: JSONValue?
    }

    /// The key and approval refusals of paying an invoice (`payInvoiceApprovalProblem`), or nil: a payment that names a
    /// tenancy is never raised for approval, so it is refused before signing when it would be. `key` nil: the signing
    /// key was not found, the retryable `NODE_UNREACHABLE`.
    ///
    /// `tagFreeOn` (M-B, the held-fee decision for policy members): with tag-free tenancy fees on, the
    /// ledger takes a member's TAGGED payment from a key with a spending policy and raises one that needs approval with
    /// the payer's tenancy fee held in escrow, so neither is refused here. Off (the default, and whenever the switch could
    /// not be read), both are refused as before. An untagged payment of a tenancy invoice is refused either way.
    static func approvalProblem(
        payerDoc: JSONValue?, key: PayKey?, give: Leg, tagged: Bool, tenancyInvoice: Bool, tagFreeOn: Bool = false
    ) -> VarnirError? {
        if !tagged && !tenancyInvoice { return nil }
        guard let key else {
            return VarnirError(
                code: .nodeUnreachable,
                message: "this client's key was not found among the identity's ledger keys, so whether the payment needs approval is unknown. Nothing was signed. Try again."
            )
        }
        var policy: JSONValue?
        if let hash = key.hash, let restrictions = payerDoc?["restrictions"], restrictions.isObject {
            let fromEntry = restrictions[hash]["policy"]
            if TenantTag.truthy(fromEntry) { policy = fromEntry }
        }
        if policy == nil, let listed = key.policy, TenantTag.truthy(listed) { policy = listed }
        let held = tagged && tagFreeOn
        if tagged && policy != nil && !held {
            return VarnirError(
                code: .validation,
                message: "a key with a spending policy cannot send a payment tagged with its tenancy (the ledger refuses it): pay with the identity's owner key, or pay the invoice's address on L1. Nothing was signed."
            )
        }
        if held { return nil }
        let needs: Bool
        do {
            needs = try OrderApproval.needsApproval(state: payerDoc ?? .null, keyStake: key.stake, keyPolicy: policy, give: give)
        } catch let error as VarnirError {
            return error
        } catch {
            return VarnirError.validation("\(error)")
        }
        if needs {
            return VarnirError(
                code: .validation,
                message: "this payment needs a co-signer's or the treasury's approval, and a payment that names a tenancy (\(tenancyInvoice ? "a tenancy invoice" : "the payer's tenancy tag")) cannot be raised for approval: pay with the identity's owner key, or pay the invoice's address on L1. Nothing was signed."
            )
        }
        return nil
    }

    // MARK: - The member's payment

    /// The `payinvoice` a tenancy MEMBER signs (`buildMemberPayInvoice`): its tagged transfer to the invoice's creator
    /// with `invoiceId` and `ref` on `$i.owner`, `$entry: payinvoice`, and the invoice, its wallet and (a tenancy invoice)
    /// the creator's shard as `$o.invoiceTenant`. The payer is debited the amount plus `quote.fee` (its own tenancy's
    /// transfer fee, `t`).
    static func buildMemberPayInvoice(
        contract: String, namespace: String, payer: String, invoice: String, wallet: String, creator: String, network: String,
        token: String, amount: String, invoiceTenant: String?, tenantId: String, master: JSONValue, parent: JSONValue?,
        payerState: JSONValue, expireAt: Int64, now: Int64
    ) throws -> MembershipTransfer {
        let built = try TenantTag.buildMembershipTransfer(
            MembershipTransferInput(
                cryptoTransferId: contract, namespace: namespace, from: payer, to: creator, network: network, token: token,
                amount: amount, tenantId: tenantId, master: master, parent: parent, senderState: payerState, expire: expireAt,
                now: now, ownerExtra: JSONObject([("invoiceId", .string(invoice)), ("ref", .string(invoice))])))
        var tx = built.tx
        tx["$entry"] = "payinvoice"
        var outputs = tx["$o"]?.objectValue ?? JSONObject()
        outputs["invoice"] = .object(JSONObject(["$stream": .string(invoice)]))
        outputs["wallet"] = .object(JSONObject(["$stream": .string(wallet)]))
        if let invoiceTenant, !invoiceTenant.isEmpty { outputs["invoiceTenant"] = .object(JSONObject(["$stream": .string(invoiceTenant)])) }
        tx["$o"] = .object(outputs)
        return MembershipTransfer(tx: tx, shardId: built.shardId, quote: built.quote, entryLabel: built.entryLabel)
    }

    // MARK: - What the tenancy takes

    /// About the most the invoice's tenancy takes from `amount` (`invoiceQuote(...).serviceFee` on the invoice's snapshot
    /// terms): bps of the gross rounded down, at least the minimum, plus the flat part, at most half the gross. "0" for
    /// terms that do not parse.
    static func serviceFee(fees: JSONValue, amount: String) -> String {
        let service = fees["service"]
        func digits(_ v: JSONValue) -> BigUInt? {
            guard let s = v.stringValue, (1...30).contains(s.utf8.count), s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return BigUInt(s)
        }
        guard let bps = service["bps"].intValue, bps >= 0, let minimum = digits(service["min"]), let flat = digits(service["flat"]),
              let gross = BigUInt(amount)
        else { return "0" }
        var base = gross * BigUInt(UInt64(bps)) / BigUInt(10_000)
        if base < minimum { base = minimum }
        let fee = base + flat
        let half = gross / BigUInt(2)
        return (fee < half ? fee : half).description
    }
}

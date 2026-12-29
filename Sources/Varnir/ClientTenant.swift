import Foundation

// `transferOnLedger(tenant:)`: a tagged transfer for a tenant this identity is
// a MEMBER of, in the tenant's `membership` signing mode (sub-tenancy spec
// section 4.5). Port of `buildTenantTagged` / `readAgreedStreams` in the
// TypeScript reference; the tenant-tag and node-reads port spec.

extension VarnirClient {
    /// One stream's outcome of an agreed node read: the document, or nil with
    /// `why` (not found on a quorum, or no quorum).
    struct AgreedStream {
        let doc: JSONValue?
        let why: String
    }

    /// Stream documents read straight from `ledgerNodes` with
    /// `nodeReadQuorum` (default 1: one node, the next only when a node gives no
    /// usable answer; 2 or more: that many must agree). Only when `nodeReadGatewayFallback` is set
    /// is a stream that reached NO quorum read through the gateways instead;
    /// a stream the nodes agreed does not exist is never second-guessed.
    func readAgreedStreams(_ ids: [String]) async throws -> [String: AgreedStream] {
        let reads = try await NodeReader.read(
            transport: transport, nodes: ledgerNodes, ids: ids, quorum: nodeReadQuorum, timeout: nodeReadTimeout)
        var out: [String: AgreedStream] = [:]
        for id in ids {
            switch reads[id] ?? .failed(reason: "no result") {
            case .agreed(let doc):
                out[id] = AgreedStream(
                    doc: doc, why: doc == nil ? nodeReadQuorum == 1 ? "not found on the ledger node" : "not found on \(nodeReadQuorum) agreeing nodes" : "")
            case .failed(let reason):
                if nodeReadGatewayFallback {
                    let doc = try? await readStreamDoc(id)
                    out[id] = AgreedStream(doc: doc, why: "\(reason); the gateway fallback found nothing either")
                } else {
                    out[id] = AgreedStream(doc: nil, why: reason)
                }
            }
        }
        return out
    }

    /// The tagged body: reads the tenant master, a sub-tenant's parent and
    /// this identity's own stream (for its `tm` record) from the nodes, then
    /// builds it, refusing early with a TENANT_* code. No gateway is asked
    /// unless `nodeReadGatewayFallback` is set.
    /// What `ownTenancy` read: the tenancy this identity's own record makes it
    /// a member of, and the documents the tag is built from.
    struct OwnTenancy {
        let tenantId: String
        let master: JSONValue
        let parent: JSONValue
        let state: JSONValue
        let tmKey: String
    }

    /// Whether a switch-off refusal is remembered for this membership record;
    /// a changed or expired one is cleared.
    func tagFreeOffActive(_ tmKey: String) -> Bool {
        tagFreeOffLock.lock()
        defer { tagFreeOffLock.unlock() }
        guard let off = tagFreeOff else { return false }
        if Date() < off.until && off.tm == tmKey { return true }
        tagFreeOff = nil
        return false
    }

    /// Records a switch-off refusal for this membership record.
    func rememberTagFreeOff(_ tmKey: String) {
        tagFreeOffLock.lock()
        defer { tagFreeOffLock.unlock() }
        tagFreeOff = (Date().addingTimeInterval(Self.tagFreeOffMemory), tmKey)
    }

    /// The tenancy this identity's own record makes it a member of
    /// (`TenantTag.identityTenancy`), or nil (untagged). Own stream unreadable
    /// or absent, or no ledger nodes: nil (the ledger decides). The tenancy
    /// unreadable: tenantReadFailed. `remembered` is true when it is nil only
    /// because a switch-off refusal is remembered for this record. `useMemory`
    /// false skips that memory: a transfer with a `maxTenantFee` (the capped
    /// form names the tenancy id, which the ledger accepts with the switch off
    /// too) and `quoteTenantFee`. A withdrawal always uses it (its capped form
    /// names no id). `kind` ("transfer", "withdrawal" or "send") is used only
    /// in the tenantReadFailed message.
    func ownTenancy(useMemory: Bool = true, kind: String = "transfer") async throws
        -> (own: OwnTenancy?, remembered: Bool)
    {
        guard !ledgerNodes.isEmpty else { return (nil, false) }
        guard let reads = try? await readAgreedStreams([identity]), let state = reads[identity]?.doc else { return (nil, false) }
        guard let tenantId = TenantTag.membershipTenancyId(state) else { return (nil, false) }
        // A switch-off refusal remembered for this same membership record: send
        // untagged without reading the tenancy.
        let tmKey = (try? state["tm"].canonicalString) ?? "null"
        if useMemory && tagFreeOffActive(tmKey) { return (nil, true) }
        func readOrNull(_ id: String, _ what: String) async throws -> JSONValue {
            let r = try await readAgreedStreams([id])[id]
            if let doc = r?.doc { return doc }
            if let why = r?.why, why.hasPrefix("not found") { return .null }
            throw VarnirError(
                code: .tenantReadFailed,
                message: "Could not read \(what) \(id) from the ledger nodes (\(r?.why ?? "no result")), so whether "
                    + "this \(kind) carries its tenancy fee is unknown. Nothing was signed. Retry shortly.")
        }
        let master = try await readOrNull(tenantId, "this identity's tenancy")
        var parent: JSONValue = .null
        if let parentId = master["parentId"].stringValue, !parentId.isEmpty {
            parent = try await readOrNull(parentId, "this identity's tenancy's parent")
        }
        guard TenantTag.identityTenancy(senderId: identity, senderState: state, master: master, parent: parent) != nil else {
            return (nil, false)
        }
        return (OwnTenancy(tenantId: tenantId, master: master, parent: parent, state: state, tmKey: tmKey), false)
    }

    /// `sendOnL1`'s member-paid withdrawal (W2) for the tenancy this
    /// identity's own record names. `built` nil sends the plain withdrawal: not
    /// a member the ledger counts, a switch-off refusal remembered for the same
    /// record (`remembered`), or a tenancy whose config the builder cannot use
    /// (the ledger decides). The caller's own amount or cap, malformed or below
    /// the quote, is thrown: nothing signed.
    func buildOwnWithdrawal(_ tx: JSONObject, amountRaw: String, maxFee: String?) async throws
        -> (built: MemberWithdrawal?, tmKey: String?, remembered: Bool)
    {
        let (own, remembered) = try await ownTenancy(useMemory: true, kind: "withdrawal")
        guard let own else { return (nil, nil, remembered) }
        do {
            let built = try TenantTag.buildMemberWithdrawal(
                MemberWithdrawalInput(
                    tx: tx, from: identity, amount: amountRaw, tenantId: own.tenantId, master: own.master,
                    parent: own.parent.isNull ? nil : own.parent, senderState: own.state, maxFee: maxFee))
            return (built, own.tmKey, false)
        } catch let error as VarnirError
            where !["amount must", "maxTenantFee must", "This identity's tenancy now charges"].contains(where: {
                error.message.hasPrefix($0)
            })
        {
            return (nil, own.tmKey, false)
        }
    }

    /// The tenancy fee a send of `amountRaw` (smallest unit of the asset sent)
    /// from this identity would carry, for the review a wallet shows before
    /// signing, or nil when this identity sends as the hub (no membership
    /// record, a record without `m`, revoked, a stopped or `live` tenancy: the
    /// rule `send` tags by). `transfer` is the fee of a send that settles on
    /// the ledger, `withdrawal` of an L1 withdrawal (W2); they differ. Pass the
    /// one for the route to `send` as `maxTenantFee` (the larger when the
    /// route is not known), so a fee that rose in between is refused before
    /// signing.
    ///
    /// Reads only (this identity's stream, its tenancy and a sub's parent, from
    /// the ledger nodes); signs nothing. tenantReadFailed when the tenancy
    /// cannot be read; validation for an amount that is not a whole-number
    /// string or a fee config the quote cannot use.
    public func quoteTenantFee(amountRaw: String) async throws -> TenantFeeQuote? {
        guard (1...40).contains(amountRaw.utf8.count), amountRaw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw VarnirError.validation("amountRaw must be a whole-number string in the smallest unit of the asset sent.")
        }
        guard let own = try await ownTenancy(useMemory: false, kind: "send").own else { return nil }
        let parent = own.parent.isNull ? nil : own.parent
        do {
            return TenantFeeQuote(
                tenantId: own.tenantId,
                shardId: TenantTag.shardStreamId(
                    own.tenantId, try TenantTag.shardIndexFor(identity, feeConfig: own.master["feeConfig"])),
                transfer: try TenantTag.quoteMemberFee(master: own.master, parent: parent, op: "transfer", amount: amountRaw),
                withdrawal: try TenantTag.quoteMemberFee(
                    master: own.master, parent: parent, op: "withdrawal", amount: amountRaw))
        } catch let error as VarnirError {
            throw VarnirError.validation("This identity's tenancy fee cannot be quoted: \(error.message)")
        }
    }

    /// Ends a remembered switch-off refusal (the switch is on).
    func forgetTagFreeOff() {
        tagFreeOffLock.lock()
        defer { tagFreeOffLock.unlock() }
        tagFreeOff = nil
    }

    func buildTenantTagged(
        tenantId: String, leg: Leg, toIdentity: String, ownerExtra: JSONObject, toExtra: JSONObject,
        own: OwnTenancy? = nil
    ) async throws -> MembershipTransfer {
        if let own {
            guard let contract = transferContract else {
                throw VarnirError.validation("transferOnLedger needs transferContract")
            }
            return try TenantTag.buildMembershipTransfer(
                MembershipTransferInput(
                    cryptoTransferId: contract, namespace: namespace, from: identity, to: toIdentity,
                    network: leg.network, token: leg.token, amount: leg.amount, tenantId: tenantId, master: own.master,
                    parent: own.parent.isNull ? nil : own.parent, senderState: own.state, expire: expire(), now: nowMs(),
                    ownerExtra: ownerExtra, toExtra: toExtra))
        }
        guard TenantTag.isHex64(tenantId) else {
            throw VarnirError.validation(
                "tenant.id must be the 64-character hex id of the tenant master this identity joined")
        }
        guard !ledgerNodes.isEmpty else {
            throw VarnirError.validation(
                "a tenant-tagged transfer reads the ledger and sends the transfer itself, and this client has no "
                    + "ledger nodes - set VarnirClient.Options.ledgerNodes")
        }
        let first = try await readAgreedStreams([tenantId, identity])
        // An empty read is "not found" OR "nodes that did not agree": neither
        // proves "not a member", so neither is reported as that.
        guard let master = first[tenantId], let masterDoc = master.doc else {
            throw VarnirError(
                code: .tenantReadFailed,
                message: "Could not read the tenant master \(tenantId) from the ledger nodes "
                    + "(\(first[tenantId]?.why ?? "no result")). Check the id, or retry.")
        }
        guard let own = first[identity], let senderState = own.doc else {
            throw VarnirError(
                code: .tenantReadFailed,
                message: "Could not read this identity's own stream (\(identity)) from the ledger nodes "
                    + "(\(first[identity]?.why ?? "no result")), so its membership is unknown. Retry shortly.")
        }
        let parentId = masterDoc["parentId"].stringValue
        var parent: JSONValue?
        if let parentId {
            let read = try await readAgreedStreams([parentId])[parentId]
            guard let doc = read?.doc else {
                throw VarnirError(
                    code: .tenantReadFailed,
                    message: "Could not read the sub-tenant's parent master \(parentId) from the ledger nodes "
                        + "(\(read?.why ?? "no result")). Retry shortly.")
            }
            parent = doc
        }
        guard let contract = transferContract else {
            throw VarnirError.validation("transferOnLedger needs transferContract")
        }
        return try TenantTag.buildMembershipTransfer(
            MembershipTransferInput(
                cryptoTransferId: contract, namespace: namespace, from: identity, to: toIdentity,
                network: leg.network, token: leg.token, amount: leg.amount, tenantId: tenantId, master: masterDoc,
                parent: parent, senderState: senderState, expire: expire(), now: nowMs(), ownerExtra: ownerExtra,
                toExtra: toExtra))
    }

    /// `transferOnLedger` with `tenant`: built here, signed by this identity
    /// alone, and sent to the ledger nodes through the tenant family's entry
    /// node. No tenant-gateway signature is needed.
    func transferTagged(
        chain: String, toIdentity: String, amount: String, token: String?, wallet: String?, toAddress: String?,
        ref: String?, repeat: Bool, tenant: TransferTenant, maxTenantFee: String? = nil, own: OwnTenancy? = nil,
        retryOf: VarnirError? = nil
    ) async throws -> SendResult {
        let leg = try await resolveAssetLeg(chain: chain, token: token, amount: amount, action: "transferOnLedger")
        var ownerExtra = JSONObject()
        if let toAddress, !toAddress.isEmpty { ownerExtra["toAddress"] = .string(toAddress) }
        if let ref, !ref.isEmpty { ownerExtra["ref"] = .string(ref) }
        if `repeat` { ownerExtra["repeat"] = .bool(true) }
        var toExtra = JSONObject()
        if let wallet, !wallet.isEmpty { toExtra["wallet"] = .string(wallet) }

        let tagged: MembershipTransfer
        do {
            tagged = try await buildTenantTagged(
                tenantId: tenant.id, leg: leg, toIdentity: toIdentity, ownerExtra: ownerExtra, toExtra: toExtra, own: own)
        } catch let error as VarnirError where own != nil {
            // A tenancy the ledger counts this identity a member of but whose
            // config the builder cannot use is sent untagged (the ledger decides).
            // Not on the one tagged rebuild after a stale memory: no second send.
            _ = error
            if let retryOf { throw retryOf }
            try await assertWithinAvailable(leg, action: "transferOnLedger")
            let contract = try requireContract(transferContract, "transferContract", "transferOnLedger")
            return try await submitTransfer(
                Transactions.transferOnLedger(
                    identity: identity, toIdentity: toIdentity, network: leg.network, token: leg.token,
                    amount: leg.amount, wallet: wallet, toAddress: toAddress, ref: ref, repeat: `repeat`,
                    contract: contract, namespace: namespace, expire: expire()),
                kind: .l2)
        }
        // A self-added tag carries the caller's cap as maxFee (refused here
        // below the quote), or with no cap the tag-free form (feeBoundShape).
        let tx = own != nil || maxTenantFee != nil
            ? try TenantTag.feeBoundShape(tagged.tx, quoteFee: tagged.quote.fee, maxFee: maxTenantFee)
            : tagged.tx
        // The tenant fee is debited as well, in the same asset, so the
        // phantom-order guard checks amount + fee.
        let debited = (BigUInt(leg.amount) ?? .zero) + (BigUInt(tagged.quote.fee) ?? .zero)
        try await assertWithinAvailable(
            Leg(network: leg.network, token: leg.token, amount: debited.description), action: "transferOnLedger")

        // Signed by the sender only: `$sigs` holds exactly one key.
        let signature = try Signing.signPayload(tx.canonicalString, privateKey: privateKey)
        let envelope = try Transactions.envelope(tx, sigs: [(identity, signature)]).canonicalString
        // A tagged transfer writes the tenant's shard: it enters at the
        // tenant family's node, as the tenant gateway and the minigates send
        // every tenant write, so it does not race their writes to that shard.
        let receipt: LedgerReceipt
        do {
            receipt = try await submitAtEntryNode(ledgerNodes, label: tagged.entryLabel, envelope: envelope)
        } catch let first as VarnirError where own != nil && !first.afterTransportFailure && TenantTag.isSwitchOffTagRefusal(first.message) {
            // Refused only because tag-free fees are off: the same transfer
            // untagged, once (a tag this SDK added on its own only).
            let contract = try requireContract(transferContract, "transferContract", "transferOnLedger")
            let plain = Transactions.transferOnLedger(
                identity: identity, toIdentity: toIdentity, network: leg.network, token: leg.token, amount: leg.amount,
                wallet: wallet, toAddress: toAddress, ref: ref, repeat: `repeat`, contract: contract,
                namespace: namespace, expire: expire())
            let result: SendResult
            do {
                result = try await submitTransfer(plain, kind: .l2)
            } catch let second as VarnirError where second.message.contains(TenantTag.nameItsShard) {
                throw first
            }
            // The switch is off: skip self-tagging for a while (in memory only).
            if let own { rememberTagFreeOff(own.tmKey) }
            return result
        }
        return try await finishTransfer(
            receipt, kind: .l2, tenant: TenantTransfer(shardId: tagged.shardId, quote: tagged.quote))
    }

    /// Ends this identity's membership of a tenant (Varnir.Tenants `leave`).
    ///
    /// Signed by this identity alone; the only input is its own stream, so
    /// leaving locks nothing shared. `tenantId` (64 lowercase hex, not this
    /// identity) is passed read-only as `$r.tenant` only when named, and makes
    /// the contract refuse a record of another tenant. Holding no membership
    /// record at all is `alreadyLeft: true` with no umid, not an error. A
    /// committed answer with no umid is OUTCOME_UNKNOWN.
    ///
    /// Leaving ends the membership record only: markets eligibility is a
    /// separate entry, and the tenant's gateway may let the identity join again.
    public func leaveTenant(tenantId: String? = nil) async throws -> (umid: String?, alreadyLeft: Bool) {
        if let tenantId, !TenantTag.isHex64(tenantId) || tenantId.lowercased() != tenantId {
            throw VarnirError.validation(
                "leaveTenant: tenantId must be the 64-character lowercase hex id of the tenant master stream.")
        }
        if tenantId == identity {
            throw VarnirError.validation("leaveTenant: tenantId names this identity, not a tenant master.")
        }
        guard let id = tenantsContract, !id.isEmpty else {
            throw VarnirError.validation(
                "leaveTenant needs the Varnir.Tenants contract id, which this client does not carry - set "
                    + "VarnirClient.Options.tenantsContract")
        }
        var resources = JSONObject()
        if let tenantId { resources["tenant"] = .string(tenantId) }
        let tx = JSONObject([
            "$contract": .string(Self.contractRef(id)), "$namespace": .string(namespace), "$entry": "leave",
            "$i": .object(JSONObject(["owner": .object(JSONObject(["$stream": .string(identity)]))])),
            "$r": .object(resources), "$expire": .integer(expire()),
        ])
        let receipt: LedgerReceipt
        do {
            receipt = try await submit(tx, sigKey: identity)
        } catch let error as VarnirError
            where error.message.contains("holds no membership record: there is nothing to leave")
        {
            // Varnir.Tenants runLeave's exact words for "no record at all".
            return (nil, true)
        } catch let error as VarnirError {
            // Leaving again after a leave that did land answers alreadyLeft.
            throw error.repeatSafe(true)
        }
        if receipt.umid.isEmpty {
            throw VarnirError(
                code: .outcomeUnknown, message: "The ledger accepted the leave but returned no transaction id to track it by.")
        }
        return (receipt.umid, false)
    }
}

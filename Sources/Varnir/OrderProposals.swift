import Foundation

// Approved exchange orders (treasury trading design,
// the treasury trading design, sections 5
// and 5.14). An order that needs a second key's approval is raised with
// Varnir.Swap `proposeOrder`, approved with `approveOrder` (which moves the
// order's whole give out of the balance into `orderHold[orderHash]`), and then
// settles from that hold. Port of the reference's `order-proposals.ts` and
// its client methods.

/// An order proposal, read off its own `swap.order-proposal` stream - the
/// authority on its terms.
public struct OrderProposal: Equatable, Sendable {
    /// The proposal's stream id - what `approveOrder` and `voidOrderProposal` take.
    public let id: String
    /// The identity the order is for.
    public let identity: String
    /// The order exactly as proposed (the same signed shape `createOrder` makes).
    public let order: JSONValue
    public let sig: String
    public let orderHash: String
    /// The hash of the key that raised it. The approver must be a different key.
    public let proposedBy: String?
    public let at: String?
    public let expiresAt: String?
    /// Past `expiresAt` (a missing one reads as expired, as Varnir.Swap reads
    /// it) or past the order's own `expire`.
    public let isExpired: Bool
    public let approved: String?
    public let approvedAt: String?
    public let approvedBy: String?
    public let voided: String?
    public let voidedAt: String?
    public let voidedBy: String?

    /// The order's give leg, as stored.
    public var give: JSONValue { order["give"] }
    public var want: JSONValue { order["want"] }

    /// From a stream document, or nil when it is not one (`kind: "swap-order"`).
    static func from(id: String, doc: JSONValue?, now: Int64 = nowMs()) -> OrderProposal? {
        guard let doc, doc["kind"].stringValue == "swap-order", doc["order"].isObject else { return nil }
        let order = doc["order"]
        let expiresAt = doc["expiresAt"].nonEmptyString
        let orderExpire = jsNumber(order["expire"])
        return OrderProposal(
            id: id, identity: doc["identity"].nonEmptyString ?? "", order: order, sig: doc["sig"].nonEmptyString ?? "",
            orderHash: doc["orderHash"].nonEmptyString ?? "", proposedBy: doc["proposedBy"].nonEmptyString,
            at: doc["at"].nonEmptyString, expiresAt: expiresAt,
            isExpired: isInstantPast(expiresAt, now) || !(orderExpire.map { $0 > Double(now) } ?? false),
            approved: doc["approved"].nonEmptyString, approvedAt: doc["approvedAt"].nonEmptyString,
            approvedBy: doc["approvedBy"].nonEmptyString, voided: doc["voided"].nonEmptyString,
            voidedAt: doc["voidedAt"].nonEmptyString, voidedBy: doc["voidedBy"].nonEmptyString)
    }
}

/// An order proposal waiting for an approving key, as summarised on the
/// identity's own stream and checked against the proposal stream.
public struct PendingOrderApproval: Equatable, Sendable {
    public let id: String
    public let orderHash: String
    public let give: JSONValue
    public let want: JSONValue
    /// The order's own expiry, ms since epoch.
    public let expire: Int64?
    public let proposedBy: String?
    public let at: String?
    public let expiresAt: String?
    public let isExpired: Bool
}

/// An order raised for approval: signed, recorded on the ledger as a
/// proposal, and holding NOTHING until a second key approves it.
public struct AwaitingApprovalOrder: Equatable, Sendable {
    public let signed: SignedOrder
    /// The proposal stream id - what `approveOrder` takes.
    public let proposal: String
    public let umid: String
    public let expiresAt: String?
}

/// What `placeOrder` did.
public enum PlacedOrder: Equatable, Sendable {
    /// On the book and tradeable.
    case posted(SignedOrder)
    /// Needs a second key: raised as a proposal, nothing rests yet.
    case awaitingApproval(AwaitingApprovalOrder)
}

/// Fail-closed, as the contract reads it: a missing or unreadable instant is
/// already past.
func isInstantPast(_ at: String?, _ now: Int64) -> Bool {
    guard let at, let ms = parseISO8601Ms(at) else { return true }
    return now >= ms
}

/// An async call's outcome, thrown or not, to throw later.
private func capture<T>(_ body: () async throws -> T) async -> Result<T, Error> {
    do {
        return .success(try await body())
    } catch {
        return .failure(error)
    }
}

/// `Number(value)` for a JSON number or numeric string.
private func jsNumber(_ value: JSONValue) -> Double? {
    if let n = jsonNumber(value) { return n }
    if let text = value.stringValue { return Double(text.trimmingCharacters(in: .whitespaces)) }
    return nil
}

extension VarnirClient {
    /// Places an order, raising it for approval when this key needs a second
    /// key's (`OrderApproval.needsApproval`, judged from this key and the
    /// identity's state); otherwise signs and posts it. When this client
    /// judged no approval was needed but the gateways refuse with
    /// APPROVAL_REQUIRED, it raises THAT signed order for approval once. The
    /// same when one gateway asked for approval and another did not answer: the
    /// proposal names the same order, so it settles once whatever that one booked.
    public func placeOrder(give: OrderLeg, want: OrderLeg, expireMs: Int64, salt: String? = nil) async throws
        -> PlacedOrder
    {
        if try await orderNeedsApprovalFor(give) {
            return .awaitingApproval(try await proposeOrder(give: give, want: want, expireMs: expireMs, salt: salt))
        }
        let signed = try await createOrder(give: give, want: want, expireMs: expireMs, salt: salt)
        do {
            try await postOrder(signed)
        } catch let error as VarnirError where error.code == .treasuryGated {
            return .awaitingApproval(try await submitOrderProposal(signed))
        } catch let unknown as VarnirError where (unknown.underlying as? VarnirError)?.code == .treasuryGated {
            do {
                return .awaitingApproval(try await submitOrderProposal(signed))
            } catch let proposal as VarnirError where proposal.code == .outcomeUnknown {
                throw proposal
            } catch {
                // A refused proposal does not settle whether the order is on a book.
                throw unknown
            }
        }
        return .posted(signed)
    }

    /// Whether this key's order giving `give` needs a second key's approval.
    private func orderNeedsApprovalFor(_ give: OrderLeg) async throws -> Bool {
        let leg = try await resolveAssetLeg(chain: give.chain, token: give.token, amount: give.amount, action: "order give")
        let wire = try Keys.onWirePublicKey(publicKey).publicKey
        // Both reads are made whatever the first one does, as the reference
        // makes them together; then either failure is thrown.
        let keysRead = await capture { try await self.listLedgerKeys() }
        let streamRead = await capture { try await self.getIdentityStream() }
        let keys = try keysRead.get()
        let stream = try streamRead.get()
        guard let own = keys.first(where: { Keys.samePublicKey($0.publicKey, wire) }) else { return false }
        return try OrderApproval.needsApproval(state: stream, keyStake: own.stake, keyPolicy: own.policy, give: leg)
    }

    /// Raises an order for approval (Varnir.Swap `proposeOrder`): signed as
    /// `createOrder` signs it and recorded as a proposal. Moves and holds
    /// nothing. `expireMs` must be at most 7 days away; the proposal can be
    /// approved for 24 hours.
    public func proposeOrder(give: OrderLeg, want: OrderLeg, expireMs: Int64, salt: String? = nil) async throws
        -> AwaitingApprovalOrder
    {
        _ = try requireContractId(swapContract, "swapContract", "proposeOrder")
        return try await submitOrderProposal(
            try await createOrder(give: give, want: want, expireMs: expireMs, salt: salt))
    }

    /// Submits `proposeOrder` for an order this client already signed. The
    /// proposing key signs both the order and this transaction.
    private func submitOrderProposal(_ signed: SignedOrder) async throws -> AwaitingApprovalOrder {
        let contract = try requireContract(swapContract, "swapContract", "proposeOrder")
        let tx = JSONObject([
            "$contract": .string(contract), "$namespace": .string(namespace), "$entry": "proposeOrder",
            "$i": .object(
                JSONObject([
                    "maker": .object(
                        JSONObject([
                            "$stream": .string(identity), "order": .object(signed.order.raw), "sig": .string(signed.sig),
                        ]))
                ])),
            "$expire": .integer(expire()),
        ])
        let receipt = try await submit(tx, sigKey: identity)
        if receipt.umid.isEmpty {
            throw VarnirError.validation(
                "The ledger accepted the order proposal but returned no transaction id to track it by.")
        }
        let reply = (receipt.raw["$responses"].arrayValue ?? []).first { $0["proposal"].isString } ?? .null
        guard let proposal = reply["proposal"].stringValue ?? receipt.newStreams.first else {
            throw VarnirError.outcomeUnknown(
                umid: receipt.umid,
                "Order proposal \(receipt.umid) COMMITTED, but the ledger named no proposal stream. Do NOT resend: "
                    + "check listPendingOrderApprovals() once the gateways catch up.")
        }
        return AwaitingApprovalOrder(
            signed: signed, proposal: proposal, umid: receipt.umid, expiresAt: reply["expiresAt"].stringValue)
    }

    /// An order proposal by its stream id, or nil when that stream is not one.
    public func getOrderProposal(_ id: String) async throws -> OrderProposal? {
        OrderProposal.from(id: id, doc: try await readStreamDocStrict(id))
    }

    /// Order proposals on this identity waiting for an approving key: read
    /// off its `pendingOrderApprovals`, each checked against the proposal
    /// stream so one already approved or voided is not reported.
    public func listPendingOrderApprovals() async throws -> [PendingOrderApproval] {
        let stream = try await getIdentityStream()
        var out: [PendingOrderApproval] = []
        for (id, summary) in stream["pendingOrderApprovals"].objectValue?.entries ?? [] {
            guard let proposal = (try? await getOrderProposal(id)) ?? nil, proposal.approved == nil,
                proposal.voided == nil
            else { continue }
            let expire = jsNumber(proposal.order["expire"])
            out.append(
                PendingOrderApproval(
                    id: id, orderHash: proposal.orderHash,
                    give: summary["give"].isObject ? summary["give"] : proposal.give,
                    want: summary["want"].isObject ? summary["want"] : proposal.want,
                    expire: expire.flatMap { $0.isFinite ? Int64($0) : nil }, proposedBy: proposal.proposedBy,
                    at: proposal.at, expiresAt: proposal.expiresAt, isExpired: proposal.isExpired))
        }
        return out
    }

    /// Approves an order proposal (Varnir.Swap `approveOrder`): moves the
    /// order's whole give into a hold and lets the gateways book it. Needs a
    /// live key with stake 80 or more that is not read-only or off-ledger and
    /// did not raise it - checked here first; the contract is the enforcement.
    public func approveOrder(_ proposalId: String) async throws -> (proposal: String, orderHash: String, umid: String) {
        let contract = try requireContract(swapContract, "swapContract", "approveOrder")
        guard let proposal = try await getOrderProposal(proposalId) else {
            throw VarnirError(code: .notFound, message: "\(proposalId) is not an order proposal on this network.")
        }
        if proposal.approved != nil {
            throw VarnirError(
                code: .alreadySettled,
                message: "Order proposal \(proposalId) was already approved by \(proposal.approvedBy ?? "null").")
        }
        if proposal.voided != nil {
            throw VarnirError(
                code: .alreadySettled,
                message: "Order proposal \(proposalId) was voided by \(proposal.voidedBy ?? "null") and cannot be approved.")
        }
        if proposal.isExpired {
            throw VarnirError(
                code: .expired,
                message: isInstantPast(proposal.expiresAt, nowMs())
                    ? "Order proposal \(proposalId) can no longer be approved: its approval window ended"
                        + (proposal.expiresAt.map { " at \($0)" } ?? "") + ". Void it, or raise it again."
                    : "Order proposal \(proposalId) can no longer be approved: the order itself has expired. Void it.")
        }
        let wire = try Keys.onWirePublicKey(publicKey).publicKey
        let ownKey = try await listLedgerKeys().first { Keys.samePublicKey($0.publicKey, wire) }
        if !hasTreasuryAuthority(ownKey) || ownKey?.isExpired == true {
            let what =
                ownKey.map { "has role '\($0.role.rawValue)' at stake \($0.stake)\($0.isExpired ? " and has expired" : "")" }
                ?? "is not attached to this identity at all"
            throw VarnirError(
                code: .notOwner,
                message: "This key cannot approve order proposal \(proposalId): approving needs a live key with stake "
                    + ">= 80 that is not read-only or off-ledger, and this key \(what).")
        }
        if let proposedBy = proposal.proposedBy, proposedBy == Primitives.sha256Hex(wire) {
            throw VarnirError(
                code: .treasuryGated,
                message: "Cannot verify your own proposal: \(proposalId) was raised by this same key. Approve it with "
                    + "a different key.")
        }
        let umid = try await submitProposalAction("approveOrder", contract: contract, proposalId: proposalId)
        return (proposalId, proposal.orderHash, umid)
    }

    /// Retires an unapproved order proposal (Varnir.Swap `voidOrder`): the key
    /// that raised it, or any key with stake 80 or more that is not read-only
    /// or off-ledger. Moves nothing. An APPROVED order is cancelled with
    /// `cancelOrder` instead.
    public func voidOrderProposal(_ proposalId: String) async throws -> (proposal: String, umid: String) {
        let contract = try requireContract(swapContract, "swapContract", "voidOrderProposal")
        guard let proposal = try await getOrderProposal(proposalId) else {
            throw VarnirError(code: .notFound, message: "\(proposalId) is not an order proposal on this network.")
        }
        if proposal.approved != nil {
            throw VarnirError(
                code: .alreadySettled,
                message: "Order proposal \(proposalId) was already approved. Cancel the order with "
                    + "cancelOrder(\"\(proposal.orderHash)\") instead.")
        }
        if proposal.voided != nil {
            throw VarnirError(
                code: .alreadySettled,
                message: "Order proposal \(proposalId) was already voided by \(proposal.voidedBy ?? "null").")
        }
        let wire = try Keys.onWirePublicKey(publicKey).publicKey
        let isProposer = proposal.proposedBy != nil && proposal.proposedBy == Primitives.sha256Hex(wire)
        let ownKey = try await listLedgerKeys().first { Keys.samePublicKey($0.publicKey, wire) }
        let readOrOffledger = ownKey.map { $0.role == .readonly || $0.role == .offledger } ?? false
        if readOrOffledger || (!isProposer && !hasTreasuryAuthority(ownKey)) {
            let what = ownKey.map { "has role '\($0.role.rawValue)' at stake \($0.stake)" } ?? "is not attached to this identity at all"
            throw VarnirError(
                code: .notOwner,
                message: "This key cannot void order proposal \(proposalId): voiding needs the key that raised it or "
                    + "a key with stake >= 80, never a read-only or off-ledger key, and this key \(what).")
        }
        let umid = try await submitProposalAction("voidOrder", contract: contract, proposalId: proposalId)
        return (proposalId, umid)
    }

    /// `approveOrder` / `voidOrder`: the terms are re-read by the contract
    /// from the proposal stream; nothing about them is sent.
    private func submitProposalAction(_ entry: String, contract: String, proposalId: String) async throws -> String {
        let tx = JSONObject([
            "$contract": .string(contract), "$namespace": .string(namespace), "$entry": .string(entry),
            "$i": .object(JSONObject(["maker": .object(JSONObject(["$stream": .string(identity)]))])),
            "$o": .object(JSONObject(["proposal": .object(JSONObject(["$stream": .string(proposalId)]))])),
            "$expire": .integer(expire()),
        ])
        let receipt = try await submit(tx, sigKey: identity)
        if receipt.umid.isEmpty {
            throw VarnirError.validation("The ledger accepted the \(entry) but returned no transaction id to track it by.")
        }
        return receipt.umid
    }

    /// Returns an approved order's hold to its owner (Varnir.Swap `release`)
    /// once the order can no longer settle. Permissionless: the contract
    /// credits nobody but `owner` (this identity by default). The gateways
    /// sweep these themselves; this is for not waiting on them.
    public func releaseOrderHold(_ orderHash: String, owner: String? = nil) async throws -> String {
        let contract = try requireContract(swapContract, "swapContract", "releaseOrderHold")
        let tx = JSONObject([
            "$contract": .string(contract), "$namespace": .string(namespace), "$entry": "release",
            "$i": .object(JSONObject(["submitter": .object(JSONObject(["$stream": .string(identity)]))])),
            "$o": .object(
                JSONObject([
                    "owner": .object(
                        JSONObject(["$stream": .string(owner ?? identity), "orderHash": .string(orderHash)]))
                ])),
            "$expire": .integer(expire()),
        ])
        let receipt = try await submit(tx, sigKey: identity)
        if receipt.umid.isEmpty {
            throw VarnirError.validation("The ledger accepted the release but returned no transaction id to track it by.")
        }
        return receipt.umid
    }
}

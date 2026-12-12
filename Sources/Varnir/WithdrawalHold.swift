import Foundation

// The new-recipient withdrawal hold (the new-recipient hold design): the
// types a hold is reported with, and the pure parsing and key rules behind
// them - the reference's `withdrawal-hold.ts`, rule for rule. No I/O here;
// the client methods that read and write holds are at the bottom.
//
// Every shape is the one Varnir.CryptoTransfer writes: the `hold` block on an
// `l1.presign` or `l2.hold` stream, what `returnToRemote` carries, and the
// identity's `withdrawHold` setting. The contract is inert until its kill
// switch is on; until then nothing on the ledger carries a `hold`, every
// parser here answers nil, and no caller's behaviour changes.

/// Where a hold stands.
public enum TransferHoldState: String, Sendable {
    /// Nothing has gone out yet; cancel or speed-up still possible.
    case held
    /// The owner redeemed the emailed code with the owner key.
    case releasedEarly = "released-early"
    /// `until` has passed. Implicit on the ledger (its state still says
    /// `held`); worked out here from the clock.
    case released
    /// The full amount (and a native withdrawal's gas hold) went back to the
    /// sender's balance.
    case cancelled
}

/// Which side a hold is on.
public enum TransferHoldKind: String, Sendable {
    /// An on-chain withdrawal (`l1.presign`).
    case l1
    /// A transfer on the Varnir ledger (`l2.hold`).
    case l2
}

/// A payment the ledger accepted and DEBITED, but is holding for 24 hours
/// because it is this identity's first payment to that recipient. Nothing has
/// reached the recipient yet.
public struct TransferHold: Equatable, Sendable {
    /// The hold's own stream id - what `speedUpTransfer` / `cancelHeldTransfer` take.
    public let id: String
    /// ISO instant the hold ends by itself, judged on the ledger's consensus clock.
    public let until: String
    public let state: TransferHoldState
    /// Always `"new-address"`.
    public let reason: String
    /// True once the gateway recorded the email to the owner; nil when not
    /// known yet (the email goes a few seconds after the send). The ledger
    /// never records "no email on file", so this is never false here.
    public let emailed: Bool?
    public let kind: TransferHoldKind
    /// Wrong speed-up codes left before speed-up locks for good (5 in all).
    public let attemptsLeft: Int

    public init(
        id: String, until: String, state: TransferHoldState, reason: String = "new-address", emailed: Bool? = nil,
        kind: TransferHoldKind, attemptsLeft: Int
    ) {
        self.id = id
        self.until = until
        self.state = state
        self.reason = reason
        self.emailed = emailed
        self.kind = kind
        self.attemptsLeft = attemptsLeft
    }
}

/// The new-recipient protection setting, as read off the identity stream.
public struct WithdrawalHoldSetting: Equatable, Sendable {
    /// Whether new recipients are held right now.
    public let enabled: Bool
    /// When a turn-off takes effect, while it is still pending; else nil.
    public let disableAt: String?
    /// Whether the identity has ever written a setting. False: the default
    /// applies, off until the owner turns it on.
    public let configured: Bool
    /// The known-recipient keys that are settled (not still inside their own hold).
    public let known: [String]
}

public enum WithdrawalHold {
    /// Hold length: the contract's HOLDMS.
    public static let holdMs: Int64 = 24 * 60 * 60 * 1000
    /// How long turning the protection off takes: the contract's HOLDDISABLEDELAYMS.
    public static let disableDelayMs: Int64 = 24 * 60 * 60 * 1000
    /// Wrong speed-up codes before speed-up locks: HOLDMAXATTEMPTS.
    public static let maxAttempts = 5
    /// Items per `holdlearn` transaction: HOLDLEARNMAX (`$r.sign<N>` and `umids` together).
    public static let learnBatch = 20
    /// The speed-up code's shape: 16 characters from Varnir.Recovery's
    /// alphabet (no 0/1/I/L/O).
    public static let codePattern = "^[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{16}$"
    private static let codeAlphabet = Set("23456789ABCDEFGHJKMNPQRSTUVWXYZ".unicodeScalars)

    /// Upper-cased, whitespace and dashes removed - the normalisation
    /// Varnir.Recovery applies to a guardian code.
    public static func normaliseCode(_ code: String) -> String {
        String(String.UnicodeScalarView(code.uppercased().unicodeScalars.filter { !isJSWhitespace($0) && $0 != "-" }))
    }

    /// Whether a code could possibly be right, after normalising. A code that
    /// fails this is never sent, so it never costs an attempt.
    public static func isPlausibleCode(_ code: String) -> Bool {
        let normalised = normaliseCode(code).unicodeScalars
        return normalised.count == 16 && normalised.allSatisfy { codeAlphabet.contains($0) }
    }

    /// The network half of a known-recipient key: Varnir.CryptoTransfer's
    /// own `canonicalNetwork()` (TRX-NILE and niles are one network).
    public static func keyNetwork(_ network: String) -> String {
        let lower = network.lowercased()
        switch lower {
        case "trx-nile", "niles": return "niles"
        case "trx-shasta", "shasta": return "shasta"
        default: return lower
        }
    }

    /// The `withdrawHold.known` key for an L1 address: an EVM address
    /// lower-cased, anything else kept exactly (trimmed first).
    public static func withdrawalKey(network: String, address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        let isEVM =
            bytes.count == 42 && trimmed.hasPrefix("0x")
            && bytes.dropFirst(2).allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        return "\(keyNetwork(network)):\(isEVM ? trimmed.lowercased() : trimmed)"
    }

    /// The `withdrawHold.known` key for a Varnir identity paid on the ledger.
    public static func ledgerKey(identity: String) -> String { "ledger:\(identity.lowercased())" }

    /// Which kind of hold a stream document is: an `l1.presign` carries the
    /// withdrawal's `toAddress`/`wallet`/`preSignedStream`; an `l2.hold` none.
    public static func kind(ofDoc doc: JSONValue) -> TransferHoldKind {
        doc["toAddress"].isString || doc["wallet"].isString || doc["preSignedStream"].isString ? .l1 : .l2
    }

    /// The invoice wallet a held ledger payment of an invoice reserves, or nil
    /// for any other hold. A held `payinvoice` (Varnir.CryptoTransfer) records
    /// `invoice: {id, wallet, key, tenantId}` on its `l2.hold` stream, and the
    /// contract refuses a cancel or release of that hold unless it names this
    /// wallet as `$o.wallet`. Ported from `heldInvoiceWallet` in withdrawal-hold.ts.
    public static func heldInvoiceWallet(_ doc: JSONValue) -> String? {
        doc["invoice"].isObject ? doc["invoice"]["wallet"].nonEmptyString : nil
    }

    /// Reads a raw `hold` block, or nil when it is not one. Fails safe: an
    /// unknown `state` reads as held, never as released.
    public static func parse(
        _ raw: JSONValue, fallbackId: String? = nil, fallbackKind: TransferHoldKind? = nil, at now: Int64? = nil
    ) -> TransferHold? {
        let now = now ?? nowMs()
        guard raw.isObject, let until = isoOrNil(raw["until"]) else { return nil }
        guard let id = raw["id"].nonEmptyString ?? raw["stream"].nonEmptyString ?? fallbackId else { return nil }
        let state: TransferHoldState
        switch raw["state"].stringValue {
        case "cancelled": state = .cancelled
        case "released-early": state = .releasedEarly
        case "released": state = .released
        default:
            // "released" is implicit on the ledger: the consensus clock
            // passing `until` is what lets the release through.
            state = (parseISO8601Ms(until) ?? Int64.max) <= now ? .released : .held
        }
        let notify = raw["notify"]
        let emailed: Bool? = notify.isObject && notify["sentAt"].nonEmptyString != nil ? true : nil
        let failed = jsonNumber(raw["failedAttempts"]).map { max(0, $0.rounded(.down)) } ?? 0
        let kind = TransferHoldKind(rawValue: raw["kind"].stringValue ?? "") ?? fallbackKind ?? .l1
        let left = Double(maxAttempts) - failed
        return TransferHold(
            id: id, until: until, state: state, emailed: emailed, kind: kind, attemptsLeft: left > 0 ? Int(left) : 0)
    }

    /// The hold a transaction's `$responses` report, if any: one level into
    /// each response, and into arrays, up to depth 2, for an object with a
    /// `hold` block.
    public static func fromResponses(_ responses: JSONValue, kind: TransferHoldKind, at now: Int64? = nil)
        -> TransferHold?
    {
        guard let list = responses.arrayValue else { return nil }
        func visit(_ value: JSONValue, _ depth: Int) -> TransferHold? {
            if depth > 2 { return nil }
            if let items = value.arrayValue {
                for item in items {
                    if let found = visit(item, depth + 1) { return found }
                }
                return nil
            }
            guard value.isObject, value["hold"].isObject else { return nil }
            return parse(value["hold"], fallbackId: value["id"].stringValue, fallbackKind: kind, at: now)
        }
        for response in list {
            if let found = visit(response, 0) { return found }
        }
        return nil
    }

    /// Reads `withdrawHold` off an identity stream document. A turn-off
    /// applies only from `disableAt`; an absent block, or one without
    /// `enabled: true`, reads as off.
    public static func readSetting(_ stream: JSONValue, at now: Int64? = nil) -> WithdrawalHoldSetting {
        let now = now ?? nowMs()
        let block = stream["withdrawHold"]
        var known: [String] = []
        for (key, entry) in block["known"].objectValue?.entries ?? [] {
            // A pending entry becomes known only once its own hold has run out.
            let until = entry.isObject ? isoOrNil(entry["until"]) : nil
            if until == nil || (parseISO8601Ms(until!) ?? Int64.max) <= now { known.append(key) }
        }
        guard block.isObject else {
            return WithdrawalHoldSetting(enabled: false, disableAt: nil, configured: false, known: known)
        }
        if let disableAt = isoOrNil(block["disableAt"]) {
            let pending = (parseISO8601Ms(disableAt) ?? 0) > now
            return WithdrawalHoldSetting(
                enabled: pending, disableAt: pending ? disableAt : nil, configured: true, known: known)
        }
        return WithdrawalHoldSetting(enabled: block["enabled"] == .bool(true), disableAt: nil, configured: true, known: known)
    }

    /// holdlearn's `returnToRemote`: an `{added: n}` among `$responses`.
    static func addedFromResponses(_ responses: JSONValue) -> Int? {
        for response in responses.arrayValue ?? [] {
            if let added = jsonNumber(response["added"]) { return Int(added) }
        }
        return nil
    }

    /// holdconfig's `returnToRemote`: `{withdrawHold: {enabled, disableAt?}, effectiveAt}`.
    static func disableAtFromResponses(_ responses: JSONValue) -> String? {
        for response in responses.arrayValue ?? [] where response.isObject {
            let value = response["effectiveAt"].isNull ? response["withdrawHold"]["disableAt"] : response["effectiveAt"]
            if let text = value.stringValue, parseISO8601Ms(text) != nil { return text }
        }
        return nil
    }

    private static func isoOrNil(_ value: JSONValue) -> String? {
        guard let text = value.nonEmptyString, parseISO8601Ms(text) != nil else { return nil }
        return text
    }
}

/// A JSON number as a Double, or nil. `typeof x === 'number'` in the reference.
func jsonNumber(_ value: JSONValue) -> Double? {
    switch value {
    case .integer(let n): return Double(n)
    case .number(let n): return n.isFinite ? n : nil
    default: return nil
    }
}

/// JavaScript's `\s`: the whitespace a regex strips.
func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isWhitespace || scalar == "\u{FEFF}"
}

/// An ISO instant `ms` after the epoch, as JavaScript's `toISOString` writes it.
func isoString(ms: Int64) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

// MARK: - The client methods

extension VarnirClient {
    /// A held payment by its hold id (`SendResult.hold.id`), or nil when that
    /// stream carries no hold. `state` is `.released` once `until` has
    /// passed, even though the ledger's own record still says held.
    public func getTransferHold(_ id: String) async throws -> TransferHold? {
        guard let doc = try await readStreamDocStrict(id) else { return nil }
        return WithdrawalHold.parse(doc["hold"], fallbackId: id, fallbackKind: WithdrawalHold.kind(ofDoc: doc))
    }

    /// A hold for an action on it, refusing a missing or finished one with a
    /// typed error before anything is signed.
    private func requireActiveHold(_ holdId: String, _ action: String) async throws -> TransferHold {
        guard let hold = try await getTransferHold(holdId) else {
            throw VarnirError(code: .notFound, message: "\(holdId) is not a held payment on this network.")
        }
        if hold.state != .held {
            throw VarnirError(
                code: .holdNotActive,
                message: "\(action): hold \(holdId) is no longer active - it was "
                    + "\(hold.state == .cancelled ? "cancelled" : "released").")
        }
        return hold
    }

    /// Releases a held payment now, with the speed-up code from the hold email.
    ///
    /// Needs the identity's OWNER key (stake 100): an agent or treasury key is
    /// refused with `HOLD_OWNER_KEY_REQUIRED`. A wrong code is NOT an error -
    /// the ledger counts it, and this returns `released: false` with the
    /// attempts left; at 0 speed-up is locked (`HOLD_SPEEDUP_LOCKED`). A code
    /// that is not even the right shape is refused with `HOLD_CODE_INVALID`
    /// and costs no attempt.
    public func speedUpTransfer(_ holdId: String, code: String) async throws -> (
        umid: String, released: Bool, attemptsLeft: Int
    ) {
        if !WithdrawalHold.isPlausibleCode(code) {
            throw VarnirError(
                code: .holdCodeInvalid,
                message: "That is not a speed-up code: it is 16 letters and digits (no 0, 1, I, L or O), exactly as in "
                    + "the hold email. Nothing was sent, so no attempt was used.")
        }
        if !(await signsWithOwnerKey()) {
            throw VarnirError(
                code: .holdOwnerKeyRequired,
                message: "Speeding up a held payment needs the identity's owner key (stake 100) as well as the code. "
                    + "This client signs with another key. Wait for the hold to end, or use the owner key.")
        }
        let hold = try await requireActiveHold(holdId, "speedUpTransfer")
        if hold.attemptsLeft <= 0 {
            throw VarnirError(
                code: .holdSpeedupLocked,
                message: "Speed-up is locked for hold \(holdId) after too many wrong codes. It will be released at "
                    + "\(hold.until), or can still be cancelled.")
        }
        // A ledger hold credits its recipient on release, so the contract
        // needs that identity as an output - read off the hold stream again.
        // NOT PINNED by requests.json (it deduplicates the second read);
        // results.json `speedUpTransfer: l2 names its recipient` shows both.
        var outputs = JSONObject(["hold": .object(JSONObject(["$stream": .string(holdId)]))])
        // Decision D3: a hold still holding the payer's tenancy fee (`tenantFee`,
        // state "held") pays it to the payer's shard on release, so the release
        // names that shard as `$o.tenant` and enters at that tenancy family's
        // node (the parent's for a sub-tenancy, read from the shard's copy).
        var entryTenant: String?
        if hold.kind == .l2 {
            let doc = try await readStreamDocStrict(holdId)
            // A held payment of an invoice (payinvoice) is released with the invoice's streams as
            // outputs ($o.wallet, $o.invoice, $o.invoiceTenant); this call does not name them, so
            // refuse before an attempt is spent.
            if let doc, WithdrawalHold.heldInvoiceWallet(doc) != nil {
                throw VarnirError(
                    code: .validation,
                    message: "Hold \(holdId) is a payment of an invoice, and speedUpTransfer cannot release one. "
                        + "Nothing was sent, so no attempt was used. Wait for the hold to end, or cancel it with cancelHeldTransfer.")
            }
            guard let recipient = doc?["to"].nonEmptyString else {
                throw VarnirError(code: .notFound, message: "Hold \(holdId) does not name its recipient.")
            }
            outputs["recipient"] = .object(JSONObject(["$stream": .string(recipient)]))
            let tf = doc?["tenantFee"]
            if tf?["state"].nonEmptyString == "held",
                let shard = tf?["shard"].nonEmptyString, isLowerHex64(shard),
                let tenant = tf?["tenantId"].nonEmptyString, isLowerHex64(tenant)
            {
                outputs["tenant"] = .object(JSONObject(["$stream": .string(shard)]))
                let shardDoc: JSONValue? = (try? await readStreamDocStrict(shard)) ?? nil
                let parent = shardDoc?["copy"]["parentId"].nonEmptyString
                entryTenant = parent.flatMap { isLowerHex64($0.lowercased()) ? $0.lowercased() : nil } ?? tenant
            }
        }
        let receipt = try await submitHoldTx(
            "holdrelease", "speedUpTransfer",
            input: JSONObject(["code": .string(WithdrawalHold.normaliseCode(code))]), outputs: outputs, resources: JSONObject(),
            entryTenant: entryTenant)

        // The outcome from `$responses` (the contract returns `{hold}`, a
        // wrong code included); otherwise read the hold back.
        var after = WithdrawalHold.fromResponses(receipt.raw["$responses"], kind: hold.kind)
        if after == nil { after = try? await getTransferHold(holdId) }
        if let after, after.id == holdId {
            if after.state == .releasedEarly || after.state == .released {
                forgetHold(holdId)
                return (receipt.umid, true, after.attemptsLeft)
            }
            return (receipt.umid, false, after.attemptsLeft)
        }
        // The read-back failed: the attempt is on the ledger either way.
        return (receipt.umid, false, max(0, hold.attemptsLeft - 1))
    }

    /// Cancels a held payment: the amount (and a native withdrawal's gas
    /// hold) goes back to this identity's balance and nothing is sent. Any
    /// key that can move funds may cancel.
    ///
    /// A held ledger payment of an invoice (`payinvoice`) reserves the
    /// invoice's wallet entry; the cancel then names that wallet as
    /// `$o.wallet` (read off the hold stream), which the contract requires so
    /// the reservation is cleared. Not yet proven live.
    public func cancelHeldTransfer(_ holdId: String) async throws -> String {
        let hold = try await requireActiveHold(holdId, "cancelHeldTransfer")
        var outputs = JSONObject(["hold": .object(JSONObject(["$stream": .string(holdId)]))])
        if hold.kind == .l2, let doc = try await readStreamDocStrict(holdId), let wallet = WithdrawalHold.heldInvoiceWallet(doc) {
            outputs["wallet"] = .object(JSONObject(["$stream": .string(wallet)]))
        }
        let receipt = try await submitHoldTx(
            "holdcancel", "cancelHeldTransfer", input: JSONObject(),
            outputs: outputs, resources: JSONObject())
        forgetHold(holdId)
        return receipt.umid
    }

    /// This identity's new-recipient protection setting, off its own stream.
    public func getWithdrawalHoldSetting() async throws -> WithdrawalHoldSetting {
        let stream = try await getIdentityStream()
        try requireStreamDoc(stream, "getWithdrawalHoldSetting: the stream state for '\(identity)'")
        return WithdrawalHold.readSetting(stream)
    }

    /// Turns new-recipient protection on or off, and says when that takes
    /// effect. On: at once, with any fund-authority key. Off: needs the OWNER
    /// key and takes effect 24 hours later (immediately when it was never on).
    ///
    /// NOT PINNED: `effectiveAt` for `true` is the submit time, and the last
    /// fallback for `false` (submit time + 24 h, when both `$responses` and
    /// the read-back fail) - transcribed from the reference.
    public func setWithdrawalHold(_ enabled: Bool) async throws -> (umid: String, effectiveAt: String) {
        if !enabled, !(await signsWithOwnerKey()) {
            throw VarnirError(
                code: .holdOwnerKeyRequired,
                message: "Turning new-recipient protection off needs the identity's owner key (stake 100). This "
                    + "client signs with another key.")
        }
        let submittedAt = nowMs()
        let receipt = try await submitHoldTx(
            "holdconfig", "setWithdrawalHold", input: JSONObject(["enabled": .bool(enabled)]), outputs: nil,
            resources: JSONObject())
        if enabled { return (receipt.umid, isoString(ms: submittedAt)) }
        if let fromResponses = WithdrawalHold.disableAtFromResponses(receipt.raw["$responses"]) {
            return (receipt.umid, fromResponses)
        }
        let setting = try? await getWithdrawalHoldSetting()
        return (receipt.umid, setting?.disableAt ?? isoString(ms: submittedAt + WithdrawalHold.disableDelayMs))
    }

    /// Teaches the protection the recipients this identity has already paid:
    /// the `l1.sign` stream ids of past withdrawals, and optionally the umids
    /// of past ledger transfers. The ledger checks each itself. Sent in
    /// batches of 20; `added` is how many new recipients were learned.
    ///
    /// NOT PINNED: the validation (each id 64 hex, lower-cased, de-duplicated
    /// in order, at least one id in all) - transcribed from the reference.
    public func learnKnownAddresses(_ signStreamIds: [String], ledgerTransferUmids: [String] = []) async throws -> (
        umid: String, umids: [String], added: Int
    ) {
        func clean(_ ids: [String]) throws -> [String] {
            var out: [String] = []
            for id in ids {
                guard id.utf8.count == 64, id.allSatisfy(\.isHexDigit), id.allSatisfy(\.isASCII) else {
                    throw VarnirError.validation("learnKnownAddresses: \"\(id)\" is not a 64-character hex id.")
                }
                let lower = id.lowercased()
                if !out.contains(lower) { out.append(lower) }
            }
            return out
        }
        let signs = try clean(signStreamIds)
        let umidsIn = try clean(ledgerTransferUmids)
        if signs.isEmpty && umidsIn.isEmpty {
            throw VarnirError.validation("learnKnownAddresses: pass at least one id.")
        }
        let before = try? await getWithdrawalHoldSetting()
        let items = signs.map { (sign: true, id: $0) } + umidsIn.map { (sign: false, id: $0) }
        var umids: [String] = []
        var reported = 0
        var allReported = true
        var start = 0
        while start < items.count {
            let batch = items[start..<min(start + WithdrawalHold.learnBatch, items.count)]
            start += WithdrawalHold.learnBatch
            let batchUmids = batch.filter { !$0.sign }.map(\.id)
            var resources = JSONObject()
            for (n, item) in batch.filter(\.sign).enumerated() { resources["sign\(n)"] = .string(item.id) }
            let input =
                batchUmids.isEmpty ? JSONObject() : JSONObject(["umids": .array(batchUmids.map { .string($0) })])
            let receipt = try await submitHoldTx(
                "holdlearn", "learnKnownAddresses", input: input, outputs: nil, resources: resources)
            umids.append(receipt.umid)
            if let added = WithdrawalHold.addedFromResponses(receipt.raw["$responses"]) {
                reported += added
            } else {
                allReported = false
            }
        }
        var added = reported
        if !allReported {
            let after = try? await getWithdrawalHoldSetting()
            if let before, let after { added = max(0, after.known.count - before.known.count) }
        }
        return (umids[umids.count - 1], umids, added)
    }

    /// Polls `getTransfer` until the transfer reaches a terminal state.
    ///
    /// Resolves on a successful receipt. A receipt with `success: false` (a
    /// withdrawal that failed on chain and was refunded) is thrown at once as
    /// `CONTRACT_REJECTED`. A payment held by the new-recipient protection
    /// will not produce a receipt for up to 24 hours, so it is refused at once
    /// with `WITHDRAWAL_HELD` instead of polled - when this call can see the
    /// hold: the one passed in, or one this client's own send reported. Its
    /// state is re-read first; a read that fails falls back to what was known.
    ///
    /// NOT PINNED: the defaults (timeout 120 s, interval 2 s) and the
    /// timeout, which throws `WaitTimeoutError` (the reference's plain
    /// `Error`), not a `VarnirError`.
    public func waitForTransfer(
        _ umid: String, hold: TransferHold? = nil, timeout: TimeInterval = 120, interval: TimeInterval = 2
    ) async throws -> JSONValue {
        if let known = hold ?? knownHold(umid) {
            let current = (try? await getTransferHold(known.id)) ?? nil
            let hold = current ?? known
            switch hold.state {
            case .held:
                var error = VarnirError(
                    code: .withdrawalHeld,
                    message: "Transfer \(umid) is held until \(hold.until): it is the first payment to this recipient, "
                        + "and new-recipient protection holds it for 24 hours. Nothing has gone out yet. The owner can "
                        + "cancel it or speed it up with the emailed code (cancelHeldTransfer / speedUpTransfer on "
                        + "hold \(hold.id)).")
                error.holdId = hold.id
                error.holdUntil = hold.until
                throw error
            case .cancelled:
                throw VarnirError(
                    code: .contractRejected,
                    message: "Transfer \(umid) was held and then cancelled (hold \(hold.id)); the full amount went "
                        + "back to the sender's balance.")
            case .released, .releasedEarly:
                // Released is final (a released hold cannot be cancelled), so
                // there is nothing left to remember. It now goes through the
                // normal queue.
                forgetHold(hold.id)
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let receipt = await getTransfer(umid) {
                if receipt["success"] == .bool(false) {
                    let gasFee = receipt["confirmed"]["gasFee"]
                    let fee = gasFee.nonEmptyString ?? jsonNumber(gasFee).flatMap { $0 == 0 ? nil : String(Int64($0)) }
                    throw VarnirError(
                        code: .contractRejected,
                        message: "Transfer \(umid) failed on-chain and was refunded"
                            + (fee.map { " (gas fee \($0) charged)" } ?? "") + ".")
                }
                return receipt
            }
            try await Task.sleep(nanoseconds: UInt64(max(0, interval) * 1e9))
        }
        throw WaitTimeoutError(umid: umid, timeout: timeout)
    }

    /// `waitForTransfer` for a send's own result, with its hold.
    public func waitForTransfer(_ result: SendResult, timeout: TimeInterval = 120, interval: TimeInterval = 2)
        async throws -> JSONValue
    {
        try await waitForTransfer(result.umid, hold: result.hold, timeout: timeout, interval: interval)
    }

    /// Whether this client's key is the identity's OWNER key (stake 100). An
    /// owner key hashes to its identity, which answers without a read;
    /// otherwise the authority list is checked.
    ///
    /// NOT PINNED: the no-read path (the vectors' key does not hash to their
    /// identity, so they exercise only the read).
    func signsWithOwnerKey() async -> Bool {
        if let wire = try? Keys.onWirePublicKey(publicKey).publicKey {
            if (try? Keys.computeIdentity(wire)) == identity.lowercased() { return true }
            let keys = (try? await listLedgerKeys()) ?? []
            return keys.first { Keys.samePublicKey($0.publicKey, wire) }?.stake == 100
        }
        return false
    }

    /// Signs and submits one hold entry against Varnir.CryptoTransfer:
    /// `$i.owner` first, the acted-on hold on `$o`, `$r` last.
    /// `entryTenant`: the entry writes a tenant's shard (a release naming
    /// `$o.tenant`), so it enters at that tenant family's node like every
    /// tenant write.
    private func submitHoldTx(
        _ entry: String, _ action: String, input: JSONObject, outputs: JSONObject?, resources: JSONObject,
        entryTenant: String? = nil
    ) async throws -> LedgerReceipt {
        let contract = try requireContract(transferContract, "transferContract", action)
        var owner = JSONObject(["$stream": .string(identity)])
        for (key, value) in input.entries { owner[key] = value }
        var tx = JSONObject([
            "$contract": .string(contract), "$namespace": .string(namespace), "$entry": .string(entry),
            "$i": .object(JSONObject(["owner": .object(owner)])),
        ])
        if let outputs { tx["$o"] = .object(outputs) }
        tx["$r"] = .object(resources)
        tx["$expire"] = .integer(expire())
        let receipt: LedgerReceipt
        if let entryTenant {
            let signature = try Signing.signPayload(tx.canonicalString, privateKey: privateKey)
            let envelope = try Transactions.envelope(tx, sigs: [(identity, signature)]).canonicalString
            receipt = try await submitAtEntryNode(ledgerNodes, label: entryTenant, envelope: envelope)
        } else {
            receipt = try await submit(tx, sigKey: identity)
        }
        if receipt.umid.isEmpty {
            throw VarnirError.validation("The ledger accepted the \(action) but returned no transaction id to track it by.")
        }
        return receipt
    }
}

/// `waitForTransfer` ran out of time. Not a `VarnirError`: nothing was
/// refused, the transfer simply had not finished - the reference throws a
/// plain `Error` here too.
public struct WaitTimeoutError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    public let umid: String
    public let timeout: TimeInterval
    public var description: String { "Transfer \(umid) had not completed after \(Int64(timeout * 1000))ms." }
    public var errorDescription: String? { description }
}

/// Exactly 64 lower-case hex characters: a stream id as a hold's `tenantFee` records it.
private func isLowerHex64(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

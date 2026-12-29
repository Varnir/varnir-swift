import Foundation

/// Varnir's stable error vocabulary.
///
/// The RAW VALUES cross a process boundary and are matched on by callers in
/// every language, so they are the contract - not the Swift case names.
/// The set is the TypeScript reference's `VarnirErrorCode`, whole.
public enum ErrorCode: String, Sendable, CaseIterable {
    case insufficientBalance = "INSUFFICIENT_BALANCE"
    case notOwner = "NOT_OWNER"
    case alreadySettled = "ALREADY_SETTLED"
    case expired = "EXPIRED"
    case treasuryGated = "TREASURY_GATED"
    case contractRejected = "CONTRACT_REJECTED"
    case notFound = "NOT_FOUND"
    case validation = "VALIDATION"
    case nodeUnreachable = "NODE_UNREACHABLE"

    case policyPerTxExceeded = "POLICY_PER_TX_EXCEEDED"
    case policyAssetDenied = "POLICY_ASSET_DENIED"
    case policyRecipientDenied = "POLICY_RECIPIENT_DENIED"
    case policyPeriodCapExceeded = "POLICY_PERIOD_CAP_EXCEEDED"
    case policyCosignRequired = "POLICY_COSIGN_REQUIRED"
    case scopeDenied = "SCOPE_DENIED"

    /// The recipient identity was recovered (Varnir.Recovery) to a successor.
    /// `VarnirError.newIdentity` carries the successor when the message names it.
    case identityRecovered = "IDENTITY_RECOVERED"
    /// The repeat-payment guard's own refusal: an identical payment (same
    /// sender, asset, amount, recipient and ref) was already sent within the
    /// last 10 minutes. `priorUmid` / `priorAt` identify it.
    case repeatPayment = "REPEAT_PAYMENT"
    /// The 24-hour withdrawal hold is holding this payment. `holdUntil` says
    /// until when, when the message carries it.
    case withdrawalHeld = "WITHDRAWAL_HELD"
    case holdCodeInvalid = "HOLD_CODE_INVALID"
    case holdSpeedupLocked = "HOLD_SPEEDUP_LOCKED"
    case holdOwnerKeyRequired = "HOLD_OWNER_KEY_REQUIRED"
    case holdNotActive = "HOLD_NOT_ACTIVE"
    /// The account's plan does not allow this.
    case planLimit = "PLAN_LIMIT"
    /// The transaction COMMITTED (`committedUmid`) but what it created could
    /// not be read back in time, so whether it moved money or is held for
    /// co-sign is not known yet. Never resend: confirm first.
    case outcomeUnknown = "OUTCOME_UNKNOWN"

    /// The wallet-check codes (`checkWallet` and its companions). Each error
    /// carries `retry` (what to do next) and `serverCode` (the API's own
    /// code). Wallet checks are not enabled for this account, plan or chain,
    /// or are paused.
    case checkNotEnabled = "CHECK_NOT_ENABLED"
    case insufficientCredits = "INSUFFICIENT_CREDITS"
    /// The quote's `ref` ran out before the check was placed: quote again.
    case quoteExpired = "QUOTE_EXPIRED"
    /// The credit hold was missing or could not be paid.
    case holdRejected = "HOLD_REJECTED"
    /// The price is over `maxPrice`. Nothing was held or charged.
    case priceTooHigh = "PRICE_TOO_HIGH"
    /// The wallet's history upload was refused (`reasons` says why).
    case uploadRejected = "UPLOAD_REJECTED"
    /// Too many checks: wait `retryAfterMs`.
    case rateLimited = "RATE_LIMITED"
    /// The check was accepted and is being charged: read it back later with
    /// `getWalletCheck`; do not pay again.
    case chargePending = "CHARGE_PENDING"
    /// The check service could not answer (or answered in a shape this SDK
    /// cannot read: `serverCode` "malformed_response").
    case checkUnavailable = "CHECK_UNAVAILABLE"

    /// The four tenant codes are client-side refusals of a tenant-tagged
    /// `transferOnLedger`, thrown before anything is signed or sent.
    ///
    /// The sender holds no membership record (`tm`) for that tenant, or it
    /// was revoked. Join the tenant first.
    case tenantNotMember = "TENANT_NOT_MEMBER"
    /// No longer raised: there is no membership lease (2026-11-30). Kept for
    /// code that matches on it.
    case tenantMembershipExpired = "TENANT_MEMBERSHIP_EXPIRED"
    /// The tenant signs every transfer (`live` signing), so its own key must
    /// sign the shard: send through the tenant gateway.
    case tenantNeedsGateway = "TENANT_NEEDS_GATEWAY"
    /// The tenant master, its parent or this identity's own stream could not
    /// be read from the ledger nodes (no node gave a usable answer, or, with
    /// `nodeReadQuorum` 2 or more, fewer nodes returned the same state). Never reported as
    /// `tenantNotMember`: not being able to read is not proof of not belonging.
    case tenantReadFailed = "TENANT_READ_FAILED"

    /// Whether this is a spend-policy refusal - the key was bounded, not
    /// broken. Worth distinguishing: a policy refusal is the system working.
    public var isPolicy: Bool {
        switch self {
        case .policyPerTxExceeded, .policyAssetDenied, .policyRecipientDenied, .policyPeriodCapExceeded,
            .policyCosignRequired, .scopeDenied:
            return true
        default:
            return false
        }
    }
}

/// A Varnir failure carrying a stable code.
public struct VarnirError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    public var code: ErrorCode
    /// The underlying text, kept verbatim. A classifier that discarded it
    /// would leave a caller unable to see what the ledger actually said.
    public var message: String
    /// True when the same call may be made again without checking anything: a
    /// read nobody answered, or a failure before anything was sent. False on
    /// `.nodeUnreachable` from a submitted write: a node may have committed it
    /// and lost the reply, and calling again signs a new transaction, which
    /// can pay twice.
    public var retryable: Bool
    /// The HTTP status a gateway answered with, when this came from a
    /// status-checked read (`Transport.getChecked`) - `send`'s
    /// wallet-by-address lookup uses it to tell "not a Varnir address" (404)
    /// apart from an outage. `nil` everywhere else.
    public var status: Int?
    /// Set only for `.repeatPayment`: the prior payment's umid and ISO time.
    public var priorUmid: String?
    public var priorAt: String?
    /// Set only for `.identityRecovered`, when the message names the successor.
    public var newIdentity: String?
    /// Set only for `.withdrawalHeld`, when the message carries it.
    public var holdUntil: String?
    /// Set only for `.withdrawalHeld` thrown by `waitForTransfer`: the hold
    /// to cancel or speed up.
    public var holdId: String?
    /// The wallet-check codes' guidance: what to do next (`"same-ref"`,
    /// `"new-quote"`, `"later"`, `"never"`), the server's own error code, the
    /// HTTP status, how long a rate limit asks to wait, and an upload's
    /// refusal reasons. Nil everywhere else.
    public var retry: String?
    public var serverCode: String?
    public var retryAfterMs: Int64?
    public var reasons: [String]?
    /// A wallet check's idempotency key, once a quote was issued: resume the
    /// same check with `checkWallet(address:ref:)`, never charged twice.
    public var checkRef: String?
    /// Set only for `.chargePending`: the stored report, whose charge is
    /// still being taken.
    public var walletCheckResult: WalletCheckResult?
    /// Set only for `.planLimit` from a gateway that sent the structured
    /// refusal: what was capped, at what, on which plan.
    public var planLimit: PlanLimitRefusal?
    /// True when an EARLIER node in the same submission failed at the
    /// transport level (connect error, timeout, unreadable reply) before this
    /// rejection arrived. That node may have COMMITTED and only lost the
    /// reply, so this "rejection" may be the next node refusing a duplicate -
    /// the money may already have moved. Treat the outcome as unknown, not as
    /// a clean refusal to edit and retry.
    ///
    /// Also true, with no transport failure, for an answer that does not say
    /// whether the transaction committed: "Result not confirmed",
    /// "Transaction Expired", "Transaction Exists", "Could not check whether
    /// ...", no commits with no errors, or a reply with no `$summary`.
    public var afterTransportFailure: Bool
    /// The transaction to look up, when an undecided answer names it (the new
    /// umid when the node resent it under one). Not finding it does not prove
    /// that nothing committed.
    public var umid: String?
    /// Every error the node gave with a rejection, in its order. `message` is
    /// one of them.
    public var errors: [String] = []
    /// Set only for `.outcomeUnknown`: the transaction that committed.
    public var committedUmid: String?
    /// `createInvoice` only: the next free raw amount on the wallet, set ONLY
    /// where the SDK computed it from an agreed read of the wallet (the
    /// refuse-mode clash). Never parsed from a node's text. Nil everywhere else.
    public var nextFreeAmount: String?
    /// The wallet this call claimed, when it failed after claiming one. It is
    /// this identity's: use it (`createInvoice`: as `walletId`), never claim again.
    public var walletId: String?
    /// `createInvoice` only, on `.alreadySettled`: the invoice this retry
    /// token already made (paid, cancelled or expired now). A new invoice
    /// needs a new `fixedExpireAt`.
    public var invoiceId: String?
    /// The error this one was built from, when there was one: the read error
    /// behind a recovery session method's `.nodeUnreachable` (its text is in
    /// `message` too), or the plan cap or approval refusal one gateway gave
    /// behind `postOrder`'s, when another did not answer. Nil everywhere else. Not part of equality: two errors
    /// whose other fields match compare equal whatever caused them.
    public var underlying: (any Error)? {
        get { underlyingBox.error }
        set { underlyingBox = UnderlyingError(error: newValue) }
    }
    private var underlyingBox = UnderlyingError(error: nil)

    public init(code: ErrorCode, message: String) {
        self.code = code
        self.message = message
        self.retryable = code == .nodeUnreachable
        self.status = nil
        self.afterTransportFailure = false
    }

    public var description: String { "\(code.rawValue): \(message)" }
    public var errorDescription: String? { description }
    public var isPolicy: Bool { code.isPolicy }

    public static func validation(_ message: String) -> VarnirError {
        VarnirError(code: .validation, message: message)
    }

    public static func unreachable(_ message: String) -> VarnirError {
        VarnirError(code: .nodeUnreachable, message: message)
    }

    /// Sets `retryable` on a transport failure, for the callers that know
    /// whether repeating the call is safe. Any other error is unchanged.
    func repeatSafe(_ safe: Bool) -> VarnirError {
        var error = self
        if code == .nodeUnreachable { error.retryable = safe }
        return error
    }

    /// A status-checked gateway read that every gateway answered with a
    /// non-2xx status - the LAST one seen, so 500-then-404 reports as 404.
    public static func gatewayStatus(_ status: Int, _ message: String) -> VarnirError {
        var error = VarnirError(code: status == 404 ? .notFound : .contractRejected, message: message)
        error.status = status
        return error
    }

    /// The transaction `umid` COMMITTED, but its outcome could not be read
    /// back. Never retryable: a resend could move the money twice.
    public static func outcomeUnknown(umid: String, _ message: String) -> VarnirError {
        var error = VarnirError(code: .outcomeUnknown, message: message)
        error.committedUmid = umid
        return error
    }

    /// Builds an error from a ledger rejection string, classified and with
    /// the details the reference parses out of it.
    public static func fromRejection(_ message: String, afterTransportFailure: Bool = false) -> VarnirError {
        var error = VarnirError(code: classifyRejection(message), message: message)
        error.afterTransportFailure = afterTransportFailure
        switch error.code {
        case .repeatPayment:
            if let prior = parseRepeatRefusal(message) {
                error.priorUmid = prior.priorUmid
                error.priorAt = prior.priorAt
            }
        case .identityRecovered:
            error.newIdentity = firstMatch(identityRecoveredPattern, in: message)?[1]
        case .withdrawalHeld:
            error.holdUntil = parseHeldUntil(message)
        default:
            break
        }
        return error
    }
}

/// Holds `VarnirError.underlying` so the error stays `Equatable`: equality
/// ignores it, set or not.
private struct UnderlyingError: Equatable, Sendable {
    let error: (any Error)?
    static func == (_: UnderlyingError, _: UnderlyingError) -> Bool { true }
}

// MARK: - Classification

private let identityRecoveredPattern = #"(?i)identity recovered\s*-\s*new identity is ([0-9a-f]{64})"#
private let repeatPaymentPattern =
    #"(?i)repeat payment: identical to (\S+) at (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"#
private let withdrawalHeldUntilPattern =
    #"(?i)(?:withdrawal|transfer|payment)\s+held\s+until\s+(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"#

/// The capture groups of the first match, `[0]` being the whole match.
func firstMatch(_ pattern: String, in text: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = regex.firstMatch(in: text, range: range) else { return nil }
    return (0..<match.numberOfRanges).map { index in
        guard let r = Range(match.range(at: index), in: text) else { return "" }
        return String(text[r])
    }
}

private func matches(_ pattern: String, _ text: String) -> Bool {
    firstMatch(pattern, in: text) != nil
}

/// `(priorUmid, priorAt)` from a REPEAT_PAYMENT refusal, or nil. The
/// reference's `REPEAT_PAYMENT_PATTERN` exactly: same groups,
/// case-insensitive, unanchored.
public func parseRepeatRefusal(_ message: String) -> (priorUmid: String, priorAt: String)? {
    guard let groups = firstMatch(repeatPaymentPattern, in: message) else { return nil }
    return (groups[1], groups[2])
}

/// The ISO time a WITHDRAWAL_HELD refusal says the hold lasts until, or nil.
public func parseHeldUntil(_ message: String) -> String? {
    firstMatch(withdrawalHeldUntilPattern, in: message)?[1]
}

private func classifyHoldMessage(_ m: String) -> ErrorCode? {
    if m.contains("hold_owner_key_required")
        || matches(#"(speed-?up|holdrelease|release|turn\w* (?:it )?off|disabl\w*|holdconfig)[^.]{0,60}needs? the owner key"#, m)
    {
        return .holdOwnerKeyRequired
    }
    if m.contains("hold_speedup_locked") || matches(#"speed-?up (?:is )?locked"#, m) { return .holdSpeedupLocked }
    if m.contains("hold_code_invalid") || matches(#"invalid (?:hold|speed-?up) code"#, m)
        || matches(#"(?:hold|speed-?up) code (?:is )?invalid"#, m)
    {
        return .holdCodeInvalid
    }
    if m.contains("hold_not_active") || matches(#"hold (?:is )?not active"#, m)
        || matches(#"hold (?:already|was already) (?:released|cancel)"#, m)
    {
        return .holdNotActive
    }
    if m.contains("withdrawal_held") || matches(withdrawalHeldUntilPattern, m) || matches(#"withdrawal (?:is )?held"#, m) {
        return .withdrawalHeld
    }
    return nil
}

/// Maps a ledger rejection string to a stable code - the TypeScript
/// reference's `classifyRejectionMessage`, check for check.
///
/// THE ORDER OF THESE CHECKS IS LOAD-BEARING, and each ordering constraint
/// was paid for in an earlier port: "approval mismatched" must read as
/// TREASURY_GATED before anything reads it as settled; "signature expired"
/// (a lapsed authority, 1235) must be EXPIRED before the NOT_OWNER block
/// would call a key that IS yours "not yours". Anything unrecognised becomes
/// CONTRACT_REJECTED - the honest answer, rather than a guess that sends a
/// caller to fix the wrong thing.
public func classifyRejection(_ message: String) -> ErrorCode {
    let m = message.lowercased()

    if matches(identityRecoveredPattern, message) { return .identityRecovered }
    if matches(repeatPaymentPattern, message) { return .repeatPayment }
    if let hold = classifyHoldMessage(m) { return hold }

    if m.contains("approval mismatched") || m.contains("cannot verify your own proposal")
        || m.contains("verifier key cannot raise")
    {
        return .treasuryGated
    }

    if m.contains("already filled") || m.contains("already fully filled") || m.contains("order already")
        || m.contains("approved already")
        // The void lifecycle: a second void, and a confirm of a voided proposal.
        || m.contains("voided already") || m.contains("proposal voided")
        || m.contains("already signed") || m.contains("already settled")
        || matches(#"already\s+(filled|settled|cancel)"#, m)
        // Onboard is idempotent: an existing stream name is a success.
        || m.contains("stream name exists")
    {
        return .alreadySettled
    }

    // The contract's own "to low" typo - matched as written, not as meant.
    if m.contains("part-balance") || m.contains("balance to low") || m.contains("balance too low") {
        return .insufficientBalance
    }

    if m.contains("policy_per_tx_exceeded") { return .policyPerTxExceeded }
    if m.contains("policy_asset_denied") { return .policyAssetDenied }
    if m.contains("policy_recipient_denied") { return .policyRecipientDenied }
    if m.contains("policy_period_cap_exceeded") { return .policyPeriodCapExceeded }
    if m.contains("policy_cosign_required") { return .policyCosignRequired }

    if m.contains("off-ledger key") { return .notOwner }
    if m.contains("scope_denied") || matches(#"does not have the '.*' permission"#, m) { return .scopeDenied }

    // BEFORE the NOT_OWNER block: a lapsed authority is 1235 "Signature
    // Expired", not 1220 "Signature Incorrect".
    if m.contains("signature expired") { return .expired }

    if m.contains("stake permission") || m.contains("incorrect signing key") || m.contains("afx missing")
        || m.contains("read-only and cannot") || m.contains("no owner found") || m.contains("no contract authority")
        || m.contains("no authority to void")
        // Only the stake-100 owner key may set repeat:true.
        || m.contains("repeat override needs the owner key")
    {
        return .notOwner
    }

    if m.contains("has expired") || m.contains("order expired") || m.contains("proposal expired")
        || m.contains("expiry could not be read")
    {
        return .expired
    }

    if m.contains("is not a treasury proposal") || m.contains("not a proposal") || m.contains("proposal mismatched")
        || matches(#"unknown token .* network"#, m)
    {
        return .notFound
    }

    if m.contains("is not in the token registry") || m.contains("is missing $stream")
        || m.contains("must be a decimal integer") || m.contains("decimal integer string")
        || m.contains("missing proposal to void")
        || m.contains("invalid repeat flag") || m.contains("invalid payment ref")
    {
        return .validation
    }

    return .contractRejected
}

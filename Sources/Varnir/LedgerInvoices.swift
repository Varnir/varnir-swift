import Foundation

// Invoices ON THE LEDGER (`Varnir.Invoices` `create` / `cancel`): the port of
// the Python reference's `create_invoice`, `cancel_invoice` and
// `register_invoice` (the Python SDK's src/varnir/_commerce.py). The spec,
// with the retry-safety rules every port follows, is
// the SDK ledger-invoices design (section 6b).

/// What `createInvoice` does when the asked amount is already open on the
/// wallet for that asset.
public enum AmountTakenMode: String, Sendable {
    /// The default (decision 2026-11-25 #4: declined, never adjusted): throw,
    /// with the free amount on `VarnirError.nextFreeAmount`.
    case refuse
    /// An explicit opt-in: use the next free amount and say so on
    /// `Invoice.amountAdjusted`. The payer must pay the RETURNED amount.
    case nextFree = "next_free"
}

/// What to raise a ledger invoice for (`createInvoice`).
public struct NewLedgerInvoice: Equatable, Sendable {
    /// Required: the scanner's display copy is filed under it.
    public var name: String
    /// A human decimal (`"25.50"`), scaled at the asset's decimals.
    public var amount: String
    /// The chain alias (`"niles"`). Not needed with `walletId`, whose chain is
    /// read from the ledger.
    public var chain: String?
    /// A wallet of this identity to pay into, by its 64-hex stream id.
    public var walletId: String?
    /// `"native"`, a token address from the registry, or its symbol (which
    /// must be unambiguous on the chain).
    public var currency: String
    /// Always claim a fresh address (it counts towards the plan's wallet
    /// allowance). Refused together with `walletId` or `fixedExpireAt`.
    public var newWallet: Bool
    /// The kind of key a reused or claimed wallet uses, as in `createWallet`.
    public var keyMethod: String
    /// The invoice's expiry, ms since the epoch. Refused with `fixedExpireAt`.
    public var expiresAt: Int64?
    /// The invoice's lifetime in seconds, from now (or from the retry token).
    public var expiresIn: Int64?
    public var onAmountTaken: AmountTakenMode
    public var description: String?
    public var reference: String?
    /// The webhook for this invoice only (beats the identity's global one).
    public var callbackURL: String?
    /// The RETRY TOKEN, and it IS the expiry: ms, a few minutes ahead (at
    /// most 30 minutes), unique per logical request (add random
    /// milliseconds, never a bare timestamp). See `createInvoice`.
    public var fixedExpireAt: Int64?

    public init(
        name: String, amount: String, chain: String? = nil, walletId: String? = nil, currency: String = "native",
        newWallet: Bool = false, keyMethod: String = "standard", expiresAt: Int64? = nil, expiresIn: Int64? = nil,
        onAmountTaken: AmountTakenMode = .refuse, description: String? = nil, reference: String? = nil,
        callbackURL: String? = nil, fixedExpireAt: Int64? = nil
    ) {
        self.name = name
        self.amount = amount
        self.chain = chain
        self.walletId = walletId
        self.currency = currency
        self.newWallet = newWallet
        self.keyMethod = keyMethod
        self.expiresAt = expiresAt
        self.expiresIn = expiresIn
        self.onAmountTaken = onAmountTaken
        self.description = description
        self.reference = reference
        self.callbackURL = callbackURL
        self.fixedExpireAt = fixedExpireAt
    }
}

/// The testnet's Varnir.Invoices contract id: the one explicit signal that the
/// single-node read setting is the client's own choice (anything else needs
/// two agreeing nodes unless `allowSingleNodeInvoiceReads` is set).
public let testnetInvoicesContract = "6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e"

/// How long after a token's `$expire` a transaction a node accepted may still
/// commit: the node's contract run timeout (20 minutes) plus 5 minutes
/// (the servers' environment variables GAS_MOVE_UNCONFIRMED_SUBMIT_MS,
/// the memory-tuning notes), then a clock-skew margin.
let invoiceLateCommitWindowMs: Int64 = 25 * 60 * 1000
let invoiceClockSkewMarginMs: Int64 = 60 * 1000
/// An invoice amount has at most 30 digits (Varnir.Invoices INVOICE_AMOUNT).
let invoiceMaxAmountDigits = 30
/// The most a followed next-free amount may lie above the asked one: the
/// contract's open-entry bound (INVOICE_LIMIT_OPEN_BOUND = 50).
let invoiceNextFreeMaxSteps: UInt64 = 50
/// The longest a retry token may lie ahead (it is the transaction's expiry).
let invoiceMaxTokenAheadMs: Int64 = 30 * 60 * 1000
/// How many `create` transactions one call may sign for one wallet while it
/// follows the ledger's taken-amount answers.
let invoiceCreateAttempts = 4
/// How many times `registerInvoice` retries a "not yet" answer.
let invoiceRegisterRetries = 8

/// The refusal kind (anchored); its number is never followed.
private let amountTakenKind = #"Invoices - INVOICE_AMOUNT_TAKEN \d"#
/// Varnir.Invoices' own refusals of THIS wallet (walletRefusal): another
/// wallet of the account may do.
private let walletRefusalPattern =
    #"Invoices - (the wallet (is not a deposit wallet|is a signing record|was replaced|cannot take an invoice)|\$o\.wallet is not a wallet|Bitcoin invoices are not paid)"#
/// The scanner's answers that only mean "not yet".
private let registerLagPattern =
    #"(?i)may not have reached every node|could not be read just now|No such invoice on the ledger|is not one of this identity's wallets here|created that stream is not on the ledger"#
/// A token given by address (hex, with or without 0x, or Tron base58) rather than by symbol.
private let tokenAddressPattern = #"^(?:(0x)?[0-9a-fA-F]{20,}|T[1-9A-HJ-NP-Za-km-z]{33})$"#

private func matches(_ pattern: String, _ text: String) -> Bool { firstMatch(pattern, in: text) != nil }

private func isRawAmount(_ s: String) -> Bool {
    guard let first = s.utf8.first, first >= 0x31, first <= 0x39, s.utf8.count <= invoiceMaxAmountDigits else {
        return false
    }
    return s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
}

/// A JSON value as JavaScript's truthiness reads it.
private func truthy(_ value: JSONValue) -> Bool {
    switch value {
    case .null: return false
    case .bool(let b): return b
    case .string(let s): return !s.isEmpty
    case .integer(let i): return i != 0
    case .number(let d): return d != 0 && !d.isNaN
    default: return true
    }
}

/// The closing sentence of a refusal: "Nothing was signed" only where true.
/// After a create this call signed and the ledger cleanly refused, say that
/// nothing was committed instead.
private func signedNote(_ signed: Bool) -> String {
    signed ? "Every create this call signed was refused, so nothing was committed." : "Nothing was signed."
}

private func noUsableWallet(signed: Bool = false) -> VarnirError {
    // A token call never claims a wallet. Not an unknown outcome (a retry
    // would loop for ever): the caller claims one, or names the one the
    // failed first call claimed (`error.walletId`).
    VarnirError.validation(
        "no usable wallet: claim one with createWallet() and pass walletId (a call with fixedExpireAt never "
            + "claims a wallet, as the first call may have claimed one the wallet list does not show yet: its "
            + "failure carried it as error.walletId). " + signedNote(signed))
}

private func nextAmountTooLong(signed: Bool) -> VarnirError {
    VarnirError.validation(
        "This amount is taken on the wallet and the next free amount would have more than 30 digits, which no "
            + "invoice may have. "
            + signedNote(signed) + " Use another amount or wallet.")
}

private func amountTakenError(_ amountRaw: String, _ free: String) -> VarnirError {
    var error = VarnirError(
        code: .contractRejected,
        message: "Invoices - INVOICE_AMOUNT_TAKEN \(free): an open invoice on this wallet already asks for "
            + "\(amountRaw), and nothing was adjusted. Use \(free) (the next free amount), another wallet, or "
            + "onAmountTaken .nextFree")
    // Set here, where the SDK computed it from an agreed read: never parsed from node text.
    error.nextFreeAmount = free
    return error
}

private func withCause(_ error: VarnirError, _ cause: Error) -> VarnirError {
    var error = error
    error.underlying = cause
    return error
}

extension VarnirClient {
    /// One stream's outcome of an invoice read.
    enum InvoiceRead {
        case doc(JSONValue)
        /// The read nodes agree it does not exist.
        case absent(String)
        /// No agreement (an outage, a locked stream): never "absent".
        case failed(String)

        var doc: JSONValue? {
            if case .doc(let doc) = self { return doc }
            return nil
        }
        var why: String {
            switch self {
            case .doc: return ""
            case .absent(let why), .failed(let why): return why
            }
        }
    }

    /// A listed, claimed or named wallet bound to its LEDGER state.
    struct InvoiceWalletView {
        let id: String
        var address: String?
        var state: JSONValue?
        var wallet: Wallet
        /// Set, and the wallet is never signed for, when the ledger state is
        /// unreadable, not this identity's, has no address or is on another chain.
        var problem: String?
        /// A read that failed (no quorum): an outage, not "unusable".
        var unreadable: Bool
    }

    private enum CreateOutcome {
        case done(Invoice)
        /// A refusal another wallet of the account could avoid (full, tenancy-fee wallet).
        case tryNext(VarnirError)
    }

    private enum Candidate {
        case listed(Wallet)
        case view(InvoiceWalletView)
    }

    /// Creates an invoice ON THE LEDGER (`Varnir.Invoices` `create`).
    ///
    /// This identity builds and signs the `create` locally with its own owner
    /// key (stake 100; a scoped key is refused, `NOT_OWNER`) and sends it; the
    /// ledger decides, and from then on the ledger alone decides which payment
    /// pays it. Then the display copy (name, description, reference, webhook)
    /// is registered with the scanner (`registerInvoice`); a refused
    /// registration does not throw: the invoice exists and comes back with
    /// `registered == false`.
    ///
    /// **Wallet.** One invoice is paid to ONE wallet, on one chain, in one
    /// asset. By default a wallet the account already owns on `chain` is
    /// reused (read lazily, one at a time, each from its agreed ledger state):
    /// the first usable one that is not full; only if none is, one is claimed
    /// (as `createWallet`). `walletId` names one; `newWallet` always claims.
    ///
    /// **Same amount twice.** The ledger refuses a second open invoice for the
    /// same amount and asset on a wallet. By default (`.refuse`) this throws
    /// with `nextFreeAmount`; `.nextFree` uses it and sets `amountAdjusted`.
    ///
    /// **Retrying after a lost reply.** `fixedExpireAt` is the RETRY TOKEN and
    /// IS the expiry: with it `expiresAt` is refused and the invoice's expiry
    /// derives from it, so only calls with the same token are the same
    /// logical request. After `NODE_UNREACHABLE` or `OUTCOME_UNKNOWN` call
    /// again with the SAME arguments, mode and token: before signing anything
    /// every candidate wallet's open entries are scanned for this identity's
    /// own open invoice with that expiry, whatever amount it was signed at,
    /// and it is returned (and registered) instead of creating another. A call
    /// with a token NEVER claims a wallet. A token in the past is LOOKUP ONLY:
    /// a miss is `OUTCOME_UNKNOWN` naming the time to wait until (token + 25
    /// minutes + 60 s, the late-commit window), and only after it `NOT_FOUND`,
    /// which means only that no OPEN invoice exists under the token. Without a
    /// token there is no lookup: a call that may need a retry should pass
    /// `fixedExpireAt` from the start.
    ///
    /// **Reads.** Every read that decides where a payer pays (the wallet's
    /// owner, address and network, the clash recompute, the retry lookup, the
    /// token registry's address and decimals) is an agreed read straight from
    /// `ledgerNodes`, NEVER the gateway fallback, with 2 agreeing nodes unless
    /// `invoicesContract` is the testnet's or `allowSingleNodeInvoiceReads`
    /// is set. Fewer configured ledger nodes than that is a validation error
    /// up front.
    ///
    /// **Transaction Exists.** The same token rebuilds the identical create,
    /// which the ledger refuses as a duplicate: the entry's umids name the
    /// invoice, returned when it is this identity's and open,
    /// `ALREADY_SETTLED` (with `invoiceId`) when it is paid, cancelled or
    /// expired, else `OUTCOME_UNKNOWN`. A retry makes no second invoice when the rebuilt create is identical (same
    /// token, wallet and amount; classical keys at any build, every key at build 51103 or more).
    ///
    /// **Tenancy members.** A member whose tenancy allows member-signed
    /// invoices signs a tenancy invoice itself (`Invoice.tenant`); any other
    /// member gets `VALIDATION` (its tenancy does not allow member-signed
    /// invoices; there is no gateway path). An amount below the asset's deposit minimum is `VALIDATION`
    /// before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first). The ledger's own refusal is
    /// `CONTRACT_REJECTED` for anything else.
    public func createInvoice(_ request: NewLedgerInvoice) async throws -> Invoice {
        let contract = try invoicesContractId("createInvoice")
        try requireAPIBaseURL("createInvoice")
        try requireInvoiceQuorum("createInvoice")
        if request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw VarnirError.validation("createInvoice: a name is required.")
        }
        if request.walletId != nil && request.newWallet {
            throw VarnirError.validation("Give either walletId or newWallet, not both.")
        }
        if request.newWallet && request.fixedExpireAt != nil {
            throw VarnirError.validation(
                "A retry (fixedExpireAt) must name the wallet the first call used: pass walletId, not newWallet "
                    + "(a new call would claim another wallet).")
        }
        if request.walletId == nil && request.chain == nil {
            throw VarnirError.validation("createInvoice: give a chain, or the walletId to pay into.")
        }
        let now = invoiceClock()
        let fixed = request.fixedExpireAt
        if let fixed {
            if request.expiresAt != nil {
                throw VarnirError.validation(
                    "fixedExpireAt (the retry token) already fixes the invoice's expiry: give expiresIn, or "
                        + "nothing, with it, not expiresAt.")
            }
            if fixed > now + invoiceMaxTokenAheadMs {
                throw VarnirError.validation(
                    "fixedExpireAt is the transaction's expiry and the default invoice expiry derives from it: a "
                        + "few minutes ahead, at most 30 minutes (the ledger allows an invoice 30 days by default).")
            }
        }
        // A token already in the past is LOOKUP ONLY: nothing is signed, and a
        // miss only means "no OPEN invoice under this token".
        let lookupOnly = fixed.map { $0 <= now } ?? false
        let base = fixed.map { $0 - defaultExpireAfterMs } ?? now
        let expires = try Self.invoiceExpiry(
            now: now, base: base, expiresAt: request.expiresAt, expiresIn: request.expiresIn, allowPast: lookupOnly)

        var explicit: InvoiceWalletView?
        var chain = request.chain
        if let walletId = request.walletId {
            let view = try await invoiceWalletFromLedger(walletId, hasToken: fixed != nil)
            let network = view.state?["network"].stringValue ?? ""
            guard let alias = Networks.chainConfig(network)?.alias else {
                throw VarnirError.validation("wallet \(walletId) is on \"\(network)\", a network this build does not know.")
            }
            if let asked = request.chain {
                guard let askedConfig = Networks.chainConfig(asked) else {
                    throw VarnirError.validation("unknown chain \"\(asked)\"")
                }
                if askedConfig.alias != alias {
                    throw VarnirError.validation("wallet \(walletId) is on \(alias), not \(askedConfig.alias).")
                }
            }
            explicit = view
            chain = alias
        }
        guard let chainName = chain, let cfg = Networks.chainConfig(chainName) else {
            throw VarnirError.validation("unknown chain \"\(chain ?? "")\"")
        }
        let (tokenKey, decimals, symbol) = try await invoiceAsset(cfg, request.currency)
        let askedRaw: String
        do {
            askedRaw = try toRaw(request.amount, decimals: decimals)
        } catch let error as VarnirError {
            throw VarnirError.validation("createInvoice: \(error.message)")
        }
        if !isRawAmount(askedRaw) {
            throw VarnirError.validation(
                "createInvoice: the amount must be at least one smallest unit and fit 30 digits.")
        }
        // An invoice below the asset's deposit minimum could never be paid:
        // refused before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first).
        let label = Networks.registryEntry(cfg.ledgerCode)?["label"].stringValue ?? cfg.alias
        if let problem = Invoices.depositMinimumProblem(
            ledgerCode: cfg.ledgerCode, label: label, token: tokenKey, symbol: symbol, decimals: decimals,
            amountRaw: askedRaw)
        {
            throw VarnirError.validation(problem)
        }

        var terms = InvoiceTerms(
            contract: contract, cfg: cfg, tokenKey: tokenKey, decimals: decimals, askedRaw: askedRaw, expires: expires,
            mode: request.onAmountTaken, fixedExpireAt: fixed, name: request.name, description: request.description,
            reference: request.reference, callbackURL: request.callbackURL)
        // A tenancy member's invoice carries the tenancy's fees. Read just
        // before signing: without a token now (before a wallet is claimed);
        // with a token only after the retry scan missed, so a first call's
        // invoice is found whatever the tenancy's rule says now.
        if fixed == nil { terms.tenancy = try await memberTenancy(cfg, tokenKey: tokenKey, expireAt: expire()) }
        var claimedIds: [String] = []
        // Set before each create is signed: from then on a refusal may not say "Nothing was signed".
        var signedAny = false
        do {
            func claimWallet() async throws -> InvoiceWalletView {
                let claimed = try await createWallet(chain: cfg.alias, keyMethod: request.keyMethod)
                claimedIds.append(claimed.id)
                return try await invoiceWalletView(claimed, cfg, claimed: true, signedBefore: signedAny)
            }
            var claimed = false
            var queue: [Candidate]
            if let explicit {
                queue = [.view(explicit)]
            } else if request.newWallet {
                queue = [.view(try await claimWallet())]
                claimed = true
            } else {
                // Listed only: each wallet's ledger state is read when it is tried.
                queue = try await listWallets()
                    .filter { $0.chain == cfg.alias && $0.keyMethod == request.keyMethod }
                    .map { .listed($0) }
                if queue.isEmpty && fixed != nil { throw noUsableWallet() }
            }
            var views: [String: InvoiceWalletView] = [:]
            func viewOf(_ candidate: Candidate) async throws -> InvoiceWalletView {
                switch candidate {
                case .view(let view): return view
                case .listed(let wallet):
                    if let seen = views[wallet.id] { return seen }
                    let view = try await invoiceWalletView(wallet, cfg)
                    views[wallet.id] = view
                    return view
                }
            }

            if let fixed {
                // A retry: before anything is signed, look for this call's own
                // earlier create on EVERY candidate wallet, lazily, stopping at
                // the first hit.
                var reused: String?
                for candidate in queue {
                    let view = try await viewOf(candidate)
                    // A wallet the ledger does not bind to this identity holds none of ours.
                    if view.problem != nil && view.state != nil { continue }
                    guard let state = view.state else {
                        throw VarnirError(
                            code: .outcomeUnknown,
                            message: "A retry could not read wallet \(view.id) to see whether the first call's "
                                + "invoice exists (\(view.problem ?? "unreadable")). Nothing was signed; try again.")
                    }
                    let (hit, clash) = try await priorInvoice(state, walletId: view.id, terms, preSign: true)
                    if reused == nil, let clash { reused = clash }
                    if let hit {
                        return await finishInvoice(
                            id: hit.id, umid: hit.umid, wallet: view, terms, amountRaw: hit.amount,
                            adjusted: hit.amount != askedRaw)
                    }
                }
                if let reused {
                    // Nothing acceptable on ANY wallet, and an invoice of this
                    // identity with this token's expiry at an amount that cannot
                    // be this request's: the token is another request's.
                    throw VarnirError.validation(
                        "This fixedExpireAt is already used by another invoice request (\(reused), not \(askedRaw)). "
                            + "A retry token must be unique per logical request: use a new one (add random "
                            + "milliseconds, never a bare timestamp). Nothing was signed.")
                }
                if lookupOnly {
                    let safeAt = fixed + invoiceLateCommitWindowMs + invoiceClockSkewMarginMs
                    if invoiceClock() >= safeAt {
                        throw VarnirError(
                            code: .notFound,
                            message: "No OPEN invoice exists under this retry token. The invoice may never have "
                                + "been created, or it may have been created and since paid, cancelled or expired, "
                                + "which the open-invoice index cannot show. Check listInvoices (and your payments) "
                                + "before creating another with a new fixedExpireAt. Nothing was signed.")
                    }
                    throw VarnirError(
                        code: .outcomeUnknown,
                        message: "No open invoice was found under this retry token yet, but it passed less than 25 "
                            + "minutes ago and a node that timed out may still commit it, so the create may or may "
                            + "not exist. Nothing was signed. Look again with the same fixedExpireAt after \(safeAt) "
                            + "(ms since the epoch), then check listInvoices before creating another.")
                }
                terms.tenancy = try await memberTenancy(cfg, tokenKey: tokenKey, expireAt: fixed)
            }

            var last: VarnirError?
            var unreadableWhy: String?
            while true {
                for candidate in queue {
                    let view = try await viewOf(candidate)
                    if view.unreadable && unreadableWhy == nil { unreadableWhy = view.problem }
                    if let problem = view.problem ?? Self.invoiceWalletProblem(view.state, tenantId: terms.tenancy?.id) {
                        last = VarnirError(
                            code: .contractRejected, message: "wallet \(view.id) cannot take an invoice: \(problem)")
                        continue
                    }
                    let signedBefore = signedAny
                    signedAny = true
                    switch try await createInvoiceOn(view, terms, signedBefore: signedBefore) {
                    case .done(let invoice): return invoice
                    case .tryNext(let error): last = error
                    }
                }
                if explicit != nil || claimed {
                    throw last ?? VarnirError(code: .contractRejected, message: "no wallet could take the invoice.")
                }
                if let unreadableWhy {
                    // A transient read outage is not "unusable": claiming now
                    // would burn the plan's wallet allowance.
                    throw VarnirError.unreachable(
                        "A wallet of this account could not be read from the ledger nodes (\(unreadableWhy)), so no "
                            + "wallet was claimed. " + signedNote(signedAny) + " Try again.")
                }
                // A retry never claims: the first call may have claimed a wallet
                // the (asynchronous) wallet list does not show yet.
                if fixed != nil { throw noUsableWallet(signed: signedAny) }
                // Every wallet of the account on this chain is full or unusable:
                // one fresh address, then it is a wallet like the others.
                queue = [.view(try await claimWallet())]
                claimed = true
            }
        } catch var error as VarnirError {
            // This call claimed a wallet: say which, so the caller can pass it as walletId.
            // The same call again would claim another.
            if let claimedId = claimedIds.last {
                if error.walletId == nil { error.walletId = claimedId }
                error.retryable = false
            }
            // The retry token makes the same call safe to repeat: it finds the first call's
            // invoice, and never claims again.
            if request.fixedExpireAt != nil { throw error.repeatSafe(true) }
            throw error
        }
    }

    /// The terms one `createInvoice` call signs, carried through its helpers.
    struct InvoiceTerms {
        let contract: String
        let cfg: Chain
        let tokenKey: String
        let decimals: Int
        let askedRaw: String
        let expires: Int64
        let mode: AmountTakenMode
        let fixedExpireAt: Int64?
        let name: String
        let description: String?
        let reference: String?
        let callbackURL: String?
        /// A member-signed tenancy invoice's tenancy; nil for a hub invoice.
        var tenancy: InvoiceTenancy? = nil
    }

    /// The tenancy a member-signed invoice belongs to, with the terms it signs.
    struct InvoiceTenancy {
        let id: String
        let version: Int64
        let shardId: String
        let fees: InvoiceFees
    }

    /// Signs and sends the `create` for one wallet, following taken-amount
    /// answers by a LOCAL recompute.
    private func createInvoiceOn(_ wallet: InvoiceWalletView, _ terms: InvoiceTerms, signedBefore: Bool) async throws
        -> CreateOutcome
    {
        var state = wallet.state
        var amountRaw = terms.askedRaw
        var adjusted = false

        func unknown(_ message: String, _ cause: Error) -> VarnirError {
            let advice =
                terms.fixedExpireAt == nil
                ? "This call had no fixedExpireAt, so it cannot be retried by lookup: check listInvoices() and this "
                    + "wallet's open invoices for one at this amount before creating another; do not retry blindly. "
                    + "(A call that may need a retry should pass fixedExpireAt from the start.) "
                : "Call createInvoice again with the same arguments and the same fixedExpireAt to find it. "
            return withCause(
                VarnirError(
                    code: .outcomeUnknown,
                    message: "An invoice create may have committed. Nothing was signed again. Do not create it "
                        + "again. " + advice + message), cause)
        }

        /// Our own earlier create on this wallet, from a FRESH agreed read;
        /// throws OUTCOME_UNKNOWN when it cannot be read.
        func lookupFresh(_ cause: Error) async throws -> (id: String, umid: String?, amount: String)? {
            guard let fresh = try await invoiceRead([wallet.id])[wallet.id]?.doc else {
                throw unknown("The wallet could not be read to check.", cause)
            }
            return try await priorInvoice(fresh, walletId: wallet.id, terms, preSign: false).hit
        }

        func finish(_ id: String, _ umid: String?, _ raw: String, _ adj: Bool) async -> CreateOutcome {
            .done(await finishInvoice(id: id, umid: umid, wallet: wallet, terms, amountRaw: raw, adjusted: adj))
        }

        for _ in 0..<invoiceCreateAttempts {
            if let state,
                let free = Invoices.nextFreeAmount(
                    wallet: state, network: terms.cfg.ledgerCode, token: terms.tokenKey, amount: amountRaw,
                    now: invoiceClock())
            {
                if free.count > invoiceMaxAmountDigits { throw nextAmountTooLong(signed: signedBefore) }
                if terms.mode != .nextFree { throw amountTakenError(amountRaw, free) }
                amountRaw = free
                adjusted = true
            }
            let tenancy = terms.tenancy
            var tx = Transactions.invoiceCreate(
                creator: identity, wallet: wallet.id, network: terms.cfg.ledgerCode, token: terms.tokenKey,
                amount: amountRaw, expires: terms.expires, contract: terms.contract, namespace: namespace,
                expire: terms.fixedExpireAt ?? expire(),
                tenant: tenancy.map {
                    InvoiceCreateTenant(id: $0.id, version: $0.version, shardId: $0.shardId, fees: $0.fees, memberSigned: true)
                })
            // The master is read with it, so a shard copy that has lapsed never
            // holds the invoice back (as the gateway does).
            if let tenancy { tx["$r"] = .object(JSONObject(["tenant": .string(tenancy.id)])) }
            // SERIALISED ONCE: these exact bytes are signed, sent, and hashed
            // for the entry's umids.
            let signature = try Signing.signPayload(try tx.canonicalString, privateKey: privateKey)
            let envelope = try Transactions.envelope(tx, sigs: [(identity, signature)]).canonicalString
            let receipt: LedgerReceipt
            do {
                if let tenancy {
                    // A tenancy write enters at the tenancy family's node.
                    receipt = try await submitAtEntryNode(ledgerNodes, label: tenancy.id, envelope: envelope)
                } else {
                    let (body, hadTransportFailure) = try await transport.submit(envelope)
                    receipt = try readLedgerResponse(body, hadTransportFailure: hadTransportFailure)
                }
            } catch let error as VarnirError {
                let message = error.message
                let exists = message.contains("Transaction Exists")
                if error.afterTransportFailure {
                    // ANY refusal after a node failed to answer: that node may
                    // have committed this create, and the refusal may be caused
                    // by it. Never re-sign, move wallet or adjust after one.
                    if terms.fixedExpireAt != nil {
                        if let hit = try await lookupFresh(error) {
                            return await finish(hit.id, hit.umid, hit.amount, hit.amount != terms.askedRaw)
                        }
                        // These exact bytes are on the ledger: their umid names the invoice.
                        if exists {
                            return try await invoiceOfEntry(wallet, terms, tx: tx, envelope: envelope, error, unknown)
                        }
                    }
                    throw unknown("The ledger said: " + message, error)
                }
                if exists {
                    // A clean "already on the ledger": these exact bytes were
                    // committed before, by the first call of this token. Never
                    // a plain refusal: with the token, find that invoice;
                    // without it, nothing can be matched.
                    guard terms.fixedExpireAt != nil else { throw unknown("The ledger said: " + message, error) }
                    if let hit = try await lookupFresh(error) {
                        return await finish(hit.id, hit.umid, hit.amount, hit.amount != terms.askedRaw)
                    }
                    return try await invoiceOfEntry(wallet, terms, tx: tx, envelope: envelope, error, unknown)
                }
                // The REFUSAL KIND is read from the message (anchored); the number
                // in it is never trusted: a single node named it.
                let taken = matches(amountTakenKind, message)
                if taken && terms.fixedExpireAt != nil, let hit = try await lookupFresh(error) {
                    // A clean clash on a retry may be our own lost commit.
                    return await finish(hit.id, hit.umid, hit.amount, hit.amount != terms.askedRaw)
                }
                if taken {
                    let free = try await localNextFree(wallet.id, terms, current: amountRaw, cause: error)
                    if terms.mode != .nextFree { throw withCause(amountTakenError(amountRaw, free), error) }
                    amountRaw = free
                    adjusted = true
                    state = nil
                    continue
                }
                if message.contains("INVOICE_WALLET_FULL") || message.contains("carries its tenancy's deposit fee")
                    || matches(walletRefusalPattern, message)
                {
                    return .tryNext(error)
                }
                if message.contains("this tenancy approves each invoice")
                    || message.contains("needs a live tenancy key's signature")
                {
                    throw withCause(
                        VarnirError(
                            code: .contractRejected,
                            message: "This identity belongs to a tenancy that does not allow member-signed invoices, "
                                + "so the ledger refused the invoice: ask the tenancy to allow member-signed "
                                + "invoices. The ledger said: " + message), error)
                }
                if message.contains("belongs to a tenancy") {
                    // The ledger read a membership this client did not: nothing about the tenancy's rule.
                    throw withCause(
                        VarnirError(
                            code: .contractRejected,
                            message: "The ledger counts this identity as a tenancy member, so it refused the invoice: "
                                + "try again. The ledger said: " + message), error)
                }
                if message.contains("own owner key") {
                    throw withCause(VarnirError(code: .notOwner, message: message), error)
                }
                if terms.fixedExpireAt == nil && error.code == .nodeUnreachable {
                    // Every node failed on submit and there is no retry token: the
                    // create MAY have landed, and "call again" in next-free mode
                    // would create a duplicate at the next amount.
                    throw unknown("Every ledger node failed to answer the submit: " + message, error)
                }
                throw error
            }
            guard !receipt.umid.isEmpty else {
                throw VarnirError(
                    code: .outcomeUnknown,
                    message: "The ledger accepted the invoice create but returned no transaction id to track it by. "
                        + "It may exist: look at the wallet's open invoices before trying again.")
            }
            return await finish(Invoices.id(ofUmid: receipt.umid), receipt.umid, amountRaw, adjusted)
        }
        throw VarnirError(
            code: .contractRejected,
            message: "the amount was still taken after \(invoiceCreateAttempts) tries: another invoice keeps filling "
                + "the free amounts on this wallet.")
    }

    /// `(hit, conflict)`: `hit` is this identity's open invoice on this wallet
    /// for this network and token with exactly this `expires` and an
    /// acceptable amount. EVERY open entry with that expiry is read and
    /// matched on kind, state, creator, wallet, network, token and expiry; the
    /// AMOUNT is not part of the match. An entry whose amount cannot be this
    /// request's is skipped; `conflict` names the first such one. An entry
    /// that cannot be read is an unknown outcome, never "not ours". Only a
    /// RETRY (a token) may call this.
    private func priorInvoice(_ state: JSONValue, walletId: String, _ terms: InvoiceTerms, preSign: Bool) async throws
        -> (hit: (id: String, umid: String?, amount: String)?, conflict: String?)
    {
        let prefix = Invoices.indexKey(network: terms.cfg.ledgerCode, token: terms.tokenKey, amount: "")
        var conflict: String?
        for entry in Invoices.openInvoices(of: state, now: invoiceClock())
        where entry.key.hasPrefix(prefix) && entry.expires == terms.expires {
            let read = try await invoiceRead([entry.invoiceId])[entry.invoiceId] ?? .failed("no result")
            guard let doc = read.doc else {
                throw VarnirError(
                    code: .outcomeUnknown,
                    message: "Invoice \(entry.invoiceId) on the wallet could not be read (\(read.why.isEmpty ? "not found" : read.why)), "
                        + "so whether it is this call's own earlier invoice is unknown."
                        + (preSign ? " Nothing was signed." : " Do not create it again."))
            }
            guard doc["kind"].stringValue == "varnir.invoice", doc["state"].stringValue == "open",
                doc["creator"].stringValue == identity, doc["wallet"].stringValue == walletId,
                doc["network"].stringValue == terms.cfg.ledgerCode,
                doc["token"].stringValue == Invoices.token(terms.tokenKey), doc["expires"].intValue == terms.expires,
                let amount = doc["amount"].stringValue, let got = BigUInt(amount), let asked = BigUInt(terms.askedRaw)
            else { continue }
            // An adjustment only ever goes UP (next free) and never happens in
            // refuse mode: another amount is another request that reused the token.
            if got != asked && !(terms.mode == .nextFree && got > asked) {
                if conflict == nil { conflict = "invoice \(entry.invoiceId), amount \(amount)" }
                continue
            }
            return ((entry.invoiceId, doc["umid"].stringValue, amount), conflict)
        }
        return (nil, conflict)
    }

    /// The invoice a "Transaction Exists" create made: the entry's umid
    /// (either build rule, from the exact bytes this call signed and sent),
    /// its invoice stream read with the agreed read. Ours and open: returned
    /// (and registered). Ours and paid, cancelled or expired:
    /// `ALREADY_SETTLED` with its id on `invoiceId` (a new invoice needs a new
    /// `fixedExpireAt`). Anything else (absent, unreadable, not ours):
    /// `OUTCOME_UNKNOWN`.
    private func invoiceOfEntry(
        _ wallet: InvoiceWalletView, _ terms: InvoiceTerms, tx: JSONObject, envelope: String, _ error: VarnirError,
        _ unknown: (String, Error) -> VarnirError
    ) async throws -> CreateOutcome {
        let umids = try Invoices.entryUmidCandidates(tx: tx, envelope: envelope)
        let ids = umids.map { Invoices.id(ofUmid: $0) }
        let reads = try await invoiceRead(ids)
        for (i, id) in ids.enumerated() {
            guard let doc = reads[id]?.doc, doc["kind"].stringValue == "varnir.invoice",
                doc["creator"].stringValue == identity, doc["wallet"].stringValue == wallet.id
            else { continue }
            let state = doc["state"].stringValue ?? ""
            if state == "open", let amount = doc["amount"].stringValue, firstMatch(#"^[0-9]{1,40}$"#, in: amount) != nil {
                return .done(
                    await finishInvoice(
                        id: id, umid: umids[i], wallet: wallet, terms, amountRaw: amount,
                        adjusted: amount != terms.askedRaw))
            }
            if ["paid", "cancelled", "expired"].contains(state) {
                var settled = withCause(
                    VarnirError(
                        code: .alreadySettled,
                        message: "This fixedExpireAt already made invoice \(id), which is \(state) now. The ledger "
                            + "refused the identical create again (Transaction Exists), so nothing new was committed. "
                            + "A new invoice for a new order needs a new fixedExpireAt."), error)
                settled.invoiceId = id
                throw settled
            }
        }
        throw unknown(
            "The ledger said the create exists (\(error.message)), but its invoice could not be read as this call's.",
            error)
    }

    /// The tenancy this identity's invoice belongs to, when it is a member
    /// (an unexpired `tm` record, as Varnir.Invoices memberRecordOf reads it),
    /// with the terms a member-signed invoice carries; nil for a hub invoice.
    /// Only a tenancy in membership signing whose CURRENT invoice fee rule has
    /// `memberSigned: true` takes one: any other is `VALIDATION` (the
    /// tenancy does not allow member-signed invoices). Read with the agreed invoice read; nothing is signed when
    /// it fails. TS `memberTenancy`.
    private func memberTenancy(_ cfg: Chain, tokenKey: String, expireAt: Int64) async throws -> InvoiceTenancy? {
        let own = try await invoiceRead([identity])[identity] ?? .failed("no result")
        let ownDoc: JSONValue
        switch own {
        case .doc(let doc): ownDoc = doc
        // The ledger refuses a create by an identity it does not hold anyway.
        case .absent: return nil
        case .failed(let why):
            throw VarnirError.unreachable(
                "This identity's own stream could not be read from the ledger nodes (\(why.isEmpty ? "no answer" : why)), "
                    + "so whether it belongs to a tenancy is unknown. Nothing was signed. Try again.")
        }
        let tm = ownDoc["tm"]
        let now = invoiceClock()
        // No membership lease (2026-11-30): any tm record is a membership; expires is not read.
        guard tm.isObject else { return nil }
        guard let tenantId = tm["m"].stringValue, TenantTag.isHex64(tenantId), tenantId.lowercased() == tenantId else {
            throw VarnirError.validation(
                "This identity belongs to a tenancy (an older membership record that does not name it), so the "
                    + "tenancy whose fees its invoice carries can't be found: no invoice can be created for it. "
                    + "Nothing was signed.")
        }
        let read = try await invoiceRead([tenantId])[tenantId] ?? .failed("no result")
        let master: JSONValue
        switch read {
        case .doc(let doc): master = doc
        case .absent(let why):
            throw VarnirError(
                code: .tenantReadFailed,
                message: "The tenancy \(tenantId) this identity belongs to is not on the ledger nodes (\(why)). Nothing "
                    + "was signed.")
        case .failed(let why):
            throw VarnirError.unreachable(
                "The tenancy \(tenantId) could not be read from the ledger nodes (\(why.isEmpty ? "no answer" : why)). "
                    + "Nothing was signed. Try again.")
        }
        guard master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == tenantId else {
            throw VarnirError(code: .tenantReadFailed, message: "\(tenantId) is not a tenancy stream. Nothing was signed.")
        }
        if master["parentId"].isString {
            throw VarnirError.validation(
                "This identity belongs to a sub-tenancy, which has no invoice fees yet (v1): no invoice can be created "
                    + "for it. Nothing was signed.")
        }
        if TenantTag.truthy(master["suspended"]) {
            throw VarnirError(
                code: .contractRejected,
                message: "This identity belongs to a suspended tenancy: its invoices are refused. Nothing was signed.")
        }
        let membership = try TenantTag.isMembershipSigning(master)
        let fc = master["feeConfig"]
        if !membership {
            throw VarnirError.validation(
                "This identity belongs to tenancy \(tenantId), which signs every transaction itself (signing "
                    + "mode 'live', not membership), so this tenancy does not allow member-signed invoices. Nothing "
                    + "was signed.")
        }
        guard fc.isObject, fc["invoiceFee"].isObject, fc["invoiceFee"]["memberSigned"] == .bool(true) else {
            throw VarnirError.validation(
                "This identity belongs to tenancy \(tenantId), and this tenancy does not allow member-signed "
                    + "invoices: ask the tenancy to allow them. Nothing was signed.")
        }
        // The ledger checks the lease at its own clock, at most at $expire.
        if let problem = TenantTag.membershipProblem(
            master, senderId: identity, senderState: ownDoc, at: max(now, expireAt))
        {
            throw problem
        }
        do {
            guard let version = fc["version"].intValue else {
                throw VarnirError.validation(
                    "this tenancy has set no invoice fee: its members cannot create invoices until it does")
            }
            let fees = try Invoices.termsFor(master: master, version: version, network: cfg.ledgerCode, token: tokenKey)
            let shardId = TenantTag.shardStreamId(tenantId, try TenantTag.shardIndexFor(identity, feeConfig: fc))
            return InvoiceTenancy(id: tenantId, version: version, shardId: shardId, fees: fees)
        } catch let error as VarnirError {
            throw VarnirError.validation("\(error.message). Nothing was signed.")
        }
    }

    /// The result for a committed invoice, with the display copy registered.
    private func finishInvoice(
        id: String, umid: String?, wallet: InvoiceWalletView, _ terms: InvoiceTerms, amountRaw: String, adjusted: Bool
    ) async -> Invoice {
        var base = apiBaseURL ?? ""
        while base.hasSuffix("/") { base.removeLast() }
        var invoice = Invoice(id: id, path: "/pay/\(id)", url: "\(base)/pay/\(id)", wallets: [wallet.wallet])
        invoice.address = wallet.address
        invoice.chain = terms.cfg.alias
        invoice.token = terms.tokenKey
        invoice.amount = (try? fromRaw(amountRaw, decimals: terms.decimals)) ?? amountRaw
        invoice.rawAmount = amountRaw
        invoice.amountAdjusted = adjusted
        invoice.walletId = wallet.id
        invoice.expiresAt = terms.expires
        invoice.umid = umid
        if let tenancy = terms.tenancy {
            invoice.tenant = InvoiceTenant(id: tenancy.id, shardId: tenancy.shardId, fees: tenancy.fees)
        }
        do {
            let shown = try await registerInvoice(
                id, name: terms.name, description: terms.description, reference: terms.reference,
                callbackURL: terms.callbackURL)
            if let path = shown["url"].nonEmptyString {
                invoice.path = path
                invoice.url = base + path
            }
        } catch {
            // The invoice exists and is payable. Throwing here would hide its id
            // and invite a second create, so it is returned unregistered.
            invoice.registered = false
            invoice.registrationError = (error as? VarnirError)?.message ?? "\(error)"
        }
        return invoice
    }

    /// The next free amount, computed HERE from a fresh agreed read of the
    /// wallet, never the number a node wrote. Accepted only if strictly above
    /// `current` and at most 50 above the asked amount; otherwise the clash is
    /// thrown WITHOUT a next amount.
    func localNextFree(_ walletId: String, _ terms: InvoiceTerms, current: String, cause: Error) async throws
        -> String
    {
        let fresh = try await invoiceRead([walletId])[walletId]?.doc
        let free = fresh.flatMap {
            Invoices.nextFreeAmount(
                wallet: $0, network: terms.cfg.ledgerCode, token: terms.tokenKey, amount: current, now: invoiceClock())
        }
        if let free, free.count > invoiceMaxAmountDigits { throw nextAmountTooLong(signed: true) }
        if let free, let f = BigUInt(free), let c = BigUInt(current), let a = BigUInt(terms.askedRaw), c < f,
            f <= a + BigUInt(invoiceNextFreeMaxSteps)
        {
            return free
        }
        throw withCause(
            VarnirError(
                code: .contractRejected,
                message: "This amount is taken on the wallet, but the next free amount could not be worked out from an "
                    + "agreed read of it (the ledger node's own figure is not followed). Nothing was adjusted; use "
                    + "another amount or wallet."), cause)
    }

    /// Saves the scanner's display copy of a ledger invoice this identity
    /// created: `POST /api/invoices` with `ledgerInvoiceId` (signed). The
    /// scanner reads the invoice from the ledger, proves `Varnir.Invoices`
    /// `create` made it, and keeps the name, description, reference and
    /// webhook URL beside it; amount, asset, wallet and expiry are the
    /// ledger's. Retried (8 x 1.5 s) while the scanner has not yet seen a
    /// just-created invoice. Safe to call again after a refusal (a reference
    /// already in use, a bad callback URL).
    @discardableResult
    public func registerInvoice(
        _ invoiceId: String, name: String, description: String? = nil, reference: String? = nil,
        callbackURL: String? = nil
    ) async throws -> JSONValue {
        var body = JSONObject([
            "owner": .string(identity), "ledgerInvoiceId": .string(invoiceId), "name": .string(name),
        ])
        if let description { body["description"] = .string(description) }
        if let reference { body["reference"] = .string(reference) }
        if let callbackURL { body["callbackUrl"] = .string(callbackURL) }
        let bodyText = try body.canonicalString
        var attempt = 0
        while true {
            do {
                // Re-signed on every attempt: the signature covers a timestamp.
                return try await apiSigned(
                    .post, "/api/invoices", routeTag: tagCreateInvoice, body: bodyText, action: "registerInvoice")
            } catch let error as VarnirError
                where attempt < invoiceRegisterRetries && matches(registerLagPattern, error.message)
            {
                attempt += 1
                try? await Task.sleep(nanoseconds: UInt64(invoiceRegisterRetryDelay * 1e9))
            }
        }
    }

    /// Cancels an open ledger invoice this identity created (`Varnir.Invoices`
    /// `cancel`).
    ///
    /// Reads the invoice from the ledger nodes (agreed read) for its wallet,
    /// builds and signs the `cancel` and sends it; the amount is free again at
    /// once. A refusal that follows a node that timed out re-reads the invoice:
    /// cancelled by us is done, paid or expired is `ALREADY_SETTLED`, anything
    /// else `OUTCOME_UNKNOWN`. Nothing is sent to the scanner: its row follows
    /// the ledger's `invoice-cancelled` event. Throws `NOT_FOUND` (the nodes
    /// agree there is no such invoice), `NODE_UNREACHABLE` (it could not be
    /// read), `NOT_OWNER` (another identity made it) or `ALREADY_SETTLED`.
    public func cancelInvoice(_ invoiceId: String, fixedExpireAt: Int64? = nil) async throws -> InvoiceCancel {
        let contract = try invoicesContractId("cancelInvoice")
        guard TenantTag.isHex64(invoiceId) else {
            throw VarnirError.validation("cancelInvoice: the invoice id is 64 hex characters.")
        }
        try requireInvoiceQuorum("cancelInvoice")
        let read = try await invoiceRead([invoiceId])[invoiceId] ?? .failed("no result")
        let doc: JSONValue
        switch read {
        case .doc(let found): doc = found
        case .absent(let why):
            throw VarnirError(code: .notFound, message: "invoice \(invoiceId) is not on the ledger (\(why)).")
        case .failed(let why):
            // A failed read is never "not found": the invoice may be open and payable.
            throw VarnirError.unreachable(
                "invoice \(invoiceId) could not be read from the ledger nodes (\(why)). Nothing was signed. Try again.")
        }
        guard doc["kind"].stringValue == "varnir.invoice" else {
            throw VarnirError(code: .notFound, message: "\(invoiceId) is not an invoice.")
        }
        guard doc["creator"].stringValue == identity else {
            throw VarnirError(code: .notOwner, message: "only the identity that created an invoice may cancel it.")
        }
        guard doc["state"].stringValue == "open" else {
            throw VarnirError(
                code: .alreadySettled, message: "this invoice is \(doc["state"].stringValue ?? "not open"), not open.")
        }
        guard let wallet = doc["wallet"].stringValue, TenantTag.isHex64(wallet) else {
            throw VarnirError(code: .notFound, message: "the invoice names no wallet.")
        }
        let tx = Transactions.invoiceCancel(
            creator: identity, invoice: invoiceId, wallet: wallet, contract: contract, namespace: namespace,
            expire: fixedExpireAt ?? expire())
        do {
            let receipt = try await submit(tx, sigKey: identity)
            return InvoiceCancel(id: invoiceId, umid: receipt.umid.isEmpty ? nil : receipt.umid)
        } catch let error as VarnirError where error.afterTransportFailure {
            let fresh = try await invoiceRead([invoiceId])[invoiceId]?.doc
            let state = fresh?["state"].stringValue
            if state == "cancelled" && fresh?["creator"].stringValue == identity {
                return InvoiceCancel(id: invoiceId, umid: fresh?["closedUmid"].stringValue)
            }
            if let state, ["paid", "expired", "cancelled"].contains(state) {
                throw withCause(
                    VarnirError(code: .alreadySettled, message: "this invoice is \(state), not open."), error)
            }
            throw withCause(
                VarnirError(
                    code: .outcomeUnknown,
                    message: "A cancel may have committed: a node did not answer and the next refused it. Read the "
                        + "invoice before trying again. The ledger said: " + error.message), error)
        }
    }

    /// Pays an open ledger invoice, hub or tenancy, from this identity's balance (`Varnir.CryptoTransfer`
    /// `payinvoice`): one transaction, no L1 transfer. Everything signed is read from agreed ledger nodes first, and the
    /// payment is refused before signing when it cannot be made: `NOT_FOUND`, `ALREADY_SETTLED` (not open, expired, or the
    /// merchant's wallet no longer lists it), `VALIDATION` (own invoice, a held payment already reserves it),
    /// `INSUFFICIENT_BALANCE` (below the amount, plus the payer's own tenancy fee when tagged; a payment is never split
    /// with L1).
    ///
    /// A tenancy invoice names its creator's shard (`$o.invoiceTenant`, worked out as the ledger proves it), and is
    /// refused with the retryable `NODE_UNREACHABLE` when that shard cannot be worked out now or the tenancy cannot price
    /// the payment (its fee config copy unusable, or no `invoice.service` credit price): the ledger would refuse it too.
    ///
    /// A tenancy MEMBER always pays tagged (decisions 2026-11-29 Q1, Q2): automatically for a member of the invoice's own
    /// tenancy, otherwise only with `tenant` naming its tenancy (`VALIDATION` without it). A tenancy that signs every
    /// transfer itself (signing live) is `TENANT_NEEDS_GATEWAY` (Q5); a revoked membership of a named tenancy is
    /// `TENANT_NOT_MEMBER` (no membership lease). A payment that names a tenancy and would need a co-signer's or
    /// the treasury's approval, or a tagged one from a key with a spending policy, is `VALIDATION` (Q4), except (M-B) a
    /// member's TAGGED payment once tag-free tenancy fees are on (`readTagFreeFeesOn`, read fresh just before signing; any
    /// failure reads OFF): the ledger then enforces the policy, and one that needs approval is raised as a proposal with
    /// the payer's tenancy fee held in escrow (`proposal.tenantFee`; `confirmTransfer` confirms it). An untagged payment
    /// of a tenancy invoice that needs approval is refused either way. `asMember: .refuse`
    /// is for a surface that cannot name a tenancy or show a member's fee: a member is refused before signing.
    ///
    /// A lost reply re-reads the invoice: paid by this identity is `ALREADY_SETTLED`, anything else `OUTCOME_UNKNOWN`.
    /// The ledger switch `payInvoice.enabled` is off for now, so the ledger refuses. A first payment to this merchant is
    /// held 24 hours (`held`, `holdId`, `holdUntil`; `cancelHeldTransfer` returns it); over a co-sign or treasury
    /// threshold on an untagged hub payment nothing moves and `proposal` is set. `send()` never routes here. Not yet
    /// proven live.
    public func payInvoice(
        _ invoiceId: String, fixedExpireAt: Int64? = nil, tenant: TransferTenant? = nil,
        asMember: PayInvoiceMemberMode = .allow
    ) async throws -> InvoicePayment {
        let contract = try requireContract(transferContract, "transferContract", "payInvoice")
        guard TenantTag.isHex64(invoiceId) else {
            throw VarnirError.validation("payInvoice: the invoice id is 64 hex characters.")
        }
        if let tenant, !TenantTag.isHex64(tenant.id) {
            throw VarnirError.validation("payInvoice: tenant.id is the tenancy master's 64-hex stream id.")
        }
        try requireInvoiceQuorum("payInvoice")
        let reads = try await invoiceRead([invoiceId, identity])
        let read = reads[invoiceId] ?? .failed("no result")
        let doc: JSONValue
        switch read {
        case .doc(let found): doc = found
        case .absent(let why):
            throw VarnirError(code: .notFound, message: "invoice \(invoiceId) is not on the ledger (\(why)).")
        case .failed(let why):
            throw VarnirError.unreachable(
                "invoice \(invoiceId) could not be read from the ledger nodes (\(why)). Nothing was signed. Try again.")
        }
        let now = nowMs()
        let fields: Invoices.PayInvoiceFields
        switch Invoices.payInvoiceDocProblem(invoiceId: invoiceId, payer: identity, doc: doc, now: now, tenancy: true) {
        case .failure(let refusal): throw refusal
        case .success(let ok): fields = ok
        }
        let payerDoc = reads[identity]?.doc
        // The wallet's index must list this invoice, unreserved: otherwise the ledger refuses.
        let walletDoc = try await invoiceRead([fields.wallet])[fields.wallet]?.doc
        if let refusal = Invoices.payInvoiceFundsProblem(
            invoiceId: invoiceId, fields: fields, walletDoc: walletDoc, payerDoc: payerDoc)
        {
            throw refusal
        }
        let expireAt = fixedExpireAt ?? expire()

        // The payer's tenancy (Q1, Q2): a member always pays tagged. `at`: the latest the payment can reach the ledger.
        let at = max(now, expireAt)
        if asMember == .refuse, let here = PayInvoiceTenancy.memberHereProblem(payerDoc: payerDoc, at: at) { throw here }
        var who = PayInvoiceTenancy.payerTenancy(invoice: doc, payer: identity, payerDoc: payerDoc, at: at, named: tenant?.id)
        if let lookup = who.lookup {
            let r = try await invoiceRead([lookup])[lookup] ?? .failed("no result")
            if case .failed(let why) = r {
                throw VarnirError.unreachable(
                    "The tenancy \(lookup) this identity's membership record names could not be read from the ledger nodes (\(why.isEmpty ? "no answer" : why)). Nothing was signed. Try again."
                )
            }
            who = PayInvoiceTenancy.payerTenancy(
                invoice: doc, payer: identity, payerDoc: payerDoc, at: at, named: tenant?.id, recordMasterRead: true,
                recordMaster: r.doc)
        }
        if let error = who.error { throw error }

        var member: (tenantId: String, master: JSONValue, parent: JSONValue?)?
        if let memberTenant = who.tenantId {
            let master = try await tenancyMaster(memberTenant)
            let tm = payerDoc?["tm"] ?? .null
            let revokedBefore = TenantTag.safeInteger(master["revokedBefore"]) ?? 0
            // A member of the invoice's own tenancy whose record that tenancy has revoked is no member: it pays untagged.
            // A named tenancy is checked in full when the payment is built (TENANT_NOT_MEMBER).
            if who.named || (tm.isObject && (TenantTag.safeInteger(tm["issued"]).map { $0 > revokedBefore } ?? false)) {
                if TenantTag.truthy(master["suspended"]) {
                    throw VarnirError(code: .contractRejected, message: PayInvoiceTenancy.suspendedMessage(memberTenant))
                }
                let membership: Bool
                do {
                    membership = try TenantTag.isMembershipSigning(master)
                } catch let error as VarnirError {
                    throw VarnirError.validation("\(error.message). Nothing was signed.")
                }
                if !membership {
                    throw VarnirError(
                        code: .tenantNeedsGateway,
                        message: "This identity belongs to tenancy \(memberTenant), which signs every transfer itself (signing live): a tagged invoice payment needs that tenancy's own signature, and its gateway cannot pay invoices, so this invoice cannot be paid from the balance. Pay its address on L1. Nothing was signed."
                    )
                }
                var parent: JSONValue?
                if let parentId = master["parentId"].stringValue { parent = try await tenancyMaster(parentId) }
                member = (memberTenant, master, parent)
            }
        }

        // The invoice's tenancy: the creator's shard, and whether the ledger can price the payment now.
        var invoiceTenant: String?
        var invoiceFamily: String?
        let tenancyInvoice = fields.kind == "tenancy"
        if tenancyInvoice, let invoiceTenantId = fields.tenantId {
            let shard = try await invoiceShard(invoiceTenantId, creator: fields.creator)
            if let why = PayInvoiceTenancy.invoiceUnpriceable(shard.state, tenantId: invoiceTenantId, nowMs: at) {
                throw VarnirError.unreachable(
                    "The invoice's tenancy cannot price this payment now (\(why)): the ledger would refuse it, and a ledger payment cannot wait. Retry after the tenancy's next sync, or pay the invoice's address on L1. Nothing was signed."
                )
            }
            invoiceTenant = shard.id
            // A tenancy's family root enters it: a sub-tenancy's copy names its parent.
            if let parentId = shard.state["copy"]["parentId"].stringValue, TenantTag.isHex64(parentId) {
                invoiceFamily = parentId
            } else {
                invoiceFamily = invoiceTenantId
            }
        }

        // Q4: a payment that names a tenancy is never raised for approval.
        if member != nil || tenancyInvoice {
            let key: PayInvoiceTenancy.PayKey?
            do {
                let own = try await ownLedgerKey()
                key = own.map { PayInvoiceTenancy.PayKey(stake: $0.stake, hash: Primitives.sha256Hex($0.publicKey), policy: $0.policy) }
            } catch let error as VarnirError {
                throw withCause(
                    VarnirError.unreachable(
                        "This key's authority on the identity could not be read, so whether the payment needs approval is unknown. Nothing was signed. Try again."
                    ), error)
            }
            let give = Leg(network: fields.network, token: fields.token, amount: fields.amount)
            var approval = PayInvoiceTenancy.approvalProblem(
                payerDoc: payerDoc, key: key, give: give, tagged: member != nil, tenancyInvoice: tenancyInvoice)
            // M-B: a member's tagged payment the switch-off rule refuses is checked again once the switch reads on (fresh,
            // just before signing; any failure reads off and keeps the refusal). The owner key's direct payment is never
            // refused here, so it never reads the switch.
            if approval != nil, member != nil, key != nil, await readTagFreeFeesOn(fresh: true) {
                approval = PayInvoiceTenancy.approvalProblem(
                    payerDoc: payerDoc, key: key, give: give, tagged: true, tenancyInvoice: tenancyInvoice, tagFreeOn: true)
            }
            if let approval { throw approval }
        }

        let tx: JSONObject
        var payerFee = "0"
        var payerShard: String?
        var entryLabel = invoiceFamily
        if let member {
            let built = try PayInvoiceTenancy.buildMemberPayInvoice(
                contract: contract, namespace: namespace, payer: identity, invoice: invoiceId, wallet: fields.wallet,
                creator: fields.creator, network: fields.network, token: fields.token, amount: fields.amount,
                invoiceTenant: invoiceTenant, tenantId: member.tenantId, master: member.master, parent: member.parent,
                payerState: payerDoc ?? .null, expireAt: expireAt, now: now)
            tx = built.tx
            payerFee = built.quote.fee
            payerShard = built.shardId
            // Routed by the payer's tenancy family: the tag writes its shard (the invoice's shard may be another family's).
            entryLabel = built.entryLabel
            if let feesProblem = Invoices.payInvoiceFundsProblem(
                invoiceId: invoiceId, fields: fields, walletDoc: walletDoc, payerDoc: payerDoc, payerFee: payerFee)
            {
                throw feesProblem
            }
        } else {
            tx = Transactions.payInvoice(
                payer: identity, invoice: invoiceId, wallet: fields.wallet, creator: fields.creator, network: fields.network,
                token: fields.token, amount: fields.amount, contract: contract, namespace: namespace, expire: expireAt,
                invoiceTenant: invoiceTenant)
        }
        let serviceFee = tenancyInvoice ? PayInvoiceTenancy.serviceFee(fees: fields.fees, amount: fields.amount) : "0"
        let receipt: LedgerReceipt
        do {
            if let entryLabel {
                let signature = try Signing.signPayload(tx.canonicalString, privateKey: privateKey)
                let envelope = try Transactions.envelope(tx, sigs: [(identity, signature)]).canonicalString
                receipt = try await submitAtEntryNode(ledgerNodes, label: entryLabel, envelope: envelope)
            } else {
                receipt = try await submit(tx, sigKey: identity)
            }
        } catch let error as VarnirError where error.afterTransportFailure {
            let fresh = try await invoiceRead([invoiceId])[invoiceId]?.doc
            if fresh?["state"].stringValue == "paid" && fresh?["paidBy"].stringValue == identity {
                throw withCause(VarnirError(code: .alreadySettled, message: "this invoice was paid by this identity."), error)
            }
            throw withCause(
                VarnirError(
                    code: .outcomeUnknown,
                    message: "A payment may have committed: a node did not answer and the next refused it. Read the "
                        + "invoice before paying again. The ledger said: " + error.message), error)
        }
        if receipt.umid.isEmpty {
            throw VarnirError(
                code: .outcomeUnknown, message: "The ledger accepted the payment but returned no transaction id to track it by.")
        }
        let sent = try await finishTransfer(receipt, kind: .l2)
        return InvoicePayment(
            invoiceId: invoiceId, umid: receipt.umid, hold: sent.hold, proposal: sent.proposal, serviceFee: serviceFee,
            payerFee: payerFee, invoiceShardId: invoiceTenant, payerShardId: payerShard)
    }

    /// The `$o.invoiceTenant` a confirm of a `payinvoice` proposal must name (Varnir.CryptoTransfer re-runs every invoice
    /// check at the confirm): the invoice creator's shard of its tenancy, worked out now from the agreed read, as
    /// `payInvoice` works it out; nil for a hub invoice, and for a malformed tenancy one. The proposal does not record it:
    /// a reshard since the raise moves it. Nothing is signed; a read that fails is the retryable `NODE_UNREACHABLE`.
    func confirmInvoiceTenant(_ invoiceId: String?) async throws -> String? {
        guard let invoiceId, TenantTag.isHex64(invoiceId) else {
            throw VarnirError.validation("confirmTransfer: the proposal records no valid invoice id.")
        }
        try requireInvoiceQuorum("confirmTransfer")
        let doc: JSONValue
        switch try await invoiceRead([invoiceId])[invoiceId] ?? .failed("no result") {
        case .doc(let found): doc = found
        case .absent(let why):
            throw VarnirError(code: .notFound, message: "invoice \(invoiceId) is not on the ledger (\(why)). Nothing was signed.")
        case .failed(let why):
            throw VarnirError.unreachable(
                "invoice \(invoiceId) could not be read from the ledger nodes (\(why.isEmpty ? "no answer" : why)). Nothing was signed. Try again."
            )
        }
        guard PayInvoiceTenancy.invoiceTenancyOf(doc) == "tenancy", let tenantId = doc["tenantId"].stringValue else { return nil }
        guard let creator = doc["creator"].stringValue, TenantTag.isHex64(creator) else {
            throw VarnirError.validation("the invoice names no creator. Nothing was signed.")
        }
        return try await invoiceShard(tenantId, creator: creator).id
    }

    /// A tenancy master read with the agreed invoice read; nothing is signed when it fails.
    private func tenancyMaster(_ tenantId: String) async throws -> JSONValue {
        let read = try await invoiceRead([tenantId])[tenantId] ?? .failed("no result")
        let master: JSONValue
        switch read {
        case .doc(let doc): master = doc
        case .absent(let why):
            throw VarnirError(
                code: .tenantReadFailed, message: "The tenancy \(tenantId) is not on the ledger nodes (\(why)). Nothing was signed.")
        case .failed(let why):
            throw VarnirError.unreachable(
                "The tenancy \(tenantId) could not be read from the ledger nodes (\(why.isEmpty ? "no answer" : why)). Nothing was signed. Try again."
            )
        }
        guard master["kind"].stringValue == "varnir.tenant", master["tenantId"].stringValue == tenantId else {
            throw VarnirError(code: .tenantReadFailed, message: "\(tenantId) is not a tenancy stream. Nothing was signed.")
        }
        return master
    }

    /// The invoice creator's shard of `tenantId` (`PayInvoiceTenancy.invoiceCreatorShard` over agreed reads). A stream no
    /// agreeing nodes could read, or shard copies that do not settle on one shard (a reshard in flight), is the retryable
    /// `NODE_UNREACHABLE`.
    private func invoiceShard(_ tenantId: String, creator: String) async throws -> (id: String, state: JSONValue) {
        let unreadable = UnreadableBox()
        do {
            return try await PayInvoiceTenancy.invoiceCreatorShard(tenantId: tenantId, creator: creator) { id in
                let r = try await self.invoiceRead([id])[id] ?? .failed("no result")
                if case .failed(let why) = r { await unreadable.set(why.isEmpty ? "no answer" : why) }
                return r.doc
            }
        } catch {
            let why: String
            if let text = await unreadable.value {
                why = "a stream could not be read from the ledger nodes: \(text)"
            } else if let plain = error as? PayInvoiceTenancy.Failure {
                why = plain.message
            } else if let known = error as? VarnirError {
                why = known.message
            } else {
                why = "\(error)"
            }
            throw VarnirError.unreachable(
                "The invoice's tenancy shard for its creator could not be worked out (\(why)), so the payment cannot name it. Nothing was signed. Retry later, or pay the invoice's address on L1."
            )
        }
    }

    // MARK: - Helpers

    private func invoicesContractId(_ action: String) throws -> String {
        guard let contract = invoicesContract, !contract.isEmpty else {
            throw VarnirError.validation(
                "Invoices are not on the ledger on this network (\(action): this client has no invoicesContract). "
                    + "Set VarnirClient.Options.invoicesContract to the Varnir.Invoices id when the scanner has it "
                    + "switched on, or use createScannerInvoice() where it has not.")
        }
        return contract
    }

    /// The agreeing nodes an invoice read needs: the client's own
    /// `nodeReadQuorum` when the configured invoices contract is the testnet's
    /// or `allowSingleNodeInvoiceReads` is set, else at least 2. An explicit
    /// signal, never a guess from names or hosts.
    func invoiceQuorum() -> Int {
        if invoicesContract == testnetInvoicesContract || allowSingleNodeInvoiceReads { return nodeReadQuorum }
        return max(nodeReadQuorum, 2)
    }

    /// Refuses up front when too few ledger nodes are configured for the
    /// agreement the reads need.
    private func requireInvoiceQuorum(_ action: String) throws {
        if ledgerNodes.isEmpty {
            throw VarnirError.validation(
                "\(action) reads the wallet and the token registry straight from the ledger nodes, and this client "
                    + "has no ledger nodes - set VarnirClient.Options.ledgerNodes")
        }
        let need = invoiceQuorum()
        if ledgerNodes.count < need {
            throw VarnirError.validation(
                "\(action): give at least \(need) ledger nodes (invoice reads need \(need) agreeing nodes unless the "
                    + "invoices contract is the testnet's; allowSingleNodeInvoiceReads is only for a private dev/test "
                    + "ledger). Got \(ledgerNodes.count).")
        }
    }

    /// The ledger read behind the pay-to address, the amount recompute, the
    /// token registry and the retry lookups: `invoiceQuorum()` agreeing nodes,
    /// and the gateway fallback is NEVER used here (a gateway must not be able
    /// to name the address a customer pays or the decimals an amount is
    /// signed at).
    func invoiceRead(_ ids: [String]) async throws -> [String: InvoiceRead] {
        var out: [String: InvoiceRead] = [:]
        // An id a node read cannot carry (a hostile index entry) is unreadable, never "absent".
        let readable = ids.filter { !$0.isEmpty && !$0.contains(":") }
        for id in ids where !readable.contains(id) { out[id] = .failed("not a stream id") }
        if readable.isEmpty { return out }
        let quorum = invoiceQuorum()
        let reads: [String: NodeReadResult]
        if let invoiceNodeReadOverride {
            reads = try await invoiceNodeReadOverride(readable)
        } else {
            reads = try await NodeReader.read(
                transport: transport, nodes: ledgerNodes, ids: readable, quorum: quorum, timeout: nodeReadTimeout)
        }
        for id in readable {
            switch reads[id] ?? .failed(reason: "no result") {
            case .agreed(let doc?): out[id] = .doc(doc)
            case .agreed(nil): out[id] = .absent("not found on \(quorum) agreeing nodes")
            case .failed(let reason): out[id] = .failed(reason)
            }
        }
        return out
    }

    static func invoiceExpiry(now: Int64, base: Int64, expiresAt: Int64?, expiresIn: Int64?, allowPast: Bool) throws
        -> Int64
    {
        if expiresAt != nil && expiresIn != nil {
            throw VarnirError.validation("Give either expiresAt or expiresIn, not both.")
        }
        let maxMs: Int64 = 90 * 24 * 60 * 60 * 1000
        var expires: Int64
        if let expiresAt {
            expires = expiresAt
        } else if let expiresIn {
            let (ms, o1) = expiresIn.multipliedReportingOverflow(by: 1000)
            let (sum, o2) = base.addingReportingOverflow(ms)
            if o1 || o2 { throw VarnirError.validation("An invoice may stay open at most 90 days on any ledger (30 by default).") }
            expires = sum
        } else {
            expires = base + Invoices.defaultTTLMs
        }
        // (allowPast: a lookup-only retry token is in the past, and so may be the
        // expiry derived from it; only an expiry at or before the epoch is refused.)
        if expires <= (allowPast ? 0 : now) {
            throw VarnirError.validation("The invoice's expiry must be a time (ms) after now.")
        }
        if expires > now + maxMs {
            throw VarnirError.validation("An invoice may stay open at most 90 days on any ledger (30 by default).")
        }
        return expires
    }

    /// `(token key, decimals)` for `currency`: native, an address or a symbol.
    ///
    /// A token's address and decimals are SIGNED into the invoice, so they come
    /// from the token registry stream read through the agreed invoice read,
    /// never a gateway. Unreadable is a retryable `NODE_UNREACHABLE`; an agreed
    /// absence `VALIDATION`; a disabled token is refused; a symbol matching
    /// several enabled tokens is ambiguous; decimals must be 0 to 36.
    func invoiceAsset(_ cfg: Chain, _ currency: String) async throws -> (String, Int, String) {
        var text = currency.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = "native" }
        if ["native", "#native"].contains(text.lowercased()) {
            return (nativeTokenKey, cfg.nativeDecimals, cfg.nativeSymbol)
        }
        // A Tron base58 address decodes to the registry's hex form only on a Tron
        // chain; anywhere else it is refused, before the registry is read.
        var wanted: String?
        if matches(tokenAddressPattern, text) { wanted = try registryTokenKey(network: cfg.ledgerCode, token: text) }
        let stream = try requireTokenRegistry("createInvoice")
        let read = try await invoiceRead([stream])[stream] ?? .failed("no result")
        let doc: JSONValue
        switch read {
        case .doc(let found): doc = found
        case .absent(let why):
            throw VarnirError.validation(
                "The token registry stream is absent on the agreeing ledger nodes (\(why)): no token can be invoiced "
                    + "on this network. Nothing was signed.")
        case .failed(let why):
            throw VarnirError.unreachable(
                "The token registry could not be read from the ledger nodes (\(why)), so the token's address and "
                    + "decimals cannot be confirmed. Nothing was signed. Try again.")
        }
        guard let networks = doc["tokens"].objectValue else {
            throw VarnirError.unreachable(
                "The token registry the ledger nodes returned holds no tokens, so the token's address and decimals "
                    + "cannot be confirmed. Nothing was signed. Try again.")
        }
        var found: [(address: String, meta: JSONValue)] = []
        for (network, entries) in networks.entries where network.lowercased() == cfg.ledgerCode.lowercased() {
            for (address, meta) in entries.objectValue?.entries ?? [] where meta.isObject {
                let hit =
                    wanted.map { normaliseTokenAddress(address) == $0 }
                    ?? ((meta["symbol"].stringValue ?? "").lowercased() == text.lowercased())
                if hit { found.append((address, meta)) }
            }
        }
        // Absent `enabled` means enabled: entries written before the field existed are live.
        let live = found.filter { $0.meta["enabled"] != .bool(false) }
        guard let token = live.first else {
            throw VarnirError.validation(
                "\(currency) is \(found.isEmpty ? "not in" : "disabled in") the token registry for \(cfg.alias)"
                    + (found.isEmpty
                        ? ", so its decimals are unknown and an amount cannot be scaled safely."
                        : ", so it cannot be invoiced.") + " See listTokens().")
        }
        if live.count != 1 {
            throw VarnirError.validation(
                "\"\(currency)\" is ambiguous on \(cfg.alias) (\(live.count) registry entries): give its address "
                    + "(listTokens() shows them).")
        }
        guard case .integer(let decimals) = token.meta["decimals"], (0...36).contains(decimals) else {
            throw VarnirError.validation(
                "\(currency) has no valid decimals (0 to 36) in the token registry for \(cfg.alias), so an amount "
                    + "cannot be scaled safely.")
        }
        return (token.address, Int(decimals), token.meta["symbol"].stringValue ?? token.address)
    }

    /// A wallet named by id, read from the ledger: it must be this identity's.
    /// Only an absence the read nodes agree on is `NOT_FOUND`; a read that
    /// failed is `OUTCOME_UNKNOWN` with the retry token (a caller must not take
    /// it for "nothing was committed") and a retryable `NODE_UNREACHABLE`
    /// without.
    private func invoiceWalletFromLedger(_ walletId: String, hasToken: Bool) async throws -> InvoiceWalletView {
        guard TenantTag.isHex64(walletId) else {
            throw VarnirError.validation("walletId is the wallet's 64-hex stream id.")
        }
        let read = try await invoiceRead([walletId])[walletId] ?? .failed("no result")
        let doc: JSONValue
        switch read {
        case .doc(let found): doc = found
        case .absent(let why):
            throw VarnirError(code: .notFound, message: "wallet \(walletId) is not on the ledger (\(why)).")
        case .failed(let why):
            throw VarnirError(
                code: hasToken ? .outcomeUnknown : .nodeUnreachable,
                message: "wallet \(walletId) could not be read from the ledger nodes (\(why)): this says nothing "
                    + "about whether an earlier create committed. Nothing was signed. Try again.")
        }
        guard doc["owner"].stringValue == identity else {
            throw VarnirError(code: .notOwner, message: "an invoice is paid to a wallet its creator owns.")
        }
        guard let network = doc["network"].stringValue, let address = doc["address"].nonEmptyString else {
            throw VarnirError.validation("\(walletId) is not a wallet.")
        }
        let config = Networks.chainConfig(network)
        let wallet = Wallet(
            id: walletId, address: address, chain: config?.alias ?? network, symbol: config?.nativeSymbol ?? "",
            keyMethod: doc["keyMethod"].nonEmptyString ?? "standard")
        return InvoiceWalletView(
            id: walletId, address: address, state: doc, wallet: wallet, problem: nil, unreadable: false)
    }

    /// A listed or claimed wallet bound to its LEDGER state. The pay-to
    /// address and the wallet fields come from the agreed ledger document,
    /// never from the gateway's listing or claim answer. A wallet this call
    /// has just claimed is read again with backoff until the ledger shows
    /// this identity as its owner (AssignOwner returns before every node
    /// applied it); after the budget it is an `OUTCOME_UNKNOWN` that names the wallet.
    private func invoiceWalletView(_ wallet: Wallet, _ cfg: Chain, claimed: Bool = false, signedBefore: Bool = false)
        async throws
        -> InvoiceWalletView
    {
        var read = try await invoiceRead([wallet.id])[wallet.id] ?? .failed("no result")
        var doc = read.doc
        if claimed {
            for delay in createdStreamRetryDelays {
                // No owner yet is lag, not a lie. A different owner, or another
                // address than the claim's, is not retried.
                guard doc == nil || doc?["owner"].nonEmptyString == nil else { break }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                read = try await invoiceRead([wallet.id])[wallet.id] ?? .failed("no result")
                doc = read.doc
            }
            guard let seen = doc, seen["owner"].nonEmptyString != nil else {
                throw VarnirError(
                    code: .outcomeUnknown,
                    message: "The wallet this call claimed (\(wallet.id)) is not yet visible as yours on the ledger "
                        + "nodes. " + signedNote(signedBefore) + " Retry with walletId set to it: never claim again.")
            }
            if seen["address"].stringValue != wallet.address {
                throw VarnirError(
                    code: .contractRejected,
                    message: "The wallet this call claimed (\(wallet.id)) has another address on the ledger than the "
                        + "claim answer named, so it is not signed for. " + signedNote(signedBefore))
            }
        }
        var view = InvoiceWalletView(
            id: wallet.id, address: nil, state: doc, wallet: wallet, problem: nil, unreadable: false)
        guard let doc else {
            if case .absent = read {
                view.problem = "the ledger nodes agree it does not exist"
            } else {
                view.problem = "its ledger state could not be read (\(read.why)), so its pay-to address is unverified"
                view.unreadable = true
            }
            return view
        }
        if doc["owner"].stringValue != identity {
            view.problem = "the ledger does not show this identity as its owner"
        } else if doc["address"].nonEmptyString == nil {
            view.problem = "the ledger state has no address"
        } else if Networks.chainConfig(doc["network"].stringValue ?? "")?.alias != cfg.alias {
            view.problem = "the ledger shows it on \"\(doc["network"].stringValue ?? "")\", not \(cfg.alias)"
        } else if doc["address"].stringValue != wallet.address {
            // The gateway's listing and the ledger disagree about this id's
            // address: never sign for it.
            view.problem = "the ledger's address differs from the gateway's listing"
        } else {
            let address = doc["address"].stringValue ?? ""
            view.address = address
            view.wallet = Wallet(
                id: wallet.id, address: address, chain: cfg.alias, symbol: cfg.nativeSymbol,
                keyMethod: doc["keyMethod"].nonEmptyString ?? wallet.keyMethod)
        }
        if claimed, let problem = view.problem {
            throw VarnirError(
                code: .contractRejected,
                message: "The wallet this call claimed (\(wallet.id)) cannot be signed for: \(problem). " + signedNote(signedBefore))
        }
        return view
    }

    /// Why Varnir.Invoices would refuse this wallet state (the cheap checks, as
    /// its walletRefusal: a field counts when it is PRESENT, null included),
    /// else nil. `tenantId`: the creator's tenancy on a member-signed
    /// invoice, whose own deposit fee rule does not stop the wallet.
    static func invoiceWalletProblem(_ state: JSONValue?, tenantId: String? = nil) -> String? {
        guard let state, let fields = state.objectValue else { return nil }
        if fields.contains("role") && state["role"].stringValue != "deposit" { return "it is not a deposit wallet" }
        if fields.contains("type") { return "it is not a wallet" }
        if fields.contains("utxoBook")
            || ["btc", "btc-testnet4", "btc-signet", "btc-regtest"].contains(
                (state["network"].stringValue ?? "").lowercased())
        {
            return "Bitcoin invoices are not paid on the ledger yet"
        }
        let refusals: [(String, String)] = [
            ("signed", "it is a signing record"), ("btc", "it is a signing record"), ("sender", "it is a signing record"),
            ("umidActual", "it is a signing record"), ("preSignedStream", "it is a signing record"),
            ("replacedBy", "it was replaced: use its replacement"), ("retired", "it is retired"),
            ("mpcFrozen", "it is frozen"), ("mpcPurged", "it is purged"),
        ]
        for (field, why) in refusals where fields.contains(field) { return why }
        if fields.contains("mpcProtocol") && !fields.contains("mpcCanary")
            && !(state["diffConfirmed"].isObject && truthy(state["diffConfirmed"]["sig"]))
        {
            return "the Advanced wallet has no canary signature or signed proof yet"
        }
        if !state["depositFeeRule"].isNull {
            if let tenantId, state["depositFeeRule"].isObject, state["depositFeeRule"]["tenantId"].stringValue == tenantId {
                return nil
            }
            return "it carries a tenancy's deposit fee, so only that tenancy's gateway can invoice on it"
        }
        return nil
    }
}

/// The last "could not read" reason an agreed read gave while a shard was being worked out.
private actor UnreadableBox {
    private(set) var value: String?
    func set(_ text: String) { value = text }
}

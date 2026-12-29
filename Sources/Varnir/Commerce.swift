import Foundation

/// The route tags, verbatim as scanner-web's own constants spell them. Note
/// `:id` rather than the identity: the tag names the ROUTE, not the request.
let tagCreateInvoice = "POST /api/invoices"
let tagListInvoices = "GET /api/users/:id/invoices"
let tagGetWebhook = "GET /api/users/:id/webhook"
let tagPutWebhook = "PUT /api/users/:id/webhook"
let tagDeleteWebhook = "DELETE /api/users/:id/webhook"

/// A freshly raised invoice and its hosted payment page.
///
/// From `createInvoice` (an invoice on the ledger) every field is filled; from
/// `createScannerInvoice` only `id`, `path`, `url` and `wallets`.
public struct Invoice: Equatable, Sendable {
    public let id: String
    /// The path the API returned, relative to the API base.
    public internal(set) var path: String
    /// The full URL to send someone to.
    public internal(set) var url: String
    /// The wallets created for this invoice, when it was raised with
    /// `newWallets` - their `address` is what the payer pays into. For a
    /// ledger invoice, the one wallet it is paid to. Nil otherwise.
    public let wallets: [Wallet]?
    /// The address the payer pays into (the invoice's wallet), from the
    /// ledger's own state of the wallet, never from a gateway.
    public internal(set) var address: String? = nil
    /// The chain alias (`"niles"`) the invoice is on.
    public internal(set) var chain: String? = nil
    /// `"#native"` or the token's address, as the ledger keys it.
    public internal(set) var token: String? = nil
    /// What the invoice asks, as a human decimal and in raw units. When the
    /// asked amount was already open on the wallet and `onAmountTaken` was
    /// `.nextFree`, this is the NEXT FREE amount: `amountAdjusted` says so,
    /// and the payer must pay exactly this.
    public internal(set) var amount: String? = nil
    public internal(set) var rawAmount: String? = nil
    public internal(set) var amountAdjusted = false
    /// The invoice's wallet stream id and expiry (ms since the epoch).
    public internal(set) var walletId: String? = nil
    public internal(set) var expiresAt: Int64? = nil
    /// The `create` transaction that made it (the invoice id derives from it).
    public internal(set) var umid: String? = nil
    /// Whether the scanner holds the display copy (name, description,
    /// reference, webhook URL). False means the invoice EXISTS on the ledger
    /// and is payable, but the scanner would not take its display copy:
    /// `registrationError` says why; fix it and call `registerInvoice` (never
    /// create the invoice again).
    public internal(set) var registered = true
    public internal(set) var registrationError: String? = nil
    /// A tenancy (member-signed) invoice: the tenancy, the member's shard and
    /// the fee terms signed into it. Nil for a hub invoice.
    public internal(set) var tenant: InvoiceTenant? = nil

    init(id: String, path: String, url: String, wallets: [Wallet]? = nil) {
        self.id = id
        self.path = path
        self.url = url
        self.wallets = wallets
    }
}

/// A cancelled ledger invoice: its id and the `cancel` transaction.
public struct InvoiceCancel: Equatable, Sendable {
    public let id: String
    public let umid: String?
}

/// An invoice paid from a ledger balance (`payInvoice`).
public struct InvoicePayment: Equatable, Sendable {
    public let invoiceId: String
    public let umid: String
    /// The new-recipient hold that took the payment (debited, the invoice reserved), else nil.
    public let hold: TransferHold?
    /// Set when the payment was over a co-sign or treasury threshold: nothing moved.
    public let proposal: TransferProposal?
    /// About the most the invoice's tenancy takes from the amount (`s`, from the terms signed into the invoice; "0"
    /// for a hub or malformed invoice). The ledger takes the lower of that and the tenancy's current rule, so usually
    /// less, but it can be 1 smallest unit above a quoted 0 (a minimum). The merchant receives amount - s.
    public let serviceFee: String
    /// The payer's own tenancy fee `t`, debited on top of the amount (the tag's maxFee; "0" for an untagged payer).
    public let payerFee: String
    /// The invoice creator's shard the payment writes (a tenancy invoice), else nil.
    public let invoiceShardId: String?
    /// The member payer's own shard the payment writes (a tagged payment), else nil.
    public let payerShardId: String?
    public var held: Bool { hold != nil }
}

/// What `payInvoice` does for a payer that belongs to a tenancy.
public enum PayInvoiceMemberMode: Sendable {
    /// Pay tagged with the payer's tenancy (the default).
    case allow
    /// Refuse a payer with a live membership record before signing, with a plain message: for a surface that cannot
    /// name a tenancy or show a member's fee.
    case refuse
}

/// Brand-new wallets for one invoice - see `NewInvoice.newWallets`.
public struct NewInvoiceWallets: Equatable, Sendable {
    /// One chain per new wallet, e.g. `["sep", "niles"]`. A chain named
    /// twice (by alias or ledger code) gets one wallet.
    public var chains: [String]
    /// The kind of key the new wallets use, as in `createWallet`.
    public var keyMethod: String

    public init(chains: [String], keyMethod: String = "standard") {
        self.chains = chains
        self.keyMethod = keyMethod
    }
}

/// An invoice as the API lists it, with its paid state.
public struct InvoiceRecord: Equatable, Sendable {
    public let id: String
    public let owner: String
    public let walletIds: [String]
    public let address: String?
    public let name: String?
    public let description: String?
    public let reference: String?
    public let amount: String?
    public let currency: String?
    public let callbackURL: String?
    public let createdAt: String?
    public let paid: Bool
}

/// This identity's deposit-notification callback.
public struct WebhookSettings: Equatable, Sendable {
    public let callbackURL: String?
    /// The signing secret deliveries are stamped with. Generated once, the
    /// first time any callback URL is set, and NOT rotated when the URL
    /// changes - so a receiver's verification code does not have to change
    /// every time the URL does.
    public let secret: String?
}

/// What to raise a SCANNER-ONLY invoice for (`createScannerInvoice`). A
/// ledger invoice is `NewLedgerInvoice`.
public struct NewInvoice: Equatable, Sendable {
    /// Wallet ids to accept payment on. At least one, and each must belong
    /// to this identity.
    public var walletIds: [String]
    public var name: String
    public var amount: String
    /// `"native"` unless a token is named.
    public var currency: String?
    public var description: String?
    public var reference: String?
    /// Beats the identity's global webhook for this invoice only.
    public var callbackURL: String?
    /// Gives the invoice its own brand-new wallets instead of existing ones:
    /// one per distinct chain, claimed and assigned to this identity first in
    /// one AssignOwner transaction, and returned on `Invoice.wallets`. Because a payment only matches its own wallet's
    /// invoices, two open invoices for the same amount never get mixed up.
    /// The wallets stay yours and count towards your plan's wallet allowance
    /// even if the invoice is then refused. With currency `"native"` only
    /// one chain is allowed. Give either this or `walletIds`, not both.
    public var newWallets: NewInvoiceWallets?

    /// An invoice on brand-new wallets of its own - see `newWallets`.
    public init(
        newWallets: NewInvoiceWallets, name: String, amount: String, currency: String? = nil,
        description: String? = nil, reference: String? = nil, callbackURL: String? = nil
    ) {
        self.init(
            walletIds: [], name: name, amount: amount, currency: currency, description: description,
            reference: reference, callbackURL: callbackURL)
        self.newWallets = newWallets
    }

    public init(
        walletIds: [String], name: String, amount: String, currency: String? = nil, description: String? = nil,
        reference: String? = nil, callbackURL: String? = nil
    ) {
        self.walletIds = walletIds
        self.name = name
        self.amount = amount
        self.currency = currency
        self.description = description
        self.reference = reference
        self.callbackURL = callbackURL
    }
}

/// Invoices and webhooks - Varnir's own API rather than the ledger.
///
/// Every one of these routes is authenticated with a signed header set, and
/// three rules about it are load-bearing:
///
/// - the ROUTE TAG is a fixed literal matching the server's own constant,
///   never derived from the URL, so a signature captured from one route
///   cannot be replayed against another.
/// - the signed body is the EXACT string sent: built once, signed, and that
///   same string goes on the wire.
/// - the public key goes on the wire UNCHANGED (`0x`-hex, or
///   `<type>:<base64>`), which is how the server picks the primitive.
///
/// That includes the invoice READ: identity ids are public, so an unsigned
/// list would hand any caller every merchant's invoices.
extension VarnirClient {
    /// Raises a SCANNER-ONLY invoice (`POST /api/invoices`), the pre-ledger
    /// path, against one or more of this identity's wallets.
    ///
    /// **A fallback, not the default.** `createInvoice` creates the invoice on
    /// the ledger; this one makes a row in the scanner's database and nothing
    /// on the ledger, so the scanner (not the ledger) decides what pays it.
    /// Use it only on a deployment whose scanner has not switched invoices onto
    /// the ledger (no `invoicesContract`, as on the production network today).
    /// A scanner that HAS switched (testnet, from 2026-11-26) refuses it with
    /// `INVOICE_ON_LEDGER`.
    ///
    /// `owner` is sent and is REQUIRED: there is no lookup-by-public-key
    /// left, so a request naming no owner has nothing to check the signature
    /// against.
    public func createScannerInvoice(_ invoice: NewInvoice) async throws -> Invoice {
        if !invoice.walletIds.isEmpty && invoice.newWallets != nil {
            throw VarnirError.validation("Give either wallets or newWallets, not both.")
        }
        var created: [Wallet]?
        if let spec = invoice.newWallets {
            created = try await createInvoiceWallets(spec, currency: invoice.currency ?? "native")
        }
        let walletIds = created?.map(\.id) ?? invoice.walletIds
        if walletIds.isEmpty { throw VarnirError.validation("createScannerInvoice: at least one wallet is required") }
        var body = JSONObject([
            "owner": .string(identity),
            "walletIds": .array(walletIds.map { .string($0) }),
            "name": .string(invoice.name),
            "amount": .string(invoice.amount),
            "currency": .string(invoice.currency ?? "native"),
        ])
        // Appended only when supplied, in the order the reference builds
        // them, which is the order the signature covers.
        if let value = invoice.description { body["description"] = .string(value) }
        if let value = invoice.reference { body["reference"] = .string(value) }
        if let value = invoice.callbackURL { body["callbackUrl"] = .string(value) }
        // Marks the wallets as this invoice's own (the scanner records them as
        // invoice wallets, and refuses one any other invoice already uses).
        if created != nil { body["newWallets"] = .bool(true) }

        let bodyText = try body.canonicalString
        // Each attempt is signed afresh by apiSigned: the signature covers a
        // timestamp. Only wallets created just now are retried: the API
        // checks ownership in its wallet index, which is fed asynchronously,
        // so a brand-new wallet can be refused for a few seconds.
        var attempt = 0
        var doc: JSONValue
        while true {
            do {
                doc = try await apiSigned(
                    .post, "/api/invoices", routeTag: tagCreateInvoice, body: bodyText, action: "createScannerInvoice")
                break
            } catch let error as VarnirError
                where created != nil && attempt < 10
                && error.message.range(of: "every wallet must belong to this identity", options: .caseInsensitive)
                    != nil
            {
                attempt += 1
                try? await Task.sleep(nanoseconds: UInt64(invoiceWalletRetryDelay * 1e9))
            } catch let error as VarnirError {
                // It may have been created; the same call again creates a second one.
                var error = error.repeatSafe(false)
                error.walletId = created?.first?.id
                throw error
            }
        }
        guard let id = doc["id"].stringValue, let path = doc["url"].stringValue else {
            var error = VarnirError.validation("createScannerInvoice: the API accepted the request but returned no invoice to use")
            error.walletId = created?.first?.id
            throw error
        }
        var base = apiBaseURL ?? ""
        while base.hasSuffix("/") { base.removeLast() }
        return Invoice(id: id, path: path, url: base + path, wallets: created)
    }

    /// The fresh wallets for `NewInvoice.newWallets`: one per distinct chain,
    /// all assigned in ONE AssignOwner transaction signed by this identity
    /// (see `claimAndAssign`). The shape is checked before anything is
    /// claimed, so an obviously invalid request uses up no wallets.
    private func createInvoiceWallets(_ spec: NewInvoiceWallets, currency: String) async throws -> [Wallet] {
        var seen = Set<String>()
        var chains: [String] = []
        for chain in spec.chains {
            guard let config = Networks.chainConfig(chain) else {
                throw VarnirError.validation("unknown chain \"\(chain)\"")
            }
            if seen.insert(config.ledgerCode).inserted { chains.append(chain) }
        }
        if chains.isEmpty { throw VarnirError.validation("newWallets needs at least one chain.") }
        if currency == "native" && chains.count > 1 {
            throw VarnirError.validation(
                "A native-coin invoice belongs to one network - give one chain, or use currency 'USDT'.")
        }
        return try await claimAndAssign(chains.map { (chain: $0, keyMethod: spec.keyMethod) })
    }

    /// Every invoice this identity has raised, newest first, each with its
    /// own paid state - what a selling agent polls.
    ///
    /// Signed. The key must be the identity's own or an attached key granted
    /// `invoices:create`; a refusal comes back classified from the server's
    /// own message (e.g. SCOPE_DENIED).
    public func listInvoices() async throws -> [InvoiceRecord] {
        let rows = try await apiSigned(
            .get, "/api/users/\(encodeURIComponent(identity))/invoices", routeTag: tagListInvoices, body: nil,
            action: "listInvoices")
        guard let list = rows.arrayValue else {
            throw VarnirError.fromRejection(rows["error"].stringValue ?? "\(tagListInvoices) did not answer with a list")
        }
        return list.compactMap(invoiceRecord)
    }

    /// One invoice by id, or nil. THERE IS NO SINGLE-INVOICE ROUTE, so this
    /// is the list, filtered here.
    public func getInvoice(_ id: String) async throws -> InvoiceRecord? {
        try await listInvoices().first { $0.id == id }
    }

    /// This identity's default deposit-notification callback. Signed: the
    /// response carries the signing secret.
    public func getWebhookSettings() async throws -> WebhookSettings {
        readWebhook(
            try await apiSigned(.get, webhookPath, routeTag: tagGetWebhook, body: nil, action: "getWebhookSettings"))
    }

    /// Sets, or replaces, the global default callback URL.
    public func setWebhookURL(_ callbackURL: String) async throws -> WebhookSettings {
        let body = try JSONObject(["callbackUrl": .string(callbackURL)]).canonicalString
        return readWebhook(
            try await apiSigned(.put, webhookPath, routeTag: tagPutWebhook, body: body, action: "setWebhookURL"))
    }

    /// Removes the global default callback. Per-invoice callbacks already
    /// set are unaffected.
    public func deleteWebhookURL() async throws {
        _ = try await apiSigned(.delete, webhookPath, routeTag: tagDeleteWebhook, body: nil, action: "deleteWebhookURL")
    }

    private var webhookPath: String { "/api/users/\(encodeURIComponent(identity))/webhook" }

    /// A request to Varnir's API signed with this client's key: the
    /// `X-Varnir-Api-Key` / `-Timestamp` / `-Signature` header set over
    /// `"{routeTag}\n{timestamp}\n{body}"`, and the body (when there is one)
    /// as `application/json`. Signed per call: the timestamp is part of the
    /// signed message, and the API refuses one more than 5 minutes off.
    /// A signed request to Varnir's own API: route tag, timestamp and body,
    /// signed. `ownKey` false (invoices, webhooks) signs with the key
    /// `useApiKey` attached, when there is one; true (the payout-speed
    /// record, wallet checks) always signs with this identity's own key.
    func apiSignedRequest(_ verb: Verb, _ path: String, routeTag: String, body: String?, ownKey: Bool = false) throws
        -> Request
    {
        let key = ownKey ? nil : memory.apiKey
        let timestamp = String(nowMs())
        let signature = try Signing.signPayload(
            "\(routeTag)\n\(timestamp)\n\(body ?? "")", privateKey: key?.privateKey ?? privateKey)
        var request = Request(verb, .api, path)
            .withHeader("X-Varnir-Api-Key", key?.publicKey ?? publicKey)
            .withHeader("X-Varnir-Timestamp", timestamp)
            .withHeader("X-Varnir-Signature", signature)
        if let body { request = request.withBody(body, contentType: "application/json") }
        return request
    }

    /// A signed call to Varnir's own API. These routes are scope-gated, so a
    /// refusal is CLASSIFIED rather than raised as a generic failure.
    func apiSigned(_ verb: Verb, _ path: String, routeTag: String, body: String?, action: String)
        async throws -> JSONValue
    {
        try requireAPIBaseURL(action)
        let response = try await transport.send(try apiSignedRequest(verb, path, routeTag: routeTag, body: body))
        let parsed = (try? JSONValue.parse(response.body)) ?? .null
        if !response.isSuccess {
            throw VarnirError.fromRejection(
                parsed["error"].stringValue ?? "\(routeTag) failed (HTTP \(response.status))")
        }
        if parsed.isNull && verb != .delete {
            throw VarnirError.validation("\(routeTag) answered with something that is not JSON")
        }
        return parsed
    }
}

private func readWebhook(_ doc: JSONValue) -> WebhookSettings {
    WebhookSettings(callbackURL: doc["callback_url"].nonEmptyString, secret: doc["secret"].nonEmptyString)
}

private func invoiceRecord(_ row: JSONValue) -> InvoiceRecord? {
    guard let id = row["id"].stringValue else { return nil }
    // The list route carries either a comma-joined `wallet_ids` or a single
    // `wallet_id`, depending on how old the row is.
    let walletIds: [String]
    if let joined = row["wallet_ids"].stringValue {
        walletIds = joined.split(separator: ",").map(String.init)
    } else {
        walletIds = row["wallet_id"].stringValue.map { [$0] } ?? []
    }
    return InvoiceRecord(
        id: id, owner: row["owner"].stringValue ?? "", walletIds: walletIds,
        address: row["address"].nonEmptyString, name: row["name"].nonEmptyString,
        description: row["description"].nonEmptyString, reference: row["reference"].nonEmptyString,
        amount: row["amount"].nonEmptyString, currency: row["currency"].nonEmptyString,
        callbackURL: row["callback_url"].nonEmptyString, createdAt: row["created_at"].nonEmptyString,
        paid: row["paid"] == .bool(true) || row["paid"].intValue == 1)
}

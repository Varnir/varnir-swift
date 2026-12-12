import Foundation

// Invoices on the ledger (`Varnir.Invoices`): the pure helpers and the two
// unsigned transactions. Ported from the TypeScript SDK's src/invoices.ts by
// way of the Python reference (src/varnir/invoices.py);
// the shared vectors (`invoices.json`) pin every answer here.
//
// What the ledger holds for an invoice is exactly `network`, `token`,
// `amount` and `expires` (plus the wallet it is paid to and its creator). The
// name, description, reference and webhook URL are the scanner's display
// copy (`registerInvoice`).

/// The invoice helpers the ledger mirrors: ids, index keys, the next free
/// amount.
public enum Invoices {
    /// How long an invoice stays open when the caller names no expiry. The
    /// ledger allows at most 30 days (on the CONSENSUS clock), so the default
    /// leaves an hour for this machine's clock to be ahead.
    public static let defaultTTLMs: Int64 = 30 * 24 * 60 * 60 * 1000 - 60 * 60 * 1000

    /// The contracts' `canonicalNetwork`: lower case, the Tron spellings folded.
    static func canonicalNetwork(_ network: String) -> String {
        let n = network.lowercased()
        if n == "trx-nile" { return "niles" }
        if n == "trx-shasta" { return "shasta" }
        return n
    }

    /// `(0x)?[0-9A-Fa-f]+`, the WHOLE string (a trailing newline is not hex).
    private static func isHex(_ text: String) -> Bool {
        let body = text.hasPrefix("0x") ? text.dropFirst(2) : Substring(text)
        return !body.isEmpty && body.unicodeScalars.allSatisfy { $0.properties.isASCIIHexDigit }
    }

    /// A token as invoices key it: a hex address in lower case (the `0x`
    /// kept), anything else as given; nil or empty is `#native`.
    public static func token(_ token: String?) -> String {
        guard let token, !token.isEmpty else { return nativeTokenKey }
        return isHex(token) ? token.lowercased() : token
    }

    /// `Varnir.Invoices` indexKey: `"<canonical network>:<token>:<amount>"`, a
    /// hex token in lower case without its `0x`.
    public static func indexKey(network: String, token: String?, amount: String) -> String {
        var t = Self.token(token)
        if isHex(t) && t.hasPrefix("0x") { t = String(t.dropFirst(2)) }
        return "\(canonicalNetwork(network)):\(t):\(amount)"
    }

    /// The ledger id of the invoice a `create` makes: `sha256(umid + "invoice")`, hex.
    public static func id(ofUmid umid: String) -> String { Primitives.sha256Hex(umid + "invoice") }

    /// One open entry of a wallet's invoice index.
    struct OpenEntry: Equatable {
        let key: String
        let invoiceId: String
        let expires: Int64
        /// The `l2.hold` id of the held ledger payment (`payinvoice`) reserving this invoice.
        let reserved: String?
    }

    /// An index entry's expiry, when it is a well-formed entry.
    private static func entryExpiry(_ entry: JSONValue) -> Int64? {
        guard entry.isObject, entry["invoiceId"].isString, case .integer(let expires) = entry["expires"] else {
            return nil
        }
        return expires
    }

    /// Varnir.Invoices openIndexOf's keep rule for one index entry: unexpired, or reserved by a held ledger
    /// payment.
    private static func isOpenEntry(_ entry: JSONValue, now: Int64) -> Bool {
        guard let expires = entryExpiry(entry) else { return false }
        return expires > now || entry.objectValue?["reserved"] != nil
    }

    /// The wallet's open invoices, sorted by key: unexpired entries, and entries a held ledger payment
    /// reserves (`reserved: <l2.hold id>`, payinvoice) also past their expiry.
    static func openInvoices(of wallet: JSONValue?, now: Int64) -> [OpenEntry] {
        guard let index = wallet?["openInvoices"].objectValue else { return [] }
        return index.entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.compactMap { key, entry in
            guard isOpenEntry(entry, now: now), let expires = entryExpiry(entry),
                  let id = entry["invoiceId"].stringValue else {
                return nil
            }
            return OpenEntry(key: key, invoiceId: id, expires: expires, reserved: entry["reserved"].stringValue)
        }
    }

    /// Nil when `amount` is free on the wallet for this asset, else the next
    /// free amount: the amount plus one smallest unit, then plus two, ... (the
    /// one the ledger's clash refusal names). Expired entries do not count, unless a held ledger payment
    /// reserves them: a reserved entry stays taken past its expiry, as Varnir.Invoices openIndexOf keeps it.
    public static func nextFreeAmount(
        wallet: JSONValue?, network: String, token: String?, amount: String, now: Int64
    ) -> String? {
        let index = wallet?["openInvoices"].objectValue ?? JSONObject()
        func taken(_ a: String) -> Bool {
            guard let entry = index[indexKey(network: network, token: token, amount: a)] else { return false }
            return isOpenEntry(entry, now: now)
        }
        guard taken(amount), var next = BigUInt(amount) else { return nil }
        next = next + BigUInt(1)
        while taken(next.description) { next = next + BigUInt(1) }
        return next.description
    }

    /// The next free amount an `INVOICE_AMOUNT_TAKEN <n>` refusal names, else
    /// nil. Pinned by the vectors only: `createInvoice` never follows it (a
    /// single node wrote it), it recomputes from an agreed read.
    public static func parseAmountTaken(_ message: String) -> String? {
        firstMatch(#"INVOICE_AMOUNT_TAKEN ([1-9][0-9]{0,29})\b"#, in: message)?[1]
    }

    /// The umids a signed entry can have on the ledger (Activeledger
    /// `TransactionId.of`, the minigate's umid.ts): at network build 51103
    /// or more sha256 of the serialised `$tx` alone, below it sha256 of the
    /// whole entry exactly as sent (`envelope`, `$sigs` included). Both are
    /// tried: the client does not know the nodes' build.
    static func entryUmidCandidates(tx: JSONObject, envelope: String) throws -> [String] {
        [Primitives.sha256Hex(try tx.canonicalString), Primitives.sha256Hex(envelope)]
    }

    // MARK: - Paying an invoice from a balance

    /// What a payment of an invoice is built from, as the invoice document names it.
    struct PayInvoiceFields: Equatable {
        let wallet: String
        let creator: String
        let network: String
        let token: String
        let amount: String
        let key: JSONValue
        /// `hub`, `tenancy` (names the creator's shard) or `malformed` (paid fee-free, naming no shard).
        var kind: String = "hub"
        /// The invoice's tenancy and the fee terms it snapshotted (`tenancy` only).
        var tenantId: String?
        var fees: JSONValue = .null
    }

    /// The pre-sign checks of `payInvoice` that depend only on the invoice document (shared vectors
    /// `pay-invoice.json`, checks 1-7): the refusal, or the fields the payment is built from.
    /// `tenancy: true` lets a tenancy invoice through (shared vectors `pay-invoice-tenancy.json`); without it a tenancy
    /// invoice is refused, as the hub-only form `pay-invoice.json` pins.
    static func payInvoiceDocProblem(
        invoiceId: String, payer: String, doc: JSONValue, now: Int64, tenancy: Bool = false
    ) -> Result<PayInvoiceFields, VarnirError> {
        func refuse(_ code: ErrorCode, _ message: String) -> Result<PayInvoiceFields, VarnirError> {
            .failure(VarnirError(code: code, message: message))
        }
        guard doc["kind"].stringValue == "varnir.invoice" else { return refuse(.notFound, "\(invoiceId) is not an invoice.") }
        if doc["creator"].stringValue == payer { return refuse(.validation, "an invoice cannot be paid by its own creator.") }
        guard doc["state"].stringValue == "open" else {
            let state = doc["state"]
            let text = state.stringValue ?? (state.isNull ? "undefined" : ((try? state.canonicalString) ?? "?"))
            return refuse(.alreadySettled, "this invoice is \(text), not open.")
        }
        let expired: Bool
        switch doc["expires"] {
        case .integer(let e): expired = e <= now
        case .number(let e): expired = e <= Double(now)
        default: expired = true
        }
        if expired { return refuse(.alreadySettled, "this invoice has expired.") }
        let kind = doc["tenantId"].isNull ? "hub" : PayInvoiceTenancy.invoiceTenancyOf(doc)
        if kind != "hub" && !tenancy {
            return refuse(
                .validation,
                "this invoice belongs to a tenancy: paying it from a balance is not supported yet, pay its address on L1. Nothing was signed.")
        }
        guard let wallet = doc["wallet"].stringValue, TenantTag.isHex64(wallet), let creator = doc["creator"].stringValue,
              TenantTag.isHex64(creator) else {
            return refuse(.validation, "the invoice names no wallet or creator.")
        }
        guard let network = doc["network"].stringValue, let token = doc["token"].stringValue,
              let amount = doc["amount"].stringValue, isPositiveDigits(amount) else {
            return refuse(.validation, "the invoice has no readable asset or amount.")
        }
        let isTenancy = kind == "tenancy"
        return .success(
            PayInvoiceFields(
                wallet: wallet, creator: creator, network: network, token: token, amount: amount, key: doc["key"], kind: kind,
                tenantId: isTenancy ? doc["tenantId"].stringValue : nil, fees: isTenancy ? doc["fees"] : .null))
    }

    /// `^[1-9][0-9]*$`
    private static func isPositiveDigits(_ s: String) -> Bool {
        guard let first = s.utf8.first, first >= 0x31, first <= 0x39 else { return false }
        return s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// The wallet-index and balance checks of paying an invoice, after `payInvoiceDocProblem` (checks 8-10): the
    /// refusal, or nil. A nil `walletDoc` or `payerDoc` is an unreadable document.
    ///
    /// `payerFee` is the payer's own tenancy fee `t` (a member's tag), taken on top of the amount: the balance must
    /// cover both.
    static func payInvoiceFundsProblem(
        invoiceId: String, fields: PayInvoiceFields, walletDoc: JSONValue?, payerDoc: JSONValue?, payerFee: String = "0"
    ) -> VarnirError?
    {
        var entry: JSONValue = .null
        if let walletDoc, let index = walletDoc["openInvoices"].objectValue, let key = fields.key.stringValue,
           let found = index[key] {
            entry = found
        }
        guard entry.isObject, entry["invoiceId"].stringValue == invoiceId else {
            return VarnirError(code: .alreadySettled, message: "the merchant's wallet no longer lists this invoice as open.")
        }
        if entry.objectValue?["reserved"] != nil {
            return VarnirError(
                code: .validation, message: "a payment of this invoice is already held; it is paid or returned when that hold ends.")
        }
        var balance = BigUInt.zero
        if let payerDoc, payerDoc["layer2"][fields.network][fields.token].isObject,
           let text = payerDoc["layer2"][fields.network][fields.token]["balance"].stringValue,
           !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let parsed = BigUInt(text) {
            balance = parsed
        }
        guard let need = BigUInt(fields.amount) else { return nil }
        if balance < need {
            return VarnirError(
                code: .insufficientBalance,
                message: "the balance is below the invoice amount (a payment is never split between the balance and L1). Nothing was signed.")
        }
        if let fee = BigUInt(payerFee), balance < need + fee {
            return VarnirError(
                code: .insufficientBalance,
                message: "the balance is below the invoice amount plus this identity's tenancy fee of \(payerFee) (a payment is never split between the balance and L1). Nothing was signed.")
        }
        return nil
    }

    // MARK: - Tenancy invoice terms

    private static func isFeeDigits(_ v: JSONValue) -> String? {
        guard let s = v.stringValue, (1...30).contains(s.utf8.count), s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return nil }
        return s
    }

    private static func malformed() -> VarnirError { .validation("the tenancy's invoice fee is malformed") }

    private static func clamp(_ part: JSONValue, _ cap: JSONValue, _ assetKey: String) throws -> InvoiceFeeTerms? {
        guard part.isObject, let bps = part["bps"].intValue, (0...300).contains(bps), part["assets"].isObject else {
            throw malformed()
        }
        let row = part["assets"][assetKey]
        if row.isNull { return nil }
        guard row.isObject, let min = isFeeDigits(row["min"]).flatMap({ BigUInt($0) }), let flat = isFeeDigits(row["flat"]).flatMap({ BigUInt($0) })
        else { throw malformed() }
        let c = cap["assets"][assetKey]
        func capOf(_ field: String) -> BigUInt { isFeeDigits(c[field]).flatMap({ BigUInt($0) }) ?? .zero }
        let capBps = cap["bps"].intValue ?? 0
        return InvoiceFeeTerms(
            bps: Swift.min(bps, capBps), min: Swift.min(min, capOf("min")).description,
            flat: Swift.min(flat, capOf("flat")).description)
    }

    /// The fees a tenancy invoice snapshots now (Varnir.Invoices
    /// `tenancyTerms`, TS `invoiceTermsFor`): the tenancy's `invoiceFee` at fee
    /// config `version` (the master's current or previous config) for
    /// `network:token` (the wallet's ledger network code), clamped to Varnir's
    /// `invoiceFeeCeiling` (default: 1.2% service, 1% deposit, no asset caps).
    /// Throws `.validation` with the ledger's reason when the tenancy has no
    /// invoice fee, does not invoice this asset, or would charge a service
    /// fee of 0. Pinned by `invoices-followups.json` `invoiceTerms`.
    static func termsFor(master: JSONValue, version: Int64, network: String, token: String?) throws -> InvoiceFees {
        guard master.isObject else { throw VarnirError.validation("the tenancy could not be read") }
        let fc: JSONValue
        if master["feeConfig"].isObject && master["feeConfig"]["version"].intValue == version {
            fc = master["feeConfig"]
        } else if master["previousFeeConfig"].isObject && master["previousFeeConfig"]["version"].intValue == version {
            fc = master["previousFeeConfig"]
        } else {
            fc = .null
        }
        let rule = fc["invoiceFee"]
        guard rule.isObject, rule["service"].isObject else {
            throw VarnirError.validation(
                "this tenancy has set no invoice fee: its members cannot create invoices until it does")
        }
        let ceiling: JSONValue =
            master["invoiceFeeCeiling"].isNull
            ? ["service": ["bps": 120, "assets": [:]], "deposit": ["bps": 100, "assets": [:]]]
            : master["invoiceFeeCeiling"]
        let assetKey = "\(network):\(Self.token(token))"
        guard let service = try clamp(rule["service"], ceiling["service"], assetKey) else {
            throw VarnirError.validation("this tenancy does not invoice \(assetKey)")
        }
        if service.min == "0" {
            throw VarnirError.validation(
                "Varnir's ceiling for this tenancy allows no service fee minimum on \(assetKey): no invoice in it "
                    + "until Varnir lists it")
        }
        var deposit = rule["deposit"].isNull ? nil : try clamp(rule["deposit"], ceiling["deposit"], assetKey)
        if let d = deposit, d.bps == 0, d.min == "0", d.flat == "0" { deposit = nil }
        return InvoiceFees(service: service, deposit: deposit)
    }
}

/// One fee's terms for one asset, as a tenancy invoice snapshots them.
public struct InvoiceFeeTerms: Equatable, Sendable {
    public let bps: Int64
    /// Raw smallest units, decimal strings.
    public let min: String
    public let flat: String

    public init(bps: Int64, min: String, flat: String) {
        self.bps = bps
        self.min = min
        self.flat = flat
    }

    var json: JSONValue {
        .object(JSONObject([("bps", .integer(bps)), ("min", .string(min)), ("flat", .string(flat))]))
    }
}

/// A tenancy invoice's two fees: the service fee (never 0) and the optional
/// invoice deposit fee.
public struct InvoiceFees: Equatable, Sendable {
    public let service: InvoiceFeeTerms
    public let deposit: InvoiceFeeTerms?

    public init(service: InvoiceFeeTerms, deposit: InvoiceFeeTerms?) {
        self.service = service
        self.deposit = deposit
    }

    var json: JSONValue { .object(JSONObject([("service", service.json), ("deposit", deposit?.json ?? .null)])) }
}

/// What a tenancy (member-signed) invoice carries: the tenancy, the member's
/// shard and the fee terms signed into it.
public struct InvoiceTenant: Equatable, Sendable {
    public let id: String
    public let shardId: String
    public let fees: InvoiceFees
}

/// The tenancy tag of a tenancy `create`.
public struct InvoiceCreateTenant: Equatable, Sendable {
    public let id: String
    public let version: Int64
    public let shardId: String
    public let fees: InvoiceFees
    /// The shard named as an unsigned `$o.tenant` (the member's own
    /// membership is the proof), not a signed `$i.tenant` (the gateway's).
    public let memberSigned: Bool

    public init(id: String, version: Int64, shardId: String, fees: InvoiceFees, memberSigned: Bool) {
        self.id = id
        self.version = version
        self.shardId = shardId
        self.fees = fees
        self.memberSigned = memberSigned
    }
}

extension Transactions {
    /// The unsigned `Varnir.Invoices` `create`: a hub invoice, or (`tenant`)
    /// a tenancy one with the tag the creator signs. KEY ORDER IS THE SIGNED BYTES, and it is the reference's, not the
    /// other shapes': `$namespace, $contract, $entry, $i{owner{$stream,
    /// invoice{network, token, amount, expires}}}, $o{wallet{$stream}},
    /// $expire`. `expires` is the invoice's own expiry (ms); `$expire` the
    /// transaction's. `network` is the ledger code (`TRX-NILE`), `amount` raw.
    public static func invoiceCreate(
        creator: String, wallet: String, network: String, token: String, amount: String, expires: Int64,
        contract: String, namespace: String, expire: Int64, tenant: InvoiceCreateTenant? = nil
    ) -> JSONObject {
        let invoice = JSONObject([
            "network": .string(network), "token": .string(token), "amount": .string(amount),
            "expires": .integer(expires),
        ])
        var owner = JSONObject(["$stream": .string(creator), "invoice": .object(invoice)])
        var inputs = JSONObject()
        var outputs = JSONObject(["wallet": .object(JSONObject(["$stream": .string(wallet)]))])
        if let tenant {
            // A tenancy invoice (TS buildInvoiceCreate `tenant`): the tag the
            // creator signs, then the shard: an unsigned `$o.tenant` when
            // member-signed, else a signed `$i.tenant` (the gateway's key).
            owner["tenant"] = .object(
                JSONObject([
                    "id": .string(tenant.id), "version": .integer(tenant.version), "maxFee": "0",
                    "invoiceFee": tenant.fees.json,
                ]))
            inputs["owner"] = .object(owner)
            let shard = JSONValue.object(JSONObject(["$stream": .string(tenant.shardId)]))
            if tenant.memberSigned { outputs["tenant"] = shard } else { inputs["tenant"] = shard }
        } else {
            inputs["owner"] = .object(owner)
        }
        return JSONObject([
            "$namespace": .string(namespace),
            "$contract": .string(VarnirClient.contractRef(contract)),
            "$entry": "create",
            "$i": .object(inputs),
            "$o": .object(outputs),
            "$expire": .integer(expire),
        ])
    }

    /// The unsigned `cancel`: the creator closes its open invoice and frees
    /// the amount. The same key order as `invoiceCreate`.
    public static func invoiceCancel(
        creator: String, invoice: String, wallet: String, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        JSONObject([
            "$namespace": .string(namespace),
            "$contract": .string(VarnirClient.contractRef(contract)),
            "$entry": "cancel",
            "$i": .object(JSONObject(["owner": .object(JSONObject(["$stream": .string(creator)]))])),
            "$o": .object(
                JSONObject([
                    "invoice": .object(JSONObject(["$stream": .string(invoice)])),
                    "wallet": .object(JSONObject(["$stream": .string(wallet)])),
                ])),
            "$expire": .integer(expire),
        ])
    }

    /// The unsigned `Varnir.CryptoTransfer` `payinvoice`, signed by the payer: the invoice's exact amount, network and
    /// token, `ref` = the invoice id, and the invoice, its wallet and its creator as outputs. An untagged payer: a tenancy
    /// invoice also names the creator's shard as `$o.invoiceTenant`, last (`invoiceTenant`).
    /// KEY ORDER IS THE SIGNED BYTES (the reference's): `$namespace, $contract, $entry, $i{owner{$stream, network,
    /// token, amount, invoiceId, ref}}, $o{invoice, wallet, to}, $expire`.
    public static func payInvoice(
        payer: String, invoice: String, wallet: String, creator: String, network: String, token: String, amount: String,
        contract: String, namespace: String, expire: Int64, invoiceTenant: String? = nil
    ) -> JSONObject {
        func stream(_ id: String) -> JSONValue { .object(JSONObject(["$stream": .string(id)])) }
        var outputs = JSONObject([("invoice", stream(invoice)), ("wallet", stream(wallet)), ("to", stream(creator))])
        if let invoiceTenant, !invoiceTenant.isEmpty { outputs["invoiceTenant"] = stream(invoiceTenant) }
        let owner = JSONObject([
            ("$stream", .string(payer)), ("network", .string(network)), ("token", .string(token)),
            ("amount", .string(amount)), ("invoiceId", .string(invoice)), ("ref", .string(invoice)),
        ])
        return JSONObject([
            "$namespace": .string(namespace),
            "$contract": .string(VarnirClient.contractRef(contract)),
            "$entry": "payinvoice",
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$o": .object(outputs),
            "$expire": .integer(expire),
        ])
    }
}

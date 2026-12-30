import Foundation

/// How far ahead `$expire` is stamped by default: three minutes, matching the
/// reference client and minigate's own `Chain.getExpire`. A transaction the
/// network is slow to see should lapse rather than land late.
public let defaultExpireAfterMs: Int64 = 3 * 60 * 1000

/// The route tag the scanner's `POST /api/withdrawals/speed` verifies
/// (the scanner's send-speed.ts's WITHDRAWAL_SPEED_ROUTE_TAG). A
/// fixed literal, like every other signed route's, never derived from a URL.
let withdrawalSpeedRouteTag = "POST /api/withdrawals/speed"

/// Per-attempt timeout on the speed record, so a hung API cannot hang `send`.
let withdrawalSpeedTimeout: TimeInterval = 10

/// A client acting for exactly one identity, on one deployment.
///
/// Every write is signed in this process with the key the client holds, and
/// the signed bytes are what goes on the wire - no private key is ever sent
/// anywhere, including to Varnir.
///
/// Two hosts, and the difference is not cosmetic. Ledger reads and signed
/// transactions go to the GATEWAY list; invoices and webhooks go to Varnir's
/// own API, which is a single origin. A client with no `apiBaseURL` refuses
/// the second group by name rather than sending `/api/...` to a gateway and
/// reporting a 404.
///
/// Every network call is `async`. The exchange surface is in
/// `Exchange.swift` and the commerce surface in `Commerce.swift`, both
/// extensions of this same type.
public final class VarnirClient: @unchecked Sendable {
    /// How to build a client.
    ///
    /// The contract ids have NO defaults. A wrong contract id is a
    /// transaction sent to the wrong code, and guessing one would be worse
    /// than refusing: a method that needs one it was not given fails naming
    /// the field to set.
    public struct Options: Sendable {
        public var identity: String
        public var privateKey: String
        /// The gateway list. Walked in order until one answers - more than
        /// one is the point, since a single unreachable host must not look
        /// like a rejected transaction. Signed transactions go here too.
        public var gateways: [String] = []
        /// Varnir's own API (scanner-web). Only the `/api/...` methods need it.
        public var apiBaseURL: String?
        public var namespace = "varnir"
        /// Varnir.CryptoTransfer - send, transfer, confirm, void.
        public var transferContract: String?
        /// Varnir.Keys - add, remove, approval threshold.
        public var keysContract: String?
        /// Varnir.Onboard - minting an identity from its first key. Only
        /// `VarnirClient.onboard` needs it.
        public var onboardContract: String?
        /// Varnir.Swap - orders, fills, swaps.
        public var swapContract: String?
        /// Varnir.AssignOwner - claiming an L1 wallet.
        public var assignOwnerContract: String?
        /// Varnir.Tenants - only `leaveTenant` needs it.
        public var tenantsContract: String?
        /// Varnir.Recovery - social recovery with guardian identities
        /// (`setupRecovery` and the rest). The recovery methods also need
        /// `ledgerNodes`: every recovery request goes straight to the ledger
        /// nodes and every recovery read comes from them.
        public var recoveryContract: String?
        /// Varnir.Plans - the wallet check's credit hold.
        public var plansContract: String?
        /// Varnir.Invoices - `createInvoice` and `cancelInvoice` (invoices ON
        /// THE LEDGER). Testnet: `6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e`.
        /// Unset, `createInvoice` refuses and names `createScannerInvoice`, the
        /// scanner-only fallback for a network that has no invoices contract.
        public var invoicesContract: String?
        /// Invoice reads (the pay-to address, the amount recompute, the retry
        /// lookups, cancel and the token registry) need 2 agreeing ledger nodes
        /// unless `invoicesContract` is the testnet's id. True lets them use
        /// `nodeReadQuorum` as it is, for a private dev or test ledger only.
        public var allowSingleNodeInvoiceReads = false
        /// Recovery reads (a guardian configuration, a record's approvals and
        /// withdraw counts) need 2 agreeing ledger nodes, testnet included.
        /// True lets them use `nodeReadQuorum` as it is, for a private dev or
        /// test ledger only.
        public var allowSingleNodeRecoveryReads = false
        /// The Varnir.Plans config stream (`$r.config` of a hold). Per
        /// deployment, like the registry stream. The wallet check needs both.
        public var plansConfig: String?
        /// The token registry's own stream id.
        ///
        /// PER DEPLOYMENT, not a constant. It is a document the registry
        /// contract maintains, and a different Varnir deployment keeps its
        /// own - so a hardcoded id would silently read someone else's
        /// registry and scale amounts by the wrong decimals, on the money
        /// path.
        public var tokenRegistryStream: String?
        public var expireAfterMs: Int64 = defaultExpireAfterMs
        /// The public ledger nodes (`https://node1-testnet.varnir.site` ...),
        /// IN THE SAME ORDER the gateways list them (node1, node2, node3,
        /// node4): the entry node for a tenant is picked by rendezvous
        /// hashing over these POSITIONS, so another order sends a tenant's
        /// writes through a node its gateway and minigates do not use. Only
        /// `transferOnLedger(tenant:)` needs them, for its quorum reads and
        /// to send the transfer itself.
        public var ledgerNodes: [String] = []
        /// 1 (default): a read made straight from `ledgerNodes` asks one node
        /// at a time, in order, and believes the first usable answer. A whole
        /// number of 2 or more: strict, that many nodes must return the same
        /// state. Anything below 1 is refused when the client is built.
        public var nodeReadQuorum: Int = defaultNodeReadQuorum
        /// When a node read cannot reach `nodeReadQuorum`, read that stream
        /// through the gateways instead (`GET /console/stream/<id>`).
        /// Default false: with it off, no gateway is contacted on that path.
        public var nodeReadGatewayFallback = false
        /// Per-node wait for a `POST /a/stream` answer, in seconds. Default 10.
        public var nodeReadTimeout: TimeInterval = defaultNodeReadTimeout
        /// False (default): the phantom-order guard is best-effort - when
        /// the open orders cannot be read, a debit proceeds (the contract
        /// still re-checks the balance) and `advisoryWarning` is told. True:
        /// that read failing refuses the debit with NODE_UNREACHABLE.
        public var strictReservedGuard = false
        /// Where best-effort failures are reported (an unreadable order book
        /// for the reserved guard or `getBalances`). Default: standard error,
        /// as the reference's `console.warn`. Pass `{ _ in }` to silence it.
        public var advisoryWarning: @Sendable (String) -> Void = standardErrorWarning
        /// How requests are sent. The default is `HTTPTransport` over
        /// `gateways` and `apiBaseURL`.
        public var transport: (any Transport)?

        public init(identity: String, privateKey: String) {
            self.identity = identity
            self.privateKey = privateKey
        }
    }

    public let identity: String
    /// This client's public key, in Varnir's own encoding: `0x`-hex for
    /// secp256k1, `<type>:<base64>` for a post-quantum key. It goes on the
    /// wire unchanged as `X-Varnir-Api-Key`, which is how the server
    /// resolves which primitive to verify with.
    public let publicKey: String
    let privateKey: String
    let transport: any Transport
    let namespace: String
    let transferContract: String?
    let keysContract: String?
    let onboardContract: String?
    let swapContract: String?
    let assignOwnerContract: String?
    let tenantsContract: String?
    let recoveryContract: String?
    let plansContract: String?
    let plansConfig: String?
    let invoicesContract: String?
    let allowSingleNodeInvoiceReads: Bool
    let allowSingleNodeRecoveryReads: Bool
    let strictReservedGuard: Bool
    let advisoryWarning: @Sendable (String) -> Void
    /// Kept to build the client a recovery session needs (`startRecovery`).
    let options: Options
    let tokenRegistryStream: String?
    let apiBaseURL: String?
    let expireAfterMs: Int64
    let ledgerNodes: [String]
    let nodeReadQuorum: Int
    let nodeReadGatewayFallback: Bool
    let nodeReadTimeout: TimeInterval
    /// What this client remembers between calls: the holds its own sends
    /// reported, and an attached API key. Locked, since the client is shared.
    let memory = ClientMemory()

    /// The base wait before a tenant-tagged transfer is re-sent after a lock
    /// refusal (0.25 s, doubling, jittered; four sends in all). A test hook;
    /// not part of the supported API.
    public var ledgerLockRetryDelay: TimeInterval = 0.25
    /// A switch-off refusal of a self-added tenancy tag, remembered until
    /// `until` for the membership record `tm` (ClientTenant.swift). In memory
    /// only, per client, never persisted.
    let tagFreeOffLock = NSLock()
    var tagFreeOff: (until: Date, tm: String)?
    /// How long a switch-off refusal is remembered.
    static let tagFreeOffMemory: TimeInterval = 5 * 60
    /// How long the payout-speed record waits before its one retry (two
    /// seconds). A test hook; not part of the supported API.
    public var withdrawalSpeedRetryDelay: TimeInterval = 2
    /// The backoff between reads of a stream a transaction just created (six
    /// reads over about 7.75 s). A test hook; not part of the supported API.
    public var createdStreamRetryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4]
    /// How long `registerInvoice` waits before asking the scanner again while
    /// it has not seen a just-created invoice (1.5 s, up to 8 retries). A test
    /// hook; not part of the supported API.
    public var invoiceRegisterRetryDelay: TimeInterval = 1.5
    /// The clock the ledger invoice path reads (ms since the epoch). A test
    /// hook, so the retry-token windows can be checked without waiting.
    var invoiceClock: @Sendable () -> Int64 = { nowMs() }
    /// The clock the recovery statements and `$expire` read (ms since the
    /// epoch). A test hook, so the signed bytes can be pinned.
    var recoveryClock: @Sendable () -> Int64 = { nowMs() }
    /// Replaces the agreed node read behind `invoiceRead` (the ids asked, the per-id result). A test hook, so a shared
    /// vector can give a read's exact outcome; nil (always, outside tests) reads the nodes.
    var invoiceNodeReadOverride: (@Sendable ([String]) async throws -> [String: NodeReadResult])?
    /// How long `createScannerInvoice` with `newWallets` waits before re-sending an
    /// invoice refused because a just-created wallet is not in the API's
    /// wallet index yet (1.5 s, up to 10 retries). A test hook; not part of
    /// the supported API.
    public var invoiceWalletRetryDelay: TimeInterval = 1.5
    /// How long `checkWallet` waits between "hold placed" and "the backend
    /// sees it" retries (1.5 s, growing). A test hook; not part of the
    /// supported API.
    public var walletCheckRetryDelay: TimeInterval = 1.5

    /// Builds a client, refusing anything it could not act correctly with.
    /// The private key is checked here (its type, and that its halves belong
    /// together), not at the first signature.
    public init(_ options: Options) throws {
        if options.identity.trimmingCharacters(in: .whitespaces).isEmpty {
            throw VarnirError.validation("an identity is required")
        }
        if options.privateKey.trimmingCharacters(in: .whitespaces).isEmpty {
            throw VarnirError.validation("a private key is required")
        }
        if options.gateways.isEmpty && options.transport == nil {
            throw VarnirError.validation("at least one gateway URL is required")
        }
        if options.nodeReadQuorum < 1 {
            throw VarnirError.validation(
                "nodeReadQuorum must be a whole number of at least 1 (1 = one node, 2 or more = that many nodes must agree); got "
                    + "\(options.nodeReadQuorum)")
        }
        publicKey = try Keys.publicKey(forPrivateKey: options.privateKey)
        identity = options.identity
        privateKey = options.privateKey
        transport = options.transport ?? HTTPTransport(gateways: options.gateways, apiBaseURL: options.apiBaseURL)
        namespace = options.namespace
        transferContract = options.transferContract
        keysContract = options.keysContract
        onboardContract = options.onboardContract
        swapContract = options.swapContract
        assignOwnerContract = options.assignOwnerContract
        tenantsContract = options.tenantsContract
        recoveryContract = options.recoveryContract
        plansContract = options.plansContract
        plansConfig = options.plansConfig
        invoicesContract = options.invoicesContract
        allowSingleNodeInvoiceReads = options.allowSingleNodeInvoiceReads
        allowSingleNodeRecoveryReads = options.allowSingleNodeRecoveryReads
        strictReservedGuard = options.strictReservedGuard
        advisoryWarning = options.advisoryWarning
        self.options = options
        tokenRegistryStream = options.tokenRegistryStream
        apiBaseURL = options.apiBaseURL
        expireAfterMs = options.expireAfterMs
        ledgerNodes = options.ledgerNodes
        nodeReadQuorum = options.nodeReadQuorum
        nodeReadGatewayFallback = options.nodeReadGatewayFallback
        nodeReadTimeout = options.nodeReadTimeout
    }

    /// Puts a key on the ledger and returns a client for the identity it
    /// mints.
    ///
    /// `options.identity` is IGNORED and replaced: the identity is a pure
    /// function of the public key - `sha256(publicKey + "identity")`, the
    /// same name Varnir.Onboard gives the stream - so it is computed here
    /// rather than taken on trust. Pass an empty identity.
    ///
    /// **Idempotent.** Because the id is computable without a transaction,
    /// an already-onboarded key submits nothing at all; and a key onboarded
    /// by somebody else between the check and the submission comes back as
    /// the ledger's "stream name exists", which is that same answer arriving
    /// late rather than a failure.
    public static func onboard(_ options: Options) async throws -> VarnirClient {
        if options.privateKey.trimmingCharacters(in: .whitespaces).isEmpty {
            throw VarnirError.validation("onboard: a private key is required")
        }
        let publicKey = try Keys.publicKey(forPrivateKey: options.privateKey)
        let identity = try Keys.computeIdentity(publicKey)
        var options = options
        options.identity = identity
        let client = try VarnirClient(options)

        // Ground truth, not a cache. A read failure answers false here, which
        // is the safe direction: the worst case is submitting an onboard the
        // ledger then refuses as already existing, which classifies to
        // ALREADY_SETTLED below and returns the same client.
        if await client.identityExists() { return client }

        let contract = try client.requireContract(client.onboardContract, "onboardContract", "onboard")
        // The UNTAGGED public key and its type, separately - the ledger
        // stores them that way, and the identity hash is over the untagged
        // value.
        let (keyType, onWire) = try Keys.onWirePublicKey(client.publicKey)
        let tx = Transactions.onboard(
            publicKey: onWire, keyType: keyType, contract: contract, namespace: client.namespace,
            expire: client.expire())
        let signature = try Signing.signPayload(tx.canonicalString, privateKey: client.privateKey)
        do {
            let receipt = try await client.submitEnvelope(Transactions.onboardEnvelope(tx, signature: signature))
            // The ledger names the stream itself. A disagreement would mean
            // this SDK's identity derivation has drifted from the contract's -
            // worth an error naming both rather than a client bound to an
            // identity nobody can find.
            if !receipt.newStreams.isEmpty && !receipt.newStreams.contains(identity) {
                throw VarnirError.validation(
                    "onboard: the ledger minted \(receipt.newStreams) but this key computes to \(identity) - "
                        + "the identity derivation disagrees with the contract")
            }
            return client
        } catch let error as VarnirError where error.code == .alreadySettled {
            // Onboarded between the check above and this submission: rare,
            // but the collision is real and its answer is simply the
            // computed id.
            return client
        } catch let error as VarnirError {
            // Onboarding the same key again returns the identity it already made.
            throw error.repeatSafe(true)
        }
    }

    // MARK: - Plumbing

    func expire() -> Int64 { nowMs() + expireAfterMs }

    /// A contract id as a transaction names it.
    ///
    /// `@1` is a VERSION WILDCARD, not decoration. Activeledger keeps every
    /// version of a contract it has loaded, and a transaction naming a bare
    /// id can go on resolving to a stale one indefinitely. `@1` matches any
    /// 1.x, so a redeploy is picked up without a node restart.
    static func contractRef(_ id: String) -> String { id.contains("@") ? id : "\(id)@1" }

    /// A configured contract's BARE id - the form an order's `domain` uses,
    /// because the contract compares it against its own id.
    func requireContractId(_ id: String?, _ field: String, _ action: String) throws -> String {
        guard let id, !id.isEmpty else {
            throw VarnirError.validation(
                "\(action) needs the contract id this deployment runs, which this client does not carry - "
                    + "set VarnirClient.Options.\(field)")
        }
        return id
    }

    /// The same id as a transaction names it.
    func requireContract(_ id: String?, _ field: String, _ action: String) throws -> String {
        Self.contractRef(try requireContractId(id, field, action))
    }

    func requireAPIBaseURL(_ action: String) throws {
        guard let apiBaseURL, !apiBaseURL.isEmpty else {
            throw VarnirError.validation(
                "\(action) talks to Varnir's own API rather than a gateway, and this client has no API base "
                    + "URL - set VarnirClient.Options.apiBaseURL")
        }
    }

    func requireTokenRegistry(_ action: String) throws -> String {
        guard let stream = tokenRegistryStream, !stream.isEmpty else {
            throw VarnirError.validation(
                "\(action) needs the token registry stream id, which is per-deployment and this client does "
                    + "not carry - set VarnirClient.Options.tokenRegistryStream")
        }
        return stream
    }

    /// Refuses to even ASK for a volatile document. Those hold key-share
    /// material; the gateway blocks them too, but catching it here means a
    /// bug that fed a `:volatile` id into a read never puts a key share on
    /// the wire in the first place.
    static func assertReadableStreamId(_ id: String) throws {
        if id.contains(":volatile") {
            throw VarnirError.validation("refusing to read \(id): a volatile document holds key-share material")
        }
    }

    func sendRequest(_ request: Request) async throws -> String {
        let response = try await transport.send(request)
        if response.isSuccess { return response.body }
        throw VarnirError(
            code: response.status == 404 ? .notFound : .contractRejected,
            message: "\(request.verb.rawValue) \(request.path) answered \(response.status): \(firstLine(response.body))")
    }

    /// A gateway read, parsed as JSON.
    func gatewayJSON(_ path: String) async throws -> JSONValue {
        let body = try await sendRequest(.get(.gateway, path))
        do {
            return try JSONValue.parse(body)
        } catch {
            throw VarnirError.validation("\(path) answered with something that is not JSON: \(error)")
        }
    }

    /// Signs a transaction and submits it.
    ///
    /// SERIALISED ONCE. The same string is signed and sent - re-serialising
    /// is not guaranteed to reproduce the bytes, and a caller who signs one
    /// serialisation and sends another has built a transaction the ledger
    /// refuses for reasons that look like anything but that.
    func submit(_ tx: JSONObject, sigKey: String) async throws -> LedgerReceipt {
        let signature = try Signing.signPayload(tx.canonicalString, privateKey: privateKey)
        return try await submitEnvelope(Transactions.envelope(tx, sigs: [(sigKey, signature)]))
    }

    func submitEnvelope(_ envelope: JSONObject) async throws -> LedgerReceipt {
        let answer: (body: String, hadTransportFailure: Bool)
        do {
            answer = try await transport.submit(envelope.canonicalString)
        } catch let error as VarnirError {
            // Not retryable, whatever a caller's own Transport says: a node may
            // have committed it and lost the reply.
            throw error.repeatSafe(false)
        }
        return try readLedgerResponse(answer.body, hadTransportFailure: answer.hadTransportFailure)
    }

    // MARK: - Reads

    /// The identity's ledger stream document, exactly as stored. Consensus
    /// state: what every node agrees is true, and no key material is or ever
    /// will be in it.
    public func getIdentityStream() async throws -> JSONValue {
        try Self.assertReadableStreamId(identity)
        return try await gatewayJSON("/console/stream/\(encodeURIComponent(identity))")
    }

    /// Whether an identity (this client's, by default) exists on the ledger.
    ///
    /// SWALLOWS ERRORS AND ANSWERS FALSE, matching the reference: this is
    /// used to decide whether onboarding is needed, where "I could not reach
    /// a gateway" and "it is not there" lead to the same next step. Use
    /// `getIdentityStream` when the difference matters.
    public func identityExists(_ identity: String? = nil) async -> Bool {
        let path = "/identity/\(encodeURIComponent(identity ?? self.identity))/exists"
        guard let doc = try? await gatewayJSON(path) else { return false }
        return doc["exists"] == .bool(true)
    }

    /// Every token this network credits, from the on-ledger registry - read
    /// straight off the stream, so it is consensus state and not a cache.
    public func listTokens() async throws -> [Token] {
        let stream = try requireTokenRegistry("listTokens")
        try Self.assertReadableStreamId(stream)
        let doc = try await gatewayJSON("/console/stream/\(encodeURIComponent(stream))")
        guard let networks = doc["tokens"].objectValue else { return [] }
        var tokens: [Token] = []
        for (network, entries) in networks.entries {
            guard let entries = entries.objectValue else { continue }
            for (address, meta) in entries.entries {
                tokens.append(
                    Token(
                        network: network, address: address,
                        symbol: meta["symbol"].stringValue ?? address,
                        decimals: Int(meta["decimals"].intValue ?? 0),
                        chargeable: meta["chargeable"] == .bool(true),
                        // Absent means ENABLED: entries written before the
                        // field existed are live tokens.
                        enabled: meta["enabled"] != .bool(false)))
            }
        }
        return tokens
    }

    /// One token by network and contract address, or nil. Address matching
    /// tolerates `0x` and Tron `41` prefixes and any case. On a Tron network a
    /// base58 `T…` address is decoded to the registry's hex form; one with a
    /// bad checksum throws a validation error before the registry is read.
    public func getToken(network: String, address: String) async throws -> Token? {
        let wanted = try registryTokenKey(network: network, token: address)
        return try await listTokens().first {
            $0.network.lowercased() == network.lowercased() && normaliseTokenAddress($0.address) == wanted
        }
    }

    /// Recent transactions for one identity (this client's, by default), from
    /// the same activity feed the explorer renders. The identity is a filter,
    /// not a credential - the feed is public.
    public func listTransactions(from: Int = 0, limit: Int = 25, identity: String? = nil) async throws -> JSONValue {
        try await gatewayJSON(
            "/transactions?identity=\(encodeURIComponent(identity ?? self.identity))&from=\(from)&limit=\(limit)")
    }

    /// One submitted transfer's receipt, or nil while it is still working
    /// its way through the gateway's presign queue. "Not found" and "not
    /// finished yet" are the same answer from this route. Once present,
    /// check `success`: a refunded, FAILED withdrawal is a receipt too.
    public func getTransfer(_ umid: String) async -> JSONValue? {
        guard let doc = try? await gatewayJSON("/receipt/\(encodeURIComponent(umid))"), doc.isObject else {
            return nil
        }
        return doc
    }

    /// A held treasury proposal, or nil if that stream is not one. The
    /// ordinary send path creates streams too, so "a stream was created" is
    /// not evidence of a hold - `requiresTreasury` is.
    public func getTransferProposal(_ id: String) async throws -> TransferProposal? {
        guard let doc = try await readStreamDoc(id) else { return nil }
        return Self.proposal(id: id, doc: doc)
    }

    /// One stream's document, or nil for a not-found or error body (or a
    /// gateway failure). Throws only for a volatile id.
    func readStreamDoc(_ id: String) async throws -> JSONValue? {
        try Self.assertReadableStreamId(id)
        guard let doc = try? await gatewayJSON("/console/stream/\(encodeURIComponent(id))") else { return nil }
        if !doc.isObject || doc["notFound"] == .bool(true) || doc["error"].isString { return nil }
        return doc
    }

    /// One stream's document, or nil for a not-found or error body (or a body
    /// that is not JSON). Unlike `readStreamDoc`, a gateway failure THROWS -
    /// the reference's `readStreamDoc`, for the callers that must not read an
    /// outage as "not there".
    func readStreamDocStrict(_ id: String) async throws -> JSONValue? {
        try Self.assertReadableStreamId(id)
        let body = try await sendRequest(.get(.gateway, "/console/stream/\(encodeURIComponent(id))"))
        guard let doc = try? JSONValue.parse(body), doc.isObject, doc["notFound"] != .bool(true),
            !doc["error"].isString
        else { return nil }
        return doc
    }

    /// A stream the transaction just created, read until it is visible.
    ///
    /// Read-after-write: the gateway may read a node that has not yet
    /// written this commit. Every id in `$streams.new` exists once the commit
    /// has landed, so not-found here is lag: retry with backoff, and if it
    /// never appears, throw OUTCOME_UNKNOWN carrying the committed umid
    /// rather than guess. It is not a resend signal.
    private func readCreatedStreamDoc(_ id: String, umid: String) async throws -> JSONValue {
        let delays = createdStreamRetryDelays
        for attempt in 0...delays.count {
            if let doc = try await readStreamDoc(id) { return doc }
            if attempt < delays.count { try? await Task.sleep(nanoseconds: UInt64(delays[attempt] * 1e9)) }
        }
        throw VarnirError.outcomeUnknown(
            umid: umid,
            "Transaction \(umid) COMMITTED, but the stream it created (\(id)) could not be read back, so whether "
                + "it was held for co-sign is unknown. Do NOT resend: check getTransferProposal(\"\(id)\") once "
                + "the gateways catch up")
    }

    static func proposal(id: String, doc: JSONValue) -> TransferProposal? {
        guard doc["requiresTreasury"] == .bool(true) else { return nil }
        let request = doc["request"]
        let recipient = doc["recipient"]
        return TransferProposal(
            id: id,
            umid: doc["umid"].stringValue ?? "",
            request: ProposalRequest(
                network: request["network"].nonEmptyString, token: request["token"].nonEmptyString,
                amount: request["amount"].nonEmptyString, to: request["to"].nonEmptyString),
            approvedBy: doc["approved"].nonEmptyString,
            approvedAt: doc["approvedAt"].nonEmptyString,
            proposedBy: doc["proposedBy"].nonEmptyString,
            voidedBy: doc["voided"].nonEmptyString,
            voidedAt: doc["voidedAt"].nonEmptyString,
            expiresAt: doc["expiresAt"].nonEmptyString,
            entry: doc["entry"].nonEmptyString,
            recipient: recipient["stream"].nonEmptyString.map {
                ProposalRecipient(
                    stream: $0, wallet: recipient["wallet"].nonEmptyString,
                    toAddress: recipient["toAddress"].nonEmptyString)
            },
            tenantFeeShard: TenantTag.proposalEscrowShard(doc),
            tenantFee: doc["tenantFee"].isObject ? doc["tenantFee"] : nil,
            invoice: doc["invoice"]["id"].stringValue.flatMap { id in
                doc["invoice"]["wallet"].stringValue.map { ProposalInvoice(id: id, wallet: $0) }
            })
    }

    /// Proposals on this identity waiting for a treasury key.
    ///
    /// Read off the identity's own stream, where the contract registers each
    /// one - proposal streams are readable only by id and nothing indexes
    /// them. Each entry is checked against the proposal stream itself, so
    /// one left behind by a confirmation that could not tidy up after itself
    /// is not reported as still pending.
    public func listPendingApprovals() async throws -> [PendingApproval] {
        let stream = try await getIdentityStream()
        guard let pending = stream["pendingTreasury"].objectValue else { return [] }
        var out: [PendingApproval] = []
        for (id, summary) in pending.entries {
            guard let proposal = try? await getTransferProposal(id), !proposal.isSettled else { continue }
            out.append(
                PendingApproval(
                    id: id, umid: summary["umid"].stringValue ?? "",
                    network: summary["network"].nonEmptyString, token: summary["token"].nonEmptyString,
                    amount: summary["amount"].nonEmptyString, to: summary["to"].nonEmptyString,
                    at: summary["at"].nonEmptyString,
                    // Off the proposal stream, which is the authority on the
                    // terms - not the identity's own summary.
                    expiresAt: proposal.expiresAt, isExpired: proposal.isExpired))
        }
        return out
    }

    /// Every authority on this identity, with its scopes, policy and expiry.
    ///
    /// TWO INDEPENDENT READS: the authorities from the identity's `:stream`
    /// meta document, the restrictions from its state. Each may be served by
    /// a different node, so right after a key change a key can come back
    /// present but with no scopes - a stale read, not a key attached without
    /// its policy. Never treat an empty `scopes` from a single read as proof
    /// that none is attached.
    public func listLedgerKeys() async throws -> [LedgerKey] {
        try Self.assertReadableStreamId(identity)
        let meta = try await gatewayJSON("/console/stream/\(encodeURIComponent(identity + ":stream"))")
        try requireStreamDoc(meta, "the authorities")
        let state = try await getIdentityStream()
        try requireStreamDoc(state, "the stream state")

        let restrictions = state["restrictions"]
        var out: [LedgerKey] = []
        for authority in meta["authorities"].arrayValue ?? [] {
            guard let publicKey = authority["public"].stringValue else { continue }
            let hash = authority["hash"].stringValue ?? Primitives.sha256Hex(publicKey)
            let entry = restrictions.objectValue?[hash] ?? .null
            let stake = authority["stake"].intValue ?? 0
            let label = authority["label"].nonEmptyString
            let policy = entry["policy"]
            out.append(
                LedgerKey(
                    publicKey: publicKey,
                    keyType: authority["type"].stringValue ?? "unknown",
                    stake: stake, label: label,
                    umid: authority["umid"].nonEmptyString.flatMap { $0 == publicKey ? nil : $0 },
                    // Exact 100, never `>=`: the contract writes the
                    // customer-service read role at stake 9000.
                    role: deriveKeyRole(stake: stake, label: label),
                    isOwner: stake == 100,
                    scopes: (entry["scopes"].arrayValue ?? []).compactMap(\.stringValue),
                    policy: policy.isNull ? nil : policy,
                    expire: authority["expire"].nonEmptyString))
        }
        return out
    }

    /// A single L1 deposit's status, from two independent best-effort reads:
    /// has Varnir credited it, and has the chain even seen it. `.unknown` is
    /// not proof the deposit never happened.
    public func getDeposit(chain: String, txHash: String) async throws -> DepositStatus {
        guard let config = Networks.chainConfig(chain) else { throw VarnirError.validation("unknown chain \"\(chain)\"") }

        if let doc = try? await gatewayJSON("/d/\(encodeURIComponent(txHash))"),
            let umid = doc["umid"]["$umid"].stringValue
        {
            return DepositStatus(
                chain: config.alias, txHash: txHash, status: .confirmed, umid: umid,
                userStream: doc["umid"]["$tx"]["$i"]["admin"]["multi"][0]["userStream"].nonEmptyString, l1: nil)
        }

        // The alias, not the ledger code: minigate's read-only routes speak
        // the alias ('niles'), unlike the ledger itself ('TRX-NILE').
        let l1 = (try? await gatewayJSON(
            "/pull-verify/\(encodeURIComponent(config.alias))/\(encodeURIComponent(txHash))"))
            .map {
                L1Lookup(
                    provider: $0["provider"].stringValue ?? "", blockNumber: $0["lookup"]["blockNumber"].intValue,
                    status: $0["lookup"]["status"].nonEmptyString)
            }
        return DepositStatus(
            chain: config.alias, txHash: txHash, status: l1 == nil ? .unknown : .pending, umid: nil, userStream: nil,
            l1: l1)
    }

    // MARK: - Wallets

    /// Every L1 wallet assigned to this identity. A chain this build does
    /// not know is dropped rather than guessed.
    public func listWallets() async throws -> [Wallet] {
        let rows = try await gatewayJSON("/users/\(encodeURIComponent(identity))/wallets")
        return (rows.arrayValue ?? []).compactMap { row in
            guard let id = row["id"].stringValue, let address = row["address"].stringValue,
                let network = row["network"].stringValue, let config = Networks.chainConfig(network)
            else { return nil }
            return Wallet(
                id: id, address: address, chain: config.alias, symbol: config.nativeSymbol,
                keyMethod: row["key_method"].stringValue ?? "standard")
        }
    }

    /// This identity's wallet on a chain - the existing one, or a freshly
    /// claimed one. Calling it repeatedly is safe and cheap.
    public func getWallet(chain: String) async throws -> Wallet {
        guard let config = Networks.chainConfig(chain) else { throw VarnirError.validation("unknown chain \"\(chain)\"") }
        if let existing = try await listWallets().first(where: { $0.chain == config.alias }) { return existing }
        return try await createWallet(chain: chain)
    }

    /// Claims a pregenerated L1 wallet and assigns it to this identity
    /// on-chain.
    ///
    /// The gateway only says which wallet is free; it never signs the
    /// assignment. Ownership is established by a Varnir.AssignOwner
    /// transaction signed with this identity's own key, and AssignOwner
    /// refuses an already-owned wallet - a "Key already assigned" race
    /// against another caller is retried with a fresh claim, up to three
    /// attempts.
    public func createWallet(chain: String, keyMethod: String = "standard") async throws -> Wallet {
        let wallets = try await claimAndAssign([(chain: chain, keyMethod: keyMethod)])
        return wallets[0]
    }

    /// Claims one pool wallet per spec and assigns them all to this identity
    /// in ONE AssignOwner transaction (the contract assigns every `$o`
    /// stream), so several wallets cost one ledger round and lock this
    /// identity once rather than once per wallet. Returns them in spec order.
    ///
    /// Read-after-write, tolerates lag: a gateway marks a pool wallet
    /// assigned only when the AssignOwner event reaches it, so a claim can
    /// pick one another caller just took. The contract refuses the whole
    /// transaction ("Key already assigned"); nothing is assigned twice. The
    /// gateway leases a wallet it hands out, so claiming again gets a
    /// different one: that refusal is retried with fresh claims for EVERY
    /// wallet. Any other error, or the third refusal, is thrown.
    func claimAndAssign(_ specs: [(chain: String, keyMethod: String)]) async throws -> [Wallet] {
        let configs = try specs.map { spec in
            guard let config = Networks.chainConfig(spec.chain) else {
                throw VarnirError.validation("unknown chain \"\(spec.chain)\"")
            }
            return config
        }
        let contract = try requireContract(assignOwnerContract, "assignOwnerContract", "createWallet")
        let attempts = 3
        var attempt = 1
        while true {
            var claims: [(id: String, address: String, method: String)] = []
            for (config, spec) in zip(configs, specs) {
                claims.append(try await claimPoolWallet(config, keyMethod: spec.keyMethod))
            }
            // The owner is an INPUT (see Transactions.assignOwner). The
            // signature is keyed by the STREAM ID being signed for, not the
            // $i label, and the expiry is set here, BEFORE signing.
            let tx = Transactions.assignOwner(
                identity: identity, walletStreams: claims.map(\.id), contract: contract, namespace: namespace,
                expire: expire())
            do {
                _ = try await submit(tx, sigKey: identity)
            } catch let error as VarnirError
                where attempt < attempts
                && error.message.range(of: "key already assigned", options: .caseInsensitive) != nil
            {
                attempt += 1
                continue
            }
            return zip(claims, configs).map { claimed, config in
                Wallet(
                    id: claimed.id, address: claimed.address, chain: config.alias, symbol: config.nativeSymbol,
                    keyMethod: claimed.method)
            }
        }
    }

    /// One free pool wallet on a chain, from the first gateway that has one.
    private func claimPoolWallet(
        _ config: Chain, keyMethod: String
    ) async throws -> (id: String, address: String, method: String) {
        // Every gateway, not the first that answers: each serves from its own
        // watchlist, and one with nothing left replies 200 with an error body
        // rather than failing - so ordinary failover never triggers.
        let path =
            "/pregen-pool/claim/\(encodeURIComponent(config.alias))/\(encodeURIComponent(config.poolSymbol))/"
            + encodeURIComponent(keyMethod)
            // ?identity= lets the gateway refuse an account already past its wallet cap.
            + "?identity=\(encodeURIComponent(identity))"
        var last = "none"
        for answer in await transport.sendAll(.get(.gateway, path)) {
            let body: String
            switch answer {
            case .success(let response): body = response.body
            case .failure(let error):
                last = error.message
                continue
            }
            guard let claim = try? JSONValue.parse(body) else {
                last = "a gateway answered with something that is not JSON: \(firstLine(body))"
                continue
            }
            // A plan refusal is the account's, not this gateway's: every gateway would say the same.
            if claim["code"].stringValue == "plan_limit" {
                throw VarnirError(code: .planLimit, message: claim["error"].stringValue ?? "plan limit reached")
            }
            if let error = claim["error"].stringValue {
                last = error
                continue
            }
            if let id = claim["id"].stringValue, let address = claim["address"].stringValue {
                return (id, address, claim["key_method"].stringValue ?? keyMethod)
            }
            last = "a gateway returned no wallet"
        }
        throw VarnirError(
            code: .notFound,
            message: "no \(config.alias) wallet could be claimed from any gateway. Last answer: \(last)")
    }

    /// This identity's wallet balances as the CHAIN reports them - a live
    /// read, not the ledger's own book-keeping. The two disagree whenever a
    /// deposit has landed on chain but not yet been credited.
    public func getWalletL1Balances(chain: String) async throws -> [WalletL1Balance] {
        guard let config = Networks.chainConfig(chain) else { throw VarnirError.validation("unknown chain \"\(chain)\"") }
        let wallets = try await listWallets().filter { $0.chain == config.alias }
        if wallets.isEmpty { return [] }

        let body = try JSONObject([
            "network": .string(config.alias), "addresses": .array(wallets.map { .string($0.address) }),
        ]).canonicalString
        let request = Request(.post, .gateway, "/l1-native-balance").withBody(body, contentType: "application/json")
        let text = try await sendRequest(request)
        guard let doc = try? JSONValue.parse(text) else {
            throw VarnirError.validation("/l1-native-balance answered with something that is not JSON")
        }
        guard doc["status"].stringValue == "ok" else {
            throw VarnirError.fromRejection(doc["error"].stringValue ?? "reading L1 wallet balances failed")
        }
        return wallets.map { wallet in
            let raw = doc["balances"][wallet.address].nonEmptyString
            return WalletL1Balance(
                wallet: wallet, raw: raw, amount: raw.flatMap { try? fromRaw($0, decimals: config.nativeDecimals) })
        }
    }

    // MARK: - The money path

    /// Sends `amount` to `to`, choosing where it settles per `settlement`:
    ///
    ///  - `to` is a Varnir identity (`isIdentityId`): always settles on the
    ///    ledger via `transferOnLedger` - no lookup, no L1 gas.
    ///  - `to` is an L1 address: `.auto`/`.ledger` look it up first with
    ///    `GET /wallets/by-address/<ledgerCode>/<to>`. If it names a Varnir
    ///    wallet with a live owner, the transfer settles on the ledger,
    ///    carrying `wallet`/`toAddress` so the contract can confirm the
    ///    wallet's owner before crediting it. If the lookup finds nothing
    ///    (404), the wallet has no owner, or `.l1` was passed, it falls back
    ///    to the L1 withdrawal path. Any other lookup failure also falls back
    ///    under `.auto` but is rethrown under `.ledger`, which never silently
    ///    downgrades to L1.
    ///  - The wallet's owner having been recovered to a successor identity
    ///    refuses the ledger credit. `.auto` falls back to L1 for this too;
    ///    `.ledger` rethrows.
    ///  - `.ledger` with no ledger route available throws VALIDATION and
    ///    sends nothing.
    ///
    /// READ THE RESULT REGARDLESS OF PATH. Over the signing key's co-sign
    /// threshold the ledger records a PROPOSAL instead of executing, and
    /// nothing is thrown either way. `SendResult.settled` is the check.
    ///
    /// `amount` is a human decimal string, scaled against the token's own
    /// decimals. `ref` (1-256 characters) distinguishes an otherwise
    /// identical payment for the repeat-payment guard; `repeat` deliberately
    /// resends one made in the last 10 minutes (owner key only). `speed` is
    /// how quickly an L1 withdrawal should go out - recorded, not yet acted
    /// on; see `PayoutSpeed`. It is never signed into the transaction.
    ///
    /// `maxTenantFee` (smallest unit) bounds a tenancy member's fee on
    /// whichever route the send takes: the `transfer` fee on the ledger, the
    /// `withdrawal` fee on L1 (signed as `maxFee`; one below the quote is
    /// refused before signing). The two fees differ: quote both with
    /// `quoteTenantFee` and pass the one for the route, or the larger when the
    /// route is not known. Ignored for an identity that is not a member.
    public func send(
        chain: String, to: String, amount: String, token: String? = nil, settlement: Settlement = .auto,
        ref: String? = nil, repeat: Bool = false, speed: PayoutSpeed? = nil, maxTenantFee: String? = nil
    ) async throws -> SendResult {
        try validateRef(ref, "send")
        // The destination must be a well-formed address for THIS network before
        // the by-address lookup, the ledger or a signature sees it (core
        // contract 5.2). An identity id is a ledger target, not an L1 address,
        // unless the caller pinned .l1.
        if settlement == .l1 || !isIdentityId(to) { try L1Address.assertValid(network: chain, address: to) }
        if settlement == .l1 {
            return try await sendOnL1(
                chain: chain, to: to, amount: amount, token: token, ref: ref, repeat: `repeat`, speed: speed,
                maxTenantFee: maxTenantFee)
        }
        guard let config = Networks.chainConfig(chain) else {
            throw VarnirError.validation("send: unknown chain \"\(chain)\"")
        }

        if isIdentityId(to) {
            var moved = try await transferOnLedger(
                chain: chain, toIdentity: to, amount: amount, token: token, ref: ref, repeat: `repeat`, maxTenantFee: maxTenantFee)
            moved.settledOn = .ledger
            return moved
        }

        var owner: String?
        var walletId: String?
        do {
            (owner, walletId) = try await lookupWalletByAddress(ledgerCode: config.ledgerCode, address: to)
        } catch let error as VarnirError {
            // 404 = not a Varnir address. Any other failure: `.auto` must not
            // block a payment on a lookup outage, but `.ledger` must never
            // fall back to L1.
            if settlement == .ledger && error.status != 404 { throw error }
        }

        if let owner, let walletId {
            do {
                var moved = try await transferOnLedger(
                    chain: chain, toIdentity: owner, amount: amount, token: token, wallet: walletId, toAddress: to,
                    ref: ref, repeat: `repeat`, maxTenantFee: maxTenantFee)
                moved.settledOn = .ledger
                return moved
            } catch let error as VarnirError {
                // The wallet's owner has been recovered to a new identity. On
                // L1 the deposit lands and is swept to the new identity, so
                // `.auto` goes there.
                if settlement == .ledger || !error.message.contains("Identity recovered") { throw error }
                return try await sendOnL1(
                    chain: chain, to: to, amount: amount, token: token, ref: ref, repeat: `repeat`, speed: speed,
                maxTenantFee: maxTenantFee)
            }
        }

        if settlement == .ledger {
            throw VarnirError.validation(
                "\(to) is not a Varnir identity or wallet on \(chain), and settlement 'ledger' does not allow L1")
        }
        return try await sendOnL1(
            chain: chain, to: to, amount: amount, token: token, ref: ref, repeat: `repeat`, speed: speed,
                maxTenantFee: maxTenantFee)
    }

    /// Resolves an L1 address to a Varnir wallet, through the status-checked
    /// lookup so a 404 can be told apart from a real outage. The owner is nil
    /// when the wallet exists but has no live owner.
    private func lookupWalletByAddress(ledgerCode: String, address: String) async throws -> (String?, String?) {
        let response = try await transport.getChecked(
            "/wallets/by-address/\(encodeURIComponent(ledgerCode))/\(encodeURIComponent(address))")
        guard let found = try? JSONValue.parse(response.body) else {
            throw VarnirError.validation("wallet lookup returned unreadable JSON")
        }
        return (found["owner"].nonEmptyString, found["id"].nonEmptyString)
    }

    /// The L1 withdrawal path: submits ONE presign transaction and returns
    /// its umid. It does not wait for the money to move - the gateway's
    /// presign queue finishes the broadcast asynchronously.
    ///
    /// No `$r.wallet`: this client does not CHOOSE which wallet signs. The
    /// gateway is the last hop before signing and picks a wallet that
    /// actually covers the send. `$entry` is `"sign"`; the contract rewrites
    /// it to `"presign"` itself.
    ///
    /// A withdrawal that went out carries `speed` - the one given, or
    /// Economy. Only an EXPLICIT speed is recorded with the API; a held
    /// proposal carries neither, since nothing went out.
    ///
    /// A MEMBER of a tenancy (`TenantTag.identityTenancy`, the rule
    /// `transferOnLedger` tags by) names its shard UNSIGNED in `$o.tenant`
    /// with the fee bound `$i.owner.tenant = {version, [parentVersion,]
    /// [maxFee]}` (`TenantTag.buildMemberWithdrawal`, W2), entered at the
    /// tenant family's node; `maxTenantFee` bounds the tenancy's `withdrawal`
    /// fee. With tag-free fees off the ledger refuses the shard (a switch-off
    /// refusal) and the plain withdrawal is sent once more, remembered for
    /// `tagFreeOffMemory` as for a transfer. `retryOf` is set on the one
    /// rebuild that names the shard after a remembered switch-off went stale:
    /// the refusal that started it, thrown as is (no second send) when the
    /// fresh reads find no usable tenancy.
    private func sendOnL1(
        chain: String, to: String, amount: String, token: String?, ref: String?, repeat: Bool, speed: PayoutSpeed?,
        maxTenantFee: String? = nil, retryOf: VarnirError? = nil
    ) async throws -> SendResult {
        let contract = try requireContract(transferContract, "transferContract", "send")
        let leg = try await resolveAssetLeg(chain: chain, token: token, amount: amount, action: "send")
        // Rebuilt for every send (a fresh `$expire`).
        func plainTx() -> JSONObject {
            Transactions.send(
                identity: identity, network: leg.network, token: leg.token, amount: leg.amount, to: to, ref: ref,
                repeat: `repeat`, contract: contract, namespace: namespace, expire: expire())
        }

        // A member names its shard (W2); everyone else sends the plain withdrawal.
        let own = try await buildOwnWithdrawal(plainTx(), amountRaw: leg.amount, maxFee: maxTenantFee)
        if let retryOf, own.built == nil { throw retryOf }
        // The tenancy fee is debited as well, in the same asset.
        let debited = (BigUInt(leg.amount) ?? .zero) + (own.built.flatMap { BigUInt($0.quote.fee) } ?? .zero)
        try await assertWithinAvailable(
            Leg(network: leg.network, token: leg.token, amount: debited.description), action: "send")

        var tenant = own.built.map { TenantTransfer(shardId: $0.shardId, quote: $0.quote) }
        let receipt: LedgerReceipt
        do {
            if let member = own.built {
                // It writes the tenancy's shard: entered at the tenant family's node, as a tagged transfer is.
                let signature = try Signing.signPayload(member.tx.canonicalString, privateKey: privateKey)
                let envelope = try Transactions.envelope(member.tx, sigs: [(identity, signature)]).canonicalString
                receipt = try await submitAtEntryNode(ledgerNodes, label: member.entryLabel, envelope: envelope)
            } else {
                receipt = try await submit(plainTx(), sigKey: identity)
            }
        } catch let error as VarnirError {
            // Plain only because a switch-off refusal was remembered, and refused
            // "name its shard": the switch has since been turned on. Forget it and
            // build the withdrawal again, naming the shard (fresh reads), once.
            if own.built == nil && own.remembered && error.message.contains(TenantTag.nameItsShard) {
                forgetTagFreeOff()
                if retryOf != nil || error.afterTransportFailure { throw error }
                return try await sendOnL1(
                    chain: chain, to: to, amount: amount, token: token, ref: ref, repeat: `repeat`, speed: speed,
                    maxTenantFee: maxTenantFee, retryOf: error)
            }
            // Refused only because tag-free fees are off: the plain withdrawal,
            // once. Never after a transport failure (the first may have
            // committed). Refused again "name its shard": the first refusal.
            guard own.built != nil, !error.afterTransportFailure, TenantTag.isSwitchOffTagRefusal(error.message) else {
                throw error
            }
            do {
                receipt = try await submit(plainTx(), sigKey: identity)
            } catch let second as VarnirError where second.message.contains(TenantTag.nameItsShard) {
                throw error
            }
            tenant = nil
            if let tmKey = own.tmKey { rememberTagFreeOff(tmKey) }
        }
        var result = try await finishTransfer(receipt, kind: .l1, tenant: tenant)
        result.settledOn = .l1
        if result.proposal != nil { return result }
        result.speed = speed ?? .economy
        if let speed { result.speedRecorded = await recordWithdrawalSpeed(umid: result.umid, speed: speed) }
        return result
    }

    /// Records the payout speed chosen for an L1 withdrawal that went out:
    /// `POST /api/withdrawals/speed`, body exactly `{"umid":..,"speed":..}`.
    ///
    /// BEST-EFFORT, AND NEVER FAILS THE SEND - the money has already moved,
    /// and an error here would invite the caller to send again. True on any
    /// 2xx; a 503, network error or timeout is retried ONCE after about two
    /// seconds; anything else gives up at once.
    private func recordWithdrawalSpeed(umid: String, speed: PayoutSpeed) async -> Bool {
        guard apiBaseURL != nil else { return false }
        // Built once; every attempt signs and sends these same bytes.
        // Strings only, so it always serialises.
        guard let body = try? JSONObject(["umid": .string(umid), "speed": .string(speed.rawValue)]).canonicalString
        else { return false }
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(withdrawalSpeedRetryDelay * 1e9)) }
            // Signed per attempt: the timestamp is part of the signed message.
            guard
                let request = try? apiSignedRequest(
                    .post, "/api/withdrawals/speed", routeTag: withdrawalSpeedRouteTag, body: body, ownKey: true)
            else { return false }
            // `sendAll` rather than `send`: `send` turns a 5xx into an
            // "unreachable" error, which would make a 500 look like a 503
            // and retry it. This needs the status as the API gave it.
            switch await transport.sendAll(request.withTimeout(withdrawalSpeedTimeout)).first {
            case .success(let response) where response.isSuccess: return true
            case .success(let response) where response.status != 503: return false
            default: continue  // 503, a network error or a timeout: the one retry.
            }
        }
        return false
    }

    /// Moves a pooled L2 balance to ANOTHER IDENTITY on this ledger. No L1
    /// transaction, no gas, and no bridge. Same hold semantics as `send`:
    /// check `SendResult.settled`.
    ///
    /// `wallet` and `toAddress` let `send` raise this on behalf of an
    /// address-routed send it already resolved - leave both nil for a direct
    /// identity-to-identity transfer. Its own result does not carry
    /// `settledOn`; only `send`'s does.
    ///
    /// With no `tenant` (the usual case) and `ledgerNodes` set, this reads the
    /// identity's own stream and, when its membership record names a tenancy
    /// (`tm.m`) that is live, not stopped, in `membership` signing and still
    /// counts it a member (the ledger's rule), names that tenancy's one valid
    /// shard: with `maxTenantFee` the tagged form with that cap as `maxFee`,
    /// without it the tag-free form (`{version}`, no id, no bound). Anyone
    /// else sends untagged, as before. A self-added tag the ledger refuses only
    /// because tag-free fees are off is sent once more untagged. Own stream
    /// unreadable: untagged; tenancy unreadable: tenantReadFailed.
    ///
    /// `maxTenantFee` (OPTIONAL, HIGHLY RECOMMENDED): the most tenancy fee, in
    /// the asset's smallest unit (pass the fee the user saw), signed as
    /// `maxFee`; one below the quoted fee is refused before signing. The
    /// ledger: no cap, the send processes (refused if the fee is above 3% of the amount, and refused right after a fee rise until a cap is signed); fee
    /// <= cap, it processes; fee > cap, it fails.
    public func transferOnLedger(
        chain: String, toIdentity: String, amount: String, token: String? = nil, wallet: String? = nil,
        toAddress: String? = nil, ref: String? = nil, repeat: Bool = false, tenant: TransferTenant? = nil,
        maxTenantFee: String? = nil
    ) async throws -> SendResult {
        try validateRef(ref, "transferOnLedger")
        let contract = try requireContract(transferContract, "transferContract", "transferOnLedger")
        if let tenant {
            return try await transferTagged(
                chain: chain, toIdentity: toIdentity, amount: amount, token: token, wallet: wallet,
                toAddress: toAddress, ref: ref, repeat: `repeat`, tenant: tenant, maxTenantFee: maxTenantFee)
        }
        let (own, remembered) = try await ownTenancy(useMemory: maxTenantFee == nil)
        if let own {
            return try await transferTagged(
                chain: chain, toIdentity: toIdentity, amount: amount, token: token, wallet: wallet,
                toAddress: toAddress, ref: ref, repeat: `repeat`, tenant: TransferTenant(id: own.tenantId),
                maxTenantFee: maxTenantFee, own: own)
        }
        let leg = try await resolveAssetLeg(chain: chain, token: token, amount: amount, action: "transferOnLedger")
        try await assertWithinAvailable(leg, action: "transferOnLedger")
        let tx = Transactions.transferOnLedger(
            identity: identity, toIdentity: toIdentity, network: leg.network, token: leg.token, amount: leg.amount,
            wallet: wallet, toAddress: toAddress, ref: ref, repeat: `repeat`, contract: contract,
            namespace: namespace, expire: expire())
        do {
            return try await submitTransfer(tx, kind: .l2)
        } catch let error as VarnirError where remembered && error.message.contains(TenantTag.nameItsShard) {
            // Untagged only because a switch-off refusal was remembered, and
            // refused "name its shard": the switch has since been turned on.
            // Forget it and build the transfer again, tagged (fresh reads), once.
            forgetTagFreeOff()
            if error.afterTransportFailure { throw error }
            // No usable tenancy on the fresh read: the refusal, with no second send.
            guard let again = try await ownTenancy(useMemory: maxTenantFee == nil).own else { throw error }
            return try await transferTagged(
                chain: chain, toIdentity: toIdentity, amount: amount, token: token, wallet: wallet,
                toAddress: toAddress, ref: ref, repeat: `repeat`, tenant: TransferTenant(id: again.tenantId),
                maxTenantFee: maxTenantFee, own: again, retryOf: error)
        }
    }

    // MARK: - Keys

    /// Attaches an authority to this identity. Owner-key only.
    public func addKey(publicKey: String, keyType: KeyType) async throws -> String {
        try Keys.requireVarnirType(keyType, "addKey")
        let contract = try requireContract(keysContract, "keysContract", "addKey")
        let (_, onWire) = try Keys.onWirePublicKey(publicKey)
        try refuseOwnerKey(onWire)
        let tx = Transactions.addKey(
            identity: identity, publicKey: onWire, keyType: keyType, contract: contract, namespace: namespace,
            expire: expire())
        return try await submit(tx, sigKey: identity).umid
    }

    /// Detaches an authority from this identity.
    ///
    /// Refuses the identity's OWN owner key: Varnir.Keys only removes
    /// authorities with `stake !== 100`, so the transaction would RESOLVE
    /// without changing anything and the caller would believe the key gone.
    public func removeKey(publicKey: String) async throws -> String {
        let contract = try requireContract(keysContract, "keysContract", "removeKey")
        let (_, onWire) = try Keys.onWirePublicKey(publicKey)
        if try Keys.computeIdentity(onWire) == identity {
            throw VarnirError.validation(
                "removeKey: that is this identity's own owner key, which Varnir.Keys will not remove - the "
                    + "transaction would resolve without changing anything. An identity cannot remove the key "
                    + "that owns it")
        }
        let tx = Transactions.removeKey(
            identity: identity, publicKey: onWire, contract: contract, namespace: namespace, expire: expire())
        return try await submit(tx, sigKey: identity).umid
    }

    /// Changes when a transfer needs a co-signature, leaving the treasury key
    /// alone. `"-1"` suspends approval without removing the key.
    public func setApprovalThreshold(_ threshold: String) async throws -> String {
        let contract = try requireContract(keysContract, "keysContract", "setApprovalThreshold")
        let tx = Transactions.setApprovalThreshold(
            identity: identity, threshold: .string(threshold), contract: contract, namespace: namespace, expire: expire())
        return try await submit(tx, sigKey: identity).umid
    }

    // MARK: - Proposals

    /// Confirms a held proposal, which executes the transfer on the terms the
    /// LEDGER stored - not on anything passed here.
    ///
    /// The authority checks are not ceremony: a key that cannot confirm
    /// still gets a umid back, because the contract quietly re-files the
    /// request as a BRAND-NEW proposal. So both ways a confirm can be
    /// illegitimate are caught before anything is submitted.
    public func confirmTransfer(_ proposalId: String) async throws -> String {
        let contract = try requireContract(transferContract, "transferContract", "confirmTransfer")
        let proposal = try await requireProposal(proposalId)
        if let approvedBy = proposal.approvedBy {
            throw VarnirError(
                code: .alreadySettled,
                message: "proposal \(proposalId) was already confirmed by \(approvedBy). Proposals are single-use")
        }
        // Fail-closed, the contract's own rule: no expiry reads as EXPIRED.
        if proposal.isExpired {
            throw VarnirError(
                code: .expired,
                message: "proposal \(proposalId) has expired (\(proposal.expiresAt ?? "it carries no expiresAt at all")) "
                    + "and can no longer be confirmed. Void it instead if it is no longer wanted")
        }
        // A transfer raised before the ledger stored its recipient has nobody
        // to credit; the contract refuses it with this same message.
        if proposal.entry == "transfer" && proposal.recipient == nil {
            throw VarnirError.validation(
                "proposal \(proposalId): proposal predates recipient storage; void and resubmit")
        }
        // A payinvoice proposal is confirmed by naming its own recipient, invoice and wallet again; the ledger refuses
        // it with this same message when it recorded none of them.
        if proposal.entry == "payinvoice" && (proposal.recipient == nil || proposal.invoice == nil) {
            throw VarnirError.validation(
                "Proposal \(proposalId): PayInvoice - the proposal does not record its invoice; void it and pay again.")
        }

        let ownKeyHash = try self.ownKeyHash()
        let ownKey = try await ownLedgerKey()
        if !hasTreasuryAuthority(ownKey) {
            throw VarnirError(
                code: .notOwner,
                message: "this key cannot confirm proposal \(proposalId): that needs stake >= 80 and not a read-only "
                    + "or off-ledger role, and this key \(describeKey(ownKey))")
        }
        // Separation of duties, matching the contract's own "Cannot verify
        // your own proposal".
        if proposal.proposedBy == ownKeyHash {
            throw VarnirError(
                code: .treasuryGated,
                message: "cannot verify your own proposal: \(proposalId) was raised by this same key. Confirm it "
                    + "with a different treasury key")
        }

        var tx = Transactions.confirmTransfer(
            identity: identity, proposalId: proposalId, request: proposal.request,
            recipientStream: proposal.recipient?.stream, contract: contract, namespace: namespace, expire: expire())
        // R2: a proposal holding its tenancy fee in escrow names that shard,
        // which the confirm pays; the ledger refuses a confirm without it.
        if let shard = proposal.tenantFeeShard, var outputs = tx["$o"]?.objectValue {
            outputs["tenant"] = .object(JSONObject(["$stream": .string(shard)]))
            tx["$o"] = .object(outputs)
        }
        // A payinvoice proposal (M-B) is paid on the ledger: no L1 wallet. The confirm names the invoice and its wallet
        // as stored and, for a tenancy invoice, the creator's shard as $o.invoiceTenant, worked out now from the agreed
        // node read (the ledger re-runs every invoice check at the confirm).
        if proposal.entry == "payinvoice", let invoice = proposal.invoice, var outputs = tx["$o"]?.objectValue {
            let invoiceTenant = try await confirmInvoiceTenant(invoice.id)
            outputs["invoice"] = .object(JSONObject(["$stream": .string(invoice.id)]))
            outputs["wallet"] = .object(JSONObject(["$stream": .string(invoice.wallet)]))
            if let invoiceTenant { outputs["invoiceTenant"] = .object(JSONObject(["$stream": .string(invoiceTenant)])) }
            tx["$o"] = .object(outputs)
        }
        return try await submit(tx, sigKey: identity).umid
    }

    /// Retires a held proposal without executing it. Moves no money, and
    /// cannot. Who may void: the key that RAISED it, or any key that could
    /// have confirmed it - checked by ROLE, since the legacy read role
    /// carries stake 9000.
    public func voidTransfer(_ proposalId: String) async throws -> String {
        let contract = try requireContract(transferContract, "transferContract", "voidTransfer")
        let proposal = try await requireProposal(proposalId)
        if let approvedBy = proposal.approvedBy {
            throw VarnirError(
                code: .alreadySettled,
                message: "proposal \(proposalId) was already confirmed by \(approvedBy). A confirmed proposal "
                    + "cannot be voided")
        }
        if let voidedBy = proposal.voidedBy {
            throw VarnirError(
                code: .alreadySettled,
                message: "proposal \(proposalId) was already voided by \(voidedBy). Voiding is single-use, the "
                    + "same as confirming")
        }
        let ownKey = try await ownLedgerKey()
        let isProposer = try proposal.proposedBy == ownKeyHash()
        if !isProposer && !hasTreasuryAuthority(ownKey) {
            throw VarnirError(
                code: .notOwner,
                message: "this key cannot void proposal \(proposalId): voiding needs either the key that raised it "
                    + "or one with treasury authority, and this key \(describeKey(ownKey))")
        }
        let tx = Transactions.voidTransfer(
            identity: identity, proposalId: proposalId, contract: contract, namespace: namespace, expire: expire())
        return try await submit(tx, sigKey: identity).umid
    }

    // MARK: - Shared internals

    /// A chain, an optional token and a human amount, resolved to what the
    /// ledger wants: its network code, the L2 partition key, and the raw
    /// smallest-unit amount. The partition key is the normalised CONTRACT
    /// ADDRESS, never a ticker.
    func resolveAssetLeg(chain: String, token: String?, amount: String, action: String) async throws -> Leg {
        guard let config = Networks.chainConfig(chain) else {
            throw VarnirError.validation("\(action): unknown chain \"\(chain)\"")
        }
        var tokenKey = nativeTokenKey
        var decimals = config.nativeDecimals
        if let token {
            let described = try await requireToken(network: config.ledgerCode, token: token, action: action)
            tokenKey = normaliseTokenAddress(described.address)
            decimals = described.decimals
        }
        return Leg(network: config.ledgerCode, token: tokenKey, amount: try toRaw(amount, decimals: decimals))
    }

    private func requireToken(network: String, token: String, action: String) async throws -> Token {
        guard let found = try await getToken(network: network, address: token) else {
            throw VarnirError.validation(
                "\(action): \(token) is not in the token registry for \(network), so its decimals are unknown "
                    + "and an amount cannot be scaled safely. Use listTokens() to see what this network credits")
        }
        return found
    }

    func submitTransfer(_ tx: JSONObject, kind: TransferHoldKind) async throws -> SendResult {
        try await finishTransfer(try await submit(tx, sigKey: identity), kind: kind)
    }

    /// What a send's transaction produced besides moving money: a treasury
    /// proposal (nothing moved) or a new-recipient hold (debited, not yet
    /// delivered). The two are exclusive - a proposal returns before the
    /// step where a hold is decided.
    ///
    /// The hold is read from `$responses` first (no extra request).
    /// Otherwise each stream the transaction created is read ONCE and checked
    /// for both, stopping at a proposal - so a send with no hold makes exactly
    /// the reads it made before holds existed. A send that reports a hold is
    /// remembered, so `waitForTransfer(umid)` refuses it with WITHDRAWAL_HELD.
    func finishTransfer(_ receipt: LedgerReceipt, kind: TransferHoldKind, tenant: TenantTransfer? = nil)
        async throws -> SendResult
    {
        var hold = WithdrawalHold.fromResponses(receipt.raw["$responses"], kind: kind)
        // EVERY created stream is read until visible, not just the first.
        for stream in receipt.newStreams {
            let doc = try await readCreatedStreamDoc(stream, umid: receipt.umid)
            if let proposal = Self.proposal(id: stream, doc: doc) {
                return SendResult(umid: receipt.umid, proposal: proposal, tenant: tenant)
            }
            if hold == nil { hold = WithdrawalHold.parse(doc["hold"], fallbackId: stream, fallbackKind: kind) }
        }
        if let hold { memory.rememberHold(umid: receipt.umid, hold) }
        return SendResult(umid: receipt.umid, proposal: nil, hold: hold, tenant: tenant)
    }

    func knownHold(_ umid: String) -> TransferHold? { memory.hold(umid) }

    func forgetHold(_ holdId: String) { memory.forgetHold(holdId) }

    private func requireProposal(_ proposalId: String) async throws -> TransferProposal {
        guard let proposal = try await getTransferProposal(proposalId) else {
            throw VarnirError(code: .notFound, message: "\(proposalId) is not a treasury proposal on this network")
        }
        return proposal
    }

    /// This client's own key as the LEDGER hashes it: off the UNTAGGED
    /// public key, never `publicKey`, whose `<type>:` tag would make the
    /// comparison silently never match.
    private func ownKeyHash() throws -> String {
        Primitives.sha256Hex(try Keys.onWirePublicKey(publicKey).publicKey)
    }

    func ownLedgerKey() async throws -> LedgerKey? {
        let onWire = try Keys.onWirePublicKey(publicKey).publicKey
        return try await listLedgerKeys().first { Keys.samePublicKey($0.publicKey, onWire) }
    }

}

// MARK: - Types

/// A token the network credits, from the on-ledger registry.
public struct Token: Equatable, Sendable {
    public let network: String
    public let address: String
    public let symbol: String
    public let decimals: Int
    public let chargeable: Bool
    public let enabled: Bool
}

/// An L1 wallet assigned to an identity.
public struct Wallet: Equatable, Sendable {
    public let id: String
    public let address: String
    public let chain: String
    public let symbol: String
    public let keyMethod: String
}

/// A wallet's balance as the CHAIN reports it, not as the ledger does.
public struct WalletL1Balance: Equatable, Sendable {
    public let wallet: Wallet
    /// Nil means the balance could not be read, which is NOT the same as zero
    /// and must never be treated as an empty wallet.
    public let raw: String?
    public let amount: String?
}

/// Which settlement path `send` takes.
public enum Settlement: String, Sendable {
    /// Settle on the ledger (no L1 gas) when `to` is a Varnir identity, or an
    /// address of a Varnir wallet whose owner can still be credited;
    /// otherwise fall back to L1. Never blocks a payment on the ledger route
    /// not being available.
    case auto
    /// Always withdraw over the chain. The address lookup is never attempted.
    case l1
    /// Only ever settle on the ledger; refuse (VALIDATION, nothing sent)
    /// rather than fall back to L1.
    case ledger
}

/// How quickly an L1 withdrawal should go out - `send`'s `speed`.
///
/// Payout speeds are not built on the network yet: every withdrawal still
/// goes out immediately and is charged at the Standard rate. The choice is
/// recorded for when batching ships. `PayoutSpeed(rawValue:)` reads the wire
/// spelling; `PayoutSpeed.parse` does the same but throws VALIDATION.
public enum PayoutSpeed: String, Sendable, CaseIterable {
    /// Out within 24 hours. The default when no speed is given.
    case economy
    /// Out within an hour.
    case standard
    /// Out straight away, on its own.
    case instant

    /// Reads a speed from its wire spelling, exactly. Anything else is
    /// VALIDATION - check it before calling `send` and nothing is sent.
    public static func parse(_ text: String) throws -> PayoutSpeed {
        guard let speed = PayoutSpeed(rawValue: text) else {
            throw VarnirError.validation(
                "speed must be one of: \(allCases.map(\.rawValue).joined(separator: ", ")) (got \"\(text)\"). "
                    + "Nothing was sent.")
        }
        return speed
    }
}

/// Which path `send`'s result actually took.
public enum SettledOn: String, Sendable {
    case ledger
    case l1
}

/// What a send did - and it did not necessarily move money.
public struct SendResult: Equatable, Sendable {
    public var umid: String
    /// Set when the transfer is HELD for a co-signature. No money has moved
    /// and none will until a different key confirms it.
    public var proposal: TransferProposal?
    /// Which path `send` took. Nil for `transferOnLedger` called directly.
    public var settledOn: SettledOn?
    /// The payout speed this L1 withdrawal asked for (Economy when none was
    /// given). Set only on an L1 withdrawal that actually went out. Not acted
    /// on yet.
    public var speed: PayoutSpeed?
    /// Whether Varnir's API stored the speed choice. Set only when a speed
    /// was passed EXPLICITLY. False never means the send failed - the money
    /// already moved.
    public var speedRecorded: Bool?
    /// Set only on a tenant-tagged `transferOnLedger` or a tenancy member's
    /// L1 withdrawal that named its shard (W2): the shard the tenant fee was
    /// written to and what the send cost.
    public var tenant: TenantTransfer?
    /// Set when the ledger accepted and DEBITED the payment but is HOLDING it
    /// for 24 hours: the new-recipient protection, because this identity has
    /// never paid this recipient before. The umid is real and the transaction
    /// succeeded, but nothing has reached the recipient yet. `.l1` on a
    /// withdrawal, `.l2` on a ledger transfer. `speedUpTransfer(hold.id,
    /// code:)` releases it with the owner key, `cancelHeldTransfer(hold.id)`
    /// puts the amount back, and `waitForTransfer` refuses it with
    /// WITHDRAWAL_HELD rather than polling for a day. Never set while
    /// Varnir.CryptoTransfer's hold switch is off.
    public var hold: TransferHold?

    public init(
        umid: String, proposal: TransferProposal?, settledOn: SettledOn? = nil, speed: PayoutSpeed? = nil,
        speedRecorded: Bool? = nil, hold: TransferHold? = nil, tenant: TenantTransfer? = nil
    ) {
        self.hold = hold
        self.tenant = tenant
        self.umid = umid
        self.proposal = proposal
        self.settledOn = settledOn
        self.speed = speed
        self.speedRecorded = speedRecorded
    }

    /// True only when the money actually moved: no co-sign proposal and no
    /// new-recipient hold.
    public var settled: Bool { proposal == nil && hold == nil }
    /// True when it is waiting for a co-signature. NOTHING HAS MOVED.
    public var held: Bool { proposal != nil }
}

/// A transfer held for a co-signature.
public struct TransferProposal: Equatable, Sendable {
    public let id: String
    public let umid: String
    public let request: ProposalRequest
    public let approvedBy: String?
    public let approvedAt: String?
    public let proposedBy: String?
    public let voidedBy: String?
    public let voidedAt: String?
    public let expiresAt: String?
    /// `"transfer"` for an on-ledger transfer, `"sign"` for an L1 withdrawal, `"payinvoice"` for an invoice paid from
    /// the balance (`payInvoice`; `send` never routes there).
    public let entry: String?
    /// Who an on-ledger transfer credits, as stored at the raise. Nil on a
    /// withdrawal, and on a transfer raised before the ledger stored one -
    /// void and resubmit that one.
    public let recipient: ProposalRecipient?
    /// The shard a co-sign raise holds this proposal's tenancy fee for, in
    /// escrow (`tenantFee.state` "held"): `confirmTransfer` names it as
    /// `$o.tenant`, as the ledger requires. Nil when none is held.
    public let tenantFeeShard: String?
    /// The tenancy fee this proposal holds in escrow, as the ledger stored it (`state`, `shard`, `tenantId`, `fee`,
    /// `asset`): for M-B, a member's tagged invoice payment raised for approval with tag-free fees on. Nil when the
    /// proposal records none.
    public let tenantFee: JSONValue?
    /// The invoice an invoice-payment proposal (`entry` "payinvoice", raised by `payInvoice`) pays, as the ledger stored
    /// it at the raise. `confirmTransfer` names both again (`$o.invoice`, `$o.wallet`), as the ledger requires. Nil on
    /// any other entry; an invoice-payment proposal without it cannot be confirmed (void it and pay again).
    public let invoice: ProposalInvoice?

    public init(
        id: String, umid: String, request: ProposalRequest, approvedBy: String? = nil, approvedAt: String? = nil,
        proposedBy: String? = nil, voidedBy: String? = nil, voidedAt: String? = nil, expiresAt: String? = nil,
        entry: String? = nil, recipient: ProposalRecipient? = nil, tenantFeeShard: String? = nil,
        tenantFee: JSONValue? = nil, invoice: ProposalInvoice? = nil
    ) {
        self.tenantFeeShard = tenantFeeShard
        self.tenantFee = tenantFee
        self.invoice = invoice
        self.id = id
        self.umid = umid
        self.request = request
        self.approvedBy = approvedBy
        self.approvedAt = approvedAt
        self.proposedBy = proposedBy
        self.voidedBy = voidedBy
        self.voidedAt = voidedAt
        self.expiresAt = expiresAt
        self.entry = entry
        self.recipient = recipient
    }

    /// Whether this proposal can no longer be confirmed.
    ///
    /// A PROPOSAL WITH NO `expiresAt` IS ALREADY EXPIRED - it fails CLOSED,
    /// the contract's own rule: confirming SKIPS the spending-policy check,
    /// so an undated proposal is an unbounded pre-authorisation. The
    /// OPPOSITE of `LedgerKey.isExpired`, which fails OPEN. Both are correct;
    /// do not reconcile them.
    public var isExpired: Bool {
        guard let expiresAt, let at = parseISO8601Ms(expiresAt) else { return true }
        return nowMs() >= at
    }

    /// Single-use: consumed by being confirmed, retired by being voided.
    public var isSettled: Bool { approvedBy != nil || voidedBy != nil }
}

/// The stored recipient of a held on-ledger transfer. The contract restores
/// it on confirm, never taking it from the confirmer.
public struct ProposalRecipient: Equatable, Sendable {
    public let stream: String
    public let wallet: String?
    public let toAddress: String?
}

/// The invoice a held invoice payment pays, as the ledger stored it at the raise.
public struct ProposalInvoice: Equatable, Sendable {
    /// The invoice's stream id.
    public let id: String
    /// The merchant wallet whose open-invoice index lists it.
    public let wallet: String
}

/// A proposal waiting for a treasury key, as the identity's stream
/// summarises it.
public struct PendingApproval: Equatable, Sendable {
    public let id: String
    public let umid: String
    public let network: String?
    public let token: String?
    public let amount: String?
    public let to: String?
    public let at: String?
    public let expiresAt: String?
    public let isExpired: Bool
}

/// What an authority can do, as label and stake together say.
public enum KeyRole: String, Sendable {
    case owner, dual, verifier, proposer, readonly, offledger
}

/// An authority on an identity, as the ledger stores it.
public struct LedgerKey: Equatable, Sendable {
    /// The UNTAGGED, on-wire public key - what the ledger holds.
    public let publicKey: String
    public let keyType: String
    public let stake: Int64
    public let label: String?
    public let umid: String?
    public let role: KeyRole
    public let isOwner: Bool
    public let scopes: [String]
    public let policy: JSONValue?
    public let expire: String?

    /// Whether this key has lapsed.
    ///
    /// A KEY WITH NO `expire` NEVER EXPIRES - it fails OPEN, the Activeledger
    /// engine's own rule. The exact opposite of `TransferProposal.isExpired`.
    public var isExpired: Bool {
        guard let expire, let at = parseISO8601Ms(expire) else { return false }
        return nowMs() >= at
    }
}

/// Where a deposit has got to.
public enum DepositState: String, Sendable {
    /// Varnir has credited it.
    case confirmed
    /// The chain has seen it; Varnir has not credited it yet.
    case pending
    /// Neither signal answered yes. NOT proof it never happened.
    case unknown
}

/// An independent RPC cross-check of a deposit.
public struct L1Lookup: Equatable, Sendable {
    public let provider: String
    public let blockNumber: Int64?
    public let status: String?
}

/// A deposit's status from both signals.
public struct DepositStatus: Equatable, Sendable {
    public let chain: String
    public let txHash: String
    public let status: DepositState
    public let umid: String?
    public let userStream: String?
    public let l1: L1Lookup?
}

// MARK: - Free functions

/// Whether `value` is a Varnir identity id - exactly 64 lowercase hex
/// characters, no `0x` - as opposed to an L1 address.
public func isIdentityId(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

/// Fails fast, before any request, on a `ref` outside 1-256 characters. An
/// absent `ref` means omitted, so it is not validated.
func validateRef(_ ref: String?, _ method: String) throws {
    if let ref, ref.isEmpty || ref.count > 256 {
        throw VarnirError.validation("\(method): ref must be 1-256 characters")
    }
}

/// A key's role: label first, stake bands underneath as a fail-safe, so a
/// legacy unlabelled treasury (80) or read-only (9000) key is not understated.
func deriveKeyRole(stake: Int64, label: String?) -> KeyRole {
    if stake == 100 { return .owner }
    switch label {
    case "offledger": return .offledger
    case "treasury": return .dual
    case "verifier": return .verifier
    case "read": return .readonly
    default: break
    }
    if stake >= 9000 { return .readonly }
    return stake >= 80 ? .dual : .proposer
}

/// Whether a key could CONFIRM a treasury proposal - keyed off the ROLE, not
/// a bare stake comparison, because a legacy read-only key carries stake 9000.
func hasTreasuryAuthority(_ key: LedgerKey?) -> Bool {
    guard let key else { return false }
    return key.stake >= 80 && key.role != .readonly && key.role != .offledger
}

func describeKey(_ key: LedgerKey?) -> String {
    guard let key else { return "is not attached to this identity at all" }
    if key.role == .readonly || key.role == .offledger {
        return "has role '\(key.role.rawValue)', which can never act on a treasury proposal regardless of stake"
    }
    return "only has stake \(key.stake)"
}

/// A gateway's not-found and error paths answer with a bare string or a
/// `{notFound}`/`{error}` object, sometimes on a 200. Reading fields off
/// either silently yields nothing, which would make a transient node failure
/// look like "this identity has no keys".
func requireStreamDoc(_ doc: JSONValue, _ what: String) throws {
    if !doc.isObject || doc["notFound"] == .bool(true) || doc["error"].isString {
        throw VarnirError(code: .notFound, message: "\(what) could not be read: the gateway answered \(doc)")
    }
}

func firstLine(_ body: String) -> String {
    String((body.split(separator: "\n", omittingEmptySubsequences: false).first ?? "").prefix(200))
}

func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

/// An ISO-8601 instant as milliseconds since the epoch, or nil when it cannot
/// be read. Only the ledger's `YYYY-MM-DDTHH:MM:SS(.sss)?(Z|±HH:MM)` form is
/// accepted. What a caller does with an unreadable one differs by field - a
/// proposal fails closed, an authority fails open - so this reports failure
/// rather than picking a default.
func parseISO8601Ms(_ text: String) -> Int64? {
    let chars = Array(text.utf8)
    guard chars.count >= 19, chars[4] == UInt8(ascii: "-"), chars[7] == UInt8(ascii: "-"),
        chars[10] == UInt8(ascii: "T") || chars[10] == UInt8(ascii: " ")
    else { return nil }
    func number(_ from: Int, _ to: Int) -> Int64? {
        guard to <= chars.count, chars[from..<to].allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(String(decoding: chars[from..<to], as: UTF8.self))
    }
    guard let year0 = number(0, 4), let month = number(5, 7), let day = number(8, 10), let hour = number(11, 13),
        let minute = number(14, 16), let second = number(17, 19)
    else { return nil }

    var rest = chars[19...]
    var millis: Int64 = 0
    if rest.first == UInt8(ascii: ".") {
        rest = rest.dropFirst()
        let digits = rest.prefix { (48...57).contains($0) }
        rest = rest.dropFirst(digits.count)
        let padded = (String(decoding: digits, as: UTF8.self) + "000").prefix(3)
        guard let value = Int64(padded) else { return nil }
        millis = value
    }

    var offsetMinutes: Int64 = 0
    let zone = String(decoding: rest, as: UTF8.self)
    if !(zone.isEmpty || zone == "Z" || zone == "z") {
        let z = Array(zone.utf8)
        let sign: Int64
        switch z.first {
        case UInt8(ascii: "+"): sign = 1
        case UInt8(ascii: "-"): sign = -1
        default: return nil
        }
        guard z.count >= 3, let hours = Int64(String(decoding: z[1..<3], as: UTF8.self)) else { return nil }
        var minutes: Int64 = 0
        if z.count >= 6 {
            guard let value = Int64(String(decoding: z[4..<6], as: UTF8.self)) else { return nil }
            minutes = value
        }
        offsetMinutes = sign * (hours * 60 + minutes)
    }

    // Days from the civil date, Howard Hinnant's algorithm.
    let year = month <= 2 ? year0 - 1 : year0
    let era = (year >= 0 ? year : year - 399) / 400
    let yearOfEra = year - era * 400
    let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    let days = era * 146_097 + dayOfEra - 719_468
    return (days * 86_400 + hour * 3_600 + minute * 60 + second - offsetMinutes * 60) * 1_000 + millis
}

/// What a client remembers between calls. Locked: a `VarnirClient` is shared
/// across tasks.
final class ClientMemory: @unchecked Sendable {
    private let lock = NSLock()
    /// Holds this client's own sends came back with, by umid - so
    /// `waitForTransfer(umid)` can tell a held payment from a slow one without
    /// a read of its own. Only a send that reported a hold fills it.
    ///
    /// Bounded, for a long-running client: an entry goes when
    /// `waitForTransfer` sees its hold released, when the hold is cancelled or
    /// sped up through this client, once it is older than a hold lasts
    /// (`WithdrawalHold.holdMs`: the hold has ended by then), and oldest first
    /// past `knownHoldsCap`. A cancelled entry is kept until then, so a repeat
    /// wait on a hold cancelled elsewhere still rejects at once.
    private var holds: [String: (hold: TransferHold, at: Int64, seq: Int)] = [:]
    /// Insertion order, oldest first from `orderHead`. A slot whose `seq` no
    /// longer matches its umid's entry is stale and skipped; the array
    /// (consumed prefix included) is compacted once it is more than twice the
    /// live entries, so it stays bounded too.
    private var order: [(seq: Int, umid: String)] = []
    private var orderHead = 0
    private var nextSeq = 0
    /// Hold id -> umid, so forgetting a hold is a direct lookup.
    private var umidOfHold: [String: String] = [:]
    /// The most holds remembered at once; past it the oldest goes.
    static let knownHoldsCap = 1_000
    /// The separate API key `useApiKey` attached, or nil: the onboarding key
    /// signs Varnir's API requests.
    private var attachedAPIKey: (privateKey: String, publicKey: String)?

    /// Remembers `hold` for `umid` as the newest entry, first evicting (from
    /// the oldest) every entry at least a hold lifetime old, then any past
    /// the cap.
    func rememberHold(umid: String, _ hold: TransferHold, now: Int64 = nowMs()) {
        lock.lock()
        defer { lock.unlock() }
        while let oldest = oldestUmid(), let entry = holds[oldest], now - entry.at >= WithdrawalHold.holdMs {
            forgetUmid(oldest)
        }
        forgetUmid(umid)  // re-inserted at the end, as the newest
        holds[umid] = (hold, now, nextSeq)
        order.append((nextSeq, umid))
        nextSeq += 1
        umidOfHold[hold.id] = umid
        while holds.count > Self.knownHoldsCap, let oldest = oldestUmid() {
            forgetUmid(oldest)
        }
        if order.count > 2 * holds.count + 64 {
            order = order[orderHead...].filter { holds[$0.umid]?.seq == $0.seq }
            orderHead = 0
        }
    }

    /// The oldest live umid, dropping stale slots in front of it. Locked by
    /// the caller.
    private func oldestUmid() -> String? {
        while orderHead < order.count {
            let slot = order[orderHead]
            if holds[slot.umid]?.seq == slot.seq { return slot.umid }
            orderHead += 1
        }
        order.removeAll(keepingCapacity: true)
        orderHead = 0
        return nil
    }

    /// Locked by the caller.
    private func forgetUmid(_ umid: String) {
        guard let entry = holds.removeValue(forKey: umid) else { return }
        if umidOfHold[entry.hold.id] == umid { umidOfHold.removeValue(forKey: entry.hold.id) }
    }

    /// For tests: how many entries, hold ids and order slots are held.
    var holdCounts: (entries: Int, holdIds: Int, slots: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (holds.count, umidOfHold.count, order.count)
    }

    func hold(_ umid: String) -> TransferHold? {
        lock.lock()
        defer { lock.unlock() }
        return holds[umid]?.hold
    }

    func forgetHold(_ holdId: String) {
        lock.lock()
        defer { lock.unlock() }
        if let umid = umidOfHold[holdId] { forgetUmid(umid) }
    }

    var apiKey: (privateKey: String, publicKey: String)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return attachedAPIKey
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            attachedAPIKey = newValue
        }
    }
}

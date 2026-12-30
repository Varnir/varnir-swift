import Foundation

/// One asset's spending rule on a key's policy, keyed `<NETWORK>:<token>`.
public struct AssetRule: Equatable, Sendable {
    /// Largest single debit, in smallest units.
    public var perTxMax: String?
    /// Most this key may move within `windowMs`. Needs `windowMs`.
    public var periodCap: String?
    public var windowMs: Int64?
    /// Over this, a debit needs a co-signature.
    public var coSignOver: String?

    public init(perTxMax: String? = nil, periodCap: String? = nil, windowMs: Int64? = nil, coSignOver: String? = nil) {
        self.perTxMax = perTxMax
        self.periodCap = periodCap
        self.windowMs = windowMs
        self.coSignOver = coSignOver
    }

    var json: JSONValue {
        var out = JSONObject()
        if let perTxMax { out["perTxMax"] = .string(perTxMax) }
        if let periodCap { out["periodCap"] = .string(periodCap) }
        if let windowMs { out["windowMs"] = .integer(windowMs) }
        if let coSignOver { out["coSignOver"] = .string(coSignOver) }
        return .object(out)
    }
}

/// A ledger-enforced spending policy for an added key (`restrictions.policy`).
/// Field order is the signed order: version, coSignOver, rules, recipients,
/// assetsAllowlisted.
public struct SpendPolicy: Equatable, Sendable {
    public var coSignOver: String?
    /// Per asset, in the order given (it is part of the signed message).
    public var rules: [(asset: String, rule: AssetRule)]
    /// Only these identities may be paid.
    public var recipients: [String]?
    /// Only the assets named in `rules` may be moved.
    public var assetsAllowlisted: Bool?

    public init(
        coSignOver: String? = nil, rules: [(asset: String, rule: AssetRule)] = [], recipients: [String]? = nil,
        assetsAllowlisted: Bool? = nil
    ) {
        self.coSignOver = coSignOver
        self.rules = rules
        self.recipients = recipients
        self.assetsAllowlisted = assetsAllowlisted
    }

    public static func == (lhs: SpendPolicy, rhs: SpendPolicy) -> Bool {
        lhs.coSignOver == rhs.coSignOver && lhs.rules.map(\.asset) == rhs.rules.map(\.asset)
            && lhs.rules.map(\.rule) == rhs.rules.map(\.rule) && lhs.recipients == rhs.recipients
            && lhs.assetsAllowlisted == rhs.assetsAllowlisted
    }

    var json: JSONValue {
        var out = JSONObject(["version": .integer(1)])
        if let coSignOver { out["coSignOver"] = .string(coSignOver) }
        if !rules.isEmpty {
            var map = JSONObject()
            for (asset, rule) in rules { map[asset] = rule.json }
            out["rules"] = .object(map)
        }
        if let recipients { out["recipients"] = .array(recipients.map { .string($0) }) }
        if let assetsAllowlisted { out["assetsAllowlisted"] = .bool(assetsAllowlisted) }
        return .object(out)
    }
}

/// When a transfer needs a confirming key's co-signature: one threshold for
/// every asset, or one per asset keyed `<NETWORK>.<token>`. Smallest units,
/// as strings; `"0"` gates everything, `"-1"` suspends approval.
public enum ApprovalThreshold: Equatable, Sendable {
    case all(String)
    /// In the order given: it is part of the signed message.
    case perAsset([(asset: String, threshold: String)])

    public static func == (lhs: ApprovalThreshold, rhs: ApprovalThreshold) -> Bool {
        switch (lhs, rhs) {
        case (.all(let a), .all(let b)): return a == b
        case (.perAsset(let a), .perAsset(let b)): return a.map(\.asset) == b.map(\.asset) && a.map(\.threshold) == b.map(\.threshold)
        default: return false
        }
    }

    var json: JSONValue {
        switch self {
        case .all(let value): return .string(value)
        case .perAsset(let rows):
            var out = JSONObject()
            for (asset, threshold) in rows { out[asset] = .string(threshold) }
            return .object(out)
        }
    }
}

/// `addKey`'s `expire`: an absolute ISO 8601 instant with an explicit zone.
private let authorityExpirePattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?(Z|[+-]\d{2}:\d{2})$"#

extension VarnirClient {
    /// Registers another key on this identity with a role - the setup the
    /// whole propose/confirm flow rests on, and how a process gets spending
    /// powers without being given the identity. Owner-key only: Varnir.Keys
    /// refuses a key change signed by anything else.
    ///
    ///  - `.offledger`: Varnir's API only, never the ledger; `scopes` say which
    ///    routes (none: no API access).
    ///  - `.proposer`: raises transfers, cannot confirm.
    ///  - `.verifier` / `.dual`: can confirm (dual can also raise). Adding one
    ///    ARMS approval for the whole identity at `approvalThreshold`
    ///    (default `"0"`: everything needs a co-signature).
    ///  - `.readonly`: reads only.
    /// `policy` is a ledger-enforced spend policy; `scopes` and `policy` ride
    /// as the key's `restrictions`. `expire` gives the key a lifetime.
    ///
    /// NOT PINNED: `expire` (it reads the authorities first) and every
    /// client-side VALIDATION refusal - `approvalThreshold` on an offledger
    /// or proposer key, `periodCap` without `windowMs`, a `keyType` that does
    /// not match the key, and the four `expire` checks.
    public func addKey(
        publicKey: String, role: KeyRole, keyType: KeyType? = nil, scopes: [String]? = nil, policy: SpendPolicy? = nil,
        approvalThreshold: ApprovalThreshold? = nil, expire: String? = nil
    ) async throws -> String {
        let (type, onWire) = try Keys.onWirePublicKey(publicKey)
        if let keyType, keyType != type {
            throw VarnirError.validation(
                "addKey: keyType '\(keyType.rawValue)' does not match the key's actual type '\(type.rawValue)'.")
        }
        try Keys.requireVarnirType(type, "addKey")
        let contract = try requireContract(keysContract, "keysContract", "addKey")
        var add = JSONObject(["public": .string(onWire), "type": .string(type.rawValue)])
        if let expire {
            try await checkKeyExpire(expire, publicKey: onWire)
            add["expire"] = .string(expire)
        }
        try refuseOwnerKey(onWire)
        for (asset, rule) in policy?.rules ?? [] where rule.periodCap != nil && rule.windowMs == nil {
            throw VarnirError.validation(
                "addKey: policy rule '\(asset)' sets periodCap without windowMs. A rolling-window cap needs its window "
                    + "length, or the rule is stored on-ledger and never limits anything.")
        }
        var restrictions: JSONValue?
        if scopes != nil || policy != nil {
            var out = JSONObject(["version": .integer(1)])
            if let scopes { out["scopes"] = .array(scopes.map { .string($0) }) }
            if let policy { out["policy"] = policy.json }
            restrictions = .object(out)
        }
        var owner = JSONObject(["$stream": .string(identity)])
        switch role {
        case .offledger:
            if approvalThreshold != nil {
                throw VarnirError.validation(
                    "approvalThreshold applies to a confirming key (verifier or dual), not an offledger key.")
            }
            owner["add"] = .object(add)
            owner["offledger"] = .bool(true)
            owner["scopes"] = .array((scopes ?? []).map { .string($0) })
        case .dual, .verifier:
            // Always a string: Varnir.Keys gates on truthiness, so a numeric 0
            // would leave the identity ungated.
            owner["treasury"] = (approvalThreshold ?? .all("0")).json
            if role == .verifier { owner["verifyOnly"] = .bool(true) }
            owner["add"] = .object(add)
        case .readonly:
            owner["read"] = .bool(true)
            owner["add"] = .object(add)
        case .proposer:
            if approvalThreshold != nil {
                throw VarnirError.validation(
                    "approvalThreshold applies to a key that can confirm (verifier or dual), not a proposer. The "
                        + "threshold is a property of the identity, set when a confirming key is added.")
            }
            owner["add"] = .object(add)
        case .owner:
            throw VarnirError.validation(
                "addKey: an identity has exactly one owner key, the one that onboarded it; add a key with another role")
        }
        if let restrictions { owner["restrictions"] = restrictions }
        let tx = JSONObject([
            "$contract": .string(contract), "$namespace": .string(namespace),
            "$i": .object(JSONObject(["owner": .object(owner)])), "$expire": .integer(self.expire()),
        ])
        return try await submit(tx, sigKey: identity).umid
    }

    /// Refuses an add that names this identity's owner key: adding a key that is
    /// already attached REPLACES it. Only the owner key can sign a key change,
    /// so the key signing this one is the owner's too.
    func refuseOwnerKey(_ onWire: String) throws {
        let own = try Keys.onWirePublicKey(publicKey).publicKey
        if try Keys.computeIdentity(onWire) == identity || Keys.samePublicKey(own, onWire) {
            throw VarnirError.validation(
                "addKey: that is this identity's own stake-100 owner key. Adding it would replace it with a lesser "
                    + "key, and nothing could re-key the identity again.")
        }
    }

    /// Client-side fail-fast for `expire`, mirroring Varnir.Keys' own
    /// `checkKeyExpire`. A convenience, not the enforcement: the contract
    /// re-checks all four against its consensus clock.
    private func checkKeyExpire(_ expire: String, publicKey: String) async throws {
        guard wholeMatch(authorityExpirePattern, expire) else {
            throw VarnirError.validation(
                "addKey: expire must be an absolute ISO 8601 instant with an explicit zone, e.g. "
                    + "'2030-01-01T00:00:00Z' - got \"\(expire)\". It is a deadline, not a TTL.")
        }
        guard let at = parseISO8601Ms(expire) else {
            throw VarnirError.validation("addKey: expire '\(expire)' is ISO-shaped but not a real date.")
        }
        if at <= nowMs() {
            throw VarnirError.validation(
                "addKey: expire '\(expire)' is already in the past. A key that expires on arrival can never sign anything.")
        }
        if try Keys.computeIdentity(publicKey) == identity {
            throw VarnirError.validation(
                "addKey: that is this identity's own stake-100 owner key, which cannot be given an expiry. Re-keying "
                    + "is owner-signed, so once the owner key lapsed nothing could ever re-key the identity.")
        }
        // A read that failed, or came back empty, told us nothing: the
        // contract makes the same check against its own read.
        guard let keys = try? await listLedgerKeys(), !keys.isEmpty else { return }
        let surviving = keys.filter { !Keys.samePublicKey($0.publicKey, publicKey) }
        if !surviving.contains(where: { $0.expire == nil }) {
            throw VarnirError.validation(
                "addKey: this is the only key on '\(identity)' with no expiry, so giving it one would leave every "
                    + "authority expiring and lock the identity out on a timer. At least one key must have no expiry "
                    + "at all - a far-future date does not count.")
        }
    }

    /// Signs this client's requests to Varnir's OWN API (invoices, webhooks)
    /// with a separate key - typically an `.offledger` key with narrow
    /// scopes - instead of the onboarding key. Every later API call is
    /// scoped by it, until `useOwnKey()`. Ledger transactions, the
    /// payout-speed record and wallet checks always use the onboarding key.
    ///
    /// NOT PINNED: refusing half a key pair. A Swift client always holds its
    /// onboarding key, so the reference's API-key-only client (and
    /// `useOwnKey` refusing on one) does not exist here.
    public func useApiKey(privateKey: String, publicKey: String) throws {
        if privateKey.trimmingCharacters(in: .whitespaces).isEmpty || publicKey.trimmingCharacters(in: .whitespaces).isEmpty
        {
            throw VarnirError.validation("useApiKey needs both halves of the key pair (privateKey and publicKey).")
        }
        // The halves must belong together, or every signed call fails later
        // for a reason that looks like a permission problem.
        let derived = try Keys.publicKey(forPrivateKey: privateKey)
        guard Keys.samePublicKey(try Keys.onWirePublicKey(derived).publicKey, try Keys.onWirePublicKey(publicKey).publicKey)
        else {
            throw VarnirError.validation("useApiKey: that public key is not the public half of that private key.")
        }
        memory.apiKey = (privateKey, publicKey)
    }

    /// `useApiKey` with a generated or stored key pair.
    public func useApiKey(_ keyPair: KeyPair) throws {
        try useApiKey(privateKey: keyPair.privateKey, publicKey: keyPair.publicKey)
    }

    /// Goes back to signing API requests with this identity's own
    /// onboarding key. Does NOT withdraw the attached key: it stays an
    /// authority until `removeKey` or its own `expire`.
    public func useOwnKey() {
        memory.apiKey = nil
    }

    /// Calls `onPending` whenever a proposal appears that this watcher has not
    /// reported before. Returns a function that stops it.
    ///
    /// Polling, deliberately: an approver is usually an automated process
    /// that can neither host a callback nor hold a connection open, and the
    /// identity stream is consensus state. The first poll runs at once; the
    /// next is scheduled only after one finishes, so a slow read never stacks
    /// polls. An id is reported at most once per watcher, even if it goes and
    /// comes back. Any error (a poll's, or one `onPending` throws) goes to
    /// `onError` and never ends the watcher. Stopping cancels the wait; a
    /// poll already in flight finishes but reports nothing further.
    ///
    /// NOT PINNED: no vector can drive a timer. Transcribed from the
    /// reference's algorithm (the parity port list).
    @discardableResult
    public func watchPendingApprovals(
        interval: TimeInterval = 15, onError: (@Sendable (Error) -> Void)? = nil,
        _ onPending: @escaping @Sendable (PendingApproval) throws -> Void
    ) -> @Sendable () -> Void {
        let state = WatchState()
        let task = Task { [self] in
            var seen = Set<String>()
            while !state.stopped {
                do {
                    for approval in try await listPendingApprovals() {
                        if state.stopped { return }
                        if seen.contains(approval.id) { continue }
                        seen.insert(approval.id)
                        try onPending(approval)
                    }
                } catch {
                    if !state.stopped { onError?(error) }
                }
                if state.stopped { return }
                // Its own task, so stopping cancels the wait and never a read
                // in flight, which finishes and reports nothing.
                let wait = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(max(0, interval) * 1e9)) }
                state.waiting(on: wait)
                await wait.value
            }
        }
        _ = task
        return { state.stop() }
    }
}

/// A watcher's stop flag, shared between its task and its stop function.
private final class WatchState: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var wait: Task<Void, Never>?

    var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    /// The wait before the next poll, cancelled at once if already stopped.
    func waiting(on task: Task<Void, Never>) {
        lock.lock()
        wait = task
        let stopped = flag
        lock.unlock()
        if stopped { task.cancel() }
    }

    func stop() {
        lock.lock()
        flag = true
        let pending = wait
        lock.unlock()
        pending?.cancel()
    }
}

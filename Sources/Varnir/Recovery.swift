import Foundation

// Social recovery with guardian identities (Varnir.Recovery, scheme
// `identity-v1`). Port of the TypeScript SDK's src/recovery.ts and the
// VarnirClient recovery methods; shared vectors `recovery-guardian.json`
// (generate-recovery-guardian.ts), which also pin every input against the live drill
// (Varnir's live testnet recovery drill). The contract,
// Varnir.Recovery, is the source of truth for every
// entry, field and refusal.
//
// Guardians are Varnir identities that sign with their own owner key; a
// recovery is a record stream owned by a brand-new key, bonded by a payer
// identity, approved by `threshold` guardians, then completed after a 48-hour
// wait in which the owner can still cancel. Every request goes straight to the
// ledger nodes and every read comes from them (2 agreeing nodes, never a
// gateway), so recovery keeps working without Varnir's gateways.

/// The only configuration scheme the contract accepts: guardians are Varnir identity ids.
public let recoveryScheme = "identity-v1"

/// Domain tags of the signed statements, as the contract's DOMAIN_* constants:
/// one entry's statement never reads as another's.
public enum RecoveryDomains {
    public static let approve = "varnir.recovery.approve.v1"
    public static let withdraw = "varnir.recovery.withdraw.v1"
    public static let acknowledge = "varnir.recovery.acknowledge.v1"
    public static let bond = "varnir.recovery.bond.v1"
}

/// At least 3 guardians, at most 10, threshold from 2 to the guardian count minus 1.
public let recoveryMinGuardians = 3
public let recoveryMaxGuardians = 10
public let recoveryMinThreshold = 2
/// A signed approve or withdraw statement's `expiresAt` must be at most this far ahead of the ledger's clock.
public let recoveryStatementWindowMs: Int64 = 60 * 60 * 1000
/// What this client signs: 50 minutes, inside the window so node clock skew does not refuse it.
public let recoveryStatementTtlMs: Int64 = 50 * 60 * 1000
/// A bond hold lasts this long; `start` must take it before then.
public let recoveryBondHoldMs: Int64 = 60 * 60 * 1000
/// From the threshold being met to `finalAt`: the owner's window to cancel.
public let recoveryWaitMs: Int64 = 48 * 60 * 60 * 1000
/// On a completed recovery this share of the bond is added to the recovered account; the rest is burnt.
public let recoveryBondRefundPercent = 90
/// The bounds the contract puts on the bond amount (credits; 1 credit = US$0.01). The amount in force is
/// contract data (`getRecoveryBond`).
public let recoveryBondMinCredits = 10_000
public let recoveryBondMaxCredits = 100_000

/// One entry's `$i` and `$o`.
public struct RecoveryIO: Equatable, Sendable {
    public let i: JSONObject
    public let o: JSONObject
}

/// `approve`'s `$i` and `$o`, and `body`: the hash the contract stores for this approval, which a later
/// withdraw must name.
public struct RecoveryApproveInput: Equatable, Sendable {
    public let i: JSONObject
    public let o: JSONObject
    public let body: String
}

private func streamRef(_ id: String) -> JSONValue { .object(JSONObject(["$stream": .string(id)])) }

/// `new Date(ms).toISOString()`: UTC, milliseconds, `Z`.
func recoveryISO(_ ms: Int64) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
}

/// `Date.parse` of an ISO time, or nil.
private func recoveryParseISO(_ text: String) -> Int64? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text).map { Int64((($0.timeIntervalSince1970) * 1000).rounded()) }
}

/// sha256 hex of a UTF-8 string, as the contract's `this.sha256`.
public func recoverySha256(_ text: String) -> String { Primitives.sha256Hex(text) }

/// What a guardian signs for the carried keys: sha256 of the JSON of the list, sorted by UTF-16 code unit
/// (as JavaScript sorts).
public func recoveryCarryKeysHash(_ carryKeys: [String]) throws -> String {
    let sorted = carryKeys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    return recoverySha256(try JSONValue.array(sorted.map { .string($0) }).canonicalString)
}

private func requireRecoveryId(_ value: String, _ what: String) throws {
    let ok = value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    if !ok { throw VarnirError.validation("\(what) must be a Varnir identity or stream id (64 lower-case hex).") }
}

/// The guardian set the contract accepts, checked before anything is signed: 3 to 10 distinct identity ids,
/// none the owner's own, and a threshold from 2 to the count minus 1. The contract checks all of this again,
/// and that each guardian is an existing, eligible identity.
private func guardianSet(_ method: String, _ owner: String, _ guardians: [String], _ threshold: Int) throws {
    if guardians.count < recoveryMinGuardians || guardians.count > recoveryMaxGuardians {
        throw VarnirError.validation("\(method) needs \(recoveryMinGuardians) to \(recoveryMaxGuardians) guardians.")
    }
    for (i, g) in guardians.enumerated() {
        try requireRecoveryId(g, "\(method): each guardian")
        if guardians.firstIndex(of: g) != i { throw VarnirError.validation("\(method): guardian \(g) is listed twice.") }
        if g == owner { throw VarnirError.validation("\(method): an identity cannot be its own guardian.") }
    }
    if threshold < recoveryMinThreshold || threshold > guardians.count - 1 {
        throw VarnirError.validation(
            "\(method): the threshold must be a whole number from \(recoveryMinThreshold) to \(guardians.count - 1) "
                + "(the guardian count minus 1).")
    }
}

/// The payer and the identity being recovered: both identity ids, and never the same one (the contract refuses
/// it too).
private func requirePayerAndTarget(_ method: String, _ payer: String, _ target: String) throws {
    try requireRecoveryId(target, "\(method): the identity being recovered")
    try requireRecoveryId(payer, "\(method): the payer")
    if payer == target {
        throw VarnirError.validation("\(method): the payer must be a different identity from the one being recovered.")
    }
}

private func guardianSetInput(_ owner: String, _ guardians: [String], _ threshold: Int) -> JSONObject {
    JSONObject([
        "owner": .object(
            JSONObject([
                "$stream": .string(owner), "scheme": .string(recoveryScheme),
                "guardians": .array(guardians.map { .string($0) }), "threshold": .integer(Int64(threshold)),
            ]))
    ])
}

/// `setup`, signed by the owner's single stake-100 key.
public func recoverySetupInput(owner: String, guardians: [String], threshold: Int) throws -> JSONObject {
    try guardianSet("setupRecovery", owner, guardians, threshold)
    return guardianSetInput(owner, guardians, threshold)
}

/// `update`, signed by the owner: a new guardian set, applied after 48 hours.
public func recoveryUpdateInput(owner: String, guardians: [String], threshold: Int) throws -> JSONObject {
    try guardianSet("updateRecovery", owner, guardians, threshold)
    return guardianSetInput(owner, guardians, threshold)
}

/// `update` with `{revert: true}`, signed by the owner: drops a staged change.
public func recoveryRevertInput(owner: String) -> JSONObject {
    JSONObject(["owner": .object(JSONObject(["$stream": .string(owner), "revert": true]))])
}

/// `disable`, signed by the owner: turns recovery off after 48 hours.
public func recoveryDisableInput(owner: String) -> JSONObject { JSONObject(["owner": streamRef(owner)]) }

/// `acknowledge`, signed by the guardian: bound to the owner's config version and the umid of the setup or
/// update that made it.
public func recoveryAcknowledgeInput(guardian: String, owner: String, configVersion: Int, setupUmid: String)
    -> RecoveryIO
{
    RecoveryIO(
        i: JSONObject([
            "guardian": .object(
                JSONObject([
                    "$stream": .string(guardian), "domain": .string(RecoveryDomains.acknowledge),
                    "owner": .string(owner), "configVersion": .integer(Int64(configVersion)),
                    "setupUmid": .string(setupUmid),
                ]))
        ]),
        o: JSONObject(["owner": streamRef(owner)]))
}

/// `bond`, signed by the payer: holds `credits` (the bond in force) for a recovery of `target` by the key whose
/// on-wire public key is `newPublicKey` (the hold is bound to its sha256). `notAfter` is 55 minutes from `now`,
/// inside the contract's 1-hour limit.
public func recoveryBondInput(payer: String, newPublicKey: String, target: String, credits: Int, now: Int64) throws
    -> JSONObject
{
    try requirePayerAndTarget("bondRecovery", payer, target)
    if credits < recoveryBondMinCredits || credits > recoveryBondMaxCredits {
        throw VarnirError.validation(
            "bondRecovery: the bond must be a whole number of credits from \(recoveryBondMinCredits) to "
                + "\(recoveryBondMaxCredits); got \(credits).")
    }
    if newPublicKey.isEmpty { throw VarnirError.validation("bondRecovery: give the recovery's new public key.") }
    return JSONObject([
        "payer": .object(
            JSONObject([
                "$stream": .string(payer), "domain": .string(RecoveryDomains.bond),
                "keyHash": .string(recoverySha256(newPublicKey)), "target": .string(target),
                "credits": .integer(Int64(credits)), "notAfter": .integer(now + recoveryBondHoldMs - 5 * 60 * 1000),
            ]))
    ])
}

/// `releaseBond`, signed by the payer: gives an untaken bond hold back.
public func recoveryReleaseBondInput(payer: String) -> JSONObject { JSONObject(["payer": streamRef(payer)]) }

/// `start`, self-signed by the new key (`$selfsign`, signature under `otk`), naming the payer whose hold it takes.
public func recoveryStartInput(
    newPublicKey: String, type: String, target: String, payer: String, carryKeys: [String] = []
) throws -> RecoveryIO {
    try requirePayerAndTarget("startRecovery", payer, target)
    return RecoveryIO(
        i: JSONObject([
            "otk": .object(
                JSONObject([
                    "publicKey": .string(newPublicKey), "type": .string(type), "target": .string(target),
                    "carryKeys": .array(carryKeys.map { .string($0) }),
                ]))
        ]),
        o: JSONObject(["target": streamRef(target), "payer": streamRef(payer)]))
}

/// `approve`, signed by the guardian. `newPublicKey` is the record's `newKey.public`, `carryKeys` its
/// `carryKeys`, `epoch` the guardian's withdraw count on the record (`recoveryEpochOf`); the statement expires
/// `recoveryStatementTtlMs` after `now`.
public func recoveryApproveInput(
    guardian: String, record: String, newPublicKey: String, target: String, carryKeys: [String] = [], epoch: Int,
    now: Int64
) throws -> RecoveryApproveInput {
    let newKey = recoverySha256(newPublicKey)
    let carry = try recoveryCarryKeysHash(carryKeys)
    let expiresAt = recoveryISO(now + recoveryStatementTtlMs)
    let statement = JSONObject([
        "$stream": .string(guardian), "domain": .string(RecoveryDomains.approve), "record": .string(record),
        "newKey": .string(newKey), "target": .string(target), "carryKeys": .string(carry),
        "epoch": .integer(Int64(epoch)), "expiresAt": .string(expiresAt),
    ])
    let body = recoverySha256(
        try JSONValue.array([
            .string(guardian), .string(RecoveryDomains.approve), .string(record), .string(newKey), .string(target),
            .string(carry), .integer(Int64(epoch)), .string(expiresAt),
        ]).canonicalString)
    return RecoveryApproveInput(
        i: JSONObject(["guardian": .object(statement)]),
        o: JSONObject(["record": streamRef(record), "target": streamRef(target)]), body: body)
}

/// `cancel` (the owner's veto), signed by the target's single stake-100 key.
public func recoveryCancelInput(owner: String, record: String) -> RecoveryIO {
    RecoveryIO(i: JSONObject(["owner": streamRef(owner)]), o: JSONObject(["record": streamRef(record)]))
}

/// `finalize`, signed by the new key on the record stream, once `finalAt` has passed.
public func recoveryFinalizeInput(record: String, target: String) -> RecoveryIO {
    RecoveryIO(i: JSONObject(["record": streamRef(record)]), o: JSONObject(["target": streamRef(target)]))
}

/// `expire`, signed by the new key on the record stream, once a record still awaiting approvals is past
/// `expiresAt`.
public func recoveryExpireInput(record: String, target: String) -> RecoveryIO {
    RecoveryIO(i: JSONObject(["record": streamRef(record)]), o: JSONObject(["target": streamRef(target)]))
}

/// One unsigned Varnir.Recovery transaction body, fields in the order the drill sends them. `contract` is
/// `<id>@<version>`.
public func recoveryTxBody(
    contract: String, namespace: String, entry: String, i: JSONObject, o: JSONObject?, expire: Int64
) -> JSONObject {
    var tx = JSONObject([
        "$namespace": .string(namespace), "$contract": .string(contract), "$entry": .string(entry),
        "$expire": .integer(expire), "$i": .object(i),
    ])
    if let o { tx["$o"] = .object(o) }
    return tx
}

// MARK: - What the ledger stores

/// JavaScript truthiness of a JSON value.
private func truthy(_ value: JSONValue) -> Bool {
    switch value {
    case .null: return false
    case .bool(let b): return b
    case .string(let s): return !s.isEmpty
    case .integer(let n): return n != 0
    case .number(let n): return n != 0 && !n.isNaN
    default: return true
    }
}

/// `Number.isInteger`.
private func wholeNumber(_ value: JSONValue) -> Int64? {
    switch value {
    case .integer(let n): return n
    case .number(let n) where n.isFinite && n.rounded(.towardZero) == n && abs(n) < 9.2e18: return Int64(n)
    default: return nil
    }
}

/// The `recovery` block on an identity's state, as stored (`raw`), with typed views of its fields.
public struct RecoveryConfig: Equatable, Sendable {
    /// The block exactly as stored.
    public let raw: JSONValue

    public init(raw: JSONValue) { self.raw = raw }

    /// `identity-v1` for a configuration of the current contract; absent for an old emailed-code one or a
    /// disabled one.
    public var scheme: String? { raw["scheme"].stringValue }
    /// Guardian identity ids.
    public var guardians: [String]? { raw["guardians"].arrayValue?.compactMap(\.stringValue) }
    public var threshold: Int? { wholeNumber(raw["threshold"]).map(Int.init) }
    public var guardianCount: Int? { wholeNumber(raw["guardianCount"]).map(Int.init) }
    public var version: Int? { wholeNumber(raw["version"]).map(Int.init) }
    /// The umid of the setup or update that made this version: an acknowledgement names it.
    public var setupUmid: String? { raw["setupUmid"].stringValue }
    /// Guardian id to the config version it acknowledged.
    public var acks: JSONObject { raw["acks"].objectValue ?? JSONObject() }
    /// A change staged by `updateRecovery` or `disableRecovery` (`{guardians?, threshold?, guardianCount?,
    /// disable?, effectiveAt, umid?}`), applied once `effectiveAt` passes (frozen while a recovery is active).
    public var pending: JSONValue? { raw["pending"].isObject ? raw["pending"] : nil }
    /// The open recovery record's id.
    public var active: String? { raw["active"].nonEmptyString }
    /// True while a recovery has met its threshold and is in its 48-hour wait.
    public var frozen: Bool { raw["frozen"] == .bool(true) }
    public var lastClosedAt: String? { raw["lastClosedAt"].nonEmptyString }
    /// Set only on an old emailed-code configuration, which the contract no longer accepts.
    public var enabled: Bool { raw["enabled"] == .bool(true) }
}

/// A recovery record: the stream `startRecovery` creates, owned by the new key.
public struct RecoveryRecord: Equatable, Sendable {
    /// The record's stream id.
    public let id: String
    /// The record as stored, without `_id` and `_rev`.
    public let raw: JSONValue

    public var scheme: String? { raw["scheme"].stringValue }
    /// The identity being recovered.
    public var target: String { raw["target"].stringValue ?? "" }
    /// The new key, as stored (`newKey.public`, `newKey.type`).
    public var newKeyPublic: String? { raw["newKey"]["public"].stringValue }
    public var newKeyType: String? { raw["newKey"]["type"].stringValue }
    public var newIdentity: String? { raw["newIdentity"].nonEmptyString }
    public var carryKeys: [String] { raw["carryKeys"].arrayValue?.compactMap(\.stringValue) ?? [] }
    /// `awaiting-approvals`, `waiting`, `completed`, `cancelled` or `expired`.
    public var status: String? { raw["status"].nonEmptyString }
    public var startedAt: String? { raw["startedAt"].nonEmptyString }
    public var expiresAt: String? { raw["expiresAt"].nonEmptyString }
    public var thresholdMetAt: String? { raw["thresholdMetAt"].nonEmptyString }
    /// When the 48-hour wait ends and `finalizeRecovery` may run.
    public var finalAt: String? { raw["finalAt"].nonEmptyString }
    public var guardians: [String] { raw["guardians"].arrayValue?.compactMap(\.stringValue) ?? [] }
    public var threshold: Int? { wholeNumber(raw["threshold"]).map(Int.init) }
    public var guardianCount: Int? { wholeNumber(raw["guardianCount"]).map(Int.init) }
    public var configVersion: Int? { wholeNumber(raw["configVersion"]).map(Int.init) }
    /// Guardian id to its approval `{at, umid, key, body, expiresAt}` (`body` is what a withdraw names).
    public var approvals: JSONObject { raw["approvals"].objectValue ?? JSONObject() }
    /// Guardian id to its withdraw count: the epoch its next approval must name.
    public var withdrawals: JSONObject { raw["withdrawals"].objectValue ?? JSONObject() }
    /// `{payer, credits, keyHash, holdUmid, takenAt, outcome?, burnt?, refunded?}`.
    public var bond: JSONValue { raw["bond"] }
    public var closedAt: String? { raw["closedAt"].nonEmptyString }
    public var closedReason: String? { raw["closedReason"].nonEmptyString }

    /// The reference's shape: `{...record, id}`.
    public var json: JSONValue { .object((raw.objectValue ?? JSONObject()).setting("id", .string(id))) }
}

/// Whether `config` is a guardian configuration the current contract accepts.
public func isRecoveryConfigured(_ config: RecoveryConfig?) -> Bool {
    guard let config else { return false }
    return config.raw["scheme"] == .string(recoveryScheme) && config.raw["guardians"].arrayValue != nil
}

/// The configuration in force at `now` (ms), as the contract's `effective()` reads it: a staged change whose
/// `effectiveAt` has passed is applied (unless a recovery is active), starting a new version with no
/// acknowledgements. An acknowledgement must name this version and its `setupUmid`, even before the next owner
/// transaction writes it.
public func effectiveRecoveryConfig(_ config: RecoveryConfig?, now: Int64) -> RecoveryConfig? {
    guard let config else { return nil }
    let raw = config.raw
    if !isRecoveryConfigured(config) || !truthy(raw["pending"]) || truthy(raw["active"]) { return config }
    let pending = raw["pending"]
    // JavaScript's `now < NaN` is false: an unreadable effectiveAt applies.
    if let at = pending["effectiveAt"].stringValue.flatMap(recoveryParseISO), now < at { return config }
    var base = JSONObject()
    let version = raw["version"]
    switch version {
    case .integer(let n) where n != 0: base["version"] = .integer(n + 1)
    case .number(let n) where n != 0 && !n.isNaN: base["version"] = .number(n + 1)
    default: base["version"] = .integer(1)
    }
    if truthy(raw["lastClosedAt"]) { base["lastClosedAt"] = raw["lastClosedAt"] }
    if pending["disable"] == .bool(true) { return RecoveryConfig(raw: .object(base)) }
    guard let guardians = pending["guardians"].arrayValue, wholeNumber(pending["threshold"]) != nil else {
        var kept = raw.objectValue ?? JSONObject()
        kept["pending"] = nil
        return RecoveryConfig(raw: .object(kept))
    }
    base["scheme"] = .string(recoveryScheme)
    base["guardians"] = .array(guardians)
    base["threshold"] = pending["threshold"]
    base["guardianCount"] = .integer(Int64(guardians.count))
    if let umid = pending.objectValue?["umid"] { base["setupUmid"] = umid }
    base["acks"] = .object(JSONObject())
    return RecoveryConfig(raw: .object(base))
}

/// Guardians that acknowledged the configuration's current version. A wallet shows the identity as protected
/// only once at least `threshold` of them have: acknowledging is not required for approvals to count, but it
/// shows the guardian's key works and that it agreed.
public func acknowledgedGuardians(_ config: RecoveryConfig?) -> [String] {
    guard let config, isRecoveryConfigured(config) else { return [] }
    let acks = config.raw["acks"]
    let version = config.raw["version"]
    return (config.raw["guardians"].arrayValue ?? []).compactMap(\.stringValue).filter { g in
        guard acks.objectValue?.contains(g) == true else { return false }
        let ack = acks[g]
        if let a = wholeNumber(ack), let v = wholeNumber(version) { return a == v }
        return ack == version
    }
}

/// Whether at least `threshold` guardians acknowledged the current version (see `acknowledgedGuardians`).
public func isRecoveryProtected(_ config: RecoveryConfig?) -> Bool {
    guard let config, isRecoveryConfigured(config) else { return false }
    let count = Double(acknowledgedGuardians(config).count)
    switch config.raw["threshold"] {
    case .integer(let t): return count >= Double(t)
    case .number(let t): return count >= t
    default: return false
    }
}

/// The epoch a guardian's next approval must name: its withdraw count on the record (`withdrawals[guardian]`),
/// absent or malformed = 0.
public func recoveryEpochOf(_ record: JSONValue?, guardian: String) -> Int {
    guard let n = record.flatMap({ wholeNumber($0["withdrawals"][guardian]) }), n > 0 else { return 0 }
    return Int(n)
}

/// How a bond of `credits` is split when the recovery completes: `refund` is added to the recovered account,
/// `burnt` is destroyed.
public func recoveryBondSplit(_ credits: Int) -> (refund: Int, burnt: Int) {
    let refund = Int((Double(credits * recoveryBondRefundPercent) / 100).rounded(.down))
    return (refund, credits - refund)
}

// MARK: - The contract's refusals, in plain words

/// One kind of Varnir.Recovery refusal: the contract texts that identify it (substrings of the refusal) and the
/// reason to show a person.
public struct RecoveryRefusalKind: Sendable {
    public let kind: String
    public let match: [String]
    public let reason: String
}

/// A Varnir.Recovery refusal in plain words.
public struct RecoveryRefusal: Equatable, Sendable {
    /// A `recoveryRefusals` kind.
    public let kind: String
    /// The reason to show a person.
    public let reason: String
    /// The refusal as the ledger worded it.
    public let message: String
}

/// Every kind, in the order `recoveryRefusal` tries them (the reference's RECOVERY_REFUSALS, verbatim;
/// recovery-guardian.json pins it).
public let recoveryRefusals: [RecoveryRefusalKind] = [
    .init(
        kind: "alreadySetUp", match: ["Recovery setup - already set up"],
        reason: "Recovery is already set up on this identity. Change the guardians with an update instead."),
    .init(kind: "notSetUp", match: ["recovery is not set up"], reason: "Recovery is not set up on this identity."),
    .init(
        kind: "emailedCodeConfig", match: ["emailed-code guardians are no longer supported"],
        reason:
            "This identity still has the old email guardians, which no longer work. The owner must set up guardian identities."
    ),
    .init(
        kind: "emailRefused", match: ["email fields are refused"],
        reason: "Guardians are Varnir identities. An email address is never accepted."),
    .init(
        kind: "invalidGuardianSet",
        match: [
            "Recovery setup - between", "Recovery setup - each guardian", "Recovery setup - duplicate guardian",
            "Recovery setup - the owner cannot guard itself", "Recovery setup - threshold must be",
            "Recovery setup - scheme must be", "Recovery setup - unknown field",
        ],
        reason:
            "Choose 3 to 10 different guardian identities, not your own, and a threshold from 2 to the number of guardians minus 1."
    ),
    .init(
        kind: "guardianNotEligible", match: ["Recovery - guardian "],
        reason:
            "One of the guardians cannot act as a guardian (not an ordinary identity with one owner key, recovered, frozen or a Varnir service). Choose another."
    ),
    .init(
        kind: "guardianKey", match: ["a guardian signs with its single stake-100 owner key alone"],
        reason: "A guardian must sign with its own owner key. Agent, scoped and co-sign keys can't."),
    .init(
        kind: "ownerKey",
        match: [
            "Recovery cancel - requires the identity's single live stake-100 owner key",
            "Recovery - requires the identity's stake-100 owner key",
        ],
        reason: "Only the identity's owner key can do this."),
    .init(
        kind: "recoveryActive",
        match: ["a recovery is already active on this identity", "refused while a recovery is active"],
        reason: "A recovery is already in progress on this identity."),
    .init(
        kind: "cooldown", match: ["cooldown: wait 24h"],
        reason: "A recovery closed less than 24 hours ago. Try again after the 24-hour cooldown."),
    .init(
        kind: "frozen", match: ["Identity frozen - a social recovery is in its 48h waiting period"],
        reason: "This identity is frozen while a recovery is in its 48-hour wait."),
    .init(
        kind: "configChanged",
        match: [
            "Recovery acknowledge - the configuration is now version", "Recovery acknowledge - setupUmid does not name",
        ],
        reason: "The owner's guardian list has changed. Read it again and acknowledge the current version."),
    .init(
        kind: "alreadyAcknowledged", match: ["already acknowledged at this version"],
        reason: "You have already acknowledged this guardian list."),
    .init(
        kind: "notGuardian",
        match: [
            "Recovery approve - not a guardian of this recovery", "Recovery acknowledge - not a guardian of this identity",
        ],
        reason: "This identity is not one of the guardians."),
    .init(
        kind: "noBondConfigured",
        match: [
            "Recovery bond - no bond amount is configured",
            "Recovery start - recovery is not configured (no bond amount)",
        ],
        reason: "Recovery is not open on this network yet: no bond amount is set."),
    .init(
        kind: "bondAmountChanged",
        match: ["Recovery bond - the bond in force is", "Recovery start - the payer's bond is not the"],
        reason: "The bond amount has changed. Read it again; release the old hold if there is one, then bond again."),
    .init(
        kind: "bondRequestExpired",
        match: ["Recovery bond - the signed request has expired", "Recovery bond - notAfter is too far ahead"],
        reason: "The bond request expired before it reached the ledger. Sign it again."),
    .init(
        kind: "bondHoldOpen", match: ["a bond hold is already open"],
        reason: "The payer already holds a bond. Release it before holding another."),
    .init(
        kind: "bondKeyUsed", match: ["a recovery already took a bond for that key"],
        reason: "A recovery already used a bond for this key. Make a fresh key."),
    .init(
        kind: "noBondHold",
        match: ["the payer holds no recovery bond", "Recovery releaseBond - no bond hold is open"],
        reason: "The payer holds no bond. The payer must hold the bond before the recovery starts."),
    .init(
        kind: "bondMismatch",
        match: ["the payer's bond is bound to another key", "the payer's bond is bound to another target"],
        reason: "The payer's bond is for another key or another identity. Release it and bond again."),
    .init(
        kind: "bondHoldExpired", match: ["the payer's bond hold has expired"],
        reason: "The payer's bond hold has expired (it lasts one hour). Release it and bond again."),
    .init(
        kind: "payerIsTarget", match: ["the payer cannot be the identity being recovered"],
        reason: "The payer must be a different identity from the one being recovered."),
    .init(
        kind: "memberPayer",
        match: ["the payer belongs to a tenancy; only a hub identity can pay a recovery bond"],
        reason: "The payer belongs to a tenancy. Only a Varnir identity outside a tenancy can pay a recovery bond."),
    .init(
        kind: "notEnoughCredits", match: ["Credits - not enough credits"],
        reason: "The payer does not have enough credits for the bond."),
    .init(
        kind: "keyHasIdentity", match: ["that key already has an identity"],
        reason: "This key already has an identity. Make a fresh key for the recovery and never onboard it."),
    .init(
        kind: "carryKeys", match: ["Recovery start - carryKeys"],
        reason:
            "The keys to carry over are not valid: name only the identity's own non-owner keys, including every co-sign key and the treasury key."
    ),
    .init(
        kind: "statementExpired",
        match: [
            "the signed statement has expired", "expiresAt is more than 1 hour ahead", "expiresAt must be an ISO time",
        ],
        reason: "The signed statement expired before it reached the ledger. Sign it again."),
    .init(
        kind: "alreadyApproved", match: ["Recovery approve - this guardian already approved"],
        reason: "This guardian has already approved this recovery."),
    .init(
        kind: "sameSigningKey", match: ["that signing key already approved for another guardian"],
        reason: "The same key already approved as another guardian. Each guardian must use its own key."),
    .init(
        kind: "oldEpoch", match: ["Recovery approve - the statement names epoch"],
        reason: "This approval was signed before the guardian withdrew. Sign a new approval."),
    .init(
        kind: "statementMismatch",
        match: [
            "the statement names another record", "the statement or $o.target names another target",
            "the statement names another new key", "the statement names other carried keys",
            "the statement names another approval", "$o.owner is not the identity named in the statement",
        ],
        reason:
            "The signed statement does not match the recovery on the ledger. Read the recovery again and sign afresh."),
    .init(
        kind: "notAwaiting", match: ["the threshold is met; only the owner's cancel can stop this recovery now"],
        reason: "Enough guardians have approved. Only the owner can stop this recovery now."),
    .init(
        kind: "noApproval", match: ["this guardian has no approval to withdraw"],
        reason: "This guardian has no approval to withdraw."),
    .init(
        kind: "sessionExpired", match: ["session expired; submit an expire transaction"],
        reason: "This recovery has passed its 7 days and can only be closed as expired."),
    .init(
        kind: "notExpired", match: ["Recovery expire - not expired"], reason: "This recovery has not expired yet."),
    .init(
        kind: "notWaiting", match: ["Recovery finalize - record is not waiting"],
        reason: "This recovery is not in its waiting period, so it cannot be completed."),
    .init(
        kind: "finalAtNotReached", match: ["Recovery finalize - finalAt has not been reached"],
        reason: "The 48-hour wait has not ended yet."),
    .init(
        kind: "recordNotOpen",
        match: [
            "record is not open", "is not a guardian-key recovery record",
            "Recovery - not this identity's active recovery",
        ],
        reason: "This recovery is closed or is not the active recovery of that identity."),
    .init(
        kind: "removedEntry", match: ["was removed with the emailed codes"],
        reason: "Emailed recovery codes are gone. Guardians approve with their own Varnir keys."),
]

/// The plain reason for a Varnir.Recovery refusal, or nil when `error` is not one. Takes the error the client
/// threw (a `VarnirError`) or its message. The first matching kind wins, in `recoveryRefusals` order.
public func recoveryRefusal(_ error: Any?) -> RecoveryRefusal? {
    let message: String
    switch error {
    case let text as String: message = text
    case let failure as VarnirError: message = failure.message
    default: return nil
    }
    if message.isEmpty { return nil }
    for r in recoveryRefusals where r.match.contains(where: { message.contains($0) }) {
        return RecoveryRefusal(kind: r.kind, reason: r.reason, message: message)
    }
    return nil
}

// MARK: - The client

extension VarnirClient {
    private func requireRecoveryContract(_ action: String) throws -> String {
        try requireContract(recoveryContract, "recoveryContract", action)
    }

    /// Posts `envelope` (`{$tx, $sigs}`, or `{$selfsign, $tx, $sigs}`, in the reference's order) to the ledger
    /// nodes. A committed answer with no umid is refused rather than reported as nothing.
    private func sendRecoveryEnvelope(_ action: String, _ envelope: JSONObject) async throws -> String {
        if ledgerNodes.isEmpty {
            throw VarnirError.validation(
                "\(action) goes straight to the ledger nodes: set VarnirClient.Options.ledgerNodes (the public node "
                    + "URLs, in node order)")
        }
        let receipt = try await submitToNodes(ledgerNodes, try envelope.canonicalString)
        if receipt.umid.isEmpty {
            throw VarnirError.validation("The ledger accepted the \(action) but returned no transaction id to track it by.")
        }
        return receipt.umid
    }

    /// Signs a Varnir.Recovery transaction with this client's key, keyed by this identity, and sends it to the
    /// ledger nodes as `{$tx, $sigs}`.
    private func sendRecoveryTx(_ action: String, _ entry: String, _ i: JSONObject, _ o: JSONObject? = nil)
        async throws -> String
    {
        let tx = recoveryTxBody(
            contract: try requireRecoveryContract(action), namespace: namespace, entry: entry, i: i, o: o,
            expire: recoveryClock() + expireAfterMs)
        let signature = try Signing.signPayload(tx.canonicalString, privateKey: privateKey)
        return try await sendRecoveryEnvelope(
            action,
            JSONObject([
                "$tx": .object(tx), "$sigs": .object(JSONObject([(identity, .string(signature))])),
            ]))
    }

    /// Agreeing ledger nodes a recovery read needs: at least 2, with no testnet exception, and never the gateway
    /// fallback. Only `allowSingleNodeRecoveryReads` (a private dev/test ledger) lowers it to `nodeReadQuorum`.
    /// It covers the epoch a guardian signs, the record fields it signs, the owner's config version and
    /// setupUmid, the acknowledgements, the active recovery and the bond in force: one lying node cannot set any
    /// of them.
    private var recoveryQuorum: Int { allowSingleNodeRecoveryReads ? nodeReadQuorum : max(nodeReadQuorum, 2) }

    /// One stream's state from `recoveryQuorum` agreeing ledger nodes, or nil when they agree it does not exist.
    /// A read that failed or on which the nodes disagree is a retryable `.nodeUnreachable` (nothing has been
    /// signed or sent); too few nodes configured is `.validation`.
    private func readRecoveryStream(_ action: String, _ id: String) async throws -> JSONValue? {
        let need = recoveryQuorum
        if ledgerNodes.count < need {
            throw VarnirError.validation(
                "\(action): give at least \(need) ledger nodes (recovery reads need \(need) agreeing nodes; "
                    + "allowSingleNodeRecoveryReads: true is only for a private dev/test ledger). Got \(ledgerNodes.count).")
        }
        let reads = try await NodeReader.read(
            transport: transport, nodes: ledgerNodes, ids: [id], quorum: need, timeout: nodeReadTimeout)
        switch reads[id] {
        case .agreed(let doc): return doc
        case .failed(let reason):
            // A cancelled task is cancellation, not a read failure worth retrying.
            if Task.isCancelled { throw CancellationError() }
            throw VarnirError(
                code: .nodeUnreachable,
                message: "\(action) could not read \(id) from \(need) agreeing ledger nodes, so nothing was sent: \(reason)")
        case nil:
            throw VarnirError(code: .nodeUnreachable, message: "\(action) could not read \(id), so nothing was sent")
        }
    }

    /// A recovery record of the current contract, or nil for anything else (a missing stream, an emailed-code
    /// record, no target).
    private static func asRecoveryRecord(_ id: String, _ doc: JSONValue?) -> RecoveryRecord? {
        guard let doc, doc["scheme"] == .string(recoveryScheme), doc["target"].nonEmptyString != nil,
            doc["guardians"].arrayValue != nil, var state = doc.objectValue
        else { return nil }
        state["_id"] = nil
        state["_rev"] = nil
        return RecoveryRecord(id: id, raw: .object(state))
    }

    /// The record `action` acts on, read from the ledger nodes: `.notFound` when it is not one,
    /// `.nodeUnreachable` when the read failed.
    private func requireRecoveryRecord(_ action: String, _ recordId: String) async throws -> RecoveryRecord {
        guard let record = Self.asRecoveryRecord(recordId, try await readRecoveryStream(action, recordId)) else {
            throw VarnirError(
                code: .notFound, message: "\(action): \(recordId) is not a guardian-key recovery record on the ledger.")
        }
        return record
    }

    /// Turns social recovery on for this identity, at once: 3 to 10 guardian identity ids and a threshold from 2
    /// to the guardian count minus 1. Signed with this identity's owner key. Refused by the contract when
    /// recovery is already set up (use `updateRecovery`) or a recovery is active. Each guardian should then
    /// acknowledge (`acknowledgeGuardian`); a wallet shows the identity as protected only once `threshold` of
    /// them have (`isRecoveryProtected`).
    public func setupRecovery(guardians: [String], threshold: Int) async throws -> String {
        try await sendRecoveryTx(
            "setupRecovery", "setup", try recoverySetupInput(owner: identity, guardians: guardians, threshold: threshold))
    }

    /// Stages a new guardian set, applied 48 hours later (`RecoveryConfig.pending`). The new version needs fresh
    /// acknowledgements. Refused while a recovery is active; a recovery already started keeps the guardians it
    /// started with.
    public func updateRecovery(guardians: [String], threshold: Int) async throws -> String {
        try await sendRecoveryTx(
            "updateRecovery", "update", try recoveryUpdateInput(owner: identity, guardians: guardians, threshold: threshold))
    }

    /// Drops a change staged by `updateRecovery` or `disableRecovery` (the reference's
    /// `updateRecovery({revert: true})`).
    public func revertRecoveryUpdate() async throws -> String {
        try await sendRecoveryTx("updateRecovery", "update", recoveryRevertInput(owner: identity))
    }

    /// Stages turning recovery off, applied 48 hours later. Refused while a recovery is active.
    public func disableRecovery() async throws -> String {
        try await sendRecoveryTx("disableRecovery", "disable", recoveryDisableInput(owner: identity))
    }

    /// The owner's veto: cancels this identity's active recovery at any point while it is open, during the
    /// 48-hour wait too. The bond is burnt. Needs this identity's single live owner key.
    public func cancelRecovery(_ recordId: String) async throws -> String {
        let c = recoveryCancelInput(owner: identity, record: recordId)
        return try await sendRecoveryTx("cancelRecovery", "cancel", c.i, c.o)
    }

    /// As a guardian of `owner`: "I agree to guard this identity at its current guardian list". Reads the
    /// owner's configuration in force from the ledger nodes and signs its version and the umid of the setup or
    /// update that made it. `expected` is the version a person was shown: a list that changed since is refused
    /// (`.validation`) rather than acknowledged unseen. `.notFound` when `owner` has no guardian configuration,
    /// `.validation` when this identity is not one of its guardians.
    public func acknowledgeGuardian(_ owner: String, expected: (version: Int, setupUmid: String)? = nil) async throws
        -> String
    {
        let doc = try await readRecoveryStream("acknowledgeGuardian", owner)
        let block = doc?["recovery"]
        let config = effectiveRecoveryConfig(
            block.flatMap { $0.isObject ? RecoveryConfig(raw: $0) : nil }, now: recoveryClock())
        guard let config, isRecoveryConfigured(config), let setupUmid = config.raw["setupUmid"].stringValue,
            let version = wholeNumber(config.raw["version"])
        else {
            throw VarnirError(
                code: .notFound, message: "acknowledgeGuardian: \(owner) has no guardian configuration on the ledger.")
        }
        if !(config.raw["guardians"].arrayValue ?? []).contains(.string(identity)) {
            throw VarnirError.validation("acknowledgeGuardian: \(identity) is not a guardian of \(owner).")
        }
        if let expected, expected.version != Int(version) || expected.setupUmid != setupUmid {
            throw VarnirError.validation(
                "acknowledgeGuardian: \(owner)'s guardian list changed since it was shown (now version \(version)); "
                    + "nothing was sent. Review it again.")
        }
        let a = recoveryAcknowledgeInput(
            guardian: identity, owner: owner, configVersion: Int(version), setupUmid: setupUmid)
        return try await sendRecoveryTx("acknowledgeGuardian", "acknowledge", a.i, a.o)
    }

    /// The bond in force (credits) from Varnir.Recovery's contract data, read from every configured ledger node:
    /// the answer MORE THAN HALF of them give (an amount, or "none set"). nil means more than half agree no
    /// amount is set (recovery not open on this network). When no answer has that majority it throws a
    /// retryable `.nodeUnreachable`; one node's answer is never enough on its own.
    public func getRecoveryBond() async throws -> Int? {
        _ = try requireRecoveryContract("getRecoveryBond")
        let dataId = "\(recoveryContract ?? ""):data"
        let body = try JSONValue.object(JSONObject(["$streams": .array([.string(dataId)])])).canonicalString
        let replies = await NodeReader.askEach(
            transport: transport, nodes: ledgerNodes, body: body, timeout: nodeReadTimeout)
        var order: [Int64?] = []
        var votes: [Int64?: Int] = [:]
        for case let reply? in replies {
            let doc = reply.first { $0["_id"] == .string(dataId) }
            let answer = doc.flatMap { wholeNumber($0["data"]["bondCredits"]) }
            if votes[answer] == nil { order.append(answer) }
            votes[answer, default: 0] += 1
        }
        for answer in order where votes[answer]! * 2 > ledgerNodes.count { return answer.map(Int.init) }
        let seen = order.map { "[\($0.map(String.init) ?? "null"),\(votes[$0]!)]" }.joined(separator: ",")
        throw VarnirError(
            code: .nodeUnreachable,
            message: "getRecoveryBond: no answer from more than half of the \(ledgerNodes.count) ledger nodes ([\(seen)]).")
    }

    /// As the PAYER (this identity, a hub identity holding the credits): holds the bond for a recovery of
    /// `target` by the key `newPublicKey` (the recovery's new public key; the hold is bound to its hash).
    /// `credits` defaults to the bond in force (`getRecoveryBond`). The hold lasts one hour; `startRecovery`
    /// naming this payer takes it. The whole bond is lost if the owner cancels or the recovery expires; 90% comes
    /// back to the recovered account if it completes. Needs this identity's single owner key.
    public func bondRecovery(newPublicKey: String, target: String, credits: Int? = nil) async throws -> String {
        var amount = credits
        if amount == nil {
            guard let inForce = try await getRecoveryBond() else {
                throw VarnirError(
                    code: .notFound,
                    message: "bondRecovery: no recovery bond amount is set on this network, so nothing was sent.")
            }
            amount = inForce
        }
        let wire = try Keys.onWirePublicKey(newPublicKey).publicKey
        return try await sendRecoveryTx(
            "bondRecovery", "bond",
            try recoveryBondInput(
                payer: identity, newPublicKey: wire, target: target, credits: amount!, now: recoveryClock()))
    }

    /// As the payer: gives an untaken bond hold back to this identity's credits.
    public func releaseRecoveryBond() async throws -> String {
        try await sendRecoveryTx("releaseRecoveryBond", "releaseBond", recoveryReleaseBondInput(payer: identity))
    }

    /// The `recovery` block on an identity's state, as stored (`effectiveRecoveryConfig` applies a due staged
    /// change), read from 2 agreeing ledger nodes. Defaults to this client's own identity. nil means the nodes
    /// agree there is none (or no such identity). A read that failed or on which the nodes disagree THROWS a
    /// retryable `.nodeUnreachable`: "could not read" is never reported as "no recovery", so an owner cannot miss
    /// an active recovery.
    public func getRecoveryConfig(_ identity: String? = nil) async throws -> RecoveryConfig? {
        let doc = try await readRecoveryStream("getRecoveryConfig", identity ?? self.identity)
        guard let block = doc?["recovery"], block.isObject else { return nil }
        return RecoveryConfig(raw: block)
    }

    /// The recovery record id and the new identity a public key would get, computed locally:
    /// `sha256(publicKey + "recovery")` and `sha256(publicKey + "identity")` over the untagged key, as
    /// Varnir.Recovery's `runStart` names them.
    public static func recoveryIds(_ publicKey: String) throws -> (recordId: String, newIdentity: String) {
        let onWire = try Keys.onWirePublicKey(publicKey).publicKey
        return (Primitives.sha256Hex(onWire + "recovery"), Primitives.sha256Hex(onWire + "identity"))
    }

    /// Starts a recovery of `target` with a brand-new key (`options.privateKey`), self-signed (`$selfsign`,
    /// signature under `otk`, as onboarding), taking the bond the `payer` identity holds for this key
    /// (`bondRecovery`, first). Never onboard the recovery key: the contract refuses a key that already has an
    /// identity. Sent straight to `options.ledgerNodes`. `options.identity` is ignored (it is the record id).
    ///
    /// `carryKeys` names non-owner keys of `target` (their hash, from `listLedgerKeys`) to keep on the recovered
    /// identity; every co-sign (stake-80) key and the treasury key must be included. The returned client's
    /// identity IS the record: the one `finalizeRecovery` and `expireRecovery` are called from.
    public static func startRecovery(_ options: Options, target: String, payer: String, carryKeys: [String] = [])
        async throws -> (client: VarnirClient, recordId: String, newIdentity: String, umid: String)
    {
        try await startRecovery(options, target: target, payer: payer, carryKeys: carryKeys, clock: { nowMs() })
    }

    static func startRecovery(
        _ options: Options, target: String, payer: String, carryKeys: [String], clock: @escaping @Sendable () -> Int64
    ) async throws -> (client: VarnirClient, recordId: String, newIdentity: String, umid: String) {
        let (type, publicKey) = try Keys.onWirePublicKey(try Keys.publicKey(forPrivateKey: options.privateKey))
        let (recordId, newIdentity) = try recoveryIds(publicKey)
        var options = options
        options.identity = recordId
        let client = try VarnirClient(options)
        client.recoveryClock = clock
        let contract = try client.requireRecoveryContract("startRecovery")
        let s = try recoveryStartInput(
            newPublicKey: publicKey, type: type.rawValue, target: target, payer: payer, carryKeys: carryKeys)
        let tx = recoveryTxBody(
            contract: contract, namespace: client.namespace, entry: "start", i: s.i, o: s.o,
            expire: clock() + client.expireAfterMs)
        // Nothing on the ledger vouches for this key yet, so it signs for itself.
        let signature = try Signing.signPayload(tx.canonicalString, privateKey: client.privateKey)
        let umid = try await client.sendRecoveryEnvelope(
            "startRecovery",
            JSONObject([
                "$selfsign": true, "$tx": .object(tx), "$sigs": .object(JSONObject(["otk": .string(signature)])),
            ]))
        return (client, recordId, newIdentity, umid)
    }

    /// As a guardian (this identity): approves recovery `recordId`. Reads the record from the ledger nodes and
    /// signs a statement naming the record, the hash of its new key, the target, the carried keys and this
    /// guardian's epoch (its withdraw count on the record); the statement expires 50 minutes after signing. Only
    /// approve after checking the new key's fingerprint with the person by phone or in person. Needs this
    /// identity's single owner key.
    public func approveRecovery(_ recordId: String) async throws -> String {
        let record = try await requireRecoveryRecord("approveRecovery", recordId)
        if !record.guardians.contains(identity) {
            throw VarnirError.validation("approveRecovery: \(identity) is not a guardian of recovery \(recordId).")
        }
        guard let newPublicKey = record.newKeyPublic else {
            throw VarnirError(
                code: .notFound,
                message: "approveRecovery: \(recordId) is not a guardian-key recovery record on the ledger.")
        }
        let a = try recoveryApproveInput(
            guardian: identity, record: recordId, newPublicKey: newPublicKey, target: record.target,
            carryKeys: record.carryKeys, epoch: recoveryEpochOf(record.raw, guardian: identity), now: recoveryClock())
        return try await sendRecoveryTx("approveRecovery", "approve", a.i, a.o)
    }

    /// Completes the recovery once the 48-hour wait (`RecoveryRecord.finalAt`) has passed: the account moves to
    /// the new identity derived from the new key, which also gets 90% of the bond, and the old identity is
    /// tombstoned. Called on the client `startRecovery` returned (or one built with the record id as its identity
    /// and the same key). Work then continues from `newIdentity`, not from this client.
    public func finalizeRecovery() async throws -> String {
        let record = try await requireOwnRecovery("finalizeRecovery")
        let f = recoveryFinalizeInput(record: identity, target: record.target)
        return try await sendRecoveryTx("finalizeRecovery", "finalize", f.i, f.o)
    }

    /// Closes this recovery as expired once its 7-day session has passed without enough approvals. The bond is
    /// burnt. Called on the session client.
    public func expireRecovery() async throws -> String {
        let record = try await requireOwnRecovery("expireRecovery")
        let e = recoveryExpireInput(record: identity, target: record.target)
        return try await sendRecoveryTx("expireRecovery", "expire", e.i, e.o)
    }

    /// A recovery record from 2 agreeing ledger nodes. nil means the nodes agree `recordId` is not a guardian-key
    /// recovery record. A read that failed or on which the nodes disagree THROWS a retryable `.nodeUnreachable`,
    /// never nil. Defaults to this client's own identity, the record id for a client built by `startRecovery`.
    public func getRecovery(_ recordId: String? = nil) async throws -> RecoveryRecord? {
        let id = recordId ?? identity
        return Self.asRecoveryRecord(id, try await readRecoveryStream("getRecovery", id))
    }

    /// The record this session client acts on (finalize, expire): `.notFound` when missing, `.nodeUnreachable`
    /// when the read failed.
    private func requireOwnRecovery(_ action: String) async throws -> RecoveryRecord {
        guard let record = Self.asRecoveryRecord(identity, try await readRecoveryStream(action, identity)) else {
            throw VarnirError(
                code: .notFound,
                message: "No recovery record found for \(identity) - was this client built from startRecovery?")
        }
        return record
    }
}

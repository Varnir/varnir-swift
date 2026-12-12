import Foundation

/// One asset's L2 balance on this identity, derived from its stream.
public struct Balance: Equatable, Sendable {
    /// The chain alias (`"niles"`), or nil for a ledger code this build does
    /// not know.
    public let chain: String?
    /// Nil for the chain's own coin, otherwise the token's normalised L1
    /// CONTRACT ADDRESS - the L2 partition key itself. Match on this, show
    /// `symbol`.
    public let token: String?
    /// Display ticker: the registry's, else the legacy table's, else `token`
    /// (or the ledger code for an unknown chain's coin).
    public let symbol: String
    /// Smallest units, exactly as the ledger stores them.
    public let raw: String
    /// Human decimal string, or nil when the decimals are genuinely unknown
    /// (a token the registry does not describe, or an unknown chain).
    public let amount: String?
    public let decimals: Int?
    /// Smallest units committed to THIS identity's own open resting orders.
    /// ADVISORY: `"0"` when there are none, or when the book could not be
    /// read (`reservedKnown` false).
    public let reserved: String
    /// `raw - reserved`, floored at 0.
    public let available: String
    /// False when the open orders could not be read, so `reserved` is not known.
    public let reservedKnown: Bool
    /// Smallest units held by this identity's APPROVED orders (`orderHold`).
    /// Not part of `raw` and not counted in `reserved`: the total on this
    /// asset is `raw + held`.
    public let held: String
}

/// Tickers for partitions keyed by a legacy SYMBOL rather than an address.
private let legacySymbolDecimals: [String: (symbol: String, decimals: Int)] = [
    "USDT": ("USDT", 6), "TETHER": ("USDT", 6),
]

func partitionKey(_ network: String, _ token: String) -> String { "\(network):\(token)" }

/// The order hashes an identity holds funds for - its approved orders.
func heldOrderHashes(_ stream: JSONValue) -> Set<String> {
    Set(stream["orderHold"].objectValue?.keys ?? [])
}

/// What an identity's approved orders hold, per partition key, in smallest
/// units. Empty for a recovered identity: recovery moved its holds.
func heldByPartition(_ stream: JSONValue) -> [(key: String, amount: BigUInt)] {
    if stream["recoveredTo"].nonEmptyString != nil { return [] }
    var out: [(key: String, amount: BigUInt)] = []
    for (_, hold) in stream["orderHold"].objectValue?.entries ?? [] {
        guard let network = hold["network"].stringValue else { continue }
        let token = hold["token"].nonEmptyString ?? nativeTokenKey
        let text: String
        switch hold["amount"] {
        case .string(let value): text = value
        case .integer(let value): text = String(value)
        default: continue
        }
        guard let amount = BigUInt(text) else { continue }
        let key = partitionKey(network, token)
        if let index = out.firstIndex(where: { $0.key == key }) {
            out[index].amount = out[index].amount + amount
        } else {
            out.append((key, amount))
        }
    }
    return out
}

extension VarnirClient {
    /// This identity's L2 balances, one per asset, read off its own stream:
    /// the running totals Varnir.Deposit keeps, summed across every wallet.
    ///
    /// One registry read gives each token its scale and ticker; a failure to
    /// read it leaves token amounts unknown, never wrong. The order book
    /// gives `reserved`; a failure to read it gives `reservedKnown: false`.
    /// Neither failure fails the call - `raw` is exact without them.
    public func getBalances() async throws -> [Balance] {
        let stream = try await getIdentityStream()
        let registry = (try? await listTokens()) ?? []
        // An approved order's give is already out of the balance (in its
        // hold), so it is not reserved a second time.
        let reservedMap: [String: BigUInt]?
        do {
            reservedMap = try await reservedByPartition(excluding: heldOrderHashes(stream))
        } catch {
            reservedMap = nil
            warnAdvisoryReserved("getBalances", error)
        }
        let held = heldByPartition(stream)

        // Every partition with a balance, plus any that is only held.
        var partitions: [(code: String, tokens: [(token: String, balance: String)])] = []
        for (code, tokens) in stream["layer2"].objectValue?.entries ?? [] {
            let rows = (tokens.objectValue?.entries ?? []).map { (token: $0.key, balance: $0.value["balance"].stringValue ?? "0") }
            partitions.append((code, rows))
        }
        for (key, _) in held {
            // Every key is built by partitionKey, so it has its separator.
            guard let sep = key.firstIndex(of: ":") else { continue }
            let code = String(key[..<sep])
            let token = String(key[key.index(after: sep)...])
            if let index = partitions.firstIndex(where: { $0.code == code }) {
                if !partitions[index].tokens.contains(where: { $0.token == token }) {
                    partitions[index].tokens.append((token, "0"))
                }
            } else {
                partitions.append((code, [(token, "0")]))
            }
        }

        var balances: [Balance] = []
        for (code, tokens) in partitions {
            let chain = Networks.chains.first { $0.ledgerCode.caseInsensitiveCompare(code.trimmingCharacters(in: .whitespaces)) == .orderedSame }
            for (token, raw) in tokens {
                let key = partitionKey(code, token)
                let heldAmount = held.first { $0.key == key }?.amount ?? .zero
                let reservedRaw = reservedMap?[key] ?? .zero
                let rawBig = BigUInt(raw)
                let reserved = rawBig == nil ? "0" : reservedRaw.description
                let available = rawBig.map { ($0 - reservedRaw).description } ?? raw
                let reservedKnown = reservedMap != nil && rawBig != nil
                if token == nativeTokenKey {
                    balances.append(
                        Balance(
                            chain: chain?.alias, token: nil, symbol: chain?.nativeSymbol ?? code, raw: raw,
                            amount: chain.flatMap { try? fromRaw(raw, decimals: $0.nativeDecimals) },
                            decimals: chain?.nativeDecimals, reserved: reserved, available: available,
                            reservedKnown: reservedKnown, held: heldAmount.description))
                    continue
                }
                // The registry is the only correct source for a token's scale.
                let meta = registry.first {
                    $0.network.lowercased() == code.lowercased()
                        && normaliseTokenAddress($0.address) == normaliseTokenAddress(token)
                }
                let legacy = meta == nil ? legacySymbolDecimals[token.uppercased()] : nil
                let decimals = meta?.decimals ?? legacy?.decimals
                balances.append(
                    Balance(
                        chain: chain?.alias, token: token, symbol: meta?.symbol ?? legacy?.symbol ?? token, raw: raw,
                        amount: decimals.flatMap { try? fromRaw(raw, decimals: $0) }, decimals: decimals,
                        reserved: reserved, available: available, reservedKnown: reservedKnown,
                        held: heldAmount.description))
            }
        }
        return balances
    }

    /// What this identity has committed to its own open resting orders, per
    /// partition key, in smallest units. `held` names its APPROVED orders,
    /// whose give already left the balance and so is not counted again.
    /// Reads the public book, so it throws when no gateway answers.
    func reservedByPartition(excluding held: Set<String> = []) async throws -> [String: BigUInt] {
        var map: [String: BigUInt] = [:]
        for row in try await orderBookRows() {
            let order = row["order"]
            guard order["maker"].stringValue == identity else { continue }
            if let hash = row["orderHash"].nonEmptyString, held.contains(hash) { continue }
            let give = order["give"]
            // A malformed row is not evidence of a reservation.
            guard let network = give["network"].stringValue, let token = give["token"].stringValue,
                let amount = give["amount"].stringValue.flatMap(BigUInt.init)
            else { continue }
            let key = partitionKey(network, token)
            map[key] = (map[key] ?? .zero) + amount
        }
        return map
    }

    /// The phantom-order guard: refuses a debit that would strand this
    /// identity's own open resting orders.
    ///
    /// It refuses ONLY when it can positively prove the amount exceeds
    /// `total - reserved`. Every other outcome lets the operation through:
    /// the contract re-checks the balance at fill, so a gateway too flaky to
    /// answer must not block a payment. The total is read only when
    /// something IS reserved, and approved orders (already in a hold) are
    /// then excluded.
    ///
    /// A failed order-book read is reported through `advisoryWarning` and the
    /// operation proceeds - unless `strictReservedGuard` is set, when it is
    /// NODE_UNREACHABLE instead. A later failure (the total, the re-read) is
    /// warned and steps aside, strict or not, as in the reference.
    func assertWithinAvailable(_ leg: Leg, action: String) async throws {
        let key = partitionKey(leg.network, leg.token)
        var reserved: BigUInt
        do {
            reserved = try await reservedByPartition()[key] ?? .zero
        } catch {
            if strictReservedGuard {
                throw VarnirError.unreachable(
                    "\(action): could not read open orders to check available balance, and strictReservedGuard is "
                        + "set. \((error as? VarnirError)?.message ?? "\(error)")")
            }
            warnAdvisoryReserved(action, error)
            return
        }
        if reserved.isZero { return }  // nothing committed - nothing to strand
        let total: BigUInt
        do {
            let stream = try await getIdentityStream()
            total = stream["layer2"][leg.network][leg.token]["balance"].stringValue.flatMap(BigUInt.init) ?? .zero
            let held = heldOrderHashes(stream)
            if !held.isEmpty {
                reserved = try await reservedByPartition(excluding: held)[key] ?? .zero
                if reserved.isZero { return }
            }
        } catch {
            warnAdvisoryReserved(action, error)
            return
        }
        let available = total - reserved
        guard let wanted = BigUInt(leg.amount) else { return }
        if wanted > available {
            throw VarnirError(
                code: .insufficientBalance,
                message: "\(action): \(leg.amount) exceeds the available balance of \(available) on "
                    + "\(leg.network)/\(leg.token). Your total is \(total), but \(reserved) is committed to your own "
                    + "open resting orders, which would be left unfillable. Cancel an order or reduce the amount")
        }
    }

    /// Reports a best-effort reserved/available read that failed, without
    /// failing the operation (the reference's `warnAdvisoryReserved`).
    func warnAdvisoryReserved(_ action: String, _ error: Error) {
        advisoryWarning(
            "[varnir] \(action): could not read open orders for the advisory reserved/available guard; proceeding "
                + "without it (fund safety is enforced by the contract). \((error as? VarnirError)?.message ?? "\(error)")")
    }
}

/// The default `advisoryWarning`: one line on standard error, as the
/// reference's `console.warn`.
public let standardErrorWarning: @Sendable (String) -> Void = { message in
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

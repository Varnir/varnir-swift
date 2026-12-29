import Foundation

/// A market order's default tolerance below the best crossing rate: 0.5%.
public let defaultMarketSlippageBps = 50

/// Basis-point denominator. 1 bps = 1/10000 = 0.01%.
private let bpsDenominator = BigUInt(10_000)

/// One side of a trade as a caller states it: a chain, a human amount, and
/// the token's L1 contract address (nil for the chain's own coin).
public struct OrderLeg: Equatable, Sendable {
    public var chain: String
    public var amount: String
    public var token: String?

    public init(chain: String, amount: String, token: String? = nil) {
        self.chain = chain
        self.amount = amount
        self.token = token
    }
}

/// One side of a swap: who, and what they put in.
public struct SwapLeg: Equatable, Sendable {
    public var identity: String
    public var chain: String
    public var amount: String
    public var token: String?

    public init(identity: String, chain: String, amount: String, token: String? = nil) {
        self.identity = identity
        self.chain = chain
        self.amount = amount
        self.token = token
    }
}

/// A resting order.
///
/// `raw` is the order EXACTLY as it was signed or received, and it is what
/// goes back on the wire. The decoded fields beside it are a reading of that
/// object, never a replacement for it: the contract re-serialises `raw` to
/// check the maker's signature, so an order rebuilt from its parts would
/// verify against nothing. That is why `JSONValue.parse` keeps key order.
public struct Order: Equatable, Sendable {
    public let maker: String
    public let give: Leg
    public let want: Leg
    public let expire: Int64
    public let raw: JSONObject

    public init(maker: String, give: Leg, want: Leg, expire: Int64, raw: JSONObject) {
        self.maker = maker
        self.give = give
        self.want = want
        self.expire = expire
        self.raw = raw
    }

    /// Reads an order off the wire, keeping the object it arrived as.
    public init(from value: JSONValue) throws {
        guard let raw = value.objectValue else { throw VarnirError.validation("an order must be a JSON object") }
        guard let maker = value["maker"].stringValue else { throw VarnirError.validation("expected a string at \"maker\"") }
        guard let expire = value["expire"].intValue else { throw VarnirError.validation("an order is missing its expire") }
        self.init(maker: maker, give: try legAt(value, "give"), want: try legAt(value, "want"), expire: expire, raw: raw)
    }
}

/// An order and the maker's signature over it.
public struct SignedOrder: Equatable, Sendable {
    public let order: Order
    public let sig: String
    /// The hash the contract keys the order by: hex SHA-256 of its canonical
    /// JSON. It is what a cancel names and what a fill is recorded under.
    public let orderHash: String

    public init(order: Order, sig: String, orderHash: String) {
        self.order = order
        self.sig = sig
        self.orderHash = orderHash
    }
}

/// A resting order as a gateway's book holds it.
public struct OrderBookEntry: Equatable, Sendable {
    public let order: Order
    /// Usually present, but not guaranteed: an older gateway omits it, and
    /// an order without it cannot be filled directly.
    public let sig: String?
    public let orderHash: String
    /// When the gateway first saw it. Price-TIME priority breaks ties on it.
    public let receivedAt: Int64
}

/// A co-signed swap, part-built.
///
/// Both parties sign the SAME bytes, so this is passed between them
/// collecting signatures. Do not rebuild `body` once anyone has signed.
public struct SwapTx: Equatable, Sendable {
    public var body: JSONObject
    public var sigs: [String: String]
    /// The order signatures were added in, which is the order `$sigs` is
    /// written in.
    public var signers: [String]

    public init(body: JSONObject) {
        self.body = body
        self.sigs = [:]
        self.signers = []
    }
}

/// What a market order actually did.
public struct MarketOrderResult: Equatable, Sendable {
    /// The settlement umid and the order hash it filled.
    public let fills: [(umid: String, orderHash: String)]
    public let spentGive: String
    public let receivedWant: String
    /// What the budget could not place. Reported rather than swept into a
    /// second order - see `marketOrder`.
    public let unfilledGive: String

    public static func == (lhs: MarketOrderResult, rhs: MarketOrderResult) -> Bool {
        lhs.fills.map(\.umid) == rhs.fills.map(\.umid) && lhs.fills.map(\.orderHash) == rhs.fills.map(\.orderHash)
            && lhs.spentGive == rhs.spentGive && lhs.receivedWant == rhs.receivedWant
            && lhs.unfilledGive == rhs.unfilledGive
    }
}

/// Orders, fills and swaps.
///
/// What keeps funds in the traders' control is where the signatures live. A resting
/// order is signed by its maker OFF-LEDGER and verified in-contract against
/// that maker's own authorities, so a matcher carries the order but can never
/// alter its terms or take the funds. A fill or a match is a single
/// transaction that settles both legs or neither.
extension VarnirClient {
    /// Every resting order the gateways are carrying.
    ///
    /// `GET /book/orders` FIRST: on 2026-10-20 the one-segment `/orders`
    /// answered the ledger's LEVEL_NOT_FOUND without reaching the gateway's
    /// handler. An older gateway has no `/book/orders`, so anything that is
    /// not a list there (an error, a refusal, a non-JSON body) falls back to
    /// `/orders`, whose own failure is thrown.
    public func getOrderBook() async throws -> [OrderBookEntry] {
        Self.orderBookEntries(try await orderBookRows())
    }

    /// The book's rows as the gateway sent them. The reserved-balance guard
    /// reads only `maker` and `give` off each, as the reference does, so a
    /// row this SDK could not decode as a whole order still counts there.
    func orderBookRows() async throws -> [JSONValue] {
        if let book = try? await sendRequest(.get(.gateway, "/book/orders")),
            let rows = (try? JSONValue.parse(book))?.arrayValue
        {
            return rows
        }
        let body = try await sendRequest(.get(.gateway, "/orders"))
        // Not a list is not an empty book, but nothing here can act on it
        // either; the reference treats it the same way.
        return (try? JSONValue.parse(body))?.arrayValue ?? []
    }

    static func orderBookEntries(_ rows: [JSONValue]) -> [OrderBookEntry] {
        rows.compactMap { row in
            guard row.isObject, let orderHash = row["orderHash"].stringValue,
                let order = try? Order(from: row["order"])
            else { return nil }
            return OrderBookEntry(
                order: order, sig: row["sig"].stringValue, orderHash: orderHash,
                receivedAt: row["receivedAt"].intValue ?? 0)
        }
    }

    /// Signs a resting order off-ledger. NOTHING IS SUBMITTED.
    ///
    /// The maker commits to giving `give` for `want` until `expireMs`, and a
    /// taker fills it later while the maker is offline. `domain` binds the
    /// order to this deployment, which stops one signed here being replayed
    /// on another. `salt` is an idempotency handle: the same salt reproduces
    /// the same bytes and so the same order hash on a retry; a fresh random
    /// one by default.
    public func createOrder(give: OrderLeg, want: OrderLeg, expireMs: Int64, salt: String? = nil) async throws
        -> SignedOrder
    {
        let contract = try requireContractId(swapContract, "swapContract", "createOrder")
        let giveLeg = try await resolveAssetLeg(
            chain: give.chain, token: give.token, amount: give.amount, action: "createOrder")
        let wantLeg = try await resolveAssetLeg(
            chain: want.chain, token: want.token, amount: want.amount, action: "createOrder")
        // A new order's give cannot exceed what is still available once this
        // identity's other open orders are counted.
        try await assertWithinAvailable(giveLeg, action: "createOrder")

        let chosenSalt: String
        if let salt {
            let candidate = salt.hasPrefix("0x") ? String(salt.dropFirst(2)) : salt
            guard !candidate.isEmpty, candidate.allSatisfy(\.isHexDigit) else {
                throw VarnirError.validation("createOrder: salt must be a hex string when supplied")
            }
            chosenSalt = salt
        } else {
            chosenSalt = Primitives.hex(Primitives.randomBytes(32))
        }

        // The domain names the contract by its BARE id, not the `@1` form a
        // transaction uses - the contract compares it against its own id.
        let order = Transactions.order(
            maker: identity, give: giveLeg, want: wantLeg, expireMs: expireMs, salt: chosenSalt, namespace: namespace,
            contract: contract)
        let canonical = try order.canonicalString
        return SignedOrder(
            order: Order(maker: identity, give: giveLeg, want: wantLeg, expire: expireMs, raw: order),
            sig: try Signing.signPayload(canonical, privateKey: privateKey),
            // Exactly as Varnir.Swap computes it.
            orderHash: Primitives.sha256Hex(canonical))
    }

    /// Publishes a signed order to EVERY gateway's book.
    ///
    /// A fan-out rather than a failover: each gateway keeps its own book. One
    /// gateway accepting is enough to be tradeable - the contract, not any
    /// gateway, is the authority on the signature and the maker's balance.
    public func postOrder(_ signed: SignedOrder) async throws {
        let body = try JSONObject([
            "order": .object(signed.order.raw), "sig": .string(signed.sig), "orderHash": .string(signed.orderHash),
        ]).canonicalString
        // text/plain keeps a browser's cross-origin POST a CORS simple
        // request, as the reference does.
        let request = Request(.post, .gateway, "/order").withBody(body, contentType: "text/plain")
        var refusals: [String] = []
        var planLimit: VarnirError?
        var gated: VarnirError?
        var unanswered = false
        for answer in await transport.sendAll(request) {
            switch answer {
            // Only "ok" says it is booked; anything but "ok" or "fail" (a
            // proxy's page) says nothing.
            case .success(let response) where response.isSuccess && hasStatus(response.body, "ok"):
                return
            case .success(let response) where response.isSuccess && hasStatus(response.body, "fail"):
                // `{"status":"fail"}`: the gateway's open-orders plan cap, or
                // its approval gate (treasury trading 5.13) - the order needs
                // a second key's approval first (see `placeOrder`).
                let body = (try? JSONValue.parse(response.body)) ?? .null
                if let refusal = PlanLimits.parse(body) {
                    var error = VarnirError(code: .planLimit, message: refusal.error)
                    error.planLimit = refusal
                    planLimit = planLimit ?? error
                } else if body["code"].stringValue == "APPROVAL_REQUIRED" {
                    gated = gated ?? VarnirError(code: .treasuryGated, message: body["error"].nonEmptyString ?? "Order needs approval")
                }
                refusals.append(body["error"].nonEmptyString ?? "order rejected")
            case .success(let response):
                unanswered = true
                refusals.append("gateway /order responded \(response.status)")
            case .failure(let error):
                unanswered = true
                refusals.append(error.message)
            }
        }
        // A gateway that did not answer may have booked the order, so a
        // refusal from another is the answer only when every one refused.
        let refusal = planLimit ?? gated
        if !unanswered, let refusal { throw refusal }
        let message = unanswered
            ? "the order may be resting: not every gateway answered. Check your open orders before placing it again. "
            : "no gateway accepted the order: "
        // One of them may have booked it; placing it again signs a second order.
        var error = VarnirError.unreachable(message + refusals.joined(separator: "; ")).repeatSafe(refusals.isEmpty)
        error.underlying = refusal
        throw error
    }

    /// Asks every gateway to drop one order from its in-memory book now.
    ///
    /// A propagation speed-up, never the authority: the on-ledger marker is
    /// what makes an order unfillable. So a gateway that is down is ignored
    /// rather than reported.
    public func pruneOrder(_ orderHash: String) async {
        // Strings only, so it always serialises.
        guard let body = try? JSONObject(["orderHash": .string(orderHash)]).canonicalString else { return }
        _ = await transport.sendAll(
            Request(.post, .gateway, "/order/prune").withBody(body, contentType: "text/plain"))
    }

    /// Fills a maker's resting order. THIS client is the taker.
    ///
    /// One transaction settles both legs or neither. `fillAmount` (smallest
    /// units) takes only part of the order, at the maker's OWN signed rate;
    /// it must divide evenly, so no dust is ever created. `minReceive` is
    /// this fill's own floor, carried into the transaction so the CONTRACT
    /// enforces it.
    public func fillOrder(_ signed: SignedOrder, fillAmount: String? = nil, minReceive: String? = nil) async throws
        -> String
    {
        let contract = try requireContract(swapContract, "swapContract", "fillOrder")
        if signed.order.maker == identity {
            throw VarnirError.validation(
                "fillOrder: you cannot fill your own order (maker and taker are the same identity)")
        }
        let wantAmount = try parseUnits(signed.order.want.amount, "the order's want")
        let giveAmount = try parseUnits(signed.order.give.amount, "the order's give")
        var fillWant = wantAmount
        if let fillAmount {
            let fill = try parseUnits(fillAmount, "fillAmount")
            if fill.isZero { throw VarnirError.validation("fillOrder: fillAmount must be greater than 0") }
            if fill > wantAmount {
                throw VarnirError.validation(
                    "fillOrder: fillAmount \(fill) exceeds the order's want of \(wantAmount)")
            }
            if !((giveAmount * fill) % wantAmount).isZero {
                throw VarnirError.validation(
                    "fillOrder: a partial fill of \(fill) does not divide the order evenly (give \(giveAmount) / "
                        + "want \(wantAmount)) - it would leave fractional-unit dust. Pick a fill amount where "
                        + "give x fill is divisible by want")
            }
            fillWant = fill
        }
        if let minReceive, try parseUnits(minReceive, "minReceive").isZero {
            throw VarnirError.validation("fillOrder: minReceive must be greater than 0")
        }

        let takerLeg = Leg(
            network: signed.order.want.network, token: signed.order.want.token, amount: fillWant.description)
        let tx = Transactions.fill(
            taker: identity, takerLeg: takerLeg, minReceive: minReceive,
            maker: OrderSide(maker: signed.order.maker, order: signed.order.raw, sig: signed.sig),
            contract: contract, namespace: namespace, expire: expire())
        let umid = try await submit(tx, sigKey: identity).umid
        if umid.isEmpty {
            throw VarnirError(
                code: .outcomeUnknown, message: "The ledger accepted the fill but returned no transaction id to track it by.")
        }
        return umid
    }

    /// Settles two resting orders against each other, with this client as
    /// the neutral submitter - neither debited nor credited, which is what
    /// keeps a matcher from moving funds. Full-fill only; the contract is
    /// authoritative.
    public func matchOrders(_ a: SignedOrder, _ b: SignedOrder) async throws -> String {
        let contract = try requireContract(swapContract, "swapContract", "matchOrders")
        if a.order.maker == b.order.maker {
            throw VarnirError.validation("matchOrders: cannot match two orders from the same identity (self-trade)")
        }
        func sameAsset(_ x: Leg, _ y: Leg) -> Bool { x.network == y.network && x.token == y.token }
        guard sameAsset(a.order.give, b.order.want), sameAsset(a.order.want, b.order.give) else {
            throw VarnirError.validation(
                "matchOrders: orders do not match - a.give/b.want and a.want/b.give must be the same assets")
        }
        let aWant = try parseUnits(a.order.want.amount, "a.want")
        let bWant = try parseUnits(b.order.want.amount, "b.want")
        let aGive = try parseUnits(a.order.give.amount, "a.give")
        let bGive = try parseUnits(b.order.give.amount, "b.give")
        // Cross-multiplied, so the rate is compared exactly.
        guard aWant * bWant == aGive * bGive else {
            throw VarnirError.validation(
                "matchOrders: orders do not match - different price (only same-rate orders match)")
        }
        let tx = Transactions.matchOrders(
            submitter: identity, a: OrderSide(maker: a.order.maker, order: a.order.raw, sig: a.sig),
            b: OrderSide(maker: b.order.maker, order: b.order.raw, sig: b.sig), contract: contract,
            namespace: namespace, expire: expire())
        return try await submit(tx, sigKey: identity).umid
    }

    /// Cancels one of this identity's own resting orders: marks the hash
    /// consumed on-ledger, so any later fill carrying it is rejected, then
    /// asks the gateways to forget it sooner than their own sweep would.
    public func cancelOrder(_ orderHash: String) async throws -> String {
        let contract = try requireContract(swapContract, "swapContract", "cancelOrder")
        let tx = Transactions.cancelOrder(
            maker: identity, orderHash: orderHash, contract: contract, namespace: namespace, expire: expire())
        let umid = try await submit(tx, sigKey: identity).umid
        await pruneOrder(orderHash)
        return umid
    }

    /// Builds an UNSIGNED two-leg swap between two identities.
    ///
    /// Both parties are inputs, so both must sign it: `buildSwap` -> each
    /// party's `signSwap` -> `submitSwap`. Both assets are L2 balances on the
    /// same ledger, so the legs may be on DIFFERENT chains - two credits, not
    /// a bridge.
    public func buildSwap(maker: SwapLeg, taker: SwapLeg) async throws -> SwapTx {
        let contract = try requireContract(swapContract, "swapContract", "buildSwap")
        if maker.identity.isEmpty || taker.identity.isEmpty {
            throw VarnirError.validation("buildSwap: a swap leg is missing an identity")
        }
        if maker.identity == taker.identity {
            throw VarnirError.validation(
                "buildSwap: a swap needs two different identities (maker and taker cannot be the same)")
        }
        let makerLeg = try await resolveAssetLeg(
            chain: maker.chain, token: maker.token, amount: maker.amount, action: "buildSwap")
        let takerLeg = try await resolveAssetLeg(
            chain: taker.chain, token: taker.token, amount: taker.amount, action: "buildSwap")
        // Only when the maker is THIS identity: reserved is computed from
        // this identity's own resting orders.
        if maker.identity == identity { try await assertWithinAvailable(makerLeg, action: "buildSwap") }
        return SwapTx(
            body: Transactions.swap(
                maker: maker.identity, makerLeg: makerLeg, taker: taker.identity, takerLeg: takerLeg,
                contract: contract, namespace: namespace, expire: expire()))
    }

    /// Adds this client's signature to a swap. Local: it issues no request.
    /// Each party signs on their own client, over the SAME bytes.
    public func signSwap(_ tx: inout SwapTx) throws {
        let signature = try Signing.signPayload(tx.body.canonicalString, privateKey: privateKey)
        if tx.sigs[identity] == nil { tx.signers.append(identity) }
        tx.sigs[identity] = signature
    }

    /// Submits a swap.
    ///
    /// REFUSES AN UNSIGNED ONE. `signSwap` is a local call that issues no
    /// request, which makes it the step that gets skipped - and the ledger's
    /// answer to an empty `$sigs` says nothing about the missing call. A swap
    /// carrying ONE signature is still sent: whether both inputs are covered
    /// is the ledger's to decide.
    public func submitSwap(_ tx: SwapTx) async throws -> String {
        if tx.sigs.isEmpty {
            throw VarnirError.validation(
                "submitSwap: this swap carries no signatures at all. Each party calls signSwap on their own "
                    + "client first - it is a local call that sends nothing, so it is easy to leave out")
        }
        let sigs = tx.signers.compactMap { key in tx.sigs[key].map { (key: key, signature: $0) } }
        return try await submitEnvelope(Transactions.envelope(tx.body, sigs: sigs)).umid
    }

    /// Fills immediately against the best-priced resting order that crosses
    /// this taker, instead of resting a new order and waiting.
    ///
    /// A market order sets no floor on what it wants back, so every resting
    /// order on the matching pair crosses it; the ranking is by RATE (most
    /// want-asset per unit spent, compared cross-multiplied), ties broken by
    /// the earliest seen. ONE ORDER PER CALL: what the chosen order cannot
    /// take is reported as `unfilledGive` rather than swept into a second
    /// fill.
    public func marketOrder(
        give: OrderLeg, wantNetwork: String, wantToken: String? = nil,
        maxSlippageBps: Int = defaultMarketSlippageBps
    ) async throws -> MarketOrderResult {
        _ = try requireContractId(swapContract, "swapContract", "marketOrder")
        guard maxSlippageBps >= 0, maxSlippageBps < 10_000 else {
            throw VarnirError.validation(
                "marketOrder: maxSlippageBps must be in [0, 10000) (basis points, 10000 = 100%)")
        }
        let bps = BigUInt(UInt64(maxSlippageBps))
        // The want side gets the same alias-or-ledger-code normalisation. Resolved
        // before the give leg, so an invalid want token is refused before any registry read.
        let wantCode = Networks.toLedgerCode(wantNetwork)
        let wantKey = try wantToken.map { try registryTokenKey(network: wantCode, token: $0) } ?? nativeTokenKey
        let giveLeg = try await resolveAssetLeg(
            chain: give.chain, token: give.token, amount: give.amount, action: "marketOrder")
        let budget = try parseUnits(giveLeg.amount, "the give amount")

        let now = nowMs()
        let candidates = try await getOrderBook()
            .filter {
                $0.order.maker != identity && $0.order.expire > now && $0.order.want.network == giveLeg.network
                    && $0.order.want.token == giveLeg.token && $0.order.give.network == wantCode
                    && $0.order.give.token == wantKey
            }
            .sorted { a, b in
                let left = units(a.order.give.amount) * units(b.order.want.amount)
                let right = units(b.order.give.amount) * units(a.order.want.amount)
                return left != right ? left > right : a.receivedAt < b.receivedAt
            }

        if candidates.isEmpty {
            throw VarnirError(
                code: .notFound,
                message: "marketOrder: no crossing liquidity - no resting order gives \(wantCode)/\(wantKey) for "
                    + "\(giveLeg.network)/\(giveLeg.token)")
        }

        var sawUnsigned = false
        var sawRaced = false
        for candidate in candidates {
            guard let sig = candidate.sig else {
                sawUnsigned = true
                continue
            }
            let orderGive = units(candidate.order.give.amount)
            let orderWant = units(candidate.order.want.amount)
            if orderGive.isZero || orderWant.isZero { continue }
            // Round the fill DOWN to a multiple of the order's smallest
            // dust-free step.
            let step = orderWant / BigUInt.gcd(orderGive, orderWant)
            let capped = min(budget, orderWant)
            let fillWant = (capped / step) * step
            if fillWant.isZero { continue }
            let fillGive = orderGive * fillWant / orderWant
            let minReceive = fillGive * (bpsDenominator - bps) / bpsDenominator

            let signed = SignedOrder(order: candidate.order, sig: sig, orderHash: candidate.orderHash)
            do {
                let umid = try await fillOrder(
                    signed, fillAmount: fillWant.description, minReceive: minReceive.description)
                return MarketOrderResult(
                    fills: [(umid, candidate.orderHash)], spentGive: fillWant.description,
                    receivedWant: fillGive.description, unfilledGive: (budget - fillWant).description)
            } catch let error as VarnirError where error.code == .alreadySettled && !error.afterTransportFailure {
                // Consumed between the book read and the fill. Try the next
                // best maker; any OTHER error is real and propagates, and so
                // does this one after a lost reply: it can be OUR fill that
                // settled the order, and the next order would be a second payment.
                sawRaced = true
            }
        }

        if sawRaced {
            throw VarnirError(
                code: .alreadySettled,
                message: "marketOrder: crossing liquidity for \(wantCode)/\(wantKey) existed, but every fillable "
                    + "order was consumed before this could take it - the book raced us. Retry against the "
                    + "refreshed book")
        }
        if sawUnsigned {
            throw VarnirError(
                code: .notFound,
                message: "marketOrder: crossing liquidity exists for \(wantCode)/\(wantKey), but the gateway's book "
                    + "carried no maker signature for any of it, so it cannot be filled directly")
        }
        throw VarnirError.validation(
            "marketOrder: crossing orders exist for \(wantCode)/\(wantKey), but none can accept a fill of "
                + "\(giveLeg.amount) without leaving fractional-unit dust")
    }
}

private func legAt(_ object: JSONValue, _ key: String) throws -> Leg {
    let leg = object[key]
    guard leg.isObject, let network = leg["network"].stringValue, let token = leg["token"].stringValue,
        let amount = leg["amount"].stringValue
    else { throw VarnirError.validation("expected a leg object at \"\(key)\"") }
    return Leg(network: network, token: token, amount: amount)
}

/// An amount in smallest units. Refuses anything that is not a plain decimal
/// integer - a float here would round someone's money.
private func parseUnits(_ amount: String, _ what: String) throws -> BigUInt {
    guard let value = BigUInt(amount) else {
        throw VarnirError.validation("\(what) must be a decimal integer string in smallest units, got \"\(amount)\"")
    }
    return value
}

private func units(_ amount: String) -> BigUInt { BigUInt(amount) ?? .zero }

/// minigate answers an error path with `{"status":"fail"}` on a 200, so the
/// status code alone would read that as acceptance.
private func hasStatus(_ body: String, _ status: String) -> Bool {
    (try? JSONValue.parse(body))?["status"] == .string(status)
}

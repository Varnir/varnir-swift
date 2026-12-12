import Activeledger
import Foundation

/// One side of a trade: what moves, on which network, in smallest units.
/// The three fields go into a transaction, and into a signed order, in this
/// order, because that is what the reference emits.
public struct Leg: Equatable, Hashable, Sendable {
    public var network: String
    public var token: String
    public var amount: String

    public init(network: String, token: String, amount: String) {
        self.network = network
        self.token = token
        self.amount = amount
    }

    var object: JSONObject {
        JSONObject(["network": .string(network), "token": .string(token), "amount": .string(amount)])
    }

    func input(stream: String) -> JSONObject {
        JSONObject([
            "$stream": .string(stream), "network": .string(network), "token": .string(token),
            "amount": .string(amount),
        ])
    }
}

/// The terms a held proposal stored, as the confirming transaction restates
/// them. A field the proposal did not carry is OMITTED, never sent empty.
public struct ProposalRequest: Equatable, Sendable {
    public var network: String?
    public var token: String?
    public var amount: String?
    public var to: String?

    public init(network: String? = nil, token: String? = nil, amount: String? = nil, to: String? = nil) {
        self.network = network
        self.token = token
        self.amount = amount
        self.to = to
    }
}

/// A maker's signed order as it rides inside someone else's transaction, in
/// `$o` - writable without the maker signing the transaction, because the
/// contract verifies the maker's own signature over the order instead.
public struct OrderSide: Sendable {
    public let maker: String
    public let order: JSONObject
    public let sig: String

    public init(maker: String, order: JSONObject, sig: String) {
        self.maker = maker
        self.order = order
        self.sig = sig
    }

    var output: JSONObject {
        JSONObject(["$stream": .string(maker), "order": .object(order), "sig": .string(sig)])
    }
}

/// The transaction shapes Varnir signs.
///
/// FIELD ORDER IS THE CONTRACT: the signature is over the exact bytes of the
/// serialised transaction. Three rules a port gets wrong by being reasonable,
/// each learned in an earlier port:
///
/// - `$expire` is appended LAST. In the reference it is assigned onto an
///   already-built object, which in JavaScript appends.
/// - `onboard` and the key-change shapes OMIT `$entry` entirely - absent, not
///   empty.
/// - an unsupplied optional field is ABSENT, never present-and-empty.
///   `{"to":""}` and an omitted `to` are different bytes, and so different
///   payments.
///
/// These build shapes; `JSONObject.canonicalString` serialises them.
public enum Transactions {
    /// The transaction that mints an identity from its first key. Keyed
    /// `"otk"` in `$i`: no identity exists yet to key it by.
    public static func onboard(publicKey: String, keyType: KeyType, contract: String, namespace: String, expire: Int64)
        -> JSONObject
    {
        JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$i": .object(
                JSONObject([
                    "otk": .object(JSONObject(["publicKey": .string(publicKey), "type": .string(keyType.rawValue)]))
                ])),
            "$expire": .integer(expire),
        ])
    }

    /// A withdrawal out to Layer 1. `to: nil` means OMITTED.
    ///
    /// `ref` and `repeat` are the repeat-payment guard's fields, appended
    /// LAST inside `owner`, `repeat` only when true - so a caller that sets
    /// neither signs exactly the bytes it always did.
    public static func send(
        identity: String, network: String, token: String, amount: String, to: String?, ref: String? = nil,
        repeat: Bool = false, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        var owner = JSONObject([
            "$stream": .string(identity), "network": .string(network), "token": .string(token),
            "amount": .string(amount),
        ])
        if let to, !to.isEmpty { owner["to"] = .string(to) }
        if let ref, !ref.isEmpty { owner["ref"] = .string(ref) }
        if `repeat` { owner["repeat"] = .bool(true) }
        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "sign",
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$r": .object(JSONObject()),
            "$expire": .integer(expire),
        ])
    }

    /// An instant, gas-free transfer to another Varnir identity.
    ///
    /// `wallet` (the recipient's wallet stream, written as `$o.to.wallet`
    /// after `$stream`) and `toAddress` (the L1 address this stands in for,
    /// `$i.owner.toAddress` after `amount`) are set only when `send` routed an
    /// address to a Varnir wallet; both are OMITTED otherwise. The contract
    /// checks `wallet` against its on-ledger owner; `toAddress` is display
    /// only.
    public static func transferOnLedger(
        identity: String, toIdentity: String, network: String, token: String, amount: String, wallet: String? = nil,
        toAddress: String? = nil, ref: String? = nil, repeat: Bool = false, contract: String, namespace: String,
        expire: Int64
    ) -> JSONObject {
        var owner = JSONObject([
            "$stream": .string(identity), "network": .string(network), "token": .string(token),
            "amount": .string(amount),
        ])
        if let toAddress, !toAddress.isEmpty { owner["toAddress"] = .string(toAddress) }
        if let ref, !ref.isEmpty { owner["ref"] = .string(ref) }
        if `repeat` { owner["repeat"] = .bool(true) }

        var to = JSONObject(["$stream": .string(toIdentity)])
        if let wallet, !wallet.isEmpty { to["wallet"] = .string(wallet) }

        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "transfer",
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$o": .object(JSONObject(["to": .object(to)])),
            "$expire": .integer(expire),
        ])
    }

    /// Attaches an authority. No `$entry`.
    public static func addKey(
        identity: String, publicKey: String, keyType: KeyType, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        keyChange(
            identity: identity, key: "add",
            value: .object(JSONObject(["public": .string(publicKey), "type": .string(keyType.rawValue)])),
            contract: contract, namespace: namespace, expire: expire)
    }

    /// Detaches an authority. No `$entry`. `publicKey` is the UNTAGGED,
    /// on-wire value the ledger stores.
    public static func removeKey(identity: String, publicKey: String, contract: String, namespace: String, expire: Int64)
        -> JSONObject
    {
        keyChange(
            identity: identity, key: "remove", value: .string(publicKey), contract: contract, namespace: namespace,
            expire: expire)
    }

    /// Sets when a transfer needs a co-signature. No `$entry`. `threshold`
    /// is a decimal string of smallest units, or an object keyed by asset
    /// for a per-asset rule; `"-1"` suspends approval.
    public static func setApprovalThreshold(
        identity: String, threshold: JSONValue, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        keyChange(
            identity: identity, key: "treasury", value: threshold, contract: contract, namespace: namespace,
            expire: expire)
    }

    private static func keyChange(
        identity: String, key: String, value: JSONValue, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        var owner = JSONObject(["$stream": .string(identity)])
        owner[key] = value
        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$expire": .integer(expire),
        ])
    }

    /// Claims a pregenerated L1 wallet. The owner is an INPUT, so the owner's
    /// own signature is what establishes ownership.
    public static func assignOwner(
        identity: String, walletStream: String, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        assignOwner(identity: identity, walletStreams: [walletStream], contract: contract, namespace: namespace, expire: expire)
    }

    /// Claims several pregenerated L1 wallets in ONE transaction: AssignOwner
    /// assigns every `$o` stream. The first keeps the `wallet` label, the
    /// rest are `wallet2`, `wallet3`... in `walletStreams` order. The owner
    /// is an INPUT - AssignOwner's vote() reads `$i.owner` - so the owner's
    /// own signature is what establishes ownership.
    public static func assignOwner(
        identity: String, walletStreams: [String], contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        let outputs = JSONObject(
            walletStreams.enumerated().map { index, stream in
                (index == 0 ? "wallet" : "wallet\(index + 1)", JSONValue.object(JSONObject(["$stream": .string(stream)])))
            })
        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$i": .object(JSONObject(["owner": .object(JSONObject(["$stream": .string(identity), "personal": true]))])),
            "$o": .object(outputs),
            "$expire": .integer(expire),
        ])
    }

    /// Executes a held proposal on the terms the LEDGER stored.
    ///
    /// The proposal is named `{$stream: id}` on `$o.approved` - the slot the
    /// confirm machinery reads. `recipientStream` is the stored recipient of
    /// an on-ledger transfer, named on `$o.to` so the contract loads it for
    /// writing; nil for a withdrawal.
    public static func confirmTransfer(
        identity: String, proposalId: String, request: ProposalRequest, recipientStream: String?, contract: String,
        namespace: String, expire: Int64
    ) -> JSONObject {
        var owner = JSONObject(["$stream": .string(identity)])
        for (key, value) in [("network", request.network), ("token", request.token), ("amount", request.amount), ("to", request.to)] {
            if let value { owner[key] = .string(value) }
        }
        var outputs = JSONObject(["approved": .object(JSONObject(["$stream": .string(proposalId)]))])
        if let recipientStream { outputs["to"] = .object(JSONObject(["$stream": .string(recipientStream)])) }
        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            // Overwritten by the contract from the proposal's own stored entry.
            "$entry": "sign",
            "$i": .object(JSONObject(["owner": .object(owner)])),
            "$o": .object(outputs),
            "$r": .object(JSONObject()),
            "$expire": .integer(expire),
        ])
    }

    /// Retires a held proposal without executing it. Named on `$o.proposal`,
    /// NOT `$o.approved`, so no path can read a void as a confirm; it carries
    /// no amount, network, token or destination.
    public static func voidTransfer(identity: String, proposalId: String, contract: String, namespace: String, expire: Int64)
        -> JSONObject
    {
        JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "void",
            "$i": .object(JSONObject(["owner": .object(JSONObject(["$stream": .string(identity)]))])),
            "$o": .object(JSONObject(["proposal": .object(JSONObject(["$stream": .string(proposalId)]))])),
            "$r": .object(JSONObject()),
            "$expire": .integer(expire),
        ])
    }

    /// The resting order a maker signs off-ledger. NOT a transaction, but
    /// its field order is load-bearing for the same reason: Varnir.Swap
    /// re-serialises it to check the signature and recompute the hash.
    /// `domain` is the replay guard, binding the order to one deployment.
    public static func order(
        maker: String, give: Leg, want: Leg, expireMs: Int64, salt: String, namespace: String, contract: String
    ) -> JSONObject {
        JSONObject([
            "maker": .string(maker),
            "give": .object(give.object),
            "want": .object(want.object),
            "expire": .integer(expireMs),
            "salt": .string(salt),
            "domain": .object(JSONObject(["namespace": .string(namespace), "contract": .string(contract)])),
        ])
    }

    /// A taker filling a maker's resting order. `minReceive` is appended
    /// only when supplied, so an omitted one leaves the bytes unchanged.
    public static func fill(
        taker: String, takerLeg: Leg, minReceive: String?, maker: OrderSide, contract: String, namespace: String,
        expire: Int64
    ) -> JSONObject {
        var input = takerLeg.input(stream: taker)
        if let minReceive { input["minReceive"] = .string(minReceive) }
        return JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "fill",
            "$i": .object(JSONObject(["taker": .object(input)])),
            "$o": .object(JSONObject(["maker": .object(maker.output)])),
            "$expire": .integer(expire),
        ])
    }

    /// Two resting orders settled against each other by a neutral submitter,
    /// which carries NO amount and is neither debited nor credited.
    public static func matchOrders(
        submitter: String, a: OrderSide, b: OrderSide, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "match",
            "$i": .object(JSONObject(["submitter": .object(JSONObject(["$stream": .string(submitter)]))])),
            "$o": .object(JSONObject(["a": .object(a.output), "b": .object(b.output)])),
            "$expire": .integer(expire),
        ])
    }

    /// A maker retiring one of its own resting orders.
    public static func cancelOrder(maker: String, orderHash: String, contract: String, namespace: String, expire: Int64)
        -> JSONObject
    {
        JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "cancel",
            "$i": .object(
                JSONObject(["maker": .object(JSONObject(["$stream": .string(maker), "orderHash": .string(orderHash)]))])),
            "$expire": .integer(expire),
        ])
    }

    /// A direct two-leg swap. BOTH parties are inputs, so both sign it.
    public static func swap(
        maker: String, makerLeg: Leg, taker: String, takerLeg: Leg, contract: String, namespace: String, expire: Int64
    ) -> JSONObject {
        JSONObject([
            "$contract": .string(contract),
            "$namespace": .string(namespace),
            "$entry": "swap",
            "$i": .object(
                JSONObject([
                    "maker": .object(makerLeg.input(stream: maker)), "taker": .object(takerLeg.input(stream: taker)),
                ])),
            "$expire": .integer(expire),
        ])
    }

    /// Wraps a transaction with its signature(s), ready to submit.
    ///
    /// `$sigs` is keyed by the STREAM ID being signed for, never by the `$i`
    /// key - keyed `"owner"` it fails "Input Signature Incorrect". `$sigs`
    /// comes first, matching the recorded envelopes; the signature covers
    /// `$tx` alone, so the order does not change validity.
    public static func envelope(_ tx: JSONObject, sigs: [(key: String, signature: String)]) -> JSONObject {
        var collected = JSONObject()
        for (key, signature) in sigs { collected[key] = .string(signature) }
        return JSONObject(["$sigs": .object(collected), "$tx": .object(tx)])
    }

    /// The onboard envelope, which signs for itself: `$selfsign: true` (the
    /// node verifies against the key inline, not a stored authority) and
    /// `$sigs` keyed by the literal `"otk"`.
    ///
    /// NO VECTOR CAN CATCH THIS: `$selfsign` sits OUTSIDE `$tx`, so
    /// `core.json` never sees it. Transcribed from the reference's
    /// `VarnirClient.onboard` and asserted in the tests on the request this
    /// SDK actually builds.
    public static func onboardEnvelope(_ tx: JSONObject, signature: String) -> JSONObject {
        JSONObject([
            "$selfsign": true,
            "$sigs": .object(JSONObject(["otk": .string(signature)])),
            "$tx": .object(tx),
        ])
    }
}

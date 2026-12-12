import Foundation

// Whether tag-free tenancy fees (`tenantFeeFromIdentity` on Varnir.CryptoTransfer) are on, read from the public ledger
// nodes. Port of the TypeScript SDK's `src/tag-free-switch.ts` (shared vectors `pay-invoice-mb.json` `switchReads`).
//
// The switch is contract data: each node serves `<CryptoTransfer id>:data` to `POST /a/stream`, the switch at
// `data.tenantFeeFromIdentity`; the contract reads it as on only when `enabled` is exactly `true`. Contract data is
// node-local and the ledger decides by majority, so this answers ON only when MORE THAN HALF of the configured nodes each
// serve a document with `enabled == true`. Anything else is OFF: a node that does not answer, times out, answers too
// much, serves no such document, or reads off; no nodes configured; a contract id that is not 64 hex. A node listed
// twice (the same URL) is asked and counted once.
//
// Never throws. Answers are cached per (contract id, node list) for `cacheSeconds`, in memory only; a read no node
// answered is OFF, cached for `failedCacheSeconds` only. `fresh` skips the cached answer and asks the nodes now (a
// signer's last check before signing); it still fails closed and still stores what it read.
public enum TagFreeFeesSwitch {
    /// How long an answer (ON or OFF) is reused before the nodes are asked again.
    public static let cacheSeconds: TimeInterval = 120
    /// How long a read that no node answered (OFF) is reused: short, so a recovered node set is read again soon.
    public static let failedCacheSeconds: TimeInterval = 30
    /// Per-node wait for the switch read; the nodes are asked at once, so this bounds the whole read.
    public static let timeout: TimeInterval = 5

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var answers: [String: (on: Bool, until: TimeInterval)] = [:]
    }

    private static let cache = Cache()

    /// Forgets every cached answer (tests, or a caller that must read afresh).
    public static func clearCache() {
        cache.lock.lock()
        cache.answers.removeAll()
        cache.lock.unlock()
    }

    /// One node's reply: whether it serves the `:data` document with the switch exactly on.
    private static func readsOn(_ reply: [JSONValue]?, _ dataId: String) -> Bool {
        guard let reply, let doc = reply.first(where: { $0.isObject && $0["_id"].stringValue == dataId }) else {
            return false
        }
        let sw = doc["data"]["tenantFeeFromIdentity"]
        return sw.isObject && sw["enabled"] == .bool(true)
    }

    /// True only when more than half of `nodes` serve `<cryptoTransferId>:data` with
    /// `tenantFeeFromIdentity.enabled == true` (see above). Cached; never throws; fails closed (false).
    public static func readFromNodes(
        transport: any Transport, nodes: [String], cryptoTransferId: String, timeout: TimeInterval = timeout,
        now: () -> TimeInterval = { Date().timeIntervalSince1970 }, fresh: Bool = false
    ) async -> Bool {
        // One vote per node: the same URL listed twice is asked once and counted once.
        var unique: [String] = []
        for node in nodes where !unique.contains(node) { unique.append(node) }
        guard TenantTag.isHex64(cryptoTransferId), !unique.isEmpty else { return false }
        let key = "\(cryptoTransferId)|\(unique.joined(separator: ","))"
        if !fresh {
            cache.lock.lock()
            let hit = cache.answers[key]
            cache.lock.unlock()
            if let hit, now() < hit.until { return hit.on }
        }
        let dataId = "\(cryptoTransferId):data"
        guard let body = try? JSONValue.object(JSONObject([("$streams", .array([.string(dataId)]))])).canonicalString else {
            return false
        }
        let replies = await NodeReader.askEach(transport: transport, nodes: unique, body: body, timeout: timeout)
        let on: Bool
        let until: TimeInterval
        if replies.allSatisfy({ $0 == nil }) {
            // No node answered at all: OFF, remembered only briefly.
            on = false
            until = now() + failedCacheSeconds
        } else {
            on = replies.filter { readsOn($0, dataId) }.count * 2 > unique.count
            until = now() + cacheSeconds
        }
        cache.lock.lock()
        cache.answers[key] = (on, until)
        cache.lock.unlock()
        return on
    }
}

extension VarnirClient {
    /// Whether tag-free tenancy fees (`tenantFeeFromIdentity`) are on, as more than half of this client's ledger nodes
    /// serve Varnir.CryptoTransfer's contract data (`TagFreeFeesSwitch.readFromNodes`). Cached a few minutes; never throws;
    /// anything it cannot read is false (OFF), including a client with no `transferContract` or no `ledgerNodes`.
    /// `fresh` asks the nodes now (the last check before signing); it still fails closed. Reads only; signs nothing.
    public func readTagFreeFeesOn(fresh: Bool = false) async -> Bool {
        await TagFreeFeesSwitch.readFromNodes(
            transport: transport, nodes: ledgerNodes, cryptoTransferId: transferContract ?? "", fresh: fresh)
    }
}

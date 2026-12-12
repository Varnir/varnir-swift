import Foundation

// One entry node per shared stream, and direct-to-node submission: the port of
// the TypeScript reference's `entry-node.ts` and `send-to-any-node.ts`.
//
// Measured on a 4-node Activeledger network: when several transactions that
// write the SAME stream enter through DIFFERENT nodes at once, none commits
// (each node locks the stream for its own entry transaction and votes the
// others down), and the stream stays locked for about 70 s. So every writer
// of a tenant's shard sends through the node chosen from the tenant's label,
// the same node on every gateway and minigate.
//
// The choice is rendezvous hashing over the POSITIONS of the configured
// nodes, not their URLs (the gateways name the same node differently), so
// `Options.ledgerNodes` must list the same nodes in the same order as the
// gateways do: node1, node2, node3, node4.

enum EntryNode {
    /// The label every tenant-scoped write is routed by: the tenant id,
    /// lower case.
    static func tenantLabel(_ tenantId: String) -> String { tenantId.lowercased() }

    /// `nodes` in rendezvous order for `streamId`: the first is the stream's
    /// entry node, and each next one is where every gateway goes when the
    /// ones before it are unreachable.
    static func order<T>(_ nodes: [T], for streamId: String) -> [T] {
        var scored: [(node: T, index: Int, score: String)] = []
        for (index, node) in nodes.enumerated() {
            scored.append((node, index, Primitives.sha256Hex("\(streamId)#\(index)")))
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return scored.map { $0.node }
    }

    /// A refusal because the stream was locked by another transaction ("Busy
    /// Locks", status 100, or a peer's IBL01).
    static func isLockRefusal(_ message: String) -> Bool {
        message.contains("Busy Locks") || message.contains("IBL01")
    }

    /// The wait before retry `attempt` (1-based) after a lock refusal:
    /// doubling from `base`, jittered to 50-100%.
    static func lockRetryDelay(attempt: Int, base: TimeInterval, random: Double) -> TimeInterval {
        base * pow(2, Double(attempt - 1)) * (0.5 + random / 2)
    }
}

extension VarnirClient {
    /// Posts one signed envelope to the first of `nodes` that answers, and
    /// reads the ledger's answer.
    ///
    /// A rejection is thrown and NOT retried against the next node: every
    /// node reaches the same consensus, so a contract-level rejection is the
    /// answer, and a value transfer is never re-offered to another node after
    /// an ambiguous failure. Only a node that did not answer (a connect
    /// error, a timeout, a body that is not JSON) moves on; a rejection
    /// after one of those carries `afterTransportFailure`.
    func submitToNodes(_ nodes: [String], _ envelope: String) async throws -> LedgerReceipt {
        var hadTransportFailure = false
        var last = ""
        for node in nodes {
            let request = Request(.post, .gateway, "/").withBody(envelope, contentType: "application/json")
                .withHeader("user-agent", nodeUserAgent).withTimeout(20)
            let body: String
            do {
                let response = try await transport.sendToNode(node, request)
                guard (try? JSONValue.parse(response.body)) != nil else {
                    hadTransportFailure = true
                    last = "\(node) returned unreadable JSON (status \(response.status))"
                    continue
                }
                body = response.body
            } catch {
                hadTransportFailure = true
                last = "\(node): \(error)"
                continue
            }
            return try readLedgerResponse(body, hadTransportFailure: hadTransportFailure)
        }
        throw VarnirError.unreachable(
            "none of the \(nodes.count) chain nodes answered (\(last)) - this is a transport failure, NOT an answer, "
                + "and a write may or may not have landed")
    }

    /// `submitToNodes`, entering at the node chosen by `label` and retrying
    /// the one rejection that is only contention.
    ///
    /// A lock refusal is retried: the IDENTICAL signed bytes are sent again
    /// after a jittered wait, at most four sends in all, then the refusal is
    /// thrown as it is. Resending is safe: a refused transaction did not
    /// commit, and the ledger dedupes a resend of one that did by umid
    /// ("Transaction Exists"). On a resend, "Transaction Exists" means an
    /// earlier send is on the ledger and may have committed after all - never
    /// a clean refusal to edit and send again - so it is marked an unknown
    /// outcome. A refusal after a transport failure is never retried.
    func submitAtEntryNode(_ nodes: [String], label: String, envelope: String) async throws -> LedgerReceipt {
        let ordered = EntryNode.order(nodes, for: EntryNode.tenantLabel(label))
        let attempts = 4
        var attempt = 1
        while true {
            do {
                return try await submitToNodes(ordered, envelope)
            } catch var error as VarnirError {
                if attempt > 1, error.message.contains("Transaction Exists"), error.code != .nodeUnreachable {
                    error.afterTransportFailure = true
                    throw error
                }
                let retry =
                    error.code != .nodeUnreachable && !error.afterTransportFailure
                    && EntryNode.isLockRefusal(error.message) && attempt < attempts
                guard retry else { throw error }
                let wait = EntryNode.lockRetryDelay(
                    attempt: attempt, base: ledgerLockRetryDelay, random: Double.random(in: 0..<1))
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                attempt += 1
            }
        }
    }
}

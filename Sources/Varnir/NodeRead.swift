import Foundation

// Stream reads straight from the public ledger nodes, with no gateway,
// accepted only when enough nodes agree. The port of the TypeScript
// reference's `node-read.ts`; the spec is
// the tenant-tag and node-reads port spec and the golden cases are
// `tenant-tag.json` (`nodeReads`).
//
// The request: every node serves `POST /a/stream` with `{"$streams": [id,
// ...]}` (`GET /a/stream/<id>` is 403). The reply is a JSON array in no
// promised order: the state document (`_id` = the id, `_rev`, the contract's
// fields), the `:stream` meta (`_id` = `<id>:stream`, `umid` = the last
// transaction that wrote the stream), or `{"_id": id, "locked": true}` (no
// `_rev`) for a stream a transaction is writing right now. An id the node
// does not hold has no element. Any `:volatile` id makes the whole request
// 403, so such ids are refused here before anything is sent.
//
// The rule: each id is read WITH its `<id>:stream` meta on every node at
// once. A node's answer for an id is its STATE: the state `_rev`, the meta
// `umid` and the state document itself, as canonical JSON (keys sorted).
// Two answers agree only when all three are equal. "Not held" is an answer
// too. The read succeeds when the largest group of agreeing nodes has at
// least `quorum` members and is strictly larger than every other group. A
// node that times out, refuses, sends something that is not an array, or
// reports the stream locked gives NO answer and is counted for neither side.
// That is STRICT mode (quorum >= 2). The default, quorum 1, asks the nodes one
// at a time in the configured order and believes the first usable answer for
// each id (the ledger re-checks everything a tagged transfer depends on, so a
// wrong read costs a refusal, never funds).

/// Default node-read mode: 1 = read from one node, falling back down the list
/// only when a node gives no usable answer. 2 or more = strict: that many
/// nodes must return the same state.
public let defaultNodeReadQuorum = 1
/// Default per-node wait for a `POST /a/stream` answer.
public let defaultNodeReadTimeout: TimeInterval = 10

/// The `User-Agent` the SDK sends to ledger nodes. They sit behind
/// Cloudflare, which refuses a client with a library's default agent (403,
/// `error code: 1010`), so a normal, named one is always set.
let nodeUserAgent = "varnir-swift/1.0 (+https://varnir.site)"

/// One id's outcome. `doc` is the agreed state document, or nil when the
/// quorum agrees the stream does not exist.
public enum NodeReadResult: Equatable, Sendable {
    case agreed(doc: JSONValue?)
    /// `reason` says what each node answered, for the caller's message.
    case failed(reason: String)

    public var isAgreed: Bool {
        if case .agreed = self { return true }
        return false
    }
}

/// Deepest level the key may hold: the key array `[_rev, umid, state]` is
/// level 0, the state document level 1, and so on (the TypeScript reference's
/// `canonicalAt(value, depth)` throws when `depth > 512`). A scalar or an empty
/// container AT level 512 is accepted; one level deeper is not.
let nodeReadMaxLevel = 512
/// The reply parser counts containers from the reply root, one deeper than the
/// key levels (the reply array is parser depth 1, the state document level 1 =
/// depth 2), and must still be able to read a container at level 513 so that
/// it silences only its own id. Anything deeper refuses the whole reply.
let nodeReadParseDepth = nodeReadMaxLevel + 2
/// A reply body longer than this is no answer (spec rule 2).
let nodeReadMaxBodyBytes = 8 * 1024 * 1024
/// Parsed-size budget: values (scalars, containers, object keys) one reply may hold.
let nodeReadMaxValues = 1_000_000

/// JSON with object keys sorted (by UTF-16 code unit, as JavaScript's
/// `Array.prototype.sort` does) at every level: the same document gives the
/// same string on every node. The scalars are written as `JSON.stringify`
/// writes them. THROWS for what cannot be written faithfully (deeper than
/// level 512, a number JSON cannot carry): never a substitute such as `null`,
/// which would let a hostile node agree with an honest `null`.
func nodeReadCanonicalJson(_ value: JSONValue) throws -> String {
    try nodeReadCanonicalJson(value, level: 0)
}

private func nodeReadCanonicalJson(_ value: JSONValue, level: Int) throws -> String {
    if level > nodeReadMaxLevel { throw VarnirError.validation("nested more than \(nodeReadMaxLevel) levels deep") }
    switch value {
    case .array(let items):
        return "[" + (try items.map { try nodeReadCanonicalJson($0, level: level + 1) }).joined(separator: ",") + "]"
    case .object(let members):
        let sorted = members.sorted { $0.0.utf16.lexicographicallyPrecedes($1.0.utf16) }
        let body = try sorted.map { key, member in
            try JSONValue.string(key).canonicalString + ":" + nodeReadCanonicalJson(member, level: level + 1)
        }
        return "{" + body.joined(separator: ",") + "}"
    default:
        return try value.canonicalString
    }
}

private enum NodeReply {
    case docs([JSONValue])
    case none(String)
}

private enum NodeAnswer {
    case state(node: Int, key: String, label: String, doc: JSONValue?)
    case none(node: Int, why: String)
}

extension JSONValue {
    /// Whether this object has `key` at all (a present `null` counts).
    fileprivate func has(_ key: String) -> Bool {
        if case .object(let members) = self { return members.contains { $0.0 == key } }
        return false
    }
}

/// Delivers the first value offered to one waiting continuation; later
/// offers (a reply that lands after the deadline) are ignored.
private final class OneShot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var done = false

    func install(_ c: CheckedContinuation<T, Never>) {
        lock.lock()
        if let early {
            lock.unlock()
            c.resume(returning: early)
        } else {
            continuation = c
            lock.unlock()
        }
    }

    func finish(_ value: T) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        if let c = continuation {
            continuation = nil
            lock.unlock()
            c.resume(returning: value)
        } else {
            early = value
            lock.unlock()
        }
    }
}

/// Stream reads straight from the public ledger nodes, with no gateway: the
/// reference's exported `readStreamsFromNodes`.
public enum NodeReader {
    /// Reads `ids` (bare stream ids, no `:` suffix) from every node at once
    /// and returns, per id, the state at least `quorum` nodes agree on.
    /// Never throws for a node failure: a read that cannot reach a quorum
    /// comes back `.failed`. Throws only for a bad id or a bad quorum. The
    /// transport must implement `sendToNode` (`HTTPTransport` does).
    public static func read(
        transport: any Transport, nodes: [String], ids: [String], quorum: Int = defaultNodeReadQuorum,
        timeout: TimeInterval = defaultNodeReadTimeout
    ) async throws -> [String: NodeReadResult] {
        guard quorum >= 1 else {
            throw VarnirError.validation(
                "nodeReadQuorum must be a whole number of at least 1 (1 = one node, 2 or more = that many nodes must agree); got \(quorum)"
            )
        }
        for id in ids where id.isEmpty || id.contains(":") {
            throw VarnirError.validation("a node read takes bare stream ids (no ':' suffix); got '\(id)'")
        }
        func bodyFor(_ want: [String]) throws -> String {
            let streams = want.flatMap { [JSONValue.string($0), JSONValue.string("\($0):stream")] }
            return try JSONValue.object(JSONObject(["$streams": .array(streams)])).canonicalString
        }

        if quorum == 1 {
            var results: [String: NodeReadResult] = [:]
            var seen: [String: [String]] = Dictionary(ids.map { ($0, []) }, uniquingKeysWith: { first, _ in first })
            var pending = ids
            for (index, node) in nodes.enumerated() where !pending.isEmpty {
                let reply = await ask(transport, node, try bodyFor(pending), timeout)
                for id in pending {
                    switch answer(node: index, reply: reply, id: id) {
                    case .state(_, _, _, let doc): results[id] = .agreed(doc: doc)
                    case .none(_, let why): seen[id, default: []].append("node \(index + 1): \(why)")
                    }
                }
                pending = pending.filter { results[$0] == nil }
            }
            for id in pending {
                results[id] = .failed(
                    reason:
                        "none of the \(nodes.count) ledger nodes gave a usable answer (\(seen[id, default: []].joined(separator: "; ")))"
                )
            }
            return results
        }

        let body = try bodyFor(ids)

        var replies = [NodeReply](repeating: .none("no reply"), count: nodes.count)
        await withTaskGroup(of: (Int, NodeReply).self) { group in
            for (index, node) in nodes.enumerated() {
                group.addTask { (index, await ask(transport, node, body, timeout)) }
            }
            for await (index, reply) in group { replies[index] = reply }
        }

        var results: [String: NodeReadResult] = [:]
        for id in ids {
            let answers = replies.enumerated().map { answer(node: $0.offset, reply: $0.element, id: id) }
            var order: [String] = []
            var groups: [String: [(label: String, doc: JSONValue?)]] = [:]
            for case .state(_, let key, let label, let doc) in answers {
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append((label, doc))
            }
            // Stable by first appearance, so the result never depends on
            // dictionary order when two groups tie for second.
            let sorted = order.map { groups[$0]! }.enumerated().sorted {
                $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset
            }.map(\.element)
            if let best = sorted.first, best.count >= quorum, (sorted.count > 1 ? sorted[1].count : 0) < best.count {
                results[id] = .agreed(doc: best[0].doc)
                continue
            }
            let seen = answers.map { a -> String in
                switch a {
                case .state(let node, _, let label, _): return "node \(node + 1): \(label)"
                case .none(let node, let why): return "node \(node + 1): \(why)"
                }
            }.joined(separator: "; ")
            results[id] = .failed(
                reason: "\(quorum) of \(nodes.count) ledger nodes must return the same state, and they did not (\(seen))")
        }
        return results
    }

    /// Each node's reply array to one raw `POST /a/stream` `body`, every node asked at once with the same deadline and
    /// caps as a read; nil for a node that gave no answer. In `nodes` order. For a caller that judges the replies itself
    /// (the tag-free switch read); never throws.
    static func askEach(transport: any Transport, nodes: [String], body: String, timeout: TimeInterval) async -> [[JSONValue]?] {
        var replies = [[JSONValue]?](repeating: nil, count: nodes.count)
        await withTaskGroup(of: (Int, NodeReply).self) { group in
            for (index, node) in nodes.enumerated() {
                group.addTask { (index, await ask(transport, node, body, timeout)) }
            }
            for await (index, reply) in group {
                if case .docs(let items) = reply { replies[index] = items }
            }
        }
        return replies
    }

    /// One node's reply array, or a short reason it gave none. The deadline
    /// is TOTAL and is enforced here, not trusted to the `Transport`: the
    /// request runs in its own unstructured task and the first of {reply,
    /// timer} resumes the caller. A transport that ignores cancellation, or
    /// blocks a thread, cannot hold the read past the deadline; its late
    /// answer is dropped. The timer is a dispatch timer, so it does not need
    /// a free thread in the cooperative pool.
    private static func ask(_ transport: any Transport, _ node: String, _ body: String, _ timeout: TimeInterval) async
        -> NodeReply
    {
        let ms = Int((timeout * 1000).rounded())
        let gate = OneShot<NodeReply>()
        // Kept, so that the deadline can CANCEL it: a transport that honours
        // cancellation (AsyncHTTPClient, URLSession bytes) then closes the
        // socket, and an endless or trickling body cannot pile up work across
        // repeated reads (spec rule 2).
        let work = Task.detached { gate.finish(await fetch(transport, node, body, timeout)) }
        let timer = DispatchWorkItem {
            gate.finish(.none("timed out after \(ms) ms"))
            work.cancel()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(max(ms, 0)), execute: timer)
        let reply = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<NodeReply, Never>) in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(.none("cancelled"))
            work.cancel()
            timer.cancel()
        }
        timer.cancel()
        work.cancel()
        return reply
    }

    /// The request and every step of reading its answer; any error is "no answer".
    private static func fetch(_ transport: any Transport, _ node: String, _ body: String, _ timeout: TimeInterval) async
        -> NodeReply
    {
        do {
            let request = Request(.post, .gateway, "/a/stream")
                .withBody(body, contentType: "application/json")
                .withHeader("accept", "application/json")
                .withHeader("user-agent", nodeUserAgent)
                .withTimeout(timeout)
            let response = try await transport.sendToNode(node, request)
            guard response.isSuccess else { return .none("HTTP \(response.status)") }
            guard response.body.utf8.count <= nodeReadMaxBodyBytes else {
                return .none("the reply was longer than \(nodeReadMaxBodyBytes) bytes")
            }
            // The whole text must be JSON (a parse failure silences the node
            // for every id); a bad VALUE is per-id and is judged in `answer`.
            let parsed: JSONValue
            do {
                parsed = try JSONValue.parse(
                    response.body, maxDepth: nodeReadParseDepth, keepLoneSurrogates: true,
                    maxValues: nodeReadMaxValues)
            } catch let error as VarnirError where error.description.contains(JSONParser.budgetMessage) {
                return .none("reply holds more than \(nodeReadMaxValues) values")
            } catch {
                return .none("unreachable (the reply was not JSON, or nested too deeply)")
            }
            guard case .array(let items) = parsed else { return .none("not an array") }
            return .docs(items)
        } catch {
            return .none("unreachable (\(error))")
        }
    }

    /// What one node's reply says about one id.
    private static func answer(node: Int, reply: NodeReply, id: String) -> NodeAnswer {
        guard case .docs(let items) = reply else {
            if case .none(let why) = reply { return .none(node: node, why: why) }
            return .none(node: node, why: "no reply")
        }
        let docs = items.filter { $0.isObject }
        let state = docs.first { $0["_id"].stringValue == id }
        let meta = docs.first { $0["_id"].stringValue == "\(id):stream" }
        func locked(_ doc: JSONValue?) -> Bool {
            guard let doc else { return false }
            return doc["locked"] == .bool(true) && !doc.has("_rev")
        }
        if locked(state) || locked(meta) { return .none(node: node, why: "locked") }
        guard let state else { return .state(node: node, key: "absent", label: "not found", doc: nil) }
        guard let rev = state["_rev"].stringValue else { return .none(node: node, why: "no _rev") }
        let umid = meta?["umid"].stringValue
        // Per-answer exception safety (rule 1): anything that cannot be written
        // faithfully (too deep, a number JSON cannot carry) is no answer.
        let key: String
        do {
            key = try nodeReadCanonicalJson(.array([.string(rev), umid.map { .string($0) } ?? .null, state]))
        } catch {
            return .none(node: node, why: "unreadable state (\(error))")
        }
        return .state(node: node, key: key, label: "_rev \(rev) umid \(umid ?? "none")", doc: state)
    }
}

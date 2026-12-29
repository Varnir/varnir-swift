import Foundation
import XCTest

@testable import Varnir

/// Node failover and read-after-write, each pinned to vectors generated from
/// the TypeScript reference.
final class ConformanceTests: XCTestCase {
    /// `HTTPTransport.submit` must reach the same outcome as the reference's
    /// `sendToAnyNode` for a scripted sequence of node answers - over real
    /// sockets. A "transport" answer is a closed port (a genuine connection
    /// refusal); "unreadable" serves non-JSON at 502; "body" serves the given
    /// JSON at the given status. A non-2xx status with a parseable rejection
    /// is an ANSWER: offering the same rejected bytes to another node is the
    /// replay-crash hazard `afterTransportFailure` exists to warn about.
    func testFailoverMatchesTypeScript() async throws {
        let cases = try XCTUnwrap(try vectors("failover.json")["cases"].arrayValue)
        XCTAssertFalse(cases.isEmpty, "no cases loaded")
        for c in cases {
            let name = c["name"].stringValue!
            let answers = try XCTUnwrap(c["answers"].arrayValue)
            var servers: [OneShotServer] = []
            var nodes: [String] = []
            for answer in answers {
                switch answer["kind"].stringValue {
                case "transport":
                    nodes.append(OneShotServer.closedPort())
                case "unreadable":
                    let server = OneShotServer(status: 502, body: answer["text"].stringValue ?? "<html>502</html>")
                    servers.append(server)
                    nodes.append(server.url)
                default:
                    let server = OneShotServer(
                        status: Int(answer["status"].intValue ?? 200), body: try answer["body"].canonicalString)
                    servers.append(server)
                    nodes.append(server.url)
                }
            }
            let transport = HTTPTransport(gateways: nodes, timeout: 5)
            let expected = c["expected"]
            let outcome: Result<(body: String, hadTransportFailure: Bool), Error>
            do {
                outcome = .success(try await transport.submit("{}"))
            } catch {
                outcome = .failure(error)
            }

            // Exactly as many node requests as the reference: a rejection
            // stops the walk, so its bytes are never replayed.
            let calls = Int(expected["calls"].intValue!)
            let wantHits = answers.prefix(calls).filter { $0["kind"].stringValue != "transport" }.count
            // Give a server that was reached a moment to record it.
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(servers.map(\.hits).reduce(0, +), wantHits, "\(name): node calls")

            switch expected["outcome"].stringValue {
            case "committed":
                guard case .success(let (body, _)) = outcome else {
                    XCTFail("\(name): expected a commit, got \(outcome)")
                    continue
                }
                XCTAssertEqual(try readLedgerResponse(body, hadTransportFailure: false).umid, expected["umid"].stringValue ?? "", name)
            case "rejection":
                guard case .success(let (body, hadFailure)) = outcome else {
                    XCTFail("\(name): expected a rejection body, got \(outcome)")
                    continue
                }
                do {
                    _ = try readLedgerResponse(body, hadTransportFailure: hadFailure)
                    XCTFail("\(name): expected a rejection")
                } catch let error as VarnirError {
                    XCTAssertEqual(error.code.rawValue, expected["code"].stringValue, "\(name) code")
                    XCTAssertEqual(error.afterTransportFailure, expected["afterTransportFailure"].boolValue, "\(name) afterTransportFailure")
                    XCTAssertEqual(error.priorUmid, expected["priorUmid"].stringValue, "\(name) priorUmid")
                    XCTAssertEqual(error.umid, expected["umid"].stringValue, "\(name) umid")
                    if expected.objectValue?["errors"] != nil {
                        // null: the node gave no error, so the message is this SDK's own.
                        let errors = expected["errors"].arrayValue?.compactMap(\.stringValue)
                        XCTAssertEqual(error.errors, errors ?? [error.message], "\(name) errors")
                        XCTAssertEqual(error.message, expected["message"].stringValue ?? error.message, "\(name) message")
                    }
                }
            default:
                guard case .failure(let error as VarnirError) = outcome else {
                    XCTFail("\(name): expected NODE_UNREACHABLE, got \(outcome)")
                    continue
                }
                XCTAssertEqual(error.code.rawValue, expected["code"].stringValue, "\(name) code")
                XCTAssertEqual(error.retryable, expected["retryable"].boolValue, "\(name) retryable")
            }
        }
    }

    /// After a lost reply, "already filled" can be about our own fill: a fill
    /// of the next order would pay twice.
    func testMarketOrderMatchesTypeScript() async throws {
        let cases = try XCTUnwrap(try vectors("failover.json")["marketOrders"].arrayValue)
        XCTAssertFalse(cases.isEmpty, "no cases loaded")
        for c in cases {
            let name = c["name"].stringValue!
            let expected = c["expected"]
            let script = MarketScript(book: try c["book"].canonicalString, answers: c["answers"].arrayValue ?? [])
            let gateways = (0..<4).map { "http://node\($0).test" }
            var options = VarnirClient.Options(identity: RequestVectorTests.identity, privateKey: RequestVectorTests.privateKey)
            options.gateways = gateways
            options.swapContract = RequestVectorTests.swap
            options.transport = HTTPTransport(
                gateways: gateways, apiBaseURL: nil, timeout: 5, session: nil,
                exchange: { _, request in try script.exchange(request) })
            let client = try VarnirClient(options)
            let give = OrderLeg(chain: c["give"]["chain"].stringValue!, amount: c["give"]["amount"].stringValue!)
            do {
                let result = try await client.marketOrder(give: give, wantNetwork: c["wantNetwork"].stringValue!)
                XCTAssertEqual(expected["outcome"].stringValue, "committed", "\(name): filled \(result.fills)")
                XCTAssertEqual(result.fills.map(\.umid), [expected["umid"].stringValue], name)
                XCTAssertEqual(result.fills.map(\.orderHash), [expected["orderHash"].stringValue], name)
            } catch let error as VarnirError {
                XCTAssertNotEqual(expected["outcome"].stringValue, "committed", "\(name): \(error)")
                XCTAssertEqual(error.code.rawValue, expected["code"].stringValue, name)
                if expected["outcome"].stringValue == "rejection" {
                    XCTAssertEqual(error.afterTransportFailure, expected["afterTransportFailure"].boolValue, name)
                    XCTAssertEqual(error.message, expected["message"].stringValue, name)
                } else {
                    XCTAssertEqual(error.retryable, expected["retryable"].boolValue, "\(name) retryable")
                }
            }
            XCTAssertEqual(script.calls, Int(expected["calls"].intValue!), "\(name): node calls")
        }
    }

    /// Reading back the streams a committed transaction created, through
    /// lagging and failing gateways. A lagging node answers "Stream not
    /// found" for a stream that exists: a proposal behind that must still be
    /// reported, and a stream that never appears must be OUTCOME_UNKNOWN
    /// carrying the committed umid - never NOT_FOUND, which reads as "nothing
    /// happened" and invites a resend.
    func testReadbackMatchesTypeScript() async throws {
        let cases = try XCTUnwrap(try vectors("readback.json")["cases"].arrayValue)
        XCTAssertFalse(cases.isEmpty, "no cases loaded")
        for c in cases {
            let name = c["name"].stringValue!
            let stub = GatewayWalk(
                gateways: Int(c["gateways"].intValue!), umid: c["umid"].stringValue!,
                created: (c["created"].arrayValue ?? []).compactMap(\.stringValue),
                queues: (c["answers"].objectValue?.entries ?? []).reduce(into: [:]) { $0[$1.key] = $1.value.arrayValue ?? [] })
            let key = try Keys.generateKey()
            var options = VarnirClient.Options(identity: try Keys.computeIdentity(key.publicKey), privateKey: key.privateKey)
            options.gateways = ["http://g.invalid"]
            options.transferContract = "088067b4445fe980865ae3c7fcf20564580abe0ca3f08bf123719c4a75611d1f"
            options.transport = stub
            let client = try VarnirClient(options)
            client.createdStreamRetryDelays = Array(repeating: 0, count: 5)

            let expected = c["expected"]
            do {
                let result = try await client.transferOnLedger(
                    chain: "niles", toIdentity: String(repeating: "f", count: 64), amount: "1.5")
                XCTAssertNotEqual(expected["outcome"].stringValue, "OUTCOME_UNKNOWN", "\(name): an unknown outcome read as a transfer")
                XCTAssertEqual(result.proposal?.id, expected["proposalId"].stringValue, name)
                XCTAssertEqual(expected["outcome"].stringValue == "held", expected["proposalId"].isString, name)
            } catch let error as VarnirError {
                XCTAssertEqual(expected["outcome"].stringValue, "OUTCOME_UNKNOWN", "\(name): \(error)")
                XCTAssertEqual(error.code, .outcomeUnknown, name)
                XCTAssertEqual(error.committedUmid, expected["committedUmid"].stringValue, name)
                XCTAssertFalse(error.retryable, name)
            }

            let reads = stub.readGateways
            for (id, want) in expected["reads"].objectValue?.entries ?? [] {
                XCTAssertEqual(Int64(reads[id]?.count ?? 0), want.intValue, "\(name): reads of \(id)")
            }
            for (id, want) in expected["readGateways"].objectValue?.entries ?? [] {
                XCTAssertEqual(reads[id] ?? [], (want.arrayValue ?? []).compactMap { $0.intValue.map(Int.init) }, "\(name): gateways of \(id)")
            }
            XCTAssertEqual(stub.sent, 1, "\(name): exactly one transaction")
        }
    }

    /// Varnir's gateways write their status line with no reason phrase
    /// (`HTTP/1.1 200`). Linux's URLSession refuses that as "Failed writing
    /// header", which read as every node being unreachable. A GET and a POST
    /// must both get through, over a real socket.
    func testAStatusLineWithNoReasonPhraseIsAnAnswer() async throws {
        let body = #"{"$umid":"U","$summary":{"commit":1}}"#
        let posted = OneShotServer(status: 200, body: body, reason: nil)
        let (answer, hadFailure) = try await HTTPTransport(gateways: [posted.url], timeout: 5)
            .submit("{\"$tx\":\"" + String(repeating: "x", count: 4000) + "\"}")
        XCTAssertEqual(answer, body)
        XCTAssertFalse(hadFailure)

        let read = OneShotServer(status: 200, body: #"{"exists":true}"#, reason: nil)
        let response = try await HTTPTransport(gateways: [read.url], timeout: 5).send(Request.get(.gateway, "/x"))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.body, #"{"exists":true}"#)
    }
}

/// Walks a case's gateways the way `HTTPTransport.send` does: a "transport"
/// answer is that host failing and the next one is asked; every host failing
/// is NODE_UNREACHABLE.
final class GatewayWalk: Transport, @unchecked Sendable {
    let gateways: Int
    let umid: String
    let created: [String]
    private let lock = NSLock()
    private var queues: [String: [JSONValue]]
    private var reads: [String: [Int]] = [:]
    private var sentCount = 0

    init(gateways: Int, umid: String, created: [String], queues: [String: [JSONValue]]) {
        self.gateways = gateways
        self.umid = umid
        self.created = created
        self.queues = queues
    }

    var readGateways: [String: [Int]] {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    var sent: Int {
        lock.lock()
        defer { lock.unlock() }
        return sentCount
    }

    func send(_ request: Request) async throws -> Response { try answer(request) }

    private func answer(_ request: Request) throws -> Response {
        lock.lock()
        defer { lock.unlock() }
        if request.verb == .post, request.body?.contains("$tx") == true {
            sentCount += 1
            let streams = created.map { #"{"id":"\#($0)"}"# }.joined(separator: ",")
            return ok(#"{"$umid":"\#(umid)","$summary":{"commit":1},"$streams":{"new":[\#(streams)]}}"#)
        }
        if request.base == .gateway, request.path.hasPrefix("/console/stream/") {
            let id = String(request.path.dropFirst("/console/stream/".count))
            for gateway in 0..<gateways {
                reads[id, default: []].append(gateway)
                var queue = queues[id] ?? []
                let answer: JSONValue
                switch queue.count {
                case 0: answer = ["kind": "notFound"]
                case 1: answer = queue[0]
                default: answer = queue.removeFirst()
                }
                queues[id] = queue
                switch answer["kind"].stringValue {
                case "transport": continue
                case "doc": return ok(try answer["body"].canonicalString)
                default: return ok(#"{"error":"Stream not found"}"#)
                }
            }
            throw VarnirError.unreachable("every gateway failed (simulated)")
        }
        return ok(#"{"tokens":{}}"#)
    }
}

/// Answers a read with the order book, and each submission with the next
/// scripted answer.
private final class MarketScript: @unchecked Sendable {
    private let lock = NSLock()
    private let book: String
    private let answers: [JSONValue]
    private var next = 0

    init(book: String, answers: [JSONValue]) {
        self.book = book
        self.answers = answers
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return next
    }

    func exchange(_ request: Request) throws -> Response {
        if request.verb == .get { return ok(book) }
        lock.lock()
        defer { lock.unlock() }
        let answer = answers[next]
        next += 1
        if answer["kind"].stringValue == "transport" { throw VarnirError.unreachable("connection closed (simulated)") }
        return ok(try answer["body"].canonicalString)
    }
}

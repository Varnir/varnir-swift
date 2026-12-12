import Foundation
import XCTest

@testable import Varnir

/// A hostile or hung node must give NO answer, quickly, and never take the
/// process down.
final class NodeReadHardeningTests: XCTestCase {
    private let honest = #"[{"_id":"ab","_rev":"1-x","v":1},{"_id":"ab:stream","umid":"u1"}]"#

    func testAReadReturnsAtTheDeadlineEvenWhenATransportIgnoresCancellation() async throws {
        // Node 3 blocks its thread in a plain sleep: no cancellation point.
        let transport = NodeFakeTransport { node, _ in
            if node.contains("node3") {
                usleep(3_000_000)  // blocking on purpose: no cancellation point
            }
            return ok(self.honest)
        }
        let nodes = (1...3).map { "http://node\($0).test" }
        let start = Date()
        let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.0, "the read must end near the 0.2 s deadline, not wait for the stuck node")
        XCTAssertTrue(try XCTUnwrap(results["ab"]).isAgreed, "the two honest nodes still reach the quorum")
    }

    func testAllNodesHungReturnsFailedAtTheDeadline() async throws {
        let transport = NodeFakeTransport { _, _ in
            usleep(3_000_000)  // blocking on purpose: no cancellation point
            return ok("[]")
        }
        let start = Date()
        let results = try await NodeReader.read(
            transport: transport, nodes: ["http://node1.test", "http://node2.test"], ids: ["ab"], quorum: 2, timeout: 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertFalse(try XCTUnwrap(results["ab"]).isAgreed)
    }

    func testTheParserRefusesNestingBeyondTheLimit() throws {
        XCTAssertThrowsError(try JSONValue.parse(String(repeating: "[", count: 100_000)))
        XCTAssertThrowsError(try JSONValue.parse(String(repeating: #"{"a":"#, count: 100_000)))
        let ok = String(repeating: "[", count: 512) + String(repeating: "]", count: 512)
        XCTAssertNoThrow(try JSONValue.parse(ok))
        let tooDeep = String(repeating: "[", count: 513) + String(repeating: "]", count: 513)
        XCTAssertThrowsError(try JSONValue.parse(tooDeep))
    }

    func testOneHostileNodeAmongHonestOnesGivesNoAnswerAndTheReadCompletes() async throws {
        for hostile in [String(repeating: "[", count: 100_000), String(repeating: #"{"a":"#, count: 100_000)] {
            let transport = NodeFakeTransport { node, _ in ok(node.contains("node3") ? hostile : self.honest) }
            let nodes = (1...3).map { "http://node\($0).test" }
            let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: 5)
            XCTAssertTrue(try XCTUnwrap(results["ab"]).isAgreed)
        }
    }

    // MARK: Strict parsing (spec rules 6 and 7)

    func testTheParserRefusesWhatJSONParseRefuses() {
        for bad in ["+1", ".5", "1.", "01", "-01", "NaN", "Infinity", "-Infinity", "1e", "1e+", "-", "1.e5", "[1,]", "tru"] {
            XCTAssertThrowsError(try JSONValue.parse(bad), bad)
            XCTAssertThrowsError(try JSONValue.parse("[\(bad)]"), bad)
        }
        XCTAssertThrowsError(try JSONValue.parse("\"a\nb\""), "a raw control character in a string")
        for good in ["0", "-0", "1e0", "1.5E+2", "0.1", "-12.5e-3", "[1, 2.0]"] {
            XCTAssertNoThrow(try JSONValue.parse(good), good)
        }
    }

    func testANonJSONLiteralSilencesTheWholeReplyForEveryId() async throws {
        // All three nodes send the same text. A lenient parser would read it,
        // agree, and answer; a strict one gives no answer for ANY id.
        let ids = ["ab", "cd"]
        for literal in ["+1", ".5", "1.", "01", "NaN", "Infinity", "-Infinity"] {
            let text =
                #"[{"_id":"ab","_rev":"1-x","n":1},{"_id":"ab:stream","umid":"u"},"#
                + #"{"_id":"cd","_rev":"1-x","n":\#(literal)},{"_id":"cd:stream","umid":"u"}]"#
            let transport = NodeFakeTransport { _, _ in ok(text) }
            let nodes = (1...3).map { "http://node\($0).test" }
            let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ids, quorum: 2, timeout: 5)
            for id in ids { XCTAssertFalse(try XCTUnwrap(results[id]).isAgreed, "\(literal) / \(id)") }
        }
    }

    func testTheReturnedDocIsTheAgreedDoubleNotTheFirstNodesExactNumber() async throws {
        @Sendable func reply(_ n: String) -> String {
            #"[{"_id":"ab","_rev":"1-x","n":\#(n)},{"_id":"ab:stream","umid":"u"}]"#
        }
        let transport = NodeFakeTransport { node, _ in
            ok(reply(node.contains("node1") ? "9007199254740993" : "9007199254740992"))
        }
        let nodes = (1...3).map { "http://node\($0).test" }
        let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: 5)
        guard case .agreed(let doc?) = try XCTUnwrap(results["ab"]) else { return XCTFail("expected agreement") }
        XCTAssertEqual(try doc["n"].canonicalString, "9007199254740992")
        XCTAssertNotEqual(try doc["n"].canonicalString, "9007199254740993")
    }

    func testADuplicateKeyKeepsItsFirstPositionAndLastValue() throws {
        let parsed = try JSONValue.parse(#"{"a":1,"b":2,"a":3}"#)
        XCTAssertEqual(try parsed.canonicalString, #"{"a":3,"b":2}"#)
    }

    // MARK: Depth numbering (spec rule 3)

    private func nested(_ levels: Int, _ leaf: JSONValue) -> JSONValue {
        var value = leaf
        for _ in 0..<levels { value = .array([value]) }
        return value
    }

    func testTheCanonicalFormThrowsPastLevel512AndNeverSubstitutesNull() throws {
        // `nested(k, leaf)`: the leaf sits at level k.
        XCTAssertNoThrow(try nodeReadCanonicalJson(nested(512, .string("x"))))
        XCTAssertNoThrow(try nodeReadCanonicalJson(nested(512, .array([]))))
        XCTAssertThrowsError(try nodeReadCanonicalJson(nested(513, .string("x"))))
        XCTAssertThrowsError(try nodeReadCanonicalJson(nested(513, .array([]))))
        XCTAssertThrowsError(try nodeReadCanonicalJson(.number(.infinity)), "must not be written as null")
        XCTAssertThrowsError(try nodeReadCanonicalJson(.number(.nan)))
    }

    func testDeepStateSilencesOnlyItsOwnIdAtTheBoundary() async throws {
        // A state document is level 1, so `d` is level 2 and a scalar at level
        // L sits inside L-2 arrays under `d`.
        func text(_ id: String, scalarLevel: Int) -> String {
            let deep = String(repeating: "[", count: scalarLevel - 2) + "1" + String(repeating: "]", count: scalarLevel - 2)
            return #"{"_id":"\#(id)","_rev":"1-x","d":\#(deep)},{"_id":"\#(id):stream","umid":"u"}"#
        }
        for (level, accepted) in [(512, true), (513, false)] {
            let reply = "[" + text("ab", scalarLevel: level) + "," + text("cd", scalarLevel: 3) + "]"
            let transport = NodeFakeTransport { _, _ in ok(reply) }
            let nodes = (1...2).map { "http://node\($0).test" }
            let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab", "cd"], quorum: 2, timeout: 5)
            XCTAssertEqual(try XCTUnwrap(results["ab"]).isAgreed, accepted, "scalar at level \(level)")
            XCTAssertTrue(try XCTUnwrap(results["cd"]).isAgreed, "the other id is answered")
        }
    }

    // MARK: Parser cost (a big flat object)

    func testAHundredThousandKeyObjectParsesFast() async throws {
        let members = (0..<100_000).map { #""k\#($0)":\#($0)"# }.joined(separator: ",")
        let text = "{" + members + "}"
        let start = Date()
        let parsed = try JSONValue.parse(text)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(parsed.objectValue?.count, 100_000)
        // Quadratic insertion took minutes; this is seconds even unoptimised.
        XCTAssertLessThan(elapsed, 20, "parsing 100,000 distinct keys took \(elapsed) s")

        // Through the node read too (parse, canonicalise, compare).
        let reply = #"[{"_id":"ab","_rev":"1-x","m":"#
            + text + #"},{"_id":"ab:stream","umid":"u"}]"#
        let transport = NodeFakeTransport { _, _ in ok(reply) }
        let begin = Date()
        let results = try await NodeReader.read(
            transport: transport, nodes: ["http://node1.test", "http://node2.test"], ids: ["ab"], quorum: 2, timeout: 60)
        XCTAssertTrue(try XCTUnwrap(results["ab"]).isAgreed)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 40)
    }

    // MARK: Parsed-size budget (spec rule 8)

    /// Peak resident kilobytes (VmHWM) since `resetPeak()`; nil off Linux.
    private func peakKilobytes() -> Int? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
            let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmHWM:") })
        else { return nil }
        return Int(line.dropFirst("VmHWM:".count).trimmingCharacters(in: .whitespaces).split(separator: " ")[0])
    }

    private func resetPeak() { try? "5".write(toFile: "/proc/self/clear_refs", atomically: false, encoding: .utf8) }

    private func reply(withFiller filler: String) -> String {
        #"[{"_id":"ab","_rev":"3-aa","n":"# + filler + #"},{"_id":"ab:stream","_rev":"1-m","umid":"u"}]"#
    }

    func testABodyOfTinyValuesInsideTheCapGivesNoAnswerAndBoundedMemory() async throws {
        let mb = 1024 * 1024
        let shapes: [(String, String)] = [
            ("numbers", "[" + String(repeating: "1,", count: 4 * mb - 1000) + "1]"),
            ("empty arrays", "[" + String(repeating: "[],", count: 2_700_000) + "[]]"),
            ("tiny keys", "{" + (0..<600_000).map { #""\#($0)":1,"# }.joined() + #""z":1}"#),
        ]
        for (name, filler) in shapes {
            let body = reply(withFiller: filler)
            XCTAssertLessThanOrEqual(body.utf8.count, 8 * mb, name)
            XCTAssertGreaterThan(body.utf8.count, 3 * mb, "\(name): the body must be big to prove anything")
            let transport = NodeFakeTransport { _, _ in ok(body) }
            let nodes = (1...4).map { "http://node\($0).test" }
            resetPeak()
            let before = peakKilobytes()
            let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: 120)
            let after = peakKilobytes()
            switch try XCTUnwrap(results["ab"]) {
            case .failed(let reason): XCTAssertTrue(reason.contains("more than 1000000 values"), "\(name): \(reason)")
            case .agreed: XCTFail("\(name): a body past the value budget must give no answer")
            }
            if let before, let after {
                let grown = (after - before) / 1024
                print("budget-test \(name): peak growth \(grown) MB for \(body.utf8.count / mb) MB body x 4 nodes")
                XCTAssertLessThan(grown, 400, "\(name): peak grew \(grown) MB")
            }
        }
    }

    func testAnHonestLargeStateUnderTheBudgetIsStillRead() async throws {
        let body = reply(withFiller: "[" + String(repeating: "1,", count: 200_000) + "1]")
        let transport = NodeFakeTransport { _, _ in ok(body) }
        let nodes = (1...4).map { "http://node\($0).test" }
        let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: 60)
        XCTAssertTrue(try XCTUnwrap(results["ab"]).isAgreed)
    }

    // MARK: Stand-in collisions

    private func agreed(_ a: String, _ b: String) async throws -> Bool {
        let transport = NodeFakeTransport { node, _ in
            ok(#"[{"_id":"ab","_rev":"1-x","s":"\#(node.contains("node1") ? a : b)"},{"_id":"ab:stream","umid":"u"}]"#)
        }
        let results = try await NodeReader.read(
            transport: transport, nodes: ["http://node1.test", "http://node2.test"], ids: ["ab"], quorum: 2, timeout: 10)
        return try XCTUnwrap(results["ab"]).isAgreed
    }

    func testAnEscapedPairThatDecodesToTheMarkerCannotForgeALoneSurrogate() async throws {
        let offset = "\u{F03FF}"  // what a lone \udbff stand-in carries after the marker
        // (a) lone \udbff + that scalar vs the escaped pair for U+10FFFF + that scalar
        let forged = try await agreed(#"\udbff"# + offset, #"\udbff\udfff"# + offset)
        XCTAssertFalse(forged, "an escaped pair for U+10FFFF must not equal a lone surrogate stand-in")
        // (b) an escaped pair for U+10FFFF is the same text as a raw U+10FFFF
        let same = try await agreed(#"\udbff\udfff"#, "\u{10FFFF}")
        XCTAssertTrue(same)
        // (c) the same lone surrogate agrees with itself, different ones do not
        let lone = try await agreed(#"\udbff"#, #"\udbff"#)
        XCTAssertTrue(lone)
        let differ = try await agreed(#"\ud800"#, #"\ud801"#)
        XCTAssertFalse(differ)
    }

    // MARK: Resources (spec rule 2)

    private func residentThreads() -> Int? {
        #if os(Linux)
            guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
                let line = status.split(separator: "\n").first(where: { $0.hasPrefix("Threads:") })
            else { return nil }
            return Int(line.dropFirst("Threads:".count).trimmingCharacters(in: .whitespaces))
        #else
            return nil
        #endif
    }

    private func residentKilobytes() -> Int? {
        #if os(Linux)
            guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else { return nil }
            let parts = statm.split(separator: " ")
            guard parts.count > 1, let pages = Int(parts[1]) else { return nil }
            return pages * 4
        #else
            return nil
        #endif
    }

    func testAnEndlessBodyIsTornDownAtTheDeadlineAndDoesNotAccumulate() async throws {
        let server = StreamingServer(.forever)
        defer { server.stop() }
        let transport = HTTPTransport(gateways: [], timeout: 30)
        let nodes = [server.url, server.url]
        let timeout = 0.15
        let reads = 60

        // One read first, so lazily started client threads are in the baseline.
        _ = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: timeout)
        try await Task.sleep(nanoseconds: 300_000_000)
        let baselineThreads = residentThreads()
        let baselineKB = residentKilobytes()

        var slowest = 0.0
        for _ in 0..<reads {
            let start = Date()
            let results = try await NodeReader.read(transport: transport, nodes: nodes, ids: ["ab"], quorum: 2, timeout: timeout)
            slowest = max(slowest, Date().timeIntervalSince(start))
            XCTAssertFalse(try XCTUnwrap(results["ab"]).isAgreed, "an endless body is no answer")
        }
        XCTAssertLessThan(slowest, timeout + 0.5, "every read returns within the timeout plus a small margin")

        // The exchange was torn down: the server saw every connection closed
        // by the client, not merely abandoned.
        let settle = Date().addingTimeInterval(5)
        while server.closed < server.accepted && Date() < settle { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(server.accepted, (reads + 1) * nodes.count, "every node was asked on every read")
        XCTAssertEqual(server.closed, server.accepted, "a connection was left open after its deadline")

        if let baselineThreads, let threads = residentThreads() {
            XCTAssertLessThan(threads - baselineThreads, 10, "thread count grew with the number of reads")
        }
        if let baselineKB, let kb = residentKilobytes() {
            XCTAssertLessThan(kb - baselineKB, 100 * 1024, "resident memory grew with the number of reads")
        }
    }

    func testABodyPastTheCapIsRefusedByTheDefaultTransport() async throws {
        let server = StreamingServer(.fixed(9 * 1024 * 1024))
        defer { server.stop() }
        let transport = HTTPTransport(gateways: [], timeout: 30)
        let request = Request(.post, .gateway, "/a/stream").withBody("{}", contentType: "application/json")
        let error = await assertThrowsVarnir(try await transport.sendToNode(server.url, request))
        XCTAssertEqual(error?.code, .nodeUnreachable)
    }

    func testABodyUnderTheCapIsRead() async throws {
        let server = StreamingServer(.fixed(1024 * 1024))
        defer { server.stop() }
        let transport = HTTPTransport(gateways: [], timeout: 30)
        let request = Request(.post, .gateway, "/a/stream").withBody("{}", contentType: "application/json")
        let response = try await transport.sendToNode(server.url, request)
        XCTAssertEqual(response.body.utf8.count, 1024 * 1024)
    }
}

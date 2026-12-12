import Foundation
import XCTest

@testable import Varnir

/// The known-holds memory stays bounded: a released hold is forgotten, a
/// cancelled one kept (a repeat wait still rejects at once), entries a hold
/// lifetime old are evicted on insert, and there is a hard cap, oldest first.
/// Ported from the reference's withdrawal-hold.test.ts.
final class KnownHoldsTests: XCTestCase {
    typealias R = RequestVectorTests
    static let umid = "aa" + String(repeating: "0", count: 61) + "1"
    static let presign = "bb" + String(repeating: "0", count: 61) + "2"

    static func hex(_ n: Int) -> String {
        let digits = String(n, radix: 16)
        return String(repeating: "0", count: 64 - digits.count) + digits
    }

    static func holdOf(_ id: String) -> TransferHold {
        TransferHold(
            id: id, until: "2099-01-01T00:00:00.000Z", state: .held, reason: "new-address", emailed: nil, kind: .l1,
            attemptsLeft: 5)
    }

    /// A client whose presign stream reports `state()`, and whose receipt is a success.
    func client(_ state: @escaping @Sendable () -> String) throws -> (VarnirClient, FakeTransport) {
        try R.makeClient { request in
            if request.path == "/console/stream/\(Self.presign)" {
                return ok(
                    #"{"toAddress":"0x1111111111111111111111111111111111111111","hold":{"until":"2099-01-01T00:00:00.000Z","state":"\#(state())","reason":"new-address"}}"#
                )
            }
            if request.path.hasPrefix("/receipt/") { return ok(#"{"success":true}"#) }
            return ok("{}")
        }
    }

    func testACancelledEntryIsKeptAndAReleasedOneIsRemoved() async throws {
        let released = Counter()
        let (client, t) = try client { released.peek > 0 ? "released" : "cancelled" }
        client.memory.rememberHold(umid: Self.umid, Self.holdOf(Self.presign))

        let first = await assertThrowsVarnir(try await client.waitForTransfer(Self.umid, timeout: 0.5, interval: 0.005))
        XCTAssertEqual(first?.code, .contractRejected)
        XCTAssertFalse(t.captured.contains { $0.path.hasPrefix("/receipt/") }, "a cancelled hold is not polled")
        XCTAssertNotNil(client.memory.hold(Self.umid), "the cancelled entry is kept")
        let again = await assertThrowsVarnir(try await client.waitForTransfer(Self.umid, timeout: 0.5, interval: 0.005))
        XCTAssertEqual(again?.code, .contractRejected, "a repeat wait still rejects at once")

        _ = released.next()
        let receipt = try await client.waitForTransfer(Self.umid, timeout: 0.5, interval: 0.005)
        XCTAssertEqual(receipt["success"], .bool(true))
        XCTAssertNil(client.memory.hold(Self.umid), "the released entry is removed")
        XCTAssertEqual(client.memory.holdCounts.entries, 0)
        XCTAssertEqual(client.memory.holdCounts.holdIds, 0, "and its reverse key")
    }

    func testAReleasedEarlyEntryIsRemoved() async throws {
        let (client, _) = try client { "released-early" }
        client.memory.rememberHold(umid: Self.umid, Self.holdOf(Self.presign))
        let receipt = try await client.waitForTransfer(Self.umid, timeout: 0.5, interval: 0.005)
        XCTAssertEqual(receipt["success"], .bool(true))
        XCTAssertNil(client.memory.hold(Self.umid))
    }

    func testEntriesAHoldLifetimeOldAreEvictedOnInsert() {
        let memory = ClientMemory()
        let t0: Int64 = 1_000_000_000_000
        memory.rememberHold(umid: Self.hex(1), Self.holdOf(Self.hex(101)), now: t0)
        memory.rememberHold(umid: Self.hex(2), Self.holdOf(Self.hex(102)), now: t0 + 60_000)
        // Exactly 24 h after the first.
        memory.rememberHold(umid: Self.hex(3), Self.holdOf(Self.hex(103)), now: t0 + WithdrawalHold.holdMs)
        XCTAssertNil(memory.hold(Self.hex(1)))
        XCTAssertNotNil(memory.hold(Self.hex(2)))
        XCTAssertNotNil(memory.hold(Self.hex(3)))
        XCTAssertEqual(memory.holdCounts.entries, 2)
        XCTAssertEqual(memory.holdCounts.holdIds, 2)
    }

    func testCappedOldestFirstAndReRememberingMovesToNewest() {
        let memory = ClientMemory()
        let now = nowMs()
        for i in 0..<1_005 {
            memory.rememberHold(umid: Self.hex(i), Self.holdOf(Self.hex(10_000 + i)), now: now + Int64(i))
        }
        XCTAssertEqual(ClientMemory.knownHoldsCap, 1_000)
        XCTAssertEqual(memory.holdCounts.entries, 1_000)
        XCTAssertEqual(memory.holdCounts.holdIds, 1_000)
        for i in 0..<5 { XCTAssertNil(memory.hold(Self.hex(i)), "the oldest five went first") }
        XCTAssertNotNil(memory.hold(Self.hex(5)))
        XCTAssertNotNil(memory.hold(Self.hex(1_004)))

        memory.rememberHold(umid: Self.hex(5), Self.holdOf(Self.hex(10_005)), now: now + 2_000)
        memory.rememberHold(umid: Self.hex(2_000), Self.holdOf(Self.hex(12_000)), now: now + 2_001)
        XCTAssertNotNil(memory.hold(Self.hex(5)), "the re-remembered umid is not evicted next")
        XCTAssertNil(memory.hold(Self.hex(6)))
        XCTAssertEqual(memory.holdCounts.entries, 1_000)
    }

    func testTheOrderStaysBoundedUnderChurn() {
        let memory = ClientMemory()
        let now = nowMs()
        // Remember and forget at once, many times: nothing may pile up.
        for i in 0..<10_000 {
            memory.rememberHold(umid: Self.hex(i), Self.holdOf(Self.hex(100_000 + i)), now: now)
            memory.forgetHold(Self.hex(100_000 + i))
        }
        XCTAssertEqual(memory.holdCounts.entries, 0)
        XCTAssertLessThanOrEqual(memory.holdCounts.slots, 66)
    }

    func testForgetHoldRemovesExactlyThatHold() {
        let memory = ClientMemory()
        let now = nowMs()
        for i in 0..<1_000 {
            memory.rememberHold(umid: Self.hex(i), Self.holdOf(Self.hex(10_000 + i)), now: now)
        }
        memory.forgetHold(Self.hex(10_500))
        XCTAssertNil(memory.hold(Self.hex(500)))
        XCTAssertNotNil(memory.hold(Self.hex(501)))
        XCTAssertEqual(memory.holdCounts.entries, 999)
        XCTAssertEqual(memory.holdCounts.holdIds, 999)
        memory.forgetHold(String(repeating: "0", count: 63) + "z")
        XCTAssertEqual(memory.holdCounts.entries, 999, "an unknown hold is a no-op")
    }
}

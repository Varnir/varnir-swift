import Foundation
import XCTest

@testable import Varnir

/// Webhook verification against HMACs computed independently of this SDK
/// (the same fixed vectors the Rust port pins), with the sender's scheme:
/// `v1=<hex HMAC-SHA256("{ts}." + body)>`, 300 s either way.
final class WebhookTests: XCTestCase {
    let secret = "whsec_3f9a1c2e7b4d6a8f0e1d2c3b4a5f6e7d"
    let nowSeconds: TimeInterval = 1_767_225_600  // 2026-01-01T00:00:00Z
    let timestamp = "1767225600"
    let body = #"{"event":"invoice.paid","invoiceId":"inv_42","amount":"1.5","memo":"café ☕"}"#
    let vectors: [Int: String] = [
        0: "f829d9ba9182c3277dcab44d9f2fefe9ce3e6d56e7fa8e3b61b355d289e3c065",
        -300: "942346097358a77ce11f958d7bbefac4b2f64507e676c5d7f3563ceb83988f9a",
        300: "5513fa0b680bb4dda05c26335e1cdfd64462cff9567cd47c4667ff93764f2d66",
        -301: "030072f64df07c8fe4454744c06ca7efcf503c8a865943e95850c031997dbafa",
        301: "0a9b25c5576886a300b559c112d839acb9a5ff889e87f0fd50a2c03024a4a13f",
        -600: "0975d5da5fbf197cd29b00a892c22a065d5861ef535b7799801d6afbf94d0d2e",
        -10: "701c90bc3643cef94b5f29e7b872b8598bf6b96a9b9d891846260f2c0acdba96",
    ]
    let rawBytesVector = "5f2694c19543b21bc9de52fae563d0bcf8bc1a6bb2202b7544599a7f681aa2ce"

    var now: Date { Date(timeIntervalSince1970: nowSeconds) }
    var good: String { "v1=\(vectors[0]!)" }

    func verify(_ body: String, timestamp: String?, signature: String?, secret: String? = nil, tolerance: UInt64 = 300)
        -> Bool
    {
        Webhooks.verifySignature(
            secret: secret ?? self.secret, body: body, timestamp: timestamp, signature: signature,
            tolerance: tolerance, now: now)
    }

    func at(_ offset: Int) -> Bool {
        verify(body, timestamp: String(Int(nowSeconds) + offset), signature: "v1=\(vectors[offset]!)")
    }

    func testConstantsMatchTheSender() {
        XCTAssertEqual(Webhooks.timestampHeader, "x-varnir-timestamp")
        XCTAssertEqual(Webhooks.signatureHeader, "x-varnir-signature")
        XCTAssertEqual(Webhooks.toleranceSeconds, 300)
    }

    func testAnIndependentVectorVerifies() {
        XCTAssertTrue(verify(body, timestamp: timestamp, signature: good))
        XCTAssertTrue(verify(body, timestamp: timestamp, signature: "v1=\(vectors[0]!.uppercased())"), "uppercase hex")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: "V1=\(vectors[0]!)"))
    }

    func testTamperingFails() {
        XCTAssertFalse(verify(body.replacingOccurrences(of: "1.5", with: "15"), timestamp: timestamp, signature: good))
        XCTAssertFalse(verify(body + "\n", timestamp: timestamp, signature: good), "raw bytes, exactly")
        XCTAssertFalse(verify(body, timestamp: "1767225601", signature: good), "tampered timestamp")
        var flipped = good
        let last = flipped.removeLast()
        flipped.append(last == "0" ? "1" : "0")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: flipped), "one hex digit changed")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: good, secret: secret + "x"), "wrong secret")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: good, secret: ""), "empty secret")
    }

    func testToleranceIs300SecondsEitherWayInclusive() {
        XCTAssertTrue(at(-300))
        XCTAssertTrue(at(300))
        XCTAssertFalse(at(-301))
        XCTAssertFalse(at(301))
        XCTAssertFalse(verify(body, timestamp: String(Int(nowSeconds) - 86_400), signature: good), "a day old")
    }

    func testToleranceCanBeWidenedOrNarrowed() {
        let old = String(Int(nowSeconds) - 600)
        XCTAssertFalse(verify(body, timestamp: old, signature: "v1=\(vectors[-600]!)"))
        XCTAssertTrue(verify(body, timestamp: old, signature: "v1=\(vectors[-600]!)", tolerance: 900))
        XCTAssertTrue(at(-10))
        XCTAssertFalse(verify(body, timestamp: String(Int(nowSeconds) - 10), signature: "v1=\(vectors[-10]!)", tolerance: 5))
    }

    func testTheDefaultClockIsTheSystemClock() {
        XCTAssertFalse(Webhooks.verifySignature(secret: secret, body: body, timestamp: timestamp, signature: good))
        let wide = UInt64(Date().timeIntervalSince1970 - nowSeconds + 60)
        XCTAssertTrue(
            Webhooks.verifySignature(secret: secret, body: body, timestamp: timestamp, signature: good, tolerance: wide))
    }

    func testMalformedHeadersAreFalseNotACrash() {
        let bare = vectors[0]!
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: bare), "bare hex (the old scheme)")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: "v2=\(bare)"))
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: nil))
        XCTAssertFalse(verify(body, timestamp: nil, signature: good))
        for ts in ["", "abc", "1767225600.5", "-1767225600", "1.7672256e9", " ", "0x69559b00", "+1767225600"] {
            XCTAssertFalse(verify(body, timestamp: ts, signature: good), "timestamp \(ts)")
        }
        XCTAssertFalse(verify(body, timestamp: "99999999999999999999", signature: good), "absurd timestamp")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: String(good.prefix(20))), "truncated")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: good + "ab"), "over-long")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: "v1=" + String(repeating: "zz", count: 32)))
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: "v1=\(bare.prefix(62))é"), "non-ASCII")
        XCTAssertFalse(verify(body, timestamp: timestamp, signature: ""))
        XCTAssertFalse(
            Webhooks.verifySignature(
                secret: secret, body: body, timestamp: timestamp, signature: good,
                now: Date(timeIntervalSince1970: -1)))
    }

    /// A byte body is used as-is and never decoded, so a body that is not
    /// valid UTF-8 still verifies byte for byte.
    func testAByteBodyIsUsedAsIs() {
        XCTAssertTrue(
            Webhooks.verifySignature(secret: secret, body: Data(body.utf8), timestamp: timestamp, signature: good, now: now))
        let raw = Data([0x7B, 0xFF, 0xFE, 0x00, 0x7D])
        XCTAssertTrue(
            Webhooks.verifySignature(secret: secret, body: raw, timestamp: timestamp, signature: "v1=\(rawBytesVector)", now: now))
        XCTAssertFalse(
            Webhooks.verifySignature(
                secret: secret, body: Data([0x7B, 0xFF, 0xFE, 0x01, 0x7D]), timestamp: timestamp,
                signature: "v1=\(rawBytesVector)", now: now))
    }

    func testRequestHeadersAreReadCaseInsensitivelyAndDuplicatesRefused() {
        let data = Data(body.utf8)
        XCTAssertTrue(
            Webhooks.verifyRequest(
                secret: secret, body: data, headers: ["X-VARNIR-TIMESTAMP": timestamp, "X-Varnir-Signature": good, "Host": "x"],
                now: now))
        XCTAssertTrue(
            Webhooks.verifyRequest(
                secret: secret, body: data, headers: [("x-varnir-timestamp", timestamp), ("x-varnir-signature", good)],
                now: now))
        XCTAssertFalse(
            Webhooks.verifyRequest(
                secret: secret, body: data, headers: [("x-varnir-timestamp", timestamp), ("x-varnir-signature", good)],
                now: now.addingTimeInterval(301)), "stale")
        XCTAssertFalse(
            Webhooks.verifyRequest(
                secret: secret, body: data,
                headers: [("x-varnir-timestamp", timestamp), ("x-varnir-signature", good), ("X-Varnir-Signature", good)],
                now: now), "signature sent twice")
        XCTAssertFalse(Webhooks.verifyRequest(secret: secret, body: data, headers: [("x-varnir-signature", good)], now: now))
        XCTAssertFalse(Webhooks.verifyRequest(secret: secret, body: data, headers: [:], now: now))
    }
}

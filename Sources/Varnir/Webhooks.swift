import Foundation

/// Verifying a Varnir webhook delivery - for the RECEIVER, which holds only
/// the webhook signing secret (`VarnirClient.getWebhookSettings`), not a
/// client or a key. Nothing here needs a `VarnirClient`.
///
/// The scheme (the sender is the scanner's webhook-security.ts):
///
///     X-Varnir-Timestamp: <unix seconds>
///     X-Varnir-Signature: v1=<lowercase hex HMAC-SHA256>
///
/// The HMAC is over the bytes of `"{timestamp}."` followed by the raw body,
/// keyed with the secret's UTF-8 bytes. Signing the timestamp is what stops
/// replay. Receivers allow `toleranceSeconds` either side of their own clock.
/// The pre-timestamp scheme (a bare hex HMAC of the body) is refused rather
/// than accepting an unstamped, replayable delivery.
public enum Webhooks {
    /// The delivery's unix-seconds timestamp header (lowercase; HTTP header
    /// names are case-insensitive).
    public static let timestampHeader = "x-varnir-timestamp"
    /// The delivery's `v1=<hex>` signature header.
    public static let signatureHeader = "x-varnir-signature"
    /// How far, in seconds, a delivery's timestamp may be from the
    /// receiver's clock, either way.
    public static let toleranceSeconds: UInt64 = 300

    /// Whether a webhook delivery really came from Varnir, recently.
    ///
    /// Verify against the RAW body exactly as received, BEFORE parsing it as
    /// JSON; a re-serialised parse will not match. Reject the delivery when
    /// this returns false.
    ///
    /// Returns false, never throws, for: an empty secret, a missing timestamp
    /// or signature, a signature without the `v1=` prefix, a timestamp that
    /// is not a whole number of unix seconds (digits only), a timestamp more
    /// than `tolerance` seconds in the past OR the future (the boundary
    /// itself is allowed), and a signature that does not match. Hex in either
    /// case is accepted. The comparison is constant-time.
    public static func verifySignature(
        secret: String, body: Data, timestamp: String?, signature: String?,
        tolerance: UInt64 = toleranceSeconds, now: Date = Date()
    ) -> Bool {
        guard let timestamp, let signature, !secret.isEmpty else { return false }
        // Unix seconds: digits only - no sign, no fraction, no exponent.
        let stamp = timestamp.trimmingCharacters(in: .whitespaces)
        guard !stamp.isEmpty, stamp.utf8.count <= 15, stamp.utf8.allSatisfy({ (48...57).contains($0) }),
            let stampSeconds = UInt64(stamp)
        else { return false }
        let nowSeconds = now.timeIntervalSince1970
        guard nowSeconds >= 0 else { return false }
        let current = UInt64(nowSeconds)
        let difference = current > stampSeconds ? current - stampSeconds : stampSeconds - current
        guard difference <= tolerance else { return false }

        let presentedText = signature.trimmingCharacters(in: .whitespaces)
        guard presentedText.hasPrefix("v1=") else { return false }
        let hex = presentedText.dropFirst(3)
        guard hex.utf8.count == 64, let presented = Primitives.unhex(String(hex)) else { return false }

        var message = Data(stamp.utf8)
        message.append(UInt8(ascii: "."))
        message.append(body)
        let expected = Primitives.hmacSHA256(key: Data(secret.utf8), message: message)
        return Primitives.constantTimeEqual(expected, presented)
    }

    /// `verifySignature` for a text body, used byte for byte as UTF-8.
    public static func verifySignature(
        secret: String, body: String, timestamp: String?, signature: String?,
        tolerance: UInt64 = toleranceSeconds, now: Date = Date()
    ) -> Bool {
        verifySignature(
            secret: secret, body: Data(body.utf8), timestamp: timestamp, signature: signature, tolerance: tolerance,
            now: now)
    }

    /// `verifySignature`, reading `X-Varnir-Timestamp` and
    /// `X-Varnir-Signature` out of the request's headers case-insensitively.
    ///
    /// `headers` is the name/value pairs as received (e.g. from
    /// `HTTPURLResponse.allHeaderFields`, or a server framework's header
    /// list). A header that arrives more than once is treated as missing.
    public static func verifyRequest(
        secret: String, body: Data, headers: [(name: String, value: String)],
        tolerance: UInt64 = toleranceSeconds, now: Date = Date()
    ) -> Bool {
        func single(_ wanted: String) -> String? {
            let values = headers.filter { $0.name.lowercased() == wanted }.map(\.value)
            return values.count == 1 ? values[0] : nil
        }
        return verifySignature(
            secret: secret, body: body, timestamp: single(timestampHeader), signature: single(signatureHeader),
            tolerance: tolerance, now: now)
    }

    /// `verifyRequest` for headers in a dictionary, which cannot carry a
    /// duplicate.
    public static func verifyRequest(
        secret: String, body: Data, headers: [String: String], tolerance: UInt64 = toleranceSeconds,
        now: Date = Date()
    ) -> Bool {
        verifyRequest(
            secret: secret, body: body, headers: headers.map { (name: $0.key, value: $0.value) },
            tolerance: tolerance, now: now)
    }
}

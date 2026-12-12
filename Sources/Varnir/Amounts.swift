import Foundation

/// Converts a human decimal amount to the chain's smallest unit.
///
/// The amount is a STRING on purpose, and there is no `Double` overload. A
/// `Double` cannot hold 18 decimal places; at wei scale the rounding error is
/// whole tokens, and an API that accepts one invites a caller to lose
/// precision before this code is reached. Every Varnir SDK makes the same
/// choice.
///
/// Excess precision is an error rather than truncation: truncating moves a
/// different amount than the caller wrote.
public func toRaw(_ amount: String, decimals: Int) throws -> String {
    let trimmed = amount.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { throw VarnirError.validation("amount must not be empty") }
    guard decimals >= 0 else { throw VarnirError.validation("decimals must not be negative, got \(decimals)") }
    // Exponential notation is the specific hazard: a caller who formats
    // through a float arrives here with "1e-7".
    guard isPlainDecimal(trimmed) else {
        throw VarnirError.validation("\"\(amount)\" is not a plain non-negative decimal amount")
    }

    let parts = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    let whole = String(parts[0])
    let fraction = parts.count > 1 ? String(parts[1]) : ""
    guard fraction.count <= decimals else {
        throw VarnirError.validation(
            "\"\(amount)\" has more precision than this asset's \(decimals) decimals - refusing rather than "
                + "truncating, because truncating would move a different amount than you wrote")
    }
    let digits = whole + fraction + String(repeating: "0", count: decimals - fraction.count)
    return stripLeadingZeros(digits)
}

/// Converts a smallest-unit integer back to a human decimal string, with no
/// trailing zeros and no trailing dot.
public func fromRaw(_ raw: String, decimals: Int) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { throw VarnirError.validation("raw amount must not be empty") }
    guard decimals >= 0 else { throw VarnirError.validation("decimals must not be negative, got \(decimals)") }
    guard trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
        throw VarnirError.validation("\"\(raw)\" is not a non-negative integer in smallest units")
    }
    var digits = stripLeadingZeros(trimmed)
    if decimals == 0 { return digits }
    if digits.count <= decimals {
        digits = String(repeating: "0", count: decimals - digits.count + 1) + digits
    }
    let split = digits.index(digits.endIndex, offsetBy: -decimals)
    let whole = String(digits[..<split])
    var fraction = String(digits[split...])
    while fraction.hasSuffix("0") { fraction.removeLast() }
    return fraction.isEmpty ? whole : "\(whole).\(fraction)"
}

/// Digits with at most one dot - no sign, no exponent, no whitespace inside.
private func isPlainDecimal(_ s: String) -> Bool {
    guard !s.isEmpty, s != "." else { return false }
    var seenDot = false
    for c in s {
        if c.isASCII && c.isNumber { continue }
        if c == "." && !seenDot { seenDot = true; continue }
        return false
    }
    return true
}

private func stripLeadingZeros(_ digits: String) -> String {
    let stripped = digits.drop(while: { $0 == "0" })
    return stripped.isEmpty ? "0" : String(stripped)
}

/// A non-negative integer of any size, for smallest-unit amounts.
///
/// The exchange compares and scales amounts by cross-multiplying them, and
/// two 18-decimal amounts multiplied together overflow any fixed-width
/// integer - 1e24 × 1e24 is past even 128 bits. The reference does this in
/// JavaScript's `BigInt`; this is the same arithmetic, and all of it Varnir
/// needs: parse, print, compare, add, subtract, multiply, divide.
public struct BigUInt: Comparable, Hashable, Sendable, CustomStringConvertible {
    /// Base 2^32 limbs, least significant first, no trailing zero limbs.
    private var limbs: [UInt32]

    public static let zero = BigUInt(limbs: [])

    private init(limbs: [UInt32]) {
        self.limbs = limbs
        normalise()
    }

    public init(_ value: UInt64) {
        self.init(limbs: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)])
    }

    /// A plain decimal integer string - digits only, no sign, no fraction.
    public init?(_ text: String) {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        var value = BigUInt.zero
        for c in text {
            value = value.multiplied(bySmall: 10).adding(small: UInt32(c.asciiValue! - 48))
        }
        self = value
    }

    private mutating func normalise() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    public var isZero: Bool { limbs.isEmpty }

    public var description: String {
        if isZero { return "0" }
        var digits: [Character] = []
        var value = self
        while !value.isZero {
            let (quotient, remainder) = value.divided(bySmall: 10)
            digits.append(Character(String(remainder)))
            value = quotient
        }
        return String(digits.reversed())
    }

    public static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count { return lhs.limbs.count < rhs.limbs.count }
        for index in stride(from: lhs.limbs.count - 1, through: 0, by: -1) where lhs.limbs[index] != rhs.limbs[index] {
            return lhs.limbs[index] < rhs.limbs[index]
        }
        return false
    }

    public static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var out: [UInt32] = []
        var carry: UInt64 = 0
        for index in 0..<max(lhs.limbs.count, rhs.limbs.count) {
            let sum = UInt64(lhs.limb(index)) + UInt64(rhs.limb(index)) + carry
            out.append(UInt32(truncatingIfNeeded: sum))
            carry = sum >> 32
        }
        if carry > 0 { out.append(UInt32(carry)) }
        return BigUInt(limbs: out)
    }

    /// `lhs - rhs`, clamped at zero - the saturating subtraction the
    /// reference's reserved-balance guard relies on.
    public static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs <= rhs { return .zero }
        var out: [UInt32] = []
        var borrow: Int64 = 0
        for index in 0..<lhs.limbs.count {
            var difference = Int64(lhs.limb(index)) - Int64(rhs.limb(index)) - borrow
            if difference < 0 {
                difference += 1 << 32
                borrow = 1
            } else {
                borrow = 0
            }
            out.append(UInt32(difference))
        }
        return BigUInt(limbs: out)
    }

    public static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var out = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let product = UInt64(lhs.limbs[i]) * UInt64(rhs.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(truncatingIfNeeded: product)
                carry = product >> 32
            }
            var k = i + rhs.limbs.count
            while carry > 0 {
                let sum = UInt64(out[k]) + carry
                out[k] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
                k += 1
            }
        }
        return BigUInt(limbs: out)
    }

    /// Truncating division. Division by zero is a programming error, as it
    /// is for the built-in integers.
    public static func / (lhs: BigUInt, rhs: BigUInt) -> BigUInt { lhs.quotientAndRemainder(dividingBy: rhs).quotient }

    public static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt { lhs.quotientAndRemainder(dividingBy: rhs).remainder }

    /// Long division, one bit at a time. Amounts are a few dozen digits, so
    /// the simple algorithm is the right one: nothing here is hot.
    public func quotientAndRemainder(dividingBy divisor: BigUInt) -> (quotient: BigUInt, remainder: BigUInt) {
        precondition(!divisor.isZero, "BigUInt division by zero")
        if self < divisor { return (.zero, self) }
        var quotient = [UInt32](repeating: 0, count: limbs.count)
        var remainder = BigUInt.zero
        for bit in stride(from: limbs.count * 32 - 1, through: 0, by: -1) {
            remainder = remainder.shiftedLeftOne(orWith: (limbs[bit / 32] >> UInt32(bit % 32)) & 1)
            if remainder >= divisor {
                remainder = remainder - divisor
                quotient[bit / 32] |= 1 << UInt32(bit % 32)
            }
        }
        return (BigUInt(limbs: quotient), remainder)
    }

    /// The greatest common divisor, and never zero - a zero here would be a
    /// divisor, and the callers only ever divide by it.
    public static func gcd(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        var (x, y) = (a, b)
        while !y.isZero { (x, y) = (y, x % y) }
        return x.isZero ? BigUInt(1) : x
    }

    private func limb(_ index: Int) -> UInt32 { index < limbs.count ? limbs[index] : 0 }

    private func shiftedLeftOne(orWith bit: UInt32) -> BigUInt {
        var out: [UInt32] = []
        var carry = bit
        for limb in limbs {
            out.append((limb << 1) | carry)
            carry = limb >> 31
        }
        if carry > 0 { out.append(carry) }
        return BigUInt(limbs: out)
    }

    private func multiplied(bySmall factor: UInt32) -> BigUInt {
        var out: [UInt32] = []
        var carry: UInt64 = 0
        for limb in limbs {
            let product = UInt64(limb) * UInt64(factor) + carry
            out.append(UInt32(truncatingIfNeeded: product))
            carry = product >> 32
        }
        if carry > 0 { out.append(UInt32(carry)) }
        return BigUInt(limbs: out)
    }

    private func adding(small addend: UInt32) -> BigUInt { self + BigUInt(UInt64(addend)) }

    private func divided(bySmall divisor: UInt32) -> (BigUInt, UInt32) {
        var out = [UInt32](repeating: 0, count: limbs.count)
        var remainder: UInt64 = 0
        for index in stride(from: limbs.count - 1, through: 0, by: -1) {
            let current = (remainder << 32) | UInt64(limbs[index])
            out[index] = UInt32(current / UInt64(divisor))
            remainder = current % UInt64(divisor)
        }
        return (BigUInt(limbs: out), UInt32(remainder))
    }
}

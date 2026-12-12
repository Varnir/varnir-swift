@_exported import enum Activeledger.JSONValue
import Activeledger
import Foundation

// `JSONValue` is Activeledger's: an ordered JSON value whose serialiser,
// `canonicalJSON`, reproduces JavaScript's `JSON.stringify` byte for byte.
// FIELD ORDER IS THE SIGNED MESSAGE - a transaction is signed over the exact
// bytes of its serialised `$tx` - so Foundation's `JSONSerialization`
// (unordered) and `JSONEncoder` (sorted) cannot build or re-emit one.
//
// What this file adds is what upstream does not have and Varnir needs: a
// PARSER that keeps key order (responses are read, and resting orders are
// re-signed, in the order they arrived), forgiving accessors for walking a
// response, and `JSONObject`, a mutable ordered object for building shapes.

extension JSONValue {
    // MARK: Reading

    /// The member at `key`, or `.null` when this is not an object or has no
    /// such key - the same forgiving lookup a JavaScript reader gets, so a
    /// response can be walked without a ladder of optionals.
    public subscript(key: String) -> JSONValue {
        if case .object(let members) = self { return members.first(where: { $0.0 == key })?.1 ?? .null }
        return .null
    }

    /// The element at `index`, or `.null` when out of range or not an array.
    public subscript(index: Int) -> JSONValue {
        if case .array(let items) = self, items.indices.contains(index) { return items[index] }
        return .null
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// A string that is present AND non-empty. An empty string on the wire
    /// means "not set" for every optional field this SDK reads.
    public var nonEmptyString: String? {
        guard let value = stringValue, !value.isEmpty else { return nil }
        return value
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// An integer, including a double that holds one exactly.
    public var intValue: Int64? {
        switch self {
        case .integer(let value): return value
        case .number(let value) where value.rounded() == value && abs(value) < 9.2e18: return Int64(value)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var objectValue: JSONObject? {
        if case .object(let members) = self { return JSONObject(members) }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var isObject: Bool {
        if case .object = self { return true }
        return false
    }
    public var isString: Bool { stringValue != nil }

    // MARK: Writing

    /// An ordered object as a value.
    public static func object(_ object: JSONObject) -> JSONValue { .object(object.members) }

    /// The value as JavaScript's `JSON.stringify` writes it, by upstream's
    /// `canonicalJSON`. Throws for what JavaScript could not represent (an
    /// integer past 2^53, a NaN) rather than signing bytes nobody meant.
    public var canonicalString: String {
        get throws { try canonicalJSON(self) }
    }

    // MARK: Parsing

    /// Parses JSON text, keeping object keys in the order they were read.
    public static func parse(_ text: String) throws -> JSONValue {
        try parse(text, maxDepth: JSONParser.maxDepth, keepLoneSurrogates: false)
    }

    /// The parser with its two knobs. `maxDepth` counts containers from the
    /// root (a root array is depth 1). `keepLoneSurrogates` is for reading a
    /// ledger node's reply: see `JSONParser.loneSurrogateMarker`.
    static func parse(
        _ text: String, maxDepth: Int, keepLoneSurrogates: Bool, maxValues: Int = Int.max
    ) throws -> JSONValue {
        var parser = JSONParser(scalars: Array(text.unicodeScalars))
        parser.limit = maxDepth
        parser.valuesLeft = maxValues
        parser.keepLoneSurrogates = keepLoneSurrogates
        parser.skipWhitespace()
        let value = try parser.value()
        parser.skipWhitespace()
        guard parser.at == parser.scalars.count else {
            throw JSONParser.bad("trailing characters after the JSON value")
        }
        return value
    }
}

/// An ordered JSON object: keys in insertion order, which is the order they
/// are serialised - and therefore signed - in.
///
/// Setting an existing key replaces its value IN PLACE, keeping its original
/// position, the way assigning to an existing property of a JavaScript object
/// does.
public struct JSONObject: Equatable, Sendable {
    public private(set) var entries: [(key: String, value: JSONValue)] = []
    /// Position of each key in `entries`. Without it every insert scans the
    /// whole object, and a reply of 100,000 distinct keys costs minutes.
    private var index: [String: Int] = [:]

    public init() {}

    public init(_ pairs: KeyValuePairs<String, JSONValue>) {
        for (key, value) in pairs { self[key] = value }
    }

    /// From upstream's member list. A repeated key keeps its first position
    /// and its last value, as `JSON.parse` does.
    public init(_ members: [(String, JSONValue)]) {
        for (key, value) in members { self[key] = value }
    }

    public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
        lhs.entries.count == rhs.entries.count
            && zip(lhs.entries, rhs.entries).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    }

    /// The members in upstream's form, for `JSONValue.object`.
    public var members: [(String, JSONValue)] { entries.map { ($0.key, $0.value) } }

    public var keys: [String] { entries.map(\.key) }
    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public subscript(key: String) -> JSONValue? {
        get { index[key].map { entries[$0].value } }
        set {
            if let position = index[key] {
                if let newValue {
                    entries[position].value = newValue
                } else {
                    entries.remove(at: position)
                    index = [:]
                    for (i, entry) in entries.enumerated() { index[entry.key] = i }
                }
            } else if let newValue {
                index[key] = entries.count
                entries.append((key, newValue))
            }
        }
    }

    public func contains(_ key: String) -> Bool { index[key] != nil }

    /// Returns a copy with `key` appended (or replaced in place). For
    /// building a shape in one expression, in the order it is signed.
    public func setting(_ key: String, _ value: JSONValue) -> JSONObject {
        var copy = self
        copy[key] = value
        return copy
    }

    public var canonicalString: String {
        get throws { try JSONValue.object(self).canonicalString }
    }
}

struct JSONParser {
    let scalars: [Unicode.Scalar]
    var at = 0
    /// Containers open right now. Hostile input of 100,000 `[` would
    /// otherwise recurse until the stack overflows and kills the process.
    var depth = 0
    static let maxDepth = 512
    /// The depth limit in force; `maxDepth` unless the caller widened it.
    var limit = JSONParser.maxDepth
    /// A ledger node's reply may hold a lone surrogate escape (`"\ud800"`),
    /// which `JSON.parse` keeps and a Swift `String` cannot. When this is on
    /// it is kept as a distinct two-scalar stand-in so that nodes agreeing
    /// on it agree, and `\ud800` and `\ud801` do not. Off, it is refused.
    var keepLoneSurrogates = false
    /// Marks a stand-in. A real U+10FFFF in the text is written doubled, and a
    /// lone surrogate is the marker plus U+F0000 + (surrogate - 0xD800), so
    /// plain text cannot forge one and nothing collides.
    static let loneSurrogateMarker = Unicode.Scalar(0x10FFFF)!

    /// Values (scalars, containers and object keys) this parse may still build.
    /// A byte cap does not bound the parsed tree: `1,1,1,...` is two bytes a
    /// value and a tree node costs tens of bytes. Counted while building, so
    /// the tree never grows past the budget.
    var valuesLeft = Int.max

    mutating func spend() throws {
        guard valuesLeft > 0 else { throw VarnirError.validation(Self.budgetMessage) }
        valuesLeft -= 1
    }

    static let budgetMessage = "could not read JSON: more values than the budget allows"

    static func bad(_ what: String) -> VarnirError {
        VarnirError.validation("could not read JSON: \(what)")
    }

    func peek() -> Unicode.Scalar? { at < scalars.count ? scalars[at] : nil }

    mutating func next() -> Unicode.Scalar? {
        guard at < scalars.count else { return nil }
        defer { at += 1 }
        return scalars[at]
    }

    mutating func skipWhitespace() {
        while let c = peek(), c == " " || c == "\t" || c == "\n" || c == "\r" { at += 1 }
    }

    mutating func expect(_ c: Unicode.Scalar) throws {
        guard next() == c else { throw Self.bad("expected '\(c)'") }
    }

    mutating func literal(_ word: String) throws {
        for want in word.unicodeScalars where next() != want {
            throw Self.bad("expected \(word)")
        }
    }

    mutating func value() throws -> JSONValue {
        // A read that passed its deadline cancels the task parsing for it; stop
        // burning a pool thread on a document nobody is waiting for.
        if Task.isCancelled { throw Self.bad("cancelled") }
        guard let c = peek() else { throw Self.bad("ended early") }
        try spend()
        switch c {
        case "{": return try object()
        case "[": return try array()
        case "\"": return .string(try string())
        case "t": try literal("true"); return .bool(true)
        case "f": try literal("false"); return .bool(false)
        case "n": try literal("null"); return .null
        default: return try number()
        }
    }

    mutating func object() throws -> JSONValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= limit else { throw Self.bad("nested more than \(limit) levels deep") }
        try expect("{")
        var out = JSONObject()
        skipWhitespace()
        if peek() == "}" { at += 1; return .object(out) }
        while true {
            skipWhitespace()
            try spend()
            let key = try string()
            skipWhitespace()
            try expect(":")
            skipWhitespace()
            out[key] = try value()
            skipWhitespace()
            switch next() {
            case ",": continue
            case "}": return .object(out)
            default: throw Self.bad("expected ',' or '}' in an object")
            }
        }
    }

    mutating func array() throws -> JSONValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= limit else { throw Self.bad("nested more than \(limit) levels deep") }
        try expect("[")
        var out: [JSONValue] = []
        skipWhitespace()
        if peek() == "]" { at += 1; return .array(out) }
        while true {
            skipWhitespace()
            out.append(try value())
            skipWhitespace()
            switch next() {
            case ",": continue
            case "]": return .array(out)
            default: throw Self.bad("expected ',' or ']' in an array")
            }
        }
    }

    mutating func string() throws -> String {
        try expect("\"")
        var out = String.UnicodeScalarView()
        while true {
            guard let c = next() else { throw Self.bad("a string never closed") }
            switch c {
            case "\"": return String(out)
            case "\\":
                guard let e = next() else { throw Self.bad("an escape never finished") }
                switch e {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "/": out.append("/")
                case "b": out.append("\u{08}")
                case "f": out.append("\u{0C}")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "u": try unicodeEscape(into: &out)
                default: throw Self.bad("unknown escape \\\(e)")
                }
            default:
                // JSON forbids a raw control character inside a string.
                guard c.value >= 0x20 else { throw Self.bad("a control character inside a string") }
                out.append(c)
                if keepLoneSurrogates && c == Self.loneSurrogateMarker { out.append(c) }
            }
        }
    }

    /// A `\uXXXX` escape, joining a surrogate pair when it finds one -
    /// JavaScript emits a pair for anything above the basic plane. A lone
    /// surrogate is refused, or kept as a stand-in (`keepLoneSurrogates`).
    mutating func unicodeEscape(into out: inout String.UnicodeScalarView) throws {
        let first = try hex4()
        if (0xD800..<0xDC00).contains(first) {
            // A high surrogate pairs only with an escaped low one right after.
            let save = at
            if peek() == "\\", at + 1 < scalars.count, scalars[at + 1] == "u" {
                at += 2
                if let second = try? hex4(), (0xDC00..<0xE000).contains(second) {
                    let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                    guard let scalar = Unicode.Scalar(combined) else { throw Self.bad("not a character") }
                    out.append(scalar)
                    // A pair can decode to U+10FFFF: double it like a raw one, or it
                    // would forge the stand-in for a lone surrogate.
                    if keepLoneSurrogates && scalar == Self.loneSurrogateMarker { out.append(scalar) }
                    return
                }
                at = save
            }
            try loneSurrogate(first, into: &out)
            return
        }
        if (0xDC00..<0xE000).contains(first) {
            try loneSurrogate(first, into: &out)
            return
        }
        guard let scalar = Unicode.Scalar(first) else { throw Self.bad("not a character") }
        out.append(scalar)
    }

    private func loneSurrogate(_ unit: UInt32, into out: inout String.UnicodeScalarView) throws {
        guard keepLoneSurrogates else { throw Self.bad("a lone surrogate") }
        out.append(Self.loneSurrogateMarker)
        out.append(Unicode.Scalar(0xF0000 + (unit - 0xD800))!)
    }

    mutating func hex4() throws -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let c = next(), let digit = UInt32(String(c), radix: 16) else {
                throw Self.bad("a \\u escape is not four hex digits")
            }
            value = value * 16 + digit
        }
        return value
    }

    /// A JSON number, by the grammar: `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`.
    /// `+1`, `.5`, `1.`, `01`, `NaN` and `Infinity` are not JSON, and
    /// `JSON.parse` refuses the whole text for them.
    mutating func number() throws -> JSONValue {
        let start = at
        func digits() -> Int {
            var count = 0
            while let c = peek(), ("0"..."9").contains(c) { at += 1; count += 1 }
            return count
        }
        var isInteger = true
        if peek() == "-" { at += 1 }
        if peek() == "0" {
            at += 1
        } else if let c = peek(), ("1"..."9").contains(c) {
            _ = digits()
        } else {
            throw Self.bad("expected a value")
        }
        if peek() == "." {
            isInteger = false
            at += 1
            guard digits() > 0 else { throw Self.bad("a number needs digits after '.'") }
        }
        if peek() == "e" || peek() == "E" {
            isInteger = false
            at += 1
            if peek() == "+" || peek() == "-" { at += 1 }
            guard digits() > 0 else { throw Self.bad("a number needs digits in its exponent") }
        }
        let text = String(String.UnicodeScalarView(scalars[start..<at]))
        // An integer JavaScript holds exactly stays an integer. Anything past
        // 2^53 becomes the double JSON.parse would make of it, so it
        // re-serialises as JavaScript would rather than as digits JavaScript
        // never had.
        if isInteger, let integer = Int64(text), integer.magnitude <= 1 << 53 {
            return .integer(integer)
        }
        // In a node reply an overflow is kept as Infinity, so it silences only
        // the id that holds it (the canonical form then throws); everywhere
        // else it is a parse error.
        guard let double = Double(text), double.isFinite || (keepLoneSurrogates && double.isInfinite) else {
            // `1e999` overflows to infinity: JSON cannot carry it, and it must
            // never be written back as `null` (a hostile node would then
            // agree with an honest `null`).
            throw Self.bad("\(text) is not a number JSON can carry")
        }
        return .number(double)
    }
}

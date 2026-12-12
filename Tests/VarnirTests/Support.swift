import Foundation
import XCTest

@testable import Varnir

#if canImport(Glibc)
    import Glibc
    private let streamSocket = Int32(SOCK_STREAM.rawValue)
    private let shutWrite = Int32(SHUT_WR)
#elseif canImport(Darwin)
    import Darwin
    private let streamSocket = SOCK_STREAM
    private let shutWrite = SHUT_WR
#endif

/// The package's test directory, found from this file rather than the working
/// directory, so `swift test` works from anywhere.
let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

/// A shared golden-vector file, copied in by `copy-vectors.sh`.
///
/// Missing is a hard failure: a conformance suite that silently checks zero
/// cases is worse than none.
func vectorText(_ name: String) throws -> String {
    let url = testsDirectory.appendingPathComponent("vectors/\(name)")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
        XCTFail("\(url.path) is missing - run ./copy-vectors.sh")
        throw VarnirError.validation("vectors missing")
    }
    return text
}

/// Vectors parsed with the SDK's own ORDERED reader, so an expected body
/// keeps the field order that is part of what is checked.
///
/// The depth limit is wide because the node-read vectors hold documents at
/// the 512-level boundary, and lone surrogates are kept (as a node reply's
/// are), because the expected documents hold some.
func vectors(_ name: String) throws -> JSONValue {
    try JSONValue.parse(try vectorText(name), maxDepth: 1024, keepLoneSurrogates: true)
}

/// A cross-check fixture generated from the reference's own libraries by
/// `fixtures/generate.mjs`.
func fixture(_ name: String) throws -> JSONValue {
    try JSONValue.parse(try String(contentsOf: testsDirectory.appendingPathComponent("fixtures/\(name)"), encoding: .utf8))
}

/// A real `Transport`, not a mock of HTTP: it records the request the client
/// built and hands back a canned answer. Nothing is stubbed below the
/// client's own code, so what is asserted is exactly what a node would have
/// received.
final class FakeTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Request] = []
    private let reply: @Sendable (Request) throws -> Response

    init(_ reply: @escaping @Sendable (Request) throws -> Response) {
        self.reply = reply
    }

    var captured: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func clear() {
        lock.lock()
        recorded.removeAll()
        lock.unlock()
    }

    func send(_ request: Request) async throws -> Response {
        record(request)
        return try reply(request)
    }

    /// A node read (an on-ledger transfer's own-stream read, tag-free fees B7) for a client given `ledgerNodes`:
    /// recorded like any request, then no answer from that node, as the reference's recorder answers it.
    func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        record(request)
        throw VarnirError.unreachable("recorded")
    }

    private func record(_ request: Request) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }
}

func ok(_ body: String) -> Response { Response(status: 200, body: body) }

func header(_ request: Request, _ name: String) -> String? {
    request.headers.first { $0.name.lowercased() == name.lowercased() }?.value
}

/// Asserts an async call throws a `VarnirError`, and returns it.
func assertThrowsVarnir<T>(
    _ body: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line
) async -> VarnirError? {
    do {
        _ = try await body()
        XCTFail("expected a VarnirError, got a result", file: file, line: line)
    } catch let error as VarnirError {
        return error
    } catch {
        XCTFail("expected a VarnirError, got \(error)", file: file, line: line)
    }
    return nil
}

// MARK: - One-shot HTTP servers

/// A one-shot HTTP server on localhost: accepts exactly one connection,
/// answers with a fixed status and body, and closes. Plain POSIX sockets, so
/// no server dependency enters the package for its tests.
final class OneShotServer: @unchecked Sendable {
    let url: String
    private let lock = NSLock()
    private var hitCount = 0
    var hits: Int {
        lock.lock()
        defer { lock.unlock() }
        return hitCount
    }

    /// `reason` nil writes the status line with no reason phrase at all
    /// (`HTTP/1.1 200`), as Varnir's gateways do.
    init(status: Int, body: String, reason: String? = "Status") {
        let fd = socket(AF_INET, streamSocket, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(fd, 1)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        url = "http://127.0.0.1:\(UInt16(bigEndian: bound.sin_port))"

        let response =
            "HTTP/1.1 \(status)\(reason.map { " " + $0 } ?? "")\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Connection: close\r\n\r\n\(body)"
        let thread = Thread { [self] in
            let client = accept(fd, nil, nil)
            if client >= 0 {
                lock.lock()
                hitCount += 1
                lock.unlock()
                // Read the whole request (headers and any body) before
                // answering, so the client never sees a reset mid-write.
                var buffer = [UInt8](repeating: 0, count: 65_536)
                var received = [UInt8]()
                while true {
                    let count = read(client, &buffer, buffer.count)
                    if count <= 0 { break }
                    received += buffer[0..<count]
                    if Self.complete(received) { break }
                }
                let bytes = Array(response.utf8)
                _ = bytes.withUnsafeBufferPointer { write(client, $0.baseAddress, $0.count) }
                shutdown(client, shutWrite)
                close(client)
            }
            close(fd)
        }
        thread.start()
    }

    private static func complete(_ request: [UInt8]) -> Bool {
        let text = String(decoding: request, as: UTF8.self)
        guard let end = text.range(of: "\r\n\r\n") else { return false }
        let head = text[..<end.lowerBound].lowercased()
        guard let line = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
            let length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
        else { return true }
        return text[end.upperBound...].utf8.count >= length
    }

    /// A port nothing is listening on, so a connection is refused - a genuine
    /// transport failure, not an HTTP answer.
    static func closedPort() -> String {
        let fd = socket(AF_INET, streamSocket, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        close(fd)
        return "http://127.0.0.1:\(UInt16(bigEndian: bound.sin_port))"
    }
}

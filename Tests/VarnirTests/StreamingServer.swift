import Foundation

#if canImport(Glibc)
    import Glibc
    private let sockStream = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Darwin)
    import Darwin
    private let sockStream = SOCK_STREAM
#endif

/// A localhost HTTP server for a hostile node: every connection gets a 200
/// whose body never ends (`.forever`, a chunk every few milliseconds) or is
/// `.fixed(n)` bytes long. It counts the connections it accepted and the ones
/// it finished with. A client that merely stops waiting leaves its connection
/// open, so with `.forever` the server only finishes a connection when the
/// client CLOSES it (a failed write); `closed` staying behind `accepted` is a
/// leaked exchange. Plain POSIX sockets, so no server dependency enters the
/// package for its tests.
final class StreamingServer: @unchecked Sendable {
    enum Body { case forever, fixed(Int) }

    let url: String
    private let lock = NSLock()
    private var acceptedCount = 0
    private var closedCount = 0
    private let listener: Int32

    var accepted: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedCount
    }

    var closed: Int {
        lock.lock()
        defer { lock.unlock() }
        return closedCount
    }

    init(_ body: Body) {
        signal(SIGPIPE, SIG_IGN)
        let fd = socket(AF_INET, sockStream, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(fd, 256)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        url = "http://127.0.0.1:\(UInt16(bigEndian: bound.sin_port))"
        listener = fd
        Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                lock.lock()
                acceptedCount += 1
                lock.unlock()
                Thread { [self] in serve(client, body) }.start()
            }
        }.start()
    }

    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private static func write(_ client: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBufferPointer { Glibc_or_Darwin_write(client, $0.baseAddress, $0.count) }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    private func serve(_ client: Int32, _ body: Body) {
        // Read the request, headers and any body, before answering.
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var received = [UInt8]()
        while true {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            received += buffer[0..<count]
            let text = String(decoding: received, as: UTF8.self)
            guard let end = text.range(of: "\r\n\r\n") else { continue }
            let head = text[..<end.lowerBound].lowercased()
            if let line = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
                let want = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
                text[end.upperBound...].utf8.count < want
            {
                continue
            }
            break
        }
        var open = true
        switch body {
        case .forever:
            open = Self.write(
                client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
            let chunk = String(repeating: "[", count: 8_192)
            let framed = String(chunk.utf8.count, radix: 16) + "\r\n" + chunk + "\r\n"
            while open {
                open = Self.write(client, framed)
                if open { Thread.sleep(forTimeInterval: 0.004) }
            }
        case .fixed(let size):
            open = Self.write(
                client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(size)\r\n\r\n")
            var sent = 0
            let piece = String(repeating: " ", count: 65_536)
            while open && sent < size {
                let n = min(piece.utf8.count, size - sent)
                open = Self.write(client, String(piece.prefix(n)))
                sent += n
            }
        }
        close(client)
        lock.lock()
        closedCount += 1
        lock.unlock()
    }
}

#if canImport(Glibc)
    private func Glibc_or_Darwin_write(_ fd: Int32, _ buffer: UnsafePointer<UInt8>?, _ count: Int) -> Int {
        Glibc.write(fd, buffer, count)
    }
#else
    private func Glibc_or_Darwin_write(_ fd: Int32, _ buffer: UnsafePointer<UInt8>?, _ count: Int) -> Int {
        Darwin.write(fd, buffer, count)
    }
#endif

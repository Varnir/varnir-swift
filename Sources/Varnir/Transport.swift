import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
    // Linux: HTTP goes through AsyncHTTPClient, as upstream Activeledger's
    // own Connection does there. swift-corelibs-foundation's URLSession
    // refuses a status line with no reason phrase ("HTTP/1.1 200", which is
    // what Varnir's gateways write) as "Failed writing header", so every node
    // read as unreachable.
    import AsyncHTTPClient
    import NIOCore
    import NIOFoundationCompat
    import NIOHTTP1
#endif

/// The HTTP method, spelled as the vectors spell it.
public enum Verb: String, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
}

/// Which service a request is for.
///
/// Not cosmetic: Varnir speaks to two services. The GATEWAYS are a list,
/// walked until one answers, because one being down must not present as
/// "this identity does not exist" or as a rejected transaction. The API
/// (scanner-web) is one origin serving `/api/...`. A port that models one
/// base URL sends `/api` reads to a gateway and gets a 404 that looks like an
/// empty account.
public enum Base: String, Sendable {
    case gateway
    case api
}

/// One request, as the client wants it sent.
public struct Request: Equatable, Sendable {
    public var verb: Verb
    public var base: Base
    /// Absolute path including any query string, already percent-encoded.
    public var path: String
    /// The EXACT body text to send. Text rather than a value, because for a
    /// signed request these are the bytes the signature covers.
    public var body: String?
    public var headers: [(name: String, value: String)]
    /// A per-request timeout overriding the transport's default. A
    /// `Transport` that cannot honour it may ignore it.
    public var timeout: TimeInterval?

    public init(_ verb: Verb, _ base: Base, _ path: String) {
        self.verb = verb
        self.base = base
        self.path = path
        self.body = nil
        self.headers = []
        self.timeout = nil
    }

    public static func get(_ base: Base, _ path: String) -> Request { Request(.get, base, path) }

    /// Attaches a body and the content type that goes with it. `text/plain`
    /// is not a mistake where it is used: it keeps a browser's cross-origin
    /// POST a CORS "simple request", as the reference does for `/order`.
    public func withBody(_ body: String, contentType: String) -> Request {
        var copy = self
        copy.body = body
        copy.headers.append(("content-type", contentType))
        return copy
    }

    public func withHeader(_ name: String, _ value: String) -> Request {
        var copy = self
        copy.headers.append((name, value))
        return copy
    }

    public func withTimeout(_ timeout: TimeInterval) -> Request {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    public static func == (lhs: Request, rhs: Request) -> Bool {
        lhs.verb == rhs.verb && lhs.base == rhs.base && lhs.path == rhs.path && lhs.body == rhs.body
            && lhs.timeout == rhs.timeout && lhs.headers.map(\.name) == rhs.headers.map(\.name)
            && lhs.headers.map(\.value) == rhs.headers.map(\.value)
    }
}

/// What a host answered.
public struct Response: Equatable, Sendable {
    public var status: Int
    public var body: String
    /// Response headers, names lower-cased. Only what a caller reads (a
    /// rate limit's `retry-after`) needs to be here; a `Transport` may leave
    /// it empty.
    public var headers: [String: String]

    public init(status: Int, body: String, headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    public var isSuccess: Bool { (200..<300).contains(status) }
}

/// How requests reach Varnir.
///
/// A protocol rather than a concrete HTTP client, so a caller who already
/// has one - a proxy, a custom session, a test - can supply it, and so the
/// request a method issues can be asserted rather than mocked at the socket.
/// `HTTPTransport` is the default. Only `send` is required; the other three
/// have single-host defaults, which is the honest answer for a transport
/// with nothing to fail over to.
public protocol Transport: Sendable {
    /// Sends one request and returns the first answer. An answer includes a
    /// 4xx - the ledger reports a refusal inside a 200, and scanner-web puts
    /// the reason for a 403 in the body - so only "nobody answered" throws.
    func send(_ request: Request) async throws -> Response

    /// Sends the same request to EVERY gateway, returning each answer - for
    /// the places where the first answer is not the answer: posting and
    /// pruning a resting order (each gateway keeps its own book), and
    /// claiming a pregenerated wallet (a gateway with none left answers 200
    /// with an error body, so ordinary failover never triggers).
    func sendAll(_ request: Request) async -> [Result<Response, VarnirError>]

    /// A GET where the STATUS is the answer - `send`'s wallet-by-address
    /// lookup, where 404 means "not a Varnir address" and any other failure
    /// must not read the same way. Advances past any non-2xx, returns the
    /// first 2xx, and once every gateway has failed throws the LAST status
    /// seen (`VarnirError.status`), so 500-then-404 reports as not found.
    func getChecked(_ path: String) async throws -> Response

    /// Submits a signed transaction envelope, walking gateways on a
    /// TRANSPORT failure only: a connect error, a timeout, or a body that is
    /// not JSON. A non-2xx status whose body IS JSON is an ANSWER and stops
    /// the walk - Activeledger can report a rejection at any status, and
    /// offering a rejected transaction's bytes to another node is a known
    /// crash hazard. Returns the body, and whether an EARLIER node in this
    /// call failed at the transport level (it may have committed and only
    /// lost the reply).
    func submit(_ body: String) async throws -> (body: String, hadTransportFailure: Bool)

    /// Sends one request to ONE ledger node (a base URL from
    /// `Options.ledgerNodes`), with no failover and no gateway. Used for
    /// `POST /a/stream` quorum reads and for a tenant-tagged transfer, which
    /// the SDK sends to the nodes itself. Throws only when nobody answered;
    /// any status is an answer. The default refuses, so a custom transport
    /// that only knows gateways fails loudly rather than sending a node
    /// request to a gateway.
    func sendToNode(_ node: String, _ request: Request) async throws -> Response
}

extension Transport {
    public func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] {
        do {
            return [.success(try await send(request))]
        } catch let error as VarnirError {
            return [.failure(error)]
        } catch {
            return [.failure(.unreachable("\(error)"))]
        }
    }

    public func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        throw VarnirError.validation(
            "this Transport cannot reach ledger nodes directly (\(node)): implement sendToNode(_:_:), or use HTTPTransport")
    }

    public func getChecked(_ path: String) async throws -> Response {
        let response = try await send(.get(.gateway, path))
        guard response.isSuccess else {
            throw VarnirError.gatewayStatus(response.status, "gateway \(path) responded \(response.status)")
        }
        return response
    }

    public func submit(_ body: String) async throws -> (body: String, hadTransportFailure: Bool) {
        let response = try await send(Request(.post, .gateway, "/").withBody(body, contentType: "application/json"))
        return (response.body, false)
    }
}

/// The default transport over the configured hosts: `URLSession` on Apple
/// platforms, AsyncHTTPClient on Linux (where `session` is not used).
public final class HTTPTransport: Transport, @unchecked Sendable {
    public let gateways: [String]
    public let apiBaseURL: String?
    private let session: URLSession
    private let timeout: TimeInterval
    /// Replaces the socket for one host's exchange - the tests' seam, so the
    /// walk over hosts above it is the real one. Nil in normal use.
    let exchange: (@Sendable (_ host: String, _ request: Request) async throws -> Response)?

    public convenience init(
        gateways: [String], apiBaseURL: String? = nil, timeout: TimeInterval = 30, session: URLSession? = nil
    ) {
        self.init(gateways: gateways, apiBaseURL: apiBaseURL, timeout: timeout, session: session, exchange: nil)
    }

    init(
        gateways: [String], apiBaseURL: String?, timeout: TimeInterval, session: URLSession?,
        exchange: (@Sendable (_ host: String, _ request: Request) async throws -> Response)?
    ) {
        self.gateways = gateways
        self.apiBaseURL = apiBaseURL
        self.timeout = timeout
        self.exchange = exchange
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            self.session = URLSession(configuration: configuration)
        }
    }

    private func hosts(_ base: Base) throws -> [String] {
        switch base {
        case .gateway:
            guard !gateways.isEmpty else {
                throw VarnirError.validation("no gateway URLs are configured - set VarnirClient.Options.gateways")
            }
            return gateways
        case .api:
            guard let apiBaseURL, !apiBaseURL.isEmpty else {
                throw VarnirError.validation(
                    "this call goes to Varnir's own API, and no API base URL is configured - set "
                        + "VarnirClient.Options.apiBaseURL")
            }
            return [apiBaseURL]
        }
    }

    private func once(_ host: String, _ request: Request) async throws -> Response {
        if let exchange { return try await exchange(host, request) }
        let trimmed = host.hasSuffix("/") ? String(host.dropLast()) : host
        guard let url = URL(string: trimmed + request.path) else {
            throw VarnirError.validation("\(trimmed + request.path) is not a URL")
        }
        #if canImport(FoundationNetworking)
            var client = HTTPClientRequest(url: url.absoluteString)
            client.method = HTTPMethod(rawValue: request.verb.rawValue)
            for (name, value) in request.headers { client.headers.add(name: name, value: value) }
            if let body = request.body { client.body = .bytes(ByteBuffer(string: body)) }
            let seconds = request.timeout ?? timeout
            let response = try await Self.client.execute(client, timeout: .milliseconds(Int64(seconds * 1000)))
            let buffer = try await response.body.collect(upTo: Self.maxResponseBytes)
            var headers: [String: String] = [:]
            for (name, value) in response.headers { headers[name.lowercased()] = value }
            return Response(status: Int(response.status.code), body: String(buffer: buffer), headers: headers)
        #else
            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = request.verb.rawValue
            urlRequest.timeoutInterval = request.timeout ?? timeout
            for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
            if let body = request.body { urlRequest.httpBody = Data(body.utf8) }
            // `bytes(for:)` rather than a completion-handler `dataTask`: the body
            // is read through a hard cap (an endless reply would otherwise
            // grow without bound), and cancelling the Swift task - which the
            // node reader does at its deadline - cancels the URLSessionTask and
            // closes the connection. `timeoutInterval` alone is an IDLE timeout
            // that a trickling body never trips.
            let (bytes, response) = try await session.bytes(for: urlRequest)
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxResponseBytes {
                    throw VarnirError.unreachable("\(url) sent more than \(Self.maxResponseBytes) bytes")
                }
            }
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (name, value) in http?.allHeaderFields ?? [:] {
                if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
            }
            return Response(status: http?.statusCode ?? 0, body: String(decoding: data, as: UTF8.self), headers: headers)
        #endif
    }

    /// Longest reply body read, on every platform (spec rule 2). A longer body is no answer.
    private static let maxResponseBytes = 8 * 1024 * 1024

    #if canImport(FoundationNetworking)
        /// One client for the process. It never retries a connection that
        /// failed to open: this transport walks the hosts itself, and
        /// AsyncHTTPClient's default would hold a dead host until the whole
        /// request timeout before the next one was asked.
        private static let client: HTTPClient = {
            var configuration = HTTPClient.Configuration()
            configuration.connectionPool.retryConnectionEstablishment = false
            return HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
        }()
    #endif

    /// A transport error's text. AsyncHTTPClient's `localizedDescription` is a
    /// bare type name and error number; its description names the failure.
    private func describe(_ error: Error) -> String {
        #if canImport(FoundationNetworking)
            return error is VarnirError ? error.localizedDescription : String(describing: error)
        #else
            return error.localizedDescription
        #endif
    }

    public func send(_ request: Request) async throws -> Response {
        let hosts = try hosts(request.base)
        var last = ""
        for host in hosts {
            do {
                let response = try await once(host, request)
                // A 5xx is the host failing rather than Varnir answering, so
                // the next one is worth asking. Anything below is an answer.
                if response.status >= 500 {
                    last = "\(host) returned \(response.status)"
                    continue
                }
                return response
            } catch {
                last = "\(host): \(describe(error))"
            }
        }
        throw VarnirError.unreachable(
            "none of the \(hosts.count) hosts answered \(request.verb.rawValue) \(request.path) (\(last)) - this is "
                + "a transport failure, NOT an answer, and a write may or may not have landed")
    }

    public func sendToNode(_ node: String, _ request: Request) async throws -> Response {
        do {
            return try await once(node, request)
        } catch let error as VarnirError {
            throw error
        } catch {
            throw VarnirError.unreachable("\(node): \(describe(error))")
        }
    }

    public func sendAll(_ request: Request) async -> [Result<Response, VarnirError>] {
        let hosts: [String]
        do {
            hosts = try self.hosts(request.base)
        } catch let error as VarnirError {
            return [.failure(error)]
        } catch {
            return [.failure(.unreachable("\(error)"))]
        }
        var results: [Result<Response, VarnirError>] = []
        for host in hosts {
            do {
                results.append(.success(try await once(host, request)))
            } catch {
                results.append(.failure(.unreachable("\(host): \(describe(error))")))
            }
        }
        return results
    }

    public func getChecked(_ path: String) async throws -> Response {
        let hosts = try hosts(.gateway)
        let request = Request.get(.gateway, path)
        var lastStatus: Int?
        var lastDetail = ""
        for host in hosts {
            do {
                let response = try await once(host, request)
                if response.isSuccess { return response }
                lastStatus = response.status
                lastDetail = "\(host) responded \(response.status)"
            } catch {
                // A cancelled task stops the walk: that is not this host failing.
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastStatus = nil
                lastDetail = "\(host): \(describe(error))"
            }
        }
        let message = "None of the \(hosts.count) gateways answered GET \(path) - Last error: \(lastDetail)"
        if let lastStatus { throw VarnirError.gatewayStatus(lastStatus, message) }
        throw VarnirError.unreachable(message)
    }

    public func submit(_ body: String) async throws -> (body: String, hadTransportFailure: Bool) {
        let hosts = try hosts(.gateway)
        var hadTransportFailure = false
        var last = ""
        let request = Request(.post, .gateway, "/").withBody(body, contentType: "application/json")
        for host in hosts {
            do {
                let response = try await once(host, request)
                if (try? JSONValue.parse(response.body)) != nil {
                    return (response.body, hadTransportFailure)
                }
                hadTransportFailure = true
                last = "\(host) returned unreadable JSON (status \(response.status))"
            } catch {
                hadTransportFailure = true
                last = "\(host): \(describe(error))"
            }
        }
        throw VarnirError.unreachable(
            "none of the \(hosts.count) hosts answered / (\(last)) - this is a transport failure, NOT an answer, "
                + "and a write may or may not have landed"
        )
        // Any of them may have committed it and lost the reply.
        .repeatSafe(false)
    }
}

/// What the ledger did with a submitted transaction.
public struct LedgerReceipt: Sendable {
    public let umid: String
    /// Stream ids the transaction created. A held treasury proposal arrives
    /// as one of these rather than as an error.
    public let newStreams: [String]
    public let raw: JSONValue
}

/// The entry node's own answers that do not decide the transaction. Anchored:
/// a contract's refusal that merely quotes one of them is still a refusal.
private let notConfirmedPattern = #"^Result not confirmed\b"#
private let undecidedPattern =
    #"^(Transaction (Expired|Exists)\b|Could not check whether [0-9a-f]{64} was already accepted\b)"#

/// The umid an undecided answer names: the one the node resent the
/// transaction under when it says so.
private func umidNamed(_ error: String) -> String? {
    firstMatch(#"\(resent as ([0-9a-f]{64})\)$"#, in: error)?[1] ?? firstMatch("[0-9a-f]{64}", in: error)?[0]
}

/// The rejection for a node's answer in which nothing committed.
///
/// Every error is read: an undecided one is the message wherever it is in the
/// list, so the code is never that of the refusal beside it (a caller would
/// act on that). The one exception is onboarding's "Stream Name Exists": that
/// name is taken whatever became of this transaction.
private func rejection(of answer: JSONValue, hadTransportFailure: Bool) -> VarnirError {
    let summary = answer["$summary"]
    let errors = (summary["errors"].arrayValue ?? []).map { item in
        item.isNull ? "" : item.stringValue ?? (try? item.canonicalString) ?? "\(item)"
    }
    let undecided =
        errors.first { firstMatch(notConfirmedPattern, in: $0) != nil }
        ?? errors.first { firstMatch(undecidedPattern, in: $0) != nil }
    var error: VarnirError
    if let undecided {
        let exists = errors.first { $0.lowercased().contains("stream name exists") }
        error = .fromRejection(exists ?? undecided, afterTransportFailure: true)
        error.umid = umidNamed(undecided)
        error.errors = errors
    } else if let first = errors.first {
        error = .fromRejection(first, afterTransportFailure: hadTransportFailure)
        error.errors = errors
    } else {
        let said =
            summary.objectValue != nil
            ? "the ledger answered no commits and no errors"
            : "the node answered without a result (\(((try? answer.canonicalString) ?? "").prefix(200)))"
        error = .fromRejection("\(said): the outcome is unknown", afterTransportFailure: true)
        error.errors = [error.message]
    }
    return error
}

/// Reads a node's answer to a submitted transaction.
///
/// COMMIT DECIDES SUCCESS, NOT ERRORS. `$summary.errors` can be non-empty on
/// a transaction that committed perfectly well - a node that voted late, or
/// disagreed and lost, still lands in that array. Reading it as the failure
/// test makes a successful payment look failed, and the natural next move is
/// to send it again: that double-send has been observed on the live network.
/// `commit` counts committing nodes and is 1 on a clean success, so the test
/// is `> 0`. The HTTP status is not the outcome either.
public func readLedgerResponse(_ body: String, hadTransportFailure: Bool) throws -> LedgerReceipt {
    let parsed: JSONValue
    do {
        parsed = try JSONValue.parse(body)
    } catch {
        throw VarnirError.validation("the node returned unreadable JSON: \(error)")
    }
    let summary = parsed["$summary"]
    guard (summary["commit"].intValue ?? 0) > 0 else {
        throw rejection(of: parsed, hadTransportFailure: hadTransportFailure)
    }
    let newStreams = (parsed["$streams"]["new"].arrayValue ?? []).compactMap { $0["id"].nonEmptyString }
    return LedgerReceipt(umid: parsed["$umid"].stringValue ?? "", newStreams: newStreams, raw: parsed)
}

/// JavaScript's `encodeURIComponent`, so a path segment matches the
/// reference byte for byte. `listLedgerKeys` reads `<identity>:stream`, and
/// the colon has to arrive as `%3A` or the gateway routes it elsewhere.
public func encodeURIComponent(_ value: String) -> String {
    let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8)
    var out = ""
    for byte in value.utf8 {
        if unreserved.contains(byte) {
            out.append(Character(Unicode.Scalar(byte)))
        } else {
            out += String(format: "%%%02X", byte)
        }
    }
    return out
}

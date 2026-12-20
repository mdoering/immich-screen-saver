import Foundation
import Synchronization

/// A request seen by a ``StubServer``.
public struct RecordedRequest: Sendable {
    public let method: String
    public let path: String
    public let query: String?
    public let headers: [String: String]
    public let body: Data?

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// One fake server, identified by a unique host so tests running in parallel never share state.
///
/// Stubs are keyed by `path` or `path?query`; an exact `path?query` stub wins over a plain `path` stub.
/// Unstubbed requests get a 404.
public final class StubServer: Sendable {
    enum Reply: Sendable {
        case response(status: Int, body: Data, delay: Duration)
        case failure(URLError.Code)
        /// Never answers, like a server that accepts the connection and then hangs.
        case hang
        /// Answers with a redirect to `location`.
        case redirect(status: Int, location: URL)
    }

    public let host: String
    public var baseURL: URL { URL(string: "https://\(host)")! }

    private let replies = Mutex<[String: Reply]>([:])
    private let log = Mutex<[RecordedRequest]>([])

    public init() {
        host = "\(UUID().uuidString.lowercased()).immich.example.test"
        StubURLProtocol.register(self)
    }

    public var requests: [RecordedRequest] { log.withLock { $0 } }

    public func respond(_ key: String, status: Int = 200, body: Data = Data(), delay: Duration = .zero) {
        replies.withLock { $0[key] = .response(status: status, body: body, delay: delay) }
    }

    public func respond(_ key: String, status: Int = 200, json: String) {
        respond(key, status: status, body: Data(json.utf8))
    }

    public func respond(_ key: String, fixture version: String, _ name: String) {
        respond(key, body: Fixture.data(version, name))
    }

    /// Fails the request at transport level, like a refused connection.
    public func fail(_ key: String, code: URLError.Code) {
        replies.withLock { $0[key] = .failure(code) }
    }

    /// Never answers the request.
    public func hang(_ key: String) {
        replies.withLock { $0[key] = .hang }
    }

    /// Answers with a redirect (302 by default) to `location`.
    public func redirect(_ key: String, to location: URL, status: Int = 302) {
        replies.withLock { $0[key] = .redirect(status: status, location: location) }
    }

    /// Serves the standard fixture set for an Immich version (`v3` or `v4`).
    public func serve(version: String) {
        respond("/api/server/version", fixture: version, "server-version")
        respond("/api/albums", fixture: version, "albums")
        respond("/api/albums?shared=true", body: Data("[]".utf8))
        respond("/api/search/random", fixture: version, "random")
        respond("/api/faces", fixture: version, "faces")
    }

    func handle(_ request: URLRequest) -> Reply {
        let url = request.url
        let path = url?.path ?? ""
        let query = url?.query
        log.withLock {
            $0.append(
                RecordedRequest(
                    method: request.httpMethod ?? "GET", path: path, query: query,
                    headers: request.allHTTPHeaderFields ?? [:], body: request.bodyData))
        }
        return replies.withLock { replies in
            if let query, let exact = replies["\(path)?\(query)"] { return exact }
            return replies[path] ?? .response(status: 404, body: Data(#"{"message":"Not Found"}"#.utf8), delay: .zero)
        }
    }
}

public final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = Mutex<[String: StubServer]>([:])

    static func register(_ server: StubServer) {
        servers.withLock { $0[server.host] = server }
    }

    public override class func canInit(with request: URLRequest) -> Bool { true }
    public override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// Set by `stopLoading`, so a delayed answer is not delivered after the request was cancelled.
    private let stopped = Mutex(false)

    public override func startLoading() {
        guard let url = request.url, let host = url.host,
            let server = Self.servers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch server.handle(request) {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .hang:
            break
        case .redirect(let status, let location):
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": location.absoluteString])!
            var next = request
            next.url = location
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // Reached when the redirect is refused: the redirect response is the answer.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .response(let status, let body, let delay):
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            let deliver: @Sendable () -> Void = { [self] in
                guard !stopped.withLock({ $0 }) else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
            if delay == .zero {
                deliver()
            } else {
                let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { deliver() }
            }
        }
    }

    public override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

extension URLRequest {
    /// URLSession hands bodies to URLProtocol as a stream.
    fileprivate var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// A session whose traffic is answered by ``StubServer`` instances instead of the network.
public func stubbedSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
}

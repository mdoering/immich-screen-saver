import Foundation
import Synchronization

public final class ImmichClient: Sendable {
    /// How long the version probe waits for an address before trying the next one.
    public static let defaultProbeTimeout: Duration = .seconds(3)

    private struct Active: Sendable {
        let base: URL
        let version: ServerVersion
    }

    /// The probe in flight, shared by every `connect()` caller that arrives while it runs.
    private struct Probing: Sendable {
        var id = 0
        var task: Task<Void, Never>?
        var waiters: [Int: CheckedContinuation<ServerVersion, any Error>] = [:]
        /// Callers cancelled before their continuation was registered.
        var cancelledEarly: Set<Int> = []
        var nextWaiter = 0
    }

    private let endpoint: ServerEndpoint
    private let apiKey: String
    private let session: URLSession
    private let probeTimeout: Duration
    private let active = Mutex<Active?>(nil)
    private let probing = Mutex(Probing())

    public init(
        endpoint: ServerEndpoint, apiKey: String, session: URLSession = .immichDefault,
        probeTimeout: Duration = ImmichClient.defaultProbeTimeout
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.session = session
        self.probeTimeout = probeTimeout
    }

    // MARK: Public API

    /// Probes the primary URL, then the fallback, for `/api/server/version` (without the API key: the endpoint
    /// is public). Each address gets `probeTimeout`. Only connection-level failures move on to the fallback; an
    /// HTTP error from a reachable server is reported as is. Remembers the first URL that answers.
    ///
    /// Callers that arrive while a probe runs join it rather than probing again. A cancelled caller returns at
    /// once; the probe is cancelled when no caller is left.
    public func connect() async throws -> ServerVersion {
        let waiter = probing.withLock { state in
            state.nextWaiter += 1
            return state.nextWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                join(waiter, continuation)
            }
        } onCancel: {
            leave(waiter)
        }
    }

    private func join(_ waiter: Int, _ continuation: CheckedContinuation<ServerVersion, any Error>) {
        let cancelled = probing.withLock { state in
            if state.cancelledEarly.remove(waiter) != nil { return true }
            state.waiters[waiter] = continuation
            if state.task == nil {
                state.id += 1
                let id = state.id
                state.task = Task { await self.runProbe(id) }
            }
            return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()) }
    }

    private func leave(_ waiter: Int) {
        let (continuation, orphan) = probing.withLock { state -> (CheckedContinuation<ServerVersion, any Error>?, Task<Void, Never>?) in
            guard let continuation = state.waiters.removeValue(forKey: waiter) else {
                state.cancelledEarly.insert(waiter)
                return (nil, nil)
            }
            guard state.waiters.isEmpty, let task = state.task else { return (continuation, nil) }
            // Nobody waits any more: stop probing, and let the next caller start afresh.
            state.task = nil
            return (continuation, task)
        }
        continuation?.resume(throwing: CancellationError())
        orphan?.cancel()
    }

    private func runProbe(_ id: Int) async {
        let result: Result<ServerVersion, any Error>
        do {
            result = .success(try await probe())
        } catch {
            result = .failure(error)
        }
        let waiters = probing.withLock { state -> [CheckedContinuation<ServerVersion, any Error>] in
            guard state.id == id, state.task != nil else { return [] }
            state.task = nil
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(with: result) }
    }

    private func probe() async throws -> ServerVersion {
        var lastFailure: URLError?
        for base in [endpoint.primary] + (endpoint.fallback.map { [$0] } ?? []) {
            do {
                let data = try await withTimeout(probeTimeout) {
                    try await self.send(base: base, method: "GET", path: "/api/server/version", authenticated: false)
                }
                let version = try decode(ServerVersion.self, from: data)
                guard version >= .minimumSupported else { throw ImmichError.serverTooOld(version) }
                active.withLock { $0 = Active(base: base, version: version) }
                return version
            } catch let error as URLError where Self.isConnectionLevel(error) {
                lastFailure = error
            } catch {
                throw Self.translate(error)
            }
        }
        throw ImmichError.unreachable(underlying: lastFailure?.localizedDescription ?? "no server URL")
    }

    /// Runs `operation`, failing with `URLError(.timedOut)` once `timeout` passes.
    private func withTimeout(_ timeout: Duration, _ operation: @escaping @Sendable () async throws -> Data)
        async throws -> Data
    {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let data = try await group.next() else { throw CancellationError() }
            return data
        }
    }

    /// Owned plus shared albums, de-duplicated by id.
    public func albums() async throws -> [Album] {
        async let owned: [Album] = get("/api/albums")
        async let shared: [Album] = get("/api/albums", query: [URLQueryItem(name: "shared", value: "true")])
        var seen = Set<String>()
        return try await (owned + shared).filter { seen.insert($0.id).inserted }
    }

    public func randomAssets(_ request: RandomSearchRequest) async throws -> [Asset] {
        let body = try JSONEncoder().encode(request)
        return try await get("/api/search/random", method: "POST", body: body)
    }

    public func faces(assetID: String) async throws -> [FaceBox] {
        try await get("/api/faces", query: [URLQueryItem(name: "id", value: assetID)])
    }

    public func imageData(assetID: String, variant: ImageVariant) async throws -> Data {
        let (base, version) = try await activeServer()
        let target = APIVersionAdapter.imagePath(assetID: assetID, variant: variant, version: version)
        do {
            return try await send(base: base, method: "GET", path: target.path, query: target.query)
        } catch {
            throw Self.translate(error)
        }
    }

    // MARK: Plumbing

    private func get<T: Decodable>(
        _ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> T {
        let (base, _) = try await activeServer()
        do {
            let data = try await send(base: base, method: method, path: path, query: query, body: body)
            return try decode(T.self, from: data)
        } catch {
            throw Self.translate(error)
        }
    }

    /// The remembered server, connecting first if `connect()` has not run yet.
    private func activeServer() async throws -> (URL, ServerVersion) {
        if let current = active.withLock({ $0 }) { return (current.base, current.version) }
        let version = try await connect()
        guard let current = active.withLock({ $0 }) else { throw ImmichError.notConfigured }
        return (current.base, version)
    }

    /// Performs one request. Throws `URLError` for transport failures and `ImmichError` for HTTP failures.
    /// Redirects are followed only within the server (`RedirectPolicy`); a refused one surfaces as `.http(3xx)`.
    private func send(
        base: URL, method: String, path: String, query: [URLQueryItem] = [], body: Data? = nil,
        authenticated: Bool = true
    ) async throws -> Data {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw ImmichError.notConfigured
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = basePath + path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ImmichError.notConfigured }

        var request = URLRequest(url: url)
        request.httpMethod = method
        if authenticated { request.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request, delegate: RedirectPolicy(origin: url))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw ImmichError.unauthorized
        case 403: throw ImmichError.forbidden(permission: Self.missingPermission(in: data))
        default: throw ImmichError.http(status: http.statusCode)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder.immich().decode(type, from: data)
        } catch {
            throw ImmichError.decoding(String(describing: error))
        }
    }

    private static func isConnectionLevel(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .timedOut, .cannotFindHost, .dnsLookupFailed,
            .networkConnectionLost, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    /// Maps transport errors to `ImmichError`; cancellation stays a `CancellationError`.
    private static func translate(_ error: Error) -> Error {
        if error is ImmichError || error is CancellationError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return CancellationError()
            case .appTransportSecurityRequiresSecureConnection: return ImmichError.insecureTransportBlocked
            default: return ImmichError.unreachable(underlying: urlError.localizedDescription)
            }
        }
        return ImmichError.unreachable(underlying: error.localizedDescription)
    }

    /// Extracts `asset.view` from `{"message":"Missing required permission: asset.view"}`.
    private static func missingPermission(in data: Data) -> String? {
        struct Body: Decodable { let message: String? }
        guard let message = (try? JSONDecoder().decode(Body.self, from: data))?.message else { return nil }
        let prefix = "Missing required permission:"
        guard message.hasPrefix(prefix) else { return nil }
        let permission = message.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return permission.isEmpty ? nil : permission
    }
}

/// Follows a redirect only within the server the request went to: the same host and port, or from `http` to
/// `https` on the same host. Anything else is refused, so the API key never travels to another host, and the
/// redirect response itself becomes the answer.
public final class RedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    private let origin: URL

    init(origin: URL) {
        self.origin = origin
    }

    public static func allows(from origin: URL, to target: URL) -> Bool {
        guard let fromScheme = origin.scheme?.lowercased(), let toScheme = target.scheme?.lowercased(),
            let fromHost = origin.host()?.lowercased(), let toHost = target.host()?.lowercased(),
            fromHost == toHost
        else { return false }
        switch (fromScheme, toScheme) {
        case ("https", "https"), ("http", "http"):
            return port(of: origin, scheme: fromScheme) == port(of: target, scheme: toScheme)
        case ("http", "https"):
            return true
        default:
            return false
        }
    }

    private static func port(of url: URL, scheme: String) -> Int? {
        url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let target = request.url, Self.allows(from: origin, to: target) else { return nil }
        return request
    }
}

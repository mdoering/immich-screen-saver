import Foundation
import Synchronization

public final class ImmichClient: Sendable {
    private struct Active: Sendable {
        let base: URL
        let version: ServerVersion
    }

    private let endpoint: ServerEndpoint
    private let apiKey: String
    private let session: URLSession
    private let active = Mutex<Active?>(nil)

    public init(endpoint: ServerEndpoint, apiKey: String, session: URLSession = .immichDefault) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.session = session
    }

    // MARK: Public API

    /// Probes the primary URL, then the fallback, for `/api/server/version`.
    /// Only connection-level failures move on to the fallback; an HTTP error from a
    /// reachable server is reported as is. Remembers the first URL that answers.
    public func connect() async throws -> ServerVersion {
        var lastFailure: URLError?
        for base in [endpoint.primary] + (endpoint.fallback.map { [$0] } ?? []) {
            do {
                let data = try await send(base: base, method: "GET", path: "/api/server/version")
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
    private func send(
        base: URL, method: String, path: String, query: [URLQueryItem] = [], body: Data? = nil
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
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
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

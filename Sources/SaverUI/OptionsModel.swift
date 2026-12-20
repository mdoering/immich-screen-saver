import Foundation
import ImmichKit
import MapKit
import Observation
import SaverCore

/// The main saver's photo cache, as the Options sheet sees it. The engine implements it, so clearing can tear
/// the running pipeline down first.
@MainActor
public protocol CacheControlling: AnyObject {
    func usageBytes() async -> Int64
    func clear() async throws
}

extension SaverEngine: CacheControlling {}

/// The outcome of the Options sheet's connection test.
public enum ConnectionResult: Equatable, Sendable {
    /// The server answered, is new enough, and accepted the API key.
    case ok(ServerVersion, albumCount: Int)
    case failed(message: String)
}

/// Finds places for the home location. Stubbed in tests; the default asks Apple Maps.
public typealias HomeSearch = @Sendable (String) async -> [HomeLocation]

/// State and rules of the Options sheet: edits a copy of the stored settings and writes them back on `save()`.
/// The API key goes to the `SecretStore`, never into the settings JSON.
@MainActor @Observable
public final class OptionsModel {
    /// The cache limits offered, in decimal bytes.
    public static let cacheLimitChoices: [Int64] = [500_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000, 10_000_000_000]

    public var settings: SaverSettings
    public var apiKey: String
    /// The address fields are text so they can be edited freely; `save()` turns them into URLs.
    public var serverURLText: String
    public var fallbackURLText: String
    /// Show only the selected albums, rather than the whole library.
    public var useAlbums: Bool
    public private(set) var albums: [Album] = []
    public private(set) var connectionResult: ConnectionResult?
    public private(set) var isTesting = false
    public private(set) var cacheUsageText = "Calculating…"
    public var validationError: String?

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let cache: any CacheControlling
    @ObservationIgnored private let clientFactory: @Sendable (ServerEndpoint, String) -> ImmichClient
    @ObservationIgnored private let onSave: @MainActor () -> Void
    @ObservationIgnored private let homeSearch: HomeSearch

    public init(
        store: any SettingsStore,
        secrets: any SecretStore,
        cache: any CacheControlling,
        clientFactory: @escaping @Sendable (ServerEndpoint, String) -> ImmichClient,
        onSave: @escaping @MainActor () -> Void = { SaverEngine.shared.reloadSettings() },
        homeSearch: @escaping HomeSearch = OptionsModel.searchAppleMaps
    ) {
        let settings = store.load()
        self.store = store
        self.secrets = secrets
        self.cache = cache
        self.clientFactory = clientFactory
        self.onSave = onSave
        self.homeSearch = homeSearch
        self.settings = settings
        apiKey = secrets.apiKey() ?? ""
        serverURLText = settings.serverURL?.absoluteString ?? ""
        fallbackURLText = settings.fallbackURL?.absoluteString ?? ""
        useAlbums = !settings.albumIDs.isEmpty
    }

    // MARK: Connection

    /// Whether there is enough to try a connection.
    public var canTest: Bool {
        Self.parseURL(serverURLText) != nil && !trimmedKey.isEmpty
    }

    /// Probes the server, then lists the albums, which needs the key: the version endpoint answers without one.
    @discardableResult
    public func testConnection() async -> ConnectionResult {
        guard let primary = Self.parseURL(serverURLText), !trimmedKey.isEmpty else {
            return finish(.failed(message: Self.message(for: .notConfigured)))
        }
        let fallback = Self.parseURL(fallbackURLText)
        let client = clientFactory(ServerEndpoint(primary: primary, fallback: fallback), trimmedKey)
        isTesting = true
        defer { isTesting = false }
        do {
            let version = try await client.connect()
            let found = try await client.albums()
            albums = found.sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
            return finish(.ok(version, albumCount: found.count))
        } catch let error as ImmichError {
            return finish(.failed(message: Self.message(for: error)))
        } catch {
            return finish(.failed(message: Self.message(for: .unreachable(underlying: error.localizedDescription))))
        }
    }

    private func finish(_ result: ConnectionResult) -> ConnectionResult {
        connectionResult = result
        return result
    }

    public static func message(for error: ImmichError) -> String {
        switch error {
        case .unreachable:
            "Can't reach the server. Check the address and that this Mac can reach it."
        case .insecureTransportBlocked:
            SaverEngine.insecureTransportMessage
        case .unauthorized:
            "The API key was rejected."
        case .forbidden(let permission):
            "The API key is missing the \"\(permission ?? "required")\" permission."
        case .serverTooOld(let version):
            "Immich \(version) is too old. This screen saver needs Immich 3.0 or later."
        case .http(let status):
            "The server answered with error \(status)."
        case .decoding:
            "The server's answer wasn't understood. Check the address."
        case .notConfigured:
            "Enter the server address and API key."
        }
    }

    // MARK: Albums

    public func isSelected(albumID: String) -> Bool {
        settings.albumIDs.contains(albumID)
    }

    public func setSelected(albumID: String, _ selected: Bool) {
        if selected {
            if !settings.albumIDs.contains(albumID) { settings.albumIDs.append(albumID) }
        } else {
            settings.albumIDs.removeAll { $0 == albumID }
        }
    }

    // MARK: Home location

    public func searchHome(_ query: String) async -> [HomeLocation] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return await homeSearch(trimmed)
    }

    /// Up to five places for a free-text query, labelled with the name and the town.
    @Sendable
    public static func searchAppleMaps(_ query: String) async -> [HomeLocation] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        guard let response = try? await MKLocalSearch(request: request).start() else { return [] }
        return response.mapItems.prefix(5).map { item in
            let coordinate = item.location.coordinate
            let name = item.name ?? ""
            let town = item.addressRepresentations?.cityName
            let label = [name, town].compactMap { $0 }.filter { !$0.isEmpty }.reduce(into: [String]()) {
                if !$0.contains($1) { $0.append($1) }
            }
            return HomeLocation(
                latitude: coordinate.latitude, longitude: coordinate.longitude,
                label: label.isEmpty ? "Chosen place" : label.joined(separator: ", "))
        }
    }

    // MARK: Cache

    /// The limits to offer: the standard ones, plus a stored limit that is not among them.
    public var cacheLimitOptions: [Int64] {
        var options = Self.cacheLimitChoices
        if !options.contains(settings.cacheLimitBytes) { options.append(settings.cacheLimitBytes) }
        return options.sorted()
    }

    public static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public func refreshCacheUsage() async {
        cacheUsageText = Self.sizeText(await cache.usageBytes())
    }

    public func clearCache() async {
        do {
            try await cache.clear()
        } catch {
            validationError = "The cache could not be cleared: \(error.localizedDescription)"
        }
        await refreshCacheUsage()
    }

    // MARK: Save

    /// Validates, stores settings and key separately, then tells the engine. Returns false, with
    /// `validationError` set and nothing stored, when something is wrong.
    @discardableResult
    public func save() -> Bool {
        guard let primary = Self.parseURL(serverURLText) else {
            return reject("Enter the server address, starting with http:// or https://.")
        }
        let fallbackText = fallbackURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        var fallback: URL?
        if !fallbackText.isEmpty {
            guard let url = Self.parseURL(fallbackText) else {
                return reject("The fallback address must start with http:// or https://.")
            }
            fallback = url
        }
        guard !trimmedKey.isEmpty else { return reject("Enter the API key.") }
        if useAlbums, settings.albumIDs.isEmpty {
            return reject("Choose at least one album, or show the whole library.")
        }

        var result = settings
        result.serverURL = primary
        result.fallbackURL = fallback
        if !useAlbums { result.albumIDs = [] }
        let range = SaverSettings.secondsPerPhotoRange
        result.secondsPerPhoto = min(max(result.secondsPerPhoto, range.lowerBound), range.upperBound)
        if !result.showInfoLine { result.showMiniMap = false }

        secrets.setAPIKey(trimmedKey)
        store.save(result)
        validationError = nil
        onSave()
        return true
    }

    private func reject(_ message: String) -> Bool {
        validationError = message
        return false
    }

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An http or https URL with a host, or nil.
    static func parseURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty
        else { return nil }
        return url
    }
}

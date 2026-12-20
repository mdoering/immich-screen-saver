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
    /// The server answered, is new enough, and the API key may pick and view photos. `albumCount` is nil when
    /// the albums can't be listed, which only matters for selected albums; `note` then says why.
    case ok(ServerVersion, albumCount: Int?, note: String? = nil)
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
    public var apiKey: String { didSet { if apiKey != oldValue { connectionInputsChanged() } } }
    /// The address fields are text so they can be edited freely; `save()` turns them into URLs.
    public var serverURLText: String { didSet { if serverURLText != oldValue { connectionInputsChanged() } } }
    public var fallbackURLText: String { didSet { if fallbackURLText != oldValue { connectionInputsChanged() } } }
    /// Show only the selected albums, rather than the whole library.
    public var useAlbums: Bool
    public private(set) var albums: [Album] = []
    public private(set) var connectionResult: ConnectionResult?
    public private(set) var isTesting = false
    public private(set) var cacheUsageText = "Calculating…"
    public private(set) var isClearingCache = false
    public var validationError: String?
    /// Why the cache could not be cleared; shown beside the cache controls.
    public private(set) var cacheError: String?
    /// True once `albums` came from a successful test of the current address and key.
    @ObservationIgnored private var albumsLoaded = false
    /// Counts started tests and edits, so an outdated test result is dropped.
    @ObservationIgnored private var testGeneration = 0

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

    /// Checks what the saver needs: the server (version probe), then with the key the album list (`album.read`,
    /// only a note when the whole library is shown), a random photo with the saver's own filter (`asset.read`)
    /// and that photo's preview (`asset.view`). A result that an edit or a newer test has overtaken is returned
    /// but not recorded. After a success the selection drops albums the server no longer has.
    @discardableResult
    public func testConnection() async -> ConnectionResult {
        testGeneration += 1
        let generation = testGeneration
        guard let primary = Self.parseURL(serverURLText), !trimmedKey.isEmpty else {
            return finish(.failed(message: Self.message(for: .notConfigured)), generation: generation)
        }
        let fallbackText = fallbackURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = Self.parseURL(fallbackText)
        if !fallbackText.isEmpty, fallback == nil {
            validationError = Self.invalidFallbackMessage
            return finish(.failed(message: Self.invalidFallbackMessage), generation: generation)
        }
        let client = clientFactory(ServerEndpoint(primary: primary, fallback: fallback), trimmedKey)
        isTesting = true
        do {
            let version = try await client.connect()
            var found: [Album]?
            var note: String?
            do {
                found = try await client.albums()
            } catch let ImmichError.forbidden(permission) where !useAlbums {
                note = "Albums can't be listed: the API key is missing the \"\(permission ?? "album.read")\" permission."
            }
            try await Self.checkPhotoAccess(client)
            let result = ConnectionResult.ok(version, albumCount: found?.count, note: note)
            guard generation == testGeneration else { return result }
            if let found {
                albums = found.sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
                albumsLoaded = true
                let known = Set(found.map(\.id))
                settings.albumIDs.removeAll { !known.contains($0) }
            } else {
                albums = []
                albumsLoaded = false
            }
            return finish(result, generation: generation)
        } catch let error as ImmichError {
            return finish(.failed(message: Self.message(for: error)), generation: generation)
        } catch {
            return finish(
                .failed(message: Self.message(for: .unreachable(underlying: error.localizedDescription))),
                generation: generation)
        }
    }

    /// Picks one random photo the way the saver does (`asset.read`) and loads its preview (`asset.view`). A
    /// preview that is missing for that one photo (a 404, say) proves nothing about the key and is ignored.
    private static func checkPhotoAccess(_ client: ImmichClient) async throws {
        let photos = try await client.randomAssets(RandomSearchRequest(size: 1))
        guard let photo = photos.first(where: { $0.type == .image }) else { return }
        do {
            _ = try await client.imageData(assetID: photo.id, variant: .preview)
        } catch let error as ImmichError {
            switch error {
            case .http, .decoding: return
            default: throw error
            }
        }
    }

    private func finish(_ result: ConnectionResult, generation: Int) -> ConnectionResult {
        guard generation == testGeneration else { return result }
        connectionResult = result
        isTesting = false
        return result
    }

    /// An edit of the address or key makes the last result, and the albums it loaded, stale.
    private func connectionInputsChanged() {
        testGeneration += 1
        isTesting = false
        connectionResult = nil
        albums = []
        albumsLoaded = false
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

    /// Selected albums that exist: once the list is loaded, ids it does not contain do not count.
    public var selectedAlbumCount: Int {
        albumsLoaded ? Set(settings.albumIDs).intersection(albums.map(\.id)).count : settings.albumIDs.count
    }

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
        guard !isClearingCache else { return }
        isClearingCache = true
        cacheError = nil
        do {
            try await cache.clear()
        } catch {
            cacheError = "The cache could not be cleared: \(error.localizedDescription)"
        }
        await refreshCacheUsage()
        isClearingCache = false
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
                return reject(Self.invalidFallbackMessage)
            }
            fallback = url
        }
        guard !trimmedKey.isEmpty else { return reject("Enter the API key.") }
        var result = settings
        if albumsLoaded {
            let known = Set(albums.map(\.id))
            result.albumIDs.removeAll { !known.contains($0) }
        }
        if useAlbums, result.albumIDs.isEmpty {
            return reject("Choose at least one album, or show the whole library.")
        }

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

    private static let invalidFallbackMessage = "The fallback address must start with http:// or https://."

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

import AppKit
import Foundation
import ImmichKit
import SaverCore
import Synchronization
import Testing
import TestSupport

@testable import SaverUI

private final class MemorySettingsStore: SettingsStore {
    private let stored: Mutex<SaverSettings>
    private let saves = Mutex(0)

    init(_ settings: SaverSettings = SaverSettings()) {
        stored = Mutex(settings)
    }

    var saveCount: Int { saves.withLock { $0 } }
    func load() -> SaverSettings { stored.withLock { $0 } }
    func save(_ settings: SaverSettings) {
        stored.withLock { $0 = settings }
        saves.withLock { $0 += 1 }
    }
}

private final class MemorySecretStore: SecretStore {
    private let key: Mutex<String?>

    init(_ key: String? = nil) {
        self.key = Mutex(key)
    }

    func apiKey() -> String? { key.withLock { $0 } }
    func setAPIKey(_ key: String?) { self.key.withLock { $0 = key } }
}

@MainActor
private final class FakeCache: CacheControlling {
    var bytes: Int64 = 1_500_000_000
    var clearCount = 0
    var clearFails = false

    func usageBytes() async -> Int64 { bytes }
    func clear() async throws {
        clearCount += 1
        if clearFails { throw CocoaError(.fileWriteNoPermission) }
        bytes = 0
    }
}

@MainActor
private struct Rig {
    let store: MemorySettingsStore
    let secrets: MemorySecretStore
    let cache = FakeCache()
    let model: OptionsModel
    let saved: SavedCounter

    @MainActor final class SavedCounter { var count = 0 }

    init(settings: SaverSettings = SaverSettings(), key: String? = nil, server: StubServer? = nil) {
        store = MemorySettingsStore(settings)
        secrets = MemorySecretStore(key)
        let counter = SavedCounter()
        saved = counter
        model = OptionsModel(
            store: store, secrets: secrets, cache: cache,
            clientFactory: { endpoint, key in ImmichClient(endpoint: endpoint, apiKey: key, session: stubbedSession()) },
            onSave: { counter.count += 1 })
    }
}

@MainActor
@Suite struct OptionsModelTests {
    @Test func saveRejectsMissingURLOrKey() {
        let rig = Rig()
        rig.model.serverURLText = ""
        rig.model.apiKey = "key"
        #expect(!rig.model.save())
        #expect(rig.model.validationError != nil)

        rig.model.serverURLText = "https://immich.example.test"
        rig.model.apiKey = "   "
        #expect(!rig.model.save())
        #expect(rig.model.validationError != nil)

        #expect(rig.store.saveCount == 0)
        #expect(rig.secrets.apiKey() == nil)
        #expect(rig.saved.count == 0)
    }

    @Test func saveRejectsNonHTTPScheme() {
        let rig = Rig()
        rig.model.apiKey = "key"
        rig.model.serverURLText = "ftp://x"
        #expect(!rig.model.save())
        #expect(rig.model.validationError != nil)

        rig.model.serverURLText = "immich.example.test"
        #expect(!rig.model.save())

        rig.model.serverURLText = "https://immich.example.test"
        rig.model.fallbackURLText = "ftp://nas"
        #expect(!rig.model.save())
        #expect(rig.store.saveCount == 0)
    }

    @Test func albumsModeNeedsAnAlbum() {
        let rig = Rig()
        rig.model.serverURLText = "https://immich.example.test"
        rig.model.apiKey = "key"
        rig.model.useAlbums = true
        #expect(!rig.model.save())
        #expect(rig.model.validationError == "Choose at least one album, or show the whole library.")

        rig.model.setSelected(albumID: "a1", true)
        #expect(rig.model.save())
        #expect(rig.store.load().albumIDs == ["a1"])
    }

    @Test func wholeLibraryClearsSelectedAlbums() {
        var settings = SaverSettings(serverURL: URL(string: "https://immich.example.test"), albumIDs: ["a1"])
        settings.favoritesOnly = true
        let rig = Rig(settings: settings, key: "key")
        #expect(rig.model.useAlbums)
        rig.model.useAlbums = false
        #expect(rig.model.save())
        #expect(rig.store.load().albumIDs.isEmpty)
        #expect(rig.store.load().favoritesOnly)
    }

    @Test func connectionMessagesMatchCopy() {
        let cases: [(ImmichError, String)] = [
            (
                .unreachable(underlying: "x"),
                "Can't reach the server. Check the address and that this Mac can reach it."
            ),
            (
                .insecureTransportBlocked,
                "This Mac's screen saver can't reach this server address. Use an HTTPS address for your Immich server."
            ),
            (.unauthorized, "Your Immich server rejected the API key."),
            (.forbidden(permission: "asset.view"), "The API key is missing the \"asset.view\" permission."),
            (.forbidden(permission: nil), "The API key is missing the \"required\" permission."),
            (
                .serverTooOld(ServerVersion(major: 2, minor: 5, patch: 0)),
                "Immich 2.5.0 is too old. This screen saver needs Immich 3.0 or later."
            ),
            (.http(status: 502), "The server answered with error 502."),
            (.decoding("x"), "The server's answer wasn't understood. Check the address."),
            (.notConfigured, "Enter the server address and API key."),
        ]
        for (error, message) in cases {
            #expect(OptionsModel.message(for: error) == message)
            #expect(ErrorMessages.text(for: error, on: .options) == message)
        }
    }

    /// The screen uses the same table, with a pointer to Options where the user has to act, and the offline
    /// copy for errors that only mean the server is out of reach.
    @Test func screenMessagesComeFromTheSameTable() {
        let cases: [(ImmichError, String)] = [
            (.unreachable(underlying: "x"), "Can't reach your Immich server. Retrying…"),
            (.http(status: 502), "Can't reach your Immich server. Retrying…"),
            (.decoding("x"), "Can't reach your Immich server. Retrying…"),
            (
                .insecureTransportBlocked,
                "This Mac's screen saver can't reach this server address. Use an HTTPS address for your Immich server."
            ),
            (.unauthorized, "Your Immich server rejected the API key. Open Options to enter a valid key."),
            (
                .forbidden(permission: "asset.view"),
                "The API key is missing the \"asset.view\" permission. Open Options to use another key."
            ),
            (
                .serverTooOld(ServerVersion(major: 2, minor: 5, patch: 0)),
                "Immich 2.5.0 is too old. This screen saver needs Immich 3.0 or later."
            ),
            (.notConfigured, "Open Options to connect to your Immich server."),
        ]
        for (error, message) in cases {
            #expect(ErrorMessages.text(for: error, on: .screen) == message)
            #expect(SaverEngine.message(for: error) == message)
        }
    }

    /// The first image in the v4 `random` fixture.
    private static let fixtureImageID = "22222222-2222-4222-8222-222222222222"

    /// Serves the v4 fixtures plus a preview for the first random photo.
    private func serveFullAccess(_ server: StubServer) {
        server.serve(version: "v4")
        server.respond("/api/assets/\(Self.fixtureImageID)/thumbnail", body: Data([0xFF, 0xD8]))
    }

    @Test func successfulTestChecksEveryPermissionAndLoadsAlbums() async throws {
        let server = StubServer()
        serveFullAccess(server)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = " key "

        let result = await rig.model.testConnection()

        guard case .ok(let version, let count, let note) = result else {
            Issue.record("expected ok, got \(result)")
            return
        }
        #expect(version >= .minimumSupported)
        #expect(count == rig.model.albums.count)
        #expect((count ?? 0) > 0)
        #expect(note == nil)
        #expect(rig.model.connectionResult == result)
        // The key is sent trimmed, and the authenticated album call proves it works.
        #expect(server.requests.contains { $0.path == "/api/albums" && $0.header("x-api-key") == "key" })
        // asset.read: a random photo with the saver's own filter.
        let search = try #require(server.requests.first { $0.path == "/api/search/random" })
        let searchBody = try #require(search.body)
        let body = try #require(try JSONSerialization.jsonObject(with: searchBody) as? [String: Any])
        #expect(body["size"] as? Int == 1)
        #expect(body["type"] as? String == "IMAGE")
        #expect(body["visibility"] as? String == "timeline")
        // asset.view: that photo's preview.
        #expect(server.requests.contains {
            $0.path == "/api/assets/\(Self.fixtureImageID)/thumbnail" && $0.query == "size=preview"
        })
    }

    @Test func albumsThatCannotBeListedAreANoteForTheWholeLibrary() async {
        let server = StubServer()
        serveFullAccess(server)
        let forbidden = #"{"message":"Missing required permission: album.read"}"#
        server.respond("/api/albums", status: 403, json: forbidden)
        server.respond("/api/albums?shared=true", status: 403, json: forbidden)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"
        rig.model.useAlbums = false

        let result = await rig.model.testConnection()

        guard case .ok(_, let count, let note) = result else {
            Issue.record("expected ok, got \(result)")
            return
        }
        #expect(count == nil)
        #expect(note == "Albums can't be listed: the API key is missing the \"album.read\" permission.")
        #expect(server.requests.contains { $0.path == "/api/search/random" }, "the photo checks still run")
    }

    @Test func albumsThatCannotBeListedFailTheTestWhenAlbumsAreChosen() async {
        let server = StubServer()
        serveFullAccess(server)
        let forbidden = #"{"message":"Missing required permission: album.read"}"#
        server.respond("/api/albums", status: 403, json: forbidden)
        server.respond("/api/albums?shared=true", status: 403, json: forbidden)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"
        rig.model.useAlbums = true

        #expect(
            await rig.model.testConnection()
                == .failed(message: "The API key is missing the \"album.read\" permission."))
    }

    @Test func missingAssetReadFailsTheTest() async {
        let server = StubServer()
        serveFullAccess(server)
        server.respond("/api/search/random", status: 403, json: #"{"message":"Missing required permission: asset.read"}"#)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"

        #expect(
            await rig.model.testConnection()
                == .failed(message: "The API key is missing the \"asset.read\" permission."))
    }

    @Test func missingAssetViewFailsTheTest() async {
        let server = StubServer()
        serveFullAccess(server)
        server.respond(
            "/api/assets/\(Self.fixtureImageID)/thumbnail", status: 403,
            json: #"{"message":"Missing required permission: asset.view"}"#)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"

        #expect(
            await rig.model.testConnection()
                == .failed(message: "The API key is missing the \"asset.view\" permission."))
    }

    @Test func aMissingPreviewOfOnePhotoDoesNotFailTheTest() async {
        let server = StubServer()
        server.serve(version: "v4")  // no thumbnail stub: 404
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"

        guard case .ok = await rig.model.testConnection() else {
            Issue.record("a 404 for one photo says nothing about the key")
            return
        }
    }

    @Test func rejectedKeyFailsTheTest() async {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/albums", status: 401, json: #"{"message":"Invalid API key"}"#)
        server.respond("/api/albums?shared=true", status: 401, json: #"{"message":"Invalid API key"}"#)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "bad"

        let result = await rig.model.testConnection()

        #expect(result == .failed(message: "Your Immich server rejected the API key."))
        #expect(rig.model.albums.isEmpty)
    }

    @Test func unreachableServerFailsTheTest() async {
        let server = StubServer()
        server.fail("/api/server/version", code: .cannotConnectToHost)
        let rig = Rig()
        rig.model.serverURLText = server.baseURL.absoluteString
        rig.model.apiKey = "key"

        let result = await rig.model.testConnection()

        #expect(
            result == .failed(message: "Can't reach the server. Check the address and that this Mac can reach it."))
    }

    @Test func testWithoutAddressOrKeyAsksForThem() async {
        let rig = Rig()
        let result = await rig.model.testConnection()
        #expect(result == .failed(message: "Enter the server address and API key."))
    }

    @Test func savePersistsSettingsAndKeySeparately() throws {
        let rig = Rig()
        rig.model.serverURLText = " https://immich.example.test "
        rig.model.fallbackURLText = "http://192.168.1.5:2283"
        rig.model.apiKey = "  s3cret-key  "
        rig.model.settings.secondsPerPhoto = 30
        rig.model.settings.cacheLimitBytes = 5_000_000_000

        #expect(rig.model.save())

        #expect(rig.model.validationError == nil)
        #expect(rig.saved.count == 1)
        #expect(rig.secrets.apiKey() == "s3cret-key")
        let stored = rig.store.load()
        #expect(stored.serverURL == URL(string: "https://immich.example.test"))
        #expect(stored.fallbackURL == URL(string: "http://192.168.1.5:2283"))
        #expect(stored.secondsPerPhoto == 30)
        #expect(stored.cacheLimitBytes == 5_000_000_000)
        let json = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        #expect(!json.contains("s3cret-key"))
    }

    @Test func emptyFallbackIsStoredAsNone() {
        let rig = Rig(settings: SaverSettings(fallbackURL: URL(string: "http://old.example.test")))
        rig.model.serverURLText = "https://immich.example.test"
        rig.model.fallbackURLText = "  "
        rig.model.apiKey = "key"
        #expect(rig.model.save())
        #expect(rig.store.load().fallbackURL == nil)
    }

    /// Turning the info line off does not lose the mini map choice: the engine ignores the map without the line.
    @Test func miniMapSettingIsKeptWhenInfoLineOff() {
        let rig = Rig()
        rig.model.serverURLText = "https://immich.example.test"
        rig.model.apiKey = "key"
        rig.model.settings.showInfoLine = false
        rig.model.settings.showMiniMap = true

        #expect(rig.model.save())

        #expect(rig.store.load().showInfoLine == false)
        #expect(rig.store.load().showMiniMap == true)
    }

    @Test func modelStartsFromStoredValues() {
        let settings = SaverSettings(
            serverURL: URL(string: "https://immich.example.test"), fallbackURL: URL(string: "http://nas:2283"))
        let rig = Rig(settings: settings, key: "stored")
        #expect(rig.model.serverURLText == "https://immich.example.test")
        #expect(rig.model.fallbackURLText == "http://nas:2283")
        #expect(rig.model.apiKey == "stored")
        #expect(!rig.model.useAlbums)
    }

    @Test func cacheUsageAndClear() async {
        let rig = Rig()
        await rig.model.refreshCacheUsage()
        #expect(rig.model.cacheUsageText == ByteCountFormatter.string(fromByteCount: 1_500_000_000, countStyle: .file))
        await rig.model.clearCache()
        #expect(rig.cache.clearCount == 1)
        #expect(rig.model.cacheUsageText == ByteCountFormatter.string(fromByteCount: 0, countStyle: .file))
    }

    @Test func cacheLimitChoicesAreDecimalAndKeepACustomStoredLimit() {
        #expect(OptionsModel.cacheLimitChoices == [500_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000, 10_000_000_000])
        let rig = Rig(settings: SaverSettings(cacheLimitBytes: 3_000_000_000))
        #expect(rig.model.cacheLimitOptions.contains(3_000_000_000))
        #expect(rig.model.cacheLimitOptions.count == 6)
    }

    @Test func homeSearchUsesTheInjectedSearcher() async {
        let model = OptionsModel(
            store: MemorySettingsStore(), secrets: MemorySecretStore(), cache: FakeCache(),
            clientFactory: { ImmichClient(endpoint: $0, apiKey: $1) }, onSave: {},
            homeSearch: { query in [HomeLocation(latitude: 1, longitude: 2, label: query)] })
        let found = await model.searchHome("  Berlin ")
        #expect(found == [HomeLocation(latitude: 1, longitude: 2, label: "Berlin")])
        #expect(await model.searchHome("   ").isEmpty)
    }

    @Test func homeCanBeEnteredAsCoordinates() {
        let rig = Rig()
        #expect(rig.model.setHomeCoordinates(latitude: " 52.52 ", longitude: "13,405") == nil)
        #expect(rig.model.settings.home == HomeLocation(latitude: 52.52, longitude: 13.405, label: "Custom location"))
        #expect(rig.model.setHomeCoordinates(latitude: "-90", longitude: "180") == nil)
        #expect(rig.model.settings.home?.latitude == -90)
    }

    @Test(arguments: [
        ("91", "0"), ("-90.5", "0"), ("0", "180.1"), ("0", "-181"), ("north", "0"), ("", "13"), ("52", ""),
        ("nan", "0"),
    ])
    func coordinatesOutOfRangeAreRejected(latitude: String, longitude: String) {
        let rig = Rig()
        rig.model.settings.home = HomeLocation(latitude: 1, longitude: 2, label: "Before")
        #expect(
            rig.model.setHomeCoordinates(latitude: latitude, longitude: longitude)
                == "Enter a latitude from -90 to 90 and a longitude from -180 to 180.")
        #expect(rig.model.settings.home?.label == "Before")
    }

    // MARK: Stale albums

    private func configured(albumIDs: [String], server: StubServer) -> Rig {
        let settings = SaverSettings(serverURL: server.baseURL, albumIDs: albumIDs)
        return Rig(settings: settings, key: "key")
    }

    @Test func successfulTestPrunesAlbumsTheServerDoesNotHave() async {
        let server = StubServer()
        server.serve(version: "v4")
        let rig = configured(albumIDs: ["a1", "deleted"], server: server)
        #expect(rig.model.selectedAlbumCount == 2, "unchanged until the albums are known")

        await rig.model.testConnection()

        #expect(rig.model.settings.albumIDs == ["a1"])
        #expect(rig.model.selectedAlbumCount == 1)
        #expect(rig.model.save())
        #expect(rig.store.load().albumIDs == ["a1"])
    }

    @Test func onlyStaleAlbumsCannotBeSaved() async {
        let server = StubServer()
        server.serve(version: "v4")
        let rig = configured(albumIDs: ["deleted"], server: server)

        await rig.model.testConnection()

        #expect(rig.model.selectedAlbumCount == 0)
        #expect(!rig.model.save())
        #expect(rig.model.validationError == "Choose at least one album, or show the whole library.")
        #expect(rig.store.saveCount == 0)
    }

    @Test func albumsStayUnchangedWithoutASuccessfulTest() async {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/albums", status: 401, json: "{}")
        server.respond("/api/albums?shared=true", status: 401, json: "{}")
        let rig = configured(albumIDs: ["x"], server: server)

        await rig.model.testConnection()  // fails: the key is rejected

        #expect(rig.model.settings.albumIDs == ["x"])
        #expect(rig.model.selectedAlbumCount == 1)
        #expect(rig.model.save())
        #expect(rig.store.load().albumIDs == ["x"])
    }

    // MARK: Test results

    @Test func editingTheAddressOrKeyClearsTheResultAndTheLoadedAlbums() async {
        let server = StubServer()
        server.serve(version: "v4")
        let rig = configured(albumIDs: [], server: server)
        await rig.model.testConnection()
        #expect(rig.model.connectionResult != nil)
        #expect(!rig.model.albums.isEmpty)

        rig.model.apiKey = "other"

        #expect(rig.model.connectionResult == nil)
        #expect(rig.model.albums.isEmpty)
    }

    @Test func aTestOvertakenByAnEditIsDiscarded() async {
        let server = StubServer()
        server.serve(version: "v4")
        let rig = configured(albumIDs: [], server: server)

        let running = Task { await rig.model.testConnection() }
        await Task.yield()  // the test is under way
        rig.model.serverURLText = server.baseURL.absoluteString + "/"
        _ = await running.value

        #expect(rig.model.connectionResult == nil)
        #expect(rig.model.albums.isEmpty)
        #expect(!rig.model.isTesting)
    }

    @Test func testReportsAnInvalidFallbackAddress() async {
        let server = StubServer()
        server.serve(version: "v4")
        let rig = configured(albumIDs: [], server: server)
        rig.model.fallbackURLText = "ftp://nas"

        let result = await rig.model.testConnection()

        #expect(result == .failed(message: "The fallback address must start with http:// or https://."))
        #expect(rig.model.validationError == "The fallback address must start with http:// or https://.")
        #expect(server.requests.isEmpty)
    }

    // MARK: Cache errors

    @Test func clearCacheFailureShowsBesideTheCacheControls() async {
        let rig = Rig()
        rig.cache.clearFails = true

        await rig.model.clearCache()

        #expect(rig.model.cacheError?.hasPrefix("The cache could not be cleared") == true)
        #expect(rig.model.validationError == nil)
        #expect(!rig.model.isClearingCache)

        rig.cache.clearFails = false
        await rig.model.clearCache()
        #expect(rig.model.cacheError == nil)
    }

    // MARK: Window

    @Test func windowIsReleasedWhenItCloses() {
        let before = OptionsWindowController.shownCount
        let rig = Rig()
        let window = OptionsWindowController.makeSheetWindow(model: rig.model)
        #expect(OptionsWindowController.shownCount == before + 1)

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)

        #expect(OptionsWindowController.shownCount == before)
    }
}

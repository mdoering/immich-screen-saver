import CoreGraphics
import Foundation
import ImageIO
import ImmichKit
import QuartzCore
import SaverCore
import Synchronization
import Testing
import TestSupport
import UniformTypeIdentifiers

@testable import SaverUI

private final class MemorySettingsStore: SettingsStore {
    private let stored: Mutex<SaverSettings>

    init(_ settings: SaverSettings = SaverSettings()) {
        stored = Mutex(settings)
    }

    func load() -> SaverSettings { stored.withLock { $0 } }
    func save(_ settings: SaverSettings) { stored.withLock { $0 = settings } }
}

private final class MemorySecretStore: SecretStore {
    private let key: Mutex<String?>

    init(_ key: String? = nil) {
        self.key = Mutex(key)
    }

    func apiKey() -> String? { key.withLock { $0 } }
    func setAPIKey(_ key: String?) { self.key.withLock { $0 = key } }
}

/// Encodes a small solid image in the given format.
private func encodedImage(width: Int, height: Int, type: UTType) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// Polls `condition` every 10 ms until it holds or `timeout` passes.
@MainActor
private func eventually(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// The photos a controller was asked to decode, i.e. actually put on screen.
private final class ShownPhotos: Sendable {
    private let stored = Mutex<Set<String>>([])
    var ids: Set<String> { stored.withLock { $0 } }
    func record(_ id: String) { _ = stored.withLock { $0.insert(id) } }
}

/// The two image ids in the v4 `random` fixture (the third asset is a video).
private let fixtureImageIDs = ["22222222-2222-4222-8222-222222222222", "33333333-3333-4333-8333-333333333333"]

@MainActor
final class SaverEngineTests {
    private let directory: URL
    private let server = StubServer()

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "SaverEngineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private var cacheDirectory: URL { directory.appending(path: "Caches") }
    private var supportDirectory: URL { directory.appending(path: "Support") }

    /// Serves the v4 fixtures plus a JPEG for every fixture image.
    private func serveLibrary() {
        server.serve(version: "v4")
        let jpeg = encodedImage(width: 16, height: 12, type: .jpeg)
        for id in fixtureImageIDs {
            server.respond("/api/assets/\(id)/thumbnail", body: jpeg)
        }
    }

    private func makeEngine(configured: Bool = true) -> SaverEngine {
        let settings = SaverSettings(serverURL: configured ? server.baseURL : nil, secondsPerPhoto: 5)
        let engine = SaverEngine(
            settingsStore: MemorySettingsStore(settings),
            secretStore: MemorySecretStore(configured ? "test-key" : nil),
            cacheDirectory: cacheDirectory,
            supportDirectory: supportDirectory,
            clientFactory: { endpoint, key in ImmichClient(endpoint: endpoint, apiKey: key, session: stubbedSession()) })
        return engine
    }

    private func makeController() -> SlideshowController {
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 160, height: 100)
        return SlideshowController(hostLayer: layer, screenPixelSize: CGSize(width: 320, height: 200), showsOverlay: false)
    }

    @Test func notConfiguredShowsMessage() async {
        let engine = makeEngine(configured: false)
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(engine.state == .notConfigured)
        #expect(await eventually { controller.overlayModel.message == "Open Options to connect to your Immich server." })
        #expect(controller.lastShownID == nil)
        #expect(await eventually { engine.activeLoopCount == 0 }, "nothing to loop over")

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
        #expect(engine.state == .idle)
    }

    @Test func twoScreensShowDifferentPhotos() async {
        serveLibrary()
        let engine = makeEngine()
        let left = makeController()
        let right = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: left, isPreview: false)
        engine.attach(screen: ScreenID(raw: 2), controller: right, isPreview: false)

        #expect(await eventually(timeout: .seconds(4)) { left.lastShownID != nil && right.lastShownID != nil })
        #expect(left.lastShownID != right.lastShownID)
        #expect(Set([left.lastShownID, right.lastShownID].compactMap { $0 }).isSubset(of: fixtureImageIDs))
        #expect(await eventually { engine.state == .running })
        #expect(left.overlayModel.message == nil)

        engine.detach(screen: ScreenID(raw: 1))
        engine.detach(screen: ScreenID(raw: 2))
        await engine.waitUntilStopped()
    }

    @Test func detachReleasesScreenAndStopsWhenLastDetaches() async throws {
        // Enough photos that reserving the next ones does not exhaust the pool and reset the history.
        serveLargeLibrary()
        let engine = makeEngine()
        let left = makeController()
        let right = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: left, isPreview: false)
        engine.attach(screen: ScreenID(raw: 2), controller: right, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { left.lastShownID != nil && right.lastShownID != nil })

        let parts = try #require(await engine.parts(isPreview: false))
        let prefetcher = try #require(parts.prefetcher)
        #expect(await eventually { await prefetcher.isRunning })
        #expect(engine.activeLoopCount == 2)

        let leftID = try #require(left.lastShownID)
        engine.detach(screen: ScreenID(raw: 1))
        #expect(await eventually { engine.activeLoopCount == 1 })
        #expect(await eventually { await !parts.queue.currentlyShown().contains(leftID) })
        #expect(await prefetcher.isRunning)

        engine.detach(screen: ScreenID(raw: 2))
        await engine.waitUntilStopped()
        #expect(engine.activeLoopCount == 0)
        #expect(engine.state == .idle)
        #expect(await engine.parts(isPreview: false) == nil)
        #expect(await !prefetcher.isRunning)
        #expect(await parts.queue.currentlyShown().isEmpty)

        let history = try JSONSerialization.jsonObject(
            with: Data(contentsOf: supportDirectory.appending(path: "history.json"))) as? [String: Any]
        let ids = try #require(history?["ids"] as? [String])
        #expect(Set(ids).isSuperset(of: [leftID, try #require(right.lastShownID)]))
        #expect(FileManager.default.fileExists(atPath: cacheDirectory.appending(path: "main/index.json").path))
    }

    @Test func previewDoesNotPrefetch() async throws {
        serveLibrary()
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: -1), controller: controller, isPreview: true)
        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })

        let parts = try #require(await engine.parts(isPreview: true))
        #expect(parts.prefetcher == nil)
        #expect(await engine.parts(isPreview: false) == nil)
        #expect(await parts.cache.limitBytes == 200_000_000)
        // The preview keeps its own cache, so it never writes the main saver's directory.
        #expect(FileManager.default.fileExists(atPath: cacheDirectory.appending(path: "preview/photos").path))
        #expect(!FileManager.default.fileExists(atPath: cacheDirectory.appending(path: "main").path))

        engine.detach(screen: ScreenID(raw: -1))
        await engine.waitUntilStopped()
        #expect(FileManager.default.fileExists(atPath: supportDirectory.appending(path: "history-preview.json").path))
        #expect(!FileManager.default.fileExists(atPath: supportDirectory.appending(path: "history.json").path))
    }

    @Test func serverTooOldShowsMessage() async {
        serveLibrary()
        server.respond("/api/server/version", json: #"{"major":2,"minor":9,"patch":1}"#)
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually {
            controller.overlayModel.message == "Immich 2.9.1 is too old. This screen saver needs Immich 3.0 or later."
        })
        #expect(engine.state == .failed(.serverTooOld(ServerVersion(major: 2, minor: 9, patch: 1))))
        #expect(controller.lastShownID == nil)

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    @Test func unreachableWithEmptyCacheShowsRetryMessage() async {
        server.fail("/api/server/version", code: .cannotConnectToHost)
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually { controller.overlayModel.message == "Can't reach your Immich server. Retrying…" })
        #expect(await eventually { engine.state == .offline })

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    @Test func badKeyAtStartupShowsUnauthorizedMessage() async {
        serveLibrary()
        server.respond("/api/albums", status: 401)
        server.respond("/api/search/random", status: 401)
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually {
            controller.overlayModel.message == "Your Immich server rejected the API key. Open Options to enter a valid key."
        })
        #expect(engine.state == .failed(.unauthorized))
        #expect(await eventually { engine.activeLoopCount == 0 })
        #expect(controller.lastShownID == nil)

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    /// Fifteen images, so the queue buffers more than ten of them after its first batch.
    private let largeLibraryIDs = (1...15).map { String(format: "img-%02d", $0) }

    private func serveLargeLibrary() {
        server.serve(version: "v4")
        let assets = largeLibraryIDs.map { #"{"id":"\#($0)","type":"IMAGE","isFavorite":false,"width":16,"height":12}"# }
        server.respond("/api/search/random", json: "[\(assets.joined(separator: ","))]")
        let jpeg = encodedImage(width: 16, height: 12, type: .jpeg)
        for id in largeLibraryIDs { server.respond("/api/assets/\(id)/thumbnail", body: jpeg) }
    }

    private func revokeKey() {
        for key in ["/api/albums", "/api/search/random"] + largeLibraryIDs.map({ "/api/assets/\($0)/thumbnail" }) {
            server.respond(key, status: 401)
        }
    }

    @Test func revokedKeyMidRunShowsUnauthorizedMessageUntilItWorksAgain() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        engine.photoIntervalOverride = 0.3
        engine.retryDelay = .milliseconds(200)
        let controller = makeController()
        let shown = ShownPhotos()
        controller.decoder = { url in
            shown.record(url.deletingPathExtension().lastPathComponent)
            return await SlideshowController.decodeImage(at: url)
        }
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { shown.ids.count >= 2 })
        #expect(await eventually { engine.state == .running })
        let parts = try #require(await engine.parts(isPreview: false))

        revokeKey()
        #expect(await eventually {
            controller.overlayModel.message == "Your Immich server rejected the API key. Open Options to enter a valid key."
        })
        #expect(engine.state == .failed(.unauthorized))
        #expect(engine.activeLoopCount == 1, "the screen keeps checking")
        #expect(await parts.history.ids.isSubset(of: shown.ids), "only photos that were shown count as shown")

        // Back within about one retry, although more than ten photos are still buffered.
        let countBeforeRestore = shown.ids.count
        serveLargeLibrary()
        #expect(await eventually(timeout: .milliseconds(800)) {
            controller.overlayModel.message == nil && shown.ids.count > countBeforeRestore
        })
        #expect(await parts.history.ids.isSubset(of: shown.ids))
        #expect(await eventually { engine.state == .running })

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    /// Commit times, in order, as the controller reports them.
    private final class Commits {
        var times: [ContinuousClock.Instant] = []
        var ids: [String] = []
        var gaps: [Duration] { zip(times.dropFirst(), times).map { $0 - $1 } }
    }

    /// The next photo is fetched and decoded while the current one shows, so a slow decode does not stretch
    /// the interval.
    @Test func nextPhotoIsPreparedAheadSoChangesKeepTheirSchedule() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        engine.photoIntervalOverride = 0.6
        let controller = makeController()
        controller.decoder = { url in
            try? await Task.sleep(for: .milliseconds(400))
            return await SlideshowController.decodeImage(at: url)
        }
        let commits = Commits()
        controller.didCommit = { item in
            commits.times.append(.now)
            commits.ids.append(item.metadata.id)
        }
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(6)) { commits.times.count >= 4 })
        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()

        // Without look-ahead each gap would be the interval plus the decode, 1 s or more.
        for gap in commits.gaps {
            #expect(gap >= .milliseconds(550) && gap < .milliseconds(850), "gap \(gap)")
        }
        #expect(Set(commits.ids).count == commits.ids.count)
    }

    /// The first photo goes up as soon as it is ready, and two screens then take turns: each changes once per
    /// interval, half an interval after the other.
    @Test func firstPhotoShowsAtOnceAndTwoScreensTakeTurns() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        let interval = 0.8
        engine.photoIntervalOverride = interval
        let left = makeController()
        let right = makeController()
        let leftCommits = Commits()
        let rightCommits = Commits()
        left.didCommit = { _ in leftCommits.times.append(.now) }
        right.didCommit = { _ in rightCommits.times.append(.now) }
        let started = ContinuousClock.now
        engine.attach(screen: ScreenID(raw: 1), controller: left, isPreview: false)
        engine.attach(screen: ScreenID(raw: 2), controller: right, isPreview: false)

        #expect(await eventually(timeout: .seconds(6)) {
            leftCommits.times.count >= 4 && rightCommits.times.count >= 4
        })
        engine.detach(screen: ScreenID(raw: 1))
        engine.detach(screen: ScreenID(raw: 2))
        await engine.waitUntilStopped()

        let leftFirst = try #require(leftCommits.times.first)
        let rightFirst = try #require(rightCommits.times.first)
        #expect(leftFirst - started < .milliseconds(700), "no black wait for a turn")
        #expect(rightFirst - started < .milliseconds(700), "no black wait for a turn")
        // After the first photo, every change of the right screen falls halfway between two of the left's.
        let anchor = min(leftFirst, rightFirst)
        func phase(_ instant: ContinuousClock.Instant) -> Double {
            let parts = (instant - anchor).components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            return seconds.truncatingRemainder(dividingBy: interval) / interval
        }
        for time in leftCommits.times.dropFirst() {
            let p = phase(time)
            #expect(p < 0.15 || p > 0.85, "left changes on its turn: \(p)")
        }
        for time in rightCommits.times.dropFirst() {
            #expect(abs(phase(time) - 0.5) < 0.15, "right changes half an interval later: \(phase(time))")
        }
        for gap in leftCommits.gaps.dropFirst() + rightCommits.gaps.dropFirst() {
            #expect(gap > .milliseconds(650) && gap < .milliseconds(950), "one interval: \(gap)")
        }
    }

    /// A next photo that comes late finds the previous one still moving: its Ken Burns move lasts past the delay
    /// and the fade.
    @Test func lateNextPhotoLetsThePreviousOneKeepMoving() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        engine.photoIntervalOverride = 0.5
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 160, height: 100)
        let controller = SlideshowController(
            hostLayer: layer, screenPixelSize: CGSize(width: 320, height: 200), showsOverlay: false)
        let decodes = Mutex(0)
        controller.decoder = { url in
            let count = decodes.withLock { count in
                count += 1
                return count
            }
            // The second photo is ready a second after it is due.
            if count == 2 { try? await Task.sleep(for: .milliseconds(1500)) }
            return await SlideshowController.decodeImage(at: url)
        }
        let commits = Commits()
        var previousMove: Double?
        controller.didCommit = { _ in
            commits.times.append(.now)
            if commits.times.count == 2 {
                previousMove = layer.sublayers?.first?.animation(forKey: SlideshowController.kenBurnsKey)?.duration
            }
        }
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(6)) { commits.times.count >= 2 })
        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()

        let gap = try #require(commits.gaps.first)
        #expect(gap > .milliseconds(1400), "the second photo was late")
        let move = try #require(previousMove)
        #expect(.seconds(move) >= gap + .seconds(SaverSettings.crossfadeSeconds))
    }

    /// The prepared next photo is reserved for its screen but recorded only once shown; a detach drops it.
    @Test func detachDropsThePreparedPhotoUnrecorded() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        engine.photoIntervalOverride = 30
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })
        let parts = try #require(await engine.parts(isPreview: false))
        #expect(await eventually { await parts.queue.currentlyUpcoming().count == 1 })
        let shownID = try #require(controller.lastShownID)
        let upcoming = try #require(await parts.queue.currentlyUpcoming().first)
        #expect(await parts.queue.currentlyShown() == [shownID])

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()

        #expect(await parts.queue.currentlyUpcoming().isEmpty)
        #expect(await parts.queue.currentlyShown().isEmpty)
        let history = try JSONSerialization.jsonObject(
            with: Data(contentsOf: supportDirectory.appending(path: "history.json"))) as? [String: Any]
        let ids = try #require(history?["ids"] as? [String])
        #expect(ids == [shownID])
        #expect(!ids.contains(upcoming))
    }

    /// A photo that fails to decode is dropped and the next one tried soon, not after a whole interval.
    @Test func undecodablePhotoIsReplacedQuickly() async throws {
        serveLargeLibrary()
        let engine = makeEngine()
        engine.photoIntervalOverride = 30
        let controller = makeController()
        let failed = Mutex<String?>(nil)
        controller.decoder = { url in
            let id = url.deletingPathExtension().lastPathComponent
            let fails = failed.withLock { failed in
                guard failed == nil else { return false }
                failed = id
                return true
            }
            return fails ? nil : await SlideshowController.decodeImage(at: url)
        }
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(1.5)) { controller.lastShownID != nil })
        let parts = try #require(await engine.parts(isPreview: false))
        let failedID = try #require(failed.withLock { $0 })
        #expect(controller.lastShownID != failedID)
        #expect(await !parts.history.contains(failedID))
        #expect(await !parts.queue.currentlyUpcoming().contains(failedID))

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    /// Stores a photo in the main cache for the engine's source, as an earlier session would have.
    private func seedMainCache(_ id: String) async throws {
        let settings = SaverSettings(serverURL: server.baseURL, secondsPerPhoto: 5)
        let cache = ImageCache(directory: cacheDirectory.appending(path: "main"), limitBytes: 10_000_000)
        let metadata = PhotoMetadata(
            id: id, sourceKey: settings.sourceKey(apiKey: "test-key"), takenLocal: nil, city: nil, state: nil, country: nil,
            latitude: nil, longitude: nil, pixelWidth: 16, pixelHeight: 12, faces: [])
        _ = try await cache.store(encodedImage(width: 16, height: 12, type: .jpeg), metadata: metadata, fileExtension: "jpg")
        try await cache.persist()
    }

    /// A primary address that accepts the connection and never answers must not keep the screen black for the
    /// probe timeouts: a cached photo shows within about two seconds.
    @Test func hangingServerShowsACachedPhotoQuickly() async throws {
        server.hang("/api/server/version")
        try await seedMainCache("cached")
        let engine = makeEngine()
        let controller = makeController()
        let started = ContinuousClock.now
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(2)) { controller.lastShownID == "cached" })
        #expect(ContinuousClock.now - started < .seconds(2))

        let detached = ContinuousClock.now
        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
        #expect(ContinuousClock.now - detached < .seconds(1), "a hanging probe does not hold up the teardown")
    }

    /// The cached first photo only bridges the wait: once the server answers, photos come from it.
    @Test func slowServerTakesOverAfterTheCachedFirstPhoto() async throws {
        serveLibrary()
        server.respond(
            "/api/server/version", body: Fixture.data("v4", "server-version"), delay: .milliseconds(2500))
        try await seedMainCache("cached")
        let engine = makeEngine()
        engine.photoIntervalOverride = 0.5
        let controller = makeController()
        let commits = Commits()
        controller.didCommit = { commits.ids.append($0.metadata.id) }
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(2)) { commits.ids.first == "cached" })
        #expect(await eventually(timeout: .seconds(4)) { commits.ids.contains { fixtureImageIDs.contains($0) } })
        #expect(await eventually { engine.state == .running })

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    @Test func captivePortalCountsAsOfflineAndThePhotoCachePlays() async throws {
        // A captive portal answers every request with an HTML page.
        server.respond("/api/server/version", body: Data("<html>Sign in</html>".utf8))
        server.respond("/api/search/random", body: Data("<html>Sign in</html>".utf8))
        let settings = SaverSettings(serverURL: server.baseURL, secondsPerPhoto: 5)
        let cache = ImageCache(directory: cacheDirectory.appending(path: "main"), limitBytes: 10_000_000)
        let metadata = PhotoMetadata(
            id: "cached", sourceKey: settings.sourceKey(apiKey: "test-key"), takenLocal: nil, city: nil, state: nil, country: nil,
            latitude: nil, longitude: nil, pixelWidth: 16, pixelHeight: 12, faces: [])
        _ = try await cache.store(encodedImage(width: 16, height: 12, type: .jpeg), metadata: metadata, fileExtension: "jpg")
        try await cache.persist()

        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID == "cached" })
        #expect(await eventually { engine.state == .offline })
        #expect(controller.overlayModel.message == nil)

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    /// After switching to another key (another account), the offline cache does not play the previous
    /// account's photos.
    @Test func offlineCacheDoesNotPlayAnotherAccountsPhotos() async throws {
        server.fail("/api/server/version", code: .cannotConnectToHost)
        let settings = SaverSettings(serverURL: server.baseURL, secondsPerPhoto: 5)
        let cache = ImageCache(directory: cacheDirectory.appending(path: "main"), limitBytes: 10_000_000)
        let metadata = PhotoMetadata(
            id: "theirs", sourceKey: settings.sourceKey(apiKey: "previous-key"), takenLocal: nil, city: nil,
            state: nil, country: nil, latitude: nil, longitude: nil, pixelWidth: 16, pixelHeight: 12, faces: [])
        _ = try await cache.store(encodedImage(width: 16, height: 12, type: .jpeg), metadata: metadata, fileExtension: "jpg")
        try await cache.persist()

        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)

        #expect(await eventually { controller.overlayModel.message == "Can't reach your Immich server. Retrying…" })
        #expect(controller.lastShownID == nil)

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    @Test func staleViewCannotDetachTheLiveOne() async {
        serveLibrary()
        let engine = makeEngine()
        let stale = makeController()
        let live = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: stale, isPreview: false)
        engine.attach(screen: ScreenID(raw: 1), controller: live, isPreview: false)
        engine.detach(screen: ScreenID(raw: 1), controller: stale)

        #expect(await eventually(timeout: .seconds(4)) { live.lastShownID != nil })
        #expect(engine.activeLoopCount == 1)
        #expect(engine.pipelineCount == 1)
        #expect(stale.lastShownID == nil)

        engine.detach(screen: ScreenID(raw: 1), controller: live)
        await engine.waitUntilStopped()
        #expect(engine.activeLoopCount == 0)
        #expect(engine.pipelineCount == 0)
    }

    @Test func reattachWhileConnectingKeepsOnePipelineAndShowsPhotos() async {
        serveLibrary()
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        engine.detach(screen: ScreenID(raw: 1), controller: controller)
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(engine.state == .connecting)
        #expect(engine.pipelineCount == 1)

        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })
        #expect(await eventually { engine.activeLoopCount == 1 })
        #expect(await eventually { engine.state == .running })

        engine.detach(screen: ScreenID(raw: 1), controller: controller)
        await engine.waitUntilStopped()
        #expect(engine.activeLoopCount == 0)
    }

    @Test func reloadSettingsRebuildsThePipeline() async throws {
        serveLibrary()
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })
        let before = try #require(await engine.parts(isPreview: false))

        engine.reloadSettings()
        #expect(engine.pipelineCount == 1)
        let after = try #require(await engine.parts(isPreview: false))
        #expect(after.queue !== before.queue)
        await engine.waitUntilStopped()
        // The old queue is shut down; the screen keeps going on the new one.
        #expect(await before.queue.next(for: ScreenID(raw: 9), maxPixelSize: 100, wantFaces: false) == nil)

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
    }

    @Test func clearCacheEmptiesTheMainCacheAndKeepsTheScreenRunning() async throws {
        serveLibrary()
        let engine = makeEngine()
        let controller = makeController()
        #expect(await engine.usageBytes() == 0)
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })
        #expect(await engine.usageBytes() > 0)
        let before = try #require(await engine.parts(isPreview: false))

        try await engine.clear()

        // The screen was re-attached to a rebuilt pipeline, which starts from an empty cache and refills it.
        #expect(engine.pipelineCount == 1)
        let after = try #require(await engine.parts(isPreview: false))
        #expect(after.cache !== before.cache)
        #expect(await eventually(timeout: .seconds(4)) { await engine.usageBytes() > 0 })

        engine.detach(screen: ScreenID(raw: 1))
        await engine.waitUntilStopped()
        try await engine.clear()
        #expect(await engine.usageBytes() == 0, "also clears on disk when nothing is running")
    }

    @Test func viewStoppedDuringClearIsNotReattached() async throws {
        serveLibrary()
        let engine = makeEngine()
        let controller = makeController()
        engine.attach(screen: ScreenID(raw: 1), controller: controller, isPreview: false)
        #expect(await eventually(timeout: .seconds(4)) { controller.lastShownID != nil })

        let clearing = Task { try await engine.clear() }
        // The clear runs up to its first suspension: the screen is detached, the teardown not finished.
        await Task.yield()
        engine.detach(screen: ScreenID(raw: 1), controller: controller)
        try await clearing.value
        await engine.waitUntilStopped()

        #expect(engine.pipelineCount == 0, "the stopped view stays stopped")
        #expect(engine.activeLoopCount == 0)
    }

    @Test func localMapComesFromTheCacheWhenAttached() async throws {
        let cache = ImageCache(directory: directory.appending(path: "maps"), limitBytes: 10_000_000)
        let metadata = PhotoMetadata(
            id: "p1", sourceKey: "k", takenLocal: nil, city: nil, state: nil, country: nil,
            latitude: 52.5, longitude: 13.4, pixelWidth: 10, pixelHeight: 10, faces: [])
        _ = try await cache.store(Data(repeating: 1, count: 10), metadata: metadata)
        _ = try await cache.attach(
            assetID: "p1", file: SaverEngine.localMapFile, data: encodedImage(width: 7, height: 5, type: .png))

        let image = try #require(await SaverEngine.mapImage(for: metadata, level: .local, scale: 2, cache: cache))
        #expect(image.width == 7 && image.height == 5)
    }
}

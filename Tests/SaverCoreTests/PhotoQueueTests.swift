import CoreGraphics
import Foundation
import ImageIO
import ImmichKit
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import SaverCore

private let screenA = ScreenID(raw: 1)
private let screenB = ScreenID(raw: 2)
private let screenC = ScreenID(raw: 3)

/// Set once by a background call when it returns.
private final class Completion: Sendable {
    private let flag = Mutex(false)
    var isDone: Bool { flag.withLock { $0 } }
    func finish() { flag.withLock { $0 = true } }
}

/// Serves `tinyJPEG` for every variant, except for ids whose every variant fails.
private struct FakeFetcher: ImageFetching {
    var failingIDs: Set<String> = []
    var failure: ImmichError = .http(status: 404)

    func imageData(assetID: String, variant: ImageVariant) async throws -> Data {
        await Task.yield()
        if failingIDs.contains(assetID) { throw failure }
        return tinyJPEG
    }

    func faces(assetID: String) async throws -> [FaceBox] { [] }
}

/// A temporary directory holding a history file and a cache.
private struct Env {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var historyURL: URL { dir.appending(path: "history.json") }
    let history: ShownHistory
    let cache: ImageCache

    init() {
        history = ShownHistory(fileURL: dir.appending(path: "history.json"))
        cache = ImageCache(directory: dir.appending(path: "cache"), limitBytes: 100_000_000)
    }

    func queue(
        _ source: FakeSource, sourceKey: String = "K", failingIDs: Set<String> = [],
        failure: ImmichError = .http(status: 404), retryInterval: Duration = .seconds(60)
    ) -> PhotoQueue {
        PhotoQueue(
            source: source, history: history, cache: cache,
            loader: ImageLoader(fetcher: FakeFetcher(failingIDs: failingIDs, failure: failure), cache: cache),
            sourceKey: sourceKey, retryInterval: retryInterval)
    }

    func seedCache(_ id: String, sourceKey: String) async throws {
        let metadata = PhotoMetadata(
            id: id, sourceKey: sourceKey, takenLocal: nil, city: nil, state: nil, country: nil,
            latitude: nil, longitude: nil, pixelWidth: 8, pixelHeight: 8, faces: [])
        _ = try await cache.store(tinyJPEG, metadata: metadata, fileExtension: "jpg")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

private func ids(_ prefix: String, _ count: Int) -> [String] { (0..<count).map { "\(prefix)\($0)" } }

@Suite struct PhotoQueueTests {
    @Test func neverRepeatsUntilPoolExhausted() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ids("p", 20)))

        var shown: [String] = []
        for _ in 0..<18 {
            let item = try #require(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false))
            shown.append(item.metadata.id)
        }

        #expect(Set(shown).count == 18)
        #expect(await env.history.count == 18)
    }

    @Test func twoScreensNeverShareAPhoto() async throws {
        let env = Env()
        defer { env.cleanUp() }
        // Three photos for two screens: history resets often, so only the on-screen rule keeps them apart.
        let queue = env.queue(FakeSource(ids: ids("p", 3)))

        for round in 0..<8 {
            async let a = queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)
            async let b = queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)
            let (itemA, itemB) = await (a, b)
            let idA = try #require(itemA?.metadata.id)
            let idB = try #require(itemB?.metadata.id)
            #expect(idA != idB, "round \(round)")
            #expect(await queue.currentlyShown() == [idA, idB])
        }
    }

    @Test func tinyPoolNeverBlocks() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["only"]))

        for screen in [screenA, screenB, screenA, screenB, screenA, screenB] {
            let start = ContinuousClock.now
            let item = await queue.next(for: screen, maxPixelSize: 64, wantFaces: false)
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(item?.metadata.id == "only")
        }
    }

    @Test func skipsAssetsWhoseImageFailsToLoad() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["bad", "good"], script: [["bad", "good"]]), failingIDs: ["bad"])

        let item = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)

        #expect(item?.metadata.id == "good")
        #expect(await env.history.contains("bad"), "a broken photo is not retried this cycle")
        #expect(await queue.isOffline == false)
    }

    @Test func rejectedKeyIsSurfacedAndDoesNotCountAsOffline() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids("p", 5))
        source.setFailing(true, with: .unauthorized)
        let queue = env.queue(source)

        #expect(await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false) == .needsUser(.unauthorized))
        #expect(await queue.lastSourceError == .unauthorized)
        #expect(await queue.isOffline == false)
        #expect(source.reconnectCalls == 0)

        // Each call asks the source again; a successful call clears the error.
        source.setFailing(false)
        guard case .photo(_, offline: false) = await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
        else {
            Issue.record("expected a photo once the key works")
            return
        }
        #expect(await queue.lastSourceError == nil)
    }

    @Test func rejectedKeyHandsOutAndRecordsNoCachedPhoto() async throws {
        let env = Env()
        defer { env.cleanUp() }
        try await env.seedCache("c1", sourceKey: "K")
        let source = FakeSource(ids: ids("p", 5))
        source.setFailing(true, with: .forbidden(permission: "asset.read"))
        let queue = env.queue(source)

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false) == nil)
        #expect(await !env.history.contains("c1"))
        #expect(await queue.currentlyShown().isEmpty)
    }

    @Test func serverThatNeedsTheUserIsNotOffline() async throws {
        for error in [ImmichError.serverTooOld(ServerVersion(major: 2, minor: 0, patch: 0)), .insecureTransportBlocked] {
            let env = Env()
            defer { env.cleanUp() }
            let source = FakeSource(ids: ids("p", 5))
            source.setFailing(true, with: error)
            let queue = env.queue(source)
            #expect(await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false) == .needsUser(error))
            #expect(await queue.isOffline == false)
        }
    }

    @Test func otherSourceErrorsAreRecordedToo() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ids("p", 5), failing: true))
        #expect(await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false) == .nothing(offline: true))
        #expect(await queue.lastSourceError == .unreachable(underlying: "test"))
        #expect(await queue.isOffline)
    }

    @Test func rejectedKeyOnImageLoadKeepsThePhotoAndClearsOnTheNextLoad() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(
            FakeSource(ids: ["p0", "p1", "p2"], script: [["p0", "p1", "p2"]]), failingIDs: ["p1"],
            failure: .forbidden(permission: "asset.view"))

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p0")
        #expect(
            await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
                == .needsUser(.forbidden(permission: "asset.view")))
        #expect(await !env.history.contains("p1"), "the photo is not broken, the key is")
        #expect(await queue.isOffline == false)

        // The next call loads a buffered photo: the error of the previous call is gone.
        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p2")
        #expect(await queue.lastSourceError == nil)
        #expect(await env.history.ids == ["p0", "p2"])
    }

    @Test func reconnectRefusedByTheServerEndsOfflineMode() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids("p", 5), failing: true)
        let queue = env.queue(source, retryInterval: .zero)
        #expect(await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false) == .nothing(offline: true))

        source.setFailing(true, with: .unauthorized)
        _ = await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
        #expect(await eventually { await queue.isOffline == false })
        #expect(await queue.nextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false) == .needsUser(.unauthorized))
    }

    @Test func servesFromCacheWhenSourceFails() async throws {
        let env = Env()
        defer { env.cleanUp() }
        for id in ["c1", "c2", "c3"] { try await env.seedCache(id, sourceKey: "K") }
        try await env.seedCache("elsewhere", sourceKey: "other")
        let queue = env.queue(FakeSource(ids: ids("p", 5), failing: true))

        var shown: Set<String> = []
        for _ in 0..<3 {
            let item = try #require(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false))
            shown.insert(item.metadata.id)
        }

        #expect(shown == ["c1", "c2", "c3"])
        #expect(await queue.isOffline)
    }

    @Test func offlineRetriesTheSourceAtMostOncePerInterval() async throws {
        let env = Env()
        defer { env.cleanUp() }
        try await env.seedCache("c1", sourceKey: "K")

        let slowSource = FakeSource(ids: ids("p", 5), failing: true)
        let slow = env.queue(slowSource, retryInterval: .seconds(60))
        for _ in 0..<3 { _ = await slow.next(for: screenA, maxPixelSize: 64, wantFaces: false) }
        // One retry at once after the failure, then none within the interval.
        #expect(await eventually { slowSource.reconnectCalls == 1 })
        try await Task.sleep(for: .milliseconds(50))
        for _ in 0..<3 { _ = await slow.next(for: screenA, maxPixelSize: 64, wantFaces: false) }
        #expect(slowSource.batchCalls == 1)
        #expect(slowSource.reconnectCalls == 1)

        let source = FakeSource(ids: ["p0"], failing: true)
        source.setHoldReconnect(true)
        let queue = env.queue(source, retryInterval: .seconds(60))
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "c1")
        #expect(await queue.isOffline)
        #expect(await eventually { source.isReconnectWaiting }, "the first retry starts at once")
        source.setFailing(false)
        // Still offline: served from the cache while the retry runs in the background.
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "c1")
        source.releaseReconnect()
        #expect(await eventually { await queue.isOffline == false })
        #expect(source.reconnectCalls == 1, "re-probes the server before asking for photos again")
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p0")
    }

    /// Losing the network mid-session retries at once (the client then tries the fallback address), not only
    /// after a whole retry interval.
    @Test func firstRetryAfterLosingTheSourceRunsAtOnce() async throws {
        let env = Env()
        defer { env.cleanUp() }
        try await env.seedCache("c1", sourceKey: "K")
        let source = FakeSource(ids: ids("p", 5), script: [["p0", "p1"]])
        let queue = env.queue(
            source, failingIDs: ["p1"], failure: .unreachable(underlying: "x"), retryInterval: .seconds(60))
        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p0")

        // The buffered photo fails to download for want of a network: the queue goes offline.
        source.setHoldReconnect(true)
        _ = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)
        #expect(await queue.isOffline)
        #expect(await eventually { source.isReconnectWaiting }, "the retry starts at once")
        source.releaseReconnect()
        #expect(await eventually { await queue.isOffline == false }, "back online without waiting 60 s")
        #expect(source.reconnectCalls == 1)
    }

    @Test func sourceChangeResetsHistory() async throws {
        let env = Env()
        defer { env.cleanUp() }
        await env.history.adopt(sourceKey: "A")
        for id in ids("p", 5) { await env.history.record(id) }
        try await env.seedCache("fromA", sourceKey: "A")
        let source = FakeSource(ids: ids("p", 10), script: [["p0"]])
        let queue = env.queue(source, sourceKey: "B")

        let first = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)
        #expect(first?.metadata.id == "p0", "ids seen under source A are not skipped")
        #expect(await env.history.sourceKey == "B")
        #expect(await env.history.count == 1)

        source.setFailing(true)
        let offline = await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)
        #expect(offline?.metadata.id != "fromA", "only photos cached for source B may be shown")
    }

    @Test func releaseMakesPhotoAvailableAgain() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["x", "y"], script: [["x", "y"], ["y", "x"]]))

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "x")
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "y")
        await queue.release(screen: screenA)
        #expect(await queue.currentlyShown() == ["y"])

        // Both seen, so history resets; "y" is still on screen B, the released "x" is free.
        #expect(await queue.next(for: screenC, maxPixelSize: 64, wantFaces: false)?.metadata.id == "x")
        #expect(await queue.currentlyShown() == ["x", "y"])
    }

    @Test func persistsHistoryEveryTenItemsAndOnShutdown() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ids("p", 30)))

        for _ in 0..<10 { _ = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false) }
        #expect(await ShownHistory(fileURL: env.historyURL).count == 10)
        for _ in 0..<3 { _ = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false) }
        #expect(await ShownHistory(fileURL: env.historyURL).count == 10)

        await queue.shutdown()
        #expect(await ShownHistory(fileURL: env.historyURL).count == 13)
    }
    @Test func poolEqualToScreenCountKeepsScreensApart() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["x", "y"]))

        for call in 0..<20 {
            let screen = call.isMultiple(of: 2) ? screenA : screenB
            #expect(await queue.next(for: screen, maxPixelSize: 64, wantFaces: false) != nil, "call \(call)")
            #expect(await queue.currentlyShown().count == min(call + 1, 2), "call \(call): a photo on two screens")
        }
    }

    @Test func offlineNextDoesNotWaitForReconnect() async throws {
        let env = Env()
        defer { env.cleanUp() }
        for id in ["c1", "c2"] { try await env.seedCache(id, sourceKey: "K") }
        let source = FakeSource(ids: ["p0"], failing: true)
        source.setHoldReconnect(true)
        let queue = env.queue(source, retryInterval: .zero)
        _ = await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)
        #expect(await queue.isOffline)
        source.setFailing(false)

        let completion = Completion()
        let call = Task {
            defer { completion.finish() }
            return await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)
        }
        #expect(await eventually { completion.isDone }, "an offline next must not wait for the server")
        #expect(await eventually { source.isReconnectWaiting }, "the retry runs in the background")
        #expect(source.batchCalls == 1)
        source.releaseReconnect()
        #expect(["c1", "c2"].contains(await call.value?.metadata.id ?? ""))

        #expect(await eventually { await queue.isOffline == false })
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p0")
    }

    @Test func reservedPhotoIsHeldForItsScreenAndRecordedOnlyWhenShown() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["x", "y", "z"], script: [["x", "y", "z"]]))

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "x")
        guard case .photo(let upcoming, _) = await queue.reserveNextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
        else {
            Issue.record("expected a reserved photo")
            return
        }
        #expect(upcoming.metadata.id == "y")
        #expect(await queue.currentlyShown() == ["x"], "the photo on screen stays on screen while the next waits")
        #expect(await queue.currentlyUpcoming() == ["y"])
        #expect(await env.history.ids == ["x"], "a reserved photo is not shown yet")

        // Neither the photo on screen nor the upcoming one goes to another screen.
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "z")

        await queue.markShown("y", on: screenA)
        #expect(await queue.currentlyShown() == ["y", "z"])
        #expect(await queue.currentlyUpcoming().isEmpty)
        #expect(await env.history.ids == ["x", "y", "z"])
    }

    @Test func releaseFreesTheUpcomingPhotoUnrecorded() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["x", "y"], script: [["x", "y"]]))

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "x")
        _ = await queue.reserveNextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
        #expect(await queue.currentlyUpcoming() == ["y"])

        await queue.release(screen: screenA)
        #expect(await queue.currentlyShown().isEmpty)
        #expect(await queue.currentlyUpcoming().isEmpty)
        #expect(await !env.history.contains("y"), "a photo that never went on screen is not recorded")
    }

    @Test func releaseUpcomingDropsOneReservation() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let queue = env.queue(FakeSource(ids: ["x", "y"], script: [["x", "y"]]))

        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false)?.metadata.id == "x")
        _ = await queue.reserveNextPhoto(for: screenA, maxPixelSize: 64, wantFaces: false)
        await queue.releaseUpcoming("y", on: screenA)
        #expect(await queue.currentlyUpcoming().isEmpty)
        #expect(await queue.currentlyShown() == ["x"])
        #expect(await !env.history.contains("y"))
    }

    @Test func reserveCachedPhotoTakesAFreeCachedPhotoWithoutAskingTheSource() async throws {
        let env = Env()
        defer { env.cleanUp() }
        for id in ["c1", "c2"] { try await env.seedCache(id, sourceKey: "K") }
        try await env.seedCache("elsewhere", sourceKey: "other")
        let source = FakeSource(ids: ids("p", 5))
        let queue = env.queue(source)

        guard case .photo(let first, _) = await queue.reserveCachedPhoto(for: screenA) else {
            Issue.record("expected a cached photo")
            return
        }
        guard case .photo(let second, _) = await queue.reserveCachedPhoto(for: screenB) else {
            Issue.record("expected a second cached photo")
            return
        }
        #expect(Set([first.metadata.id, second.metadata.id]) == ["c1", "c2"], "never another screen's photo")
        #expect(await queue.reserveCachedPhoto(for: screenC) == .nothing(offline: false))
        #expect(source.batchCalls == 0)
        #expect(await env.history.count == 0)
    }

    @Test func shutdownStopsHandingOutPhotos() async throws {
        let env = Env()
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids("p", 5))
        let queue = env.queue(source)
        #expect(await queue.next(for: screenA, maxPixelSize: 64, wantFaces: false) != nil)

        await queue.shutdown()

        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false) == nil)
        #expect(source.batchCalls == 1)
        #expect(source.reconnectCalls == 0)
    }
}

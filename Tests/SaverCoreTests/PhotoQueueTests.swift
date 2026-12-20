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

/// An 8x8 JPEG generated in memory.
private let tinyJPEG: Data = {
    let context = CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}()

/// A photo source over a fixed pool. Batches follow `script` call by call, then are seeded shuffles of the pool.
/// With `holdReconnect`, `reconnect()` suspends until `releaseReconnect()`.
private final class FakeSource: PhotoSource {
    private struct State {
        var failing: Bool
        var batchCalls = 0
        var reconnectCalls = 0
        var rng: SeededGenerator
        var holdReconnect = false
        var reconnectGate: CheckedContinuation<Void, Never>?
    }

    private let ids: [String]
    private let script: [[String]]
    private let reportedPoolSize: Int?
    private let state: Mutex<State>

    init(ids: [String], script: [[String]] = [], failing: Bool = false) {
        self.ids = ids
        self.script = script
        self.reportedPoolSize = ids.count
        self.state = Mutex(State(failing: failing, rng: SeededGenerator(seed: 1)))
    }

    var batchCalls: Int { state.withLock { $0.batchCalls } }
    var reconnectCalls: Int { state.withLock { $0.reconnectCalls } }
    func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }
    func setHoldReconnect(_ hold: Bool) { state.withLock { $0.holdReconnect = hold } }
    var isReconnectWaiting: Bool { state.withLock { $0.reconnectGate != nil } }
    func releaseReconnect() {
        state.withLock { state in
            state.reconnectGate?.resume()
            state.reconnectGate = nil
        }
    }

    func randomBatch(size: Int) async throws -> [Asset] {
        try state.withLock { state in
            let call = state.batchCalls
            state.batchCalls += 1
            if state.failing { throw ImmichError.unreachable(underlying: "test") }
            let batch = call < script.count ? script[call] : Array(ids.shuffled(using: &state.rng).prefix(size))
            return batch.map { Asset(id: $0) }
        }
    }

    func poolSize() async throws -> Int? { reportedPoolSize }

    func reconnect() async throws {
        let hold = state.withLock { state in
            state.reconnectCalls += 1
            return state.holdReconnect
        }
        if hold {
            await withCheckedContinuation { gate in state.withLock { $0.reconnectGate = gate } }
        }
        try state.withLock { state in
            if state.failing { throw ImmichError.unreachable(underlying: "test") }
        }
    }
}

/// Set once by a background call when it returns.
private final class Completion: Sendable {
    private let flag = Mutex(false)
    var isDone: Bool { flag.withLock { $0 } }
    func finish() { flag.withLock { $0 = true } }
}

/// Polls `condition` every 5 ms until it holds or `timeout` passes.
private func eventually(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// Serves `tinyJPEG` for every variant, except for ids whose every variant fails.
private struct FakeFetcher: ImageFetching {
    var failingIDs: Set<String> = []

    func imageData(assetID: String, variant: ImageVariant) async throws -> Data {
        await Task.yield()
        if failingIDs.contains(assetID) { throw ImmichError.http(status: 404) }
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
        retryInterval: Duration = .seconds(60)
    ) -> PhotoQueue {
        PhotoQueue(
            source: source, history: history, cache: cache,
            loader: ImageLoader(fetcher: FakeFetcher(failingIDs: failingIDs), cache: cache),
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
        #expect(slowSource.batchCalls == 1)
        #expect(slowSource.reconnectCalls == 0)

        let source = FakeSource(ids: ["p0"], failing: true)
        let queue = env.queue(source, retryInterval: .zero)
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "c1")
        #expect(await queue.isOffline)
        source.setFailing(false)
        // Still offline: served from the cache while the retry runs in the background.
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "c1")
        #expect(await eventually { await queue.isOffline == false })
        #expect(source.reconnectCalls == 1, "re-probes the server before asking for photos again")
        #expect(await queue.next(for: screenB, maxPixelSize: 64, wantFaces: false)?.metadata.id == "p0")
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

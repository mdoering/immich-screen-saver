import Foundation
import ImmichKit
import Synchronization
import Testing
@testable import SaverCore

/// Serves `tinyJPEG` after `delay`, counting calls and the most that were in flight at once.
private final class CountingFetcher: ImageFetching {
    private struct State {
        var calls = 0
        var inFlight = 0
        var maxInFlight = 0
    }

    private let state = Mutex(State())
    let delay: Duration

    init(delay: Duration = .zero) { self.delay = delay }

    var calls: Int { state.withLock { $0.calls } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }

    func imageData(assetID: String, variant: ImageVariant) async throws -> Data {
        state.withLock { state in
            state.calls += 1
            state.inFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.inFlight)
        }
        defer { state.withLock { $0.inFlight -= 1 } }
        if delay > .zero { try await Task.sleep(for: delay) }
        return tinyJPEG
    }

    func faces(assetID: String) async throws -> [FaceBox] { [] }
}

private func dir() -> URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }

private func ids(_ count: Int) -> [String] { (0..<count).map { "p\(String(format: "%03d", $0))" } }

/// The bytes one cached photo takes (the tiny JPEG plus its metadata), measured on a scratch cache.
private func bytesPerPhoto() async throws -> Int64 {
    let scratch = dir()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let cache = ImageCache(directory: scratch, limitBytes: 100_000_000)
    let loader = ImageLoader(fetcher: CountingFetcher(), cache: cache)
    _ = try await loader.load(Asset(id: "p000"), sourceKey: "K", maxPixelSize: 8, wantFaces: false)
    return await cache.usageBytes
}

private struct Env {
    let directory = dir()
    let cache: ImageCache
    let fetcher: CountingFetcher
    let loader: ImageLoader

    init(limitBytes: Int64, delay: Duration = .zero) {
        cache = ImageCache(directory: directory, limitBytes: limitBytes)
        fetcher = CountingFetcher(delay: delay)
        loader = ImageLoader(fetcher: fetcher, cache: cache)
    }

    func prefetcher(
        _ source: FakeSource, maxConcurrent: Int = 2, errorBackoff: Duration = .milliseconds(1)
    ) -> CachePrefetcher {
        CachePrefetcher(
            source: source, loader: loader, cache: cache, sourceKey: "K", maxPixelSize: 8,
            maxConcurrent: maxConcurrent, pause: .milliseconds(1), errorBackoff: errorBackoff)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

@Suite struct CachePrefetcherTests {
    @Test func fillsUntilNinetyFivePercent() async throws {
        let size = try await bytesPerPhoto()
        // Room for 10.5 photos: 95% is 9.975, so the tenth photo reaches the threshold.
        let limit = size * 10 + size / 2
        let env = Env(limitBytes: limit)
        defer { env.cleanUp() }
        let prefetcher = env.prefetcher(FakeSource(ids: ids(100)), maxConcurrent: 1)

        await prefetcher.start()
        #expect(await eventually { await !prefetcher.isRunning })

        #expect(await env.cache.count == 10)
        #expect(await env.cache.usageBytes >= Int64(Double(limit) * 0.95))
        #expect(env.fetcher.calls == 10)
    }

    @Test func neverExceedsTwoConcurrentDownloads() async throws {
        let size = try await bytesPerPhoto()
        let env = Env(limitBytes: size * 20, delay: .milliseconds(20))
        defer { env.cleanUp() }
        let prefetcher = env.prefetcher(FakeSource(ids: ids(100)), maxConcurrent: 2)

        await prefetcher.start()
        #expect(await eventually { await !prefetcher.isRunning })

        #expect(env.fetcher.maxInFlight == 2)
        #expect(await env.cache.count >= 18)
    }

    @Test func stopCancelsInFlightWork() async throws {
        let env = Env(limitBytes: 100_000_000, delay: .seconds(30))
        defer { env.cleanUp() }
        let prefetcher = env.prefetcher(FakeSource(ids: ids(100)))

        await prefetcher.start()
        #expect(await eventually { env.fetcher.calls >= 1 })
        await prefetcher.stop()
        #expect(await !prefetcher.isRunning)

        let callsAtStop = env.fetcher.calls
        try await Task.sleep(for: .milliseconds(500))
        #expect(env.fetcher.calls == callsAtStop)
        #expect(await env.cache.count == 0)
    }

    @Test func startWhileRunningIsNoOpAndRestartsAfterStop() async throws {
        let env = Env(limitBytes: 100_000_000, delay: .seconds(30))
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids(100))
        let prefetcher = env.prefetcher(source, maxConcurrent: 1)

        await prefetcher.start()
        await prefetcher.start()
        #expect(await eventually { env.fetcher.calls >= 1 })
        #expect(source.batchCalls == 1)

        await prefetcher.stop()
        await prefetcher.start()
        #expect(await prefetcher.isRunning)
        #expect(await eventually { source.batchCalls == 2 })
        await prefetcher.stop()
    }

    @Test func backsOffAfterSourceError() async throws {
        let env = Env(limitBytes: 100_000_000)
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids(100), failing: true)
        let prefetcher = env.prefetcher(source, errorBackoff: .seconds(30))

        await prefetcher.start()
        #expect(await eventually { source.batchCalls == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(source.batchCalls == 1, "no retry during the back-off")
        #expect(await prefetcher.isRunning)
        await prefetcher.stop()
    }

    @Test func resumesAfterSourceRecovers() async throws {
        let env = Env(limitBytes: 100_000_000)
        defer { env.cleanUp() }
        let source = FakeSource(ids: ids(100), failing: true)
        let prefetcher = env.prefetcher(source, errorBackoff: .milliseconds(5))

        await prefetcher.start()
        #expect(await eventually { source.batchCalls >= 2 })
        source.setFailing(false)
        #expect(await eventually { await env.cache.count > 0 })
        await prefetcher.stop()
    }

    @Test func skipsCachedAssetsAndImageErrors() async throws {
        let env = Env(limitBytes: 100_000_000)
        defer { env.cleanUp() }
        _ = try await env.loader.load(Asset(id: "p000"), sourceKey: "K", maxPixelSize: 8, wantFaces: false)
        let callsBefore = env.fetcher.calls
        // One batch of the three assets, one of them cached; the whole pool is then cached.
        let source = FakeSource(ids: ["p000", "p001", "p002"], script: [["p000", "p001", "p002"]])
        let prefetcher = env.prefetcher(source)

        await prefetcher.start()
        #expect(await eventually { await env.cache.count == 3 })
        #expect(env.fetcher.calls == callsBefore + 2)
        await prefetcher.stop()
    }

    @Test func givesUpWhenBatchesYieldNothingNew() async throws {
        let env = Env(limitBytes: 100_000_000)
        defer { env.cleanUp() }
        let source = FakeSource(ids: ["p000", "p001"])
        let prefetcher = env.prefetcher(source)

        await prefetcher.start()
        #expect(await eventually { await !prefetcher.isRunning })
        #expect(await env.cache.count == 2)
        #expect(source.batchCalls == 1 + 5, "one productive batch, then five fruitless ones")
    }
}

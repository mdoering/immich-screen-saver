import Foundation
import ImmichKit

/// Downloads extra random photos in the background until the cache is nearly full, so the saver
/// can keep going when the server is out of reach. Throttled: a few loads at a time with a pause between.
///
/// Prefetched photos are not recorded as shown. Image errors of single assets are skipped silently.
public actor CachePrefetcher {
    private static let batchSize = 20
    /// Filling stops at this share of the cache limit.
    private static let fillThreshold = 0.95
    /// Batches in a row without a single new photo after which the pool counts as exhausted.
    private static let maxFruitlessBatches = 5

    private let source: any PhotoSource
    private let loader: ImageLoader
    private let cache: ImageCache
    private let sourceKey: String
    private let sizing: PhotoSizing
    private let maxConcurrent: Int
    private let pause: Duration
    private let errorBackoff: Duration

    private var task: Task<Void, Never>?
    private var generation = 0

    /// - Parameters:
    ///   - maxConcurrent: how many photos load at once.
    ///   - pause: the wait between starting two loads.
    ///   - errorBackoff: the wait before asking the source again after it failed.
    public init(
        source: any PhotoSource, loader: ImageLoader, cache: ImageCache, sourceKey: String,
        maxPixelSize: Int, maxConcurrent: Int = 2, pause: Duration = .seconds(2),
        errorBackoff: Duration = .seconds(60)
    ) {
        self.init(
            source: source, loader: loader, cache: cache, sourceKey: sourceKey, sizing: .fixed(maxPixelSize),
            maxConcurrent: maxConcurrent, pause: pause, errorBackoff: errorBackoff)
    }

    /// - Parameters:
    ///   - sizing: how large each photo is fetched, worked out per photo.
    public init(
        source: any PhotoSource, loader: ImageLoader, cache: ImageCache, sourceKey: String,
        sizing: PhotoSizing, maxConcurrent: Int = 2, pause: Duration = .seconds(2),
        errorBackoff: Duration = .seconds(60)
    ) {
        self.source = source
        self.loader = loader
        self.cache = cache
        self.sourceKey = sourceKey
        self.sizing = sizing
        self.maxConcurrent = max(1, maxConcurrent)
        self.pause = pause
        self.errorBackoff = errorBackoff
    }

    /// True from `start()` until the cache is full, the pool is exhausted or `stop()` is called.
    public var isRunning: Bool { task != nil }

    /// Starts filling the cache; does nothing while already running.
    public func start() {
        guard task == nil else { return }
        generation += 1
        let current = generation
        task = Task {
            await run()
            finish(current)
        }
    }

    /// Cancels all work in flight. Nothing is fetched afterwards until `start()` is called again.
    public func stop() {
        task?.cancel()
        task = nil
    }

    private func finish(_ current: Int) {
        if current == generation { task = nil }
    }

    private func run() async {
        var fruitless = 0
        while !Task.isCancelled {
            if await isFull() { return }
            let batch: [Asset]
            do {
                batch = try await source.randomBatch(size: Self.batchSize)
            } catch {
                try? await Task.sleep(for: errorBackoff)
                continue
            }
            var uncached: [Asset] = []
            var seen = Set<String>()
            for asset in batch where seen.insert(asset.id).inserted {
                if await !cache.contains(id: asset.id) { uncached.append(asset) }
            }
            if await load(uncached) > 0 {
                fruitless = 0
            } else {
                fruitless += 1
                if fruitless >= Self.maxFruitlessBatches { return }
                try? await Task.sleep(for: pause)
            }
        }
    }

    /// Loads the assets, `maxConcurrent` at a time, and returns how many were stored.
    private func load(_ assets: [Asset]) async -> Int {
        let loader = loader
        let sourceKey = sourceKey
        let sizing = sizing
        return await withTaskGroup(of: Bool.self) { group in
            var running = 0
            var loaded = 0
            for asset in assets {
                if Task.isCancelled { break }
                if running >= maxConcurrent {
                    if await group.next() == true { loaded += 1 }
                    running -= 1
                }
                if await isFull() { break }
                group.addTask {
                    do {
                        _ = try await loader.load(
                            asset, sourceKey: sourceKey, maxPixelSize: sizing.maxPixelSize(for: asset), wantFaces: true)
                        return true
                    } catch {
                        return false
                    }
                }
                running += 1
                try? await Task.sleep(for: pause)
            }
            for await stored in group where stored { loaded += 1 }
            return loaded
        }
    }

    private func isFull() async -> Bool {
        let limit = await cache.limitBytes
        return await cache.usageBytes >= Int64(Double(limit) * Self.fillThreshold)
    }
}

import Foundation
import ImmichKit

/// Identifies one display's slideshow.
public struct ScreenID: Hashable, Sendable {
    public let raw: Int

    public init(raw: Int) {
        self.raw = raw
    }
}

/// The queue every screen pulls its next photo from.
///
/// It never repeats a photo until the history resets, never puts one photo on two screens at once
/// (unless the pool is smaller than the number of screens), and plays photos from the cache while
/// the source is unreachable, asking the source again at most once per `retryInterval`.
///
/// Calls for different screens interleave at every `await`: an asset is reserved for a screen before
/// its download starts, so two screens never pick the same one.
public actor PhotoQueue {
    /// Photos whose image fails to load are skipped; after this many, the cache takes over.
    private static let maxLoadAttempts = 10
    /// Enough fully seen batches for `ShownHistory.shouldReset` to trigger on an unknown pool.
    private static let maxFetchesPerCall = 3
    private static let persistEvery = 10

    private let source: any PhotoSource
    private let history: ShownHistory
    private let cache: ImageCache
    private let loader: ImageLoader
    private let sourceKey: String
    private let batchSize: Int
    private let retryInterval: Duration
    private let clock = ContinuousClock()
    /// Switches the history to `sourceKey`; awaited before the history is used.
    private let adoption: Task<Void, Never>

    /// Fetched, not yet shown assets.
    private var buffer: [Asset] = []
    private var onScreen: [ScreenID: String] = [:]
    /// Assets being downloaded for a screen.
    private var reserved: Set<String> = []
    private var consecutiveFullySeenBatches = 0
    /// The source's pool size; `.none` until asked, refreshed after each history reset.
    private var cachedPoolSize: Int?? = .none
    private var lastSourceFailure: ContinuousClock.Instant?
    private var unsavedCount = 0

    /// True when the last source call failed.
    public private(set) var isOffline = false

    public init(
        source: any PhotoSource, history: ShownHistory, cache: ImageCache, loader: ImageLoader,
        sourceKey: String, batchSize: Int = 50, retryInterval: Duration = .seconds(60)
    ) {
        self.source = source
        self.history = history
        self.cache = cache
        self.loader = loader
        self.sourceKey = sourceKey
        self.batchSize = batchSize
        self.retryInterval = retryInterval
        self.adoption = Task { await history.adopt(sourceKey: sourceKey) }
    }

    /// The next unseen photo that is not on another screen, loaded and cached; from the cache when the
    /// source fails. Nil only when neither the source nor the cache has anything, or when cancelled.
    public func next(for screen: ScreenID, maxPixelSize: Int, wantFaces: Bool) async -> PhotoItem? {
        await adoption.value
        var attempts = 0
        while attempts < Self.maxLoadAttempts, !Task.isCancelled {
            guard let asset = await reserveFromSource(for: screen) else { break }
            do {
                let item = try await loader.load(
                    asset, sourceKey: sourceKey, maxPixelSize: maxPixelSize, wantFaces: wantFaces)
                reserved.remove(asset.id)
                if Task.isCancelled { return nil }
                await handOut(item.metadata.id, to: screen)
                return item
            } catch {
                reserved.remove(asset.id)
                if Task.isCancelled || error is CancellationError { return nil }
                if let immichError = error as? ImmichError, case .unreachable = immichError {
                    // The network is gone, not the photo: keep it for later and play from the cache.
                    noteSourceFailure()
                    buffer.insert(asset, at: 0)
                    break
                }
                // A broken photo: skip it for the rest of this history cycle.
                await history.record(asset.id)
                attempts += 1
            }
        }
        if Task.isCancelled { return nil }
        return await fromCache(for: screen)
    }

    /// Frees the photo `screen` was showing.
    public func release(screen: ScreenID) {
        onScreen[screen] = nil
    }

    public func currentlyShown() -> Set<String> {
        Set(onScreen.values)
    }

    public func shutdown() async {
        unsavedCount = 0
        try? await history.persist()
    }

    // MARK: Source

    /// An asset from the source, reserved for `screen`; nil when the source is offline or has nothing.
    private func reserveFromSource(for screen: ScreenID) async -> Asset? {
        guard await sourceAvailable() else { return nil }
        var onScreenOnly: [Asset] = []
        var fetches = 0
        while !Task.isCancelled {
            while let index = buffer.firstIndex(where: { isFree($0.id) }) {
                let asset = buffer.remove(at: index)
                reserved.insert(asset.id)
                if await history.contains(asset.id) {
                    reserved.remove(asset.id)
                    continue
                }
                return asset
            }

            guard fetches < Self.maxFetchesPerCall, let batch = await fetchBatch(), !batch.isEmpty else { break }
            fetches += 1
            var unseen: [Asset] = []
            for asset in batch where !(await history.contains(asset.id)) { unseen.append(asset) }
            consecutiveFullySeenBatches = unseen.isEmpty ? consecutiveFullySeenBatches + 1 : 0
            let poolSize = await knownPoolSize()
            if await history.shouldReset(poolSize: poolSize, consecutiveFullySeenBatches: consecutiveFullySeenBatches) {
                await history.reset()
                consecutiveFullySeenBatches = 0
                cachedPoolSize = .none
                unseen = batch
            }

            let free = unseen.filter { isFree($0.id) }
            var known = Set(buffer.map(\.id))
            buffer.append(contentsOf: free.filter { known.insert($0.id).inserted })
            onScreenOnly = unseen.filter { !isFree($0.id) }
            // Unseen photos exist but all are on screens: the pool is smaller than the screen count.
            if free.isEmpty, !unseen.isEmpty { break }
        }
        guard !Task.isCancelled, !isOffline else { return nil }

        // Allow a photo that is on another screen rather than leave this one blank;
        // this screen's own photo only as a last resort.
        let candidates = onScreenOnly.filter { !reserved.contains($0.id) }
        guard let pick = candidates.first(where: { $0.id != onScreen[screen] }) ?? candidates.first else {
            return nil
        }
        reserved.insert(pick.id)
        return pick
    }

    /// True when online, or when a retry is due and `reconnect()` succeeds.
    private func sourceAvailable() async -> Bool {
        guard isOffline else { return true }
        if let lastSourceFailure, clock.now - lastSourceFailure < retryInterval { return false }
        lastSourceFailure = clock.now  // other screens wait for this attempt's outcome
        do {
            try await source.reconnect()
            isOffline = false
            return true
        } catch {
            if !(error is CancellationError) { noteSourceFailure() }
            return false
        }
    }

    private func fetchBatch() async -> [Asset]? {
        do {
            let batch = try await source.randomBatch(size: batchSize)
            isOffline = false
            return batch
        } catch {
            if !(error is CancellationError) { noteSourceFailure() }
            return nil
        }
    }

    private func noteSourceFailure() {
        isOffline = true
        lastSourceFailure = clock.now
    }

    private func knownPoolSize() async -> Int? {
        if let cachedPoolSize { return cachedPoolSize }
        let size: Int? = try? await source.poolSize()
        cachedPoolSize = .some(size)
        return size
    }

    // MARK: Cache

    /// A cached photo for this source: unseen and not on a screen if possible, then any not on a screen,
    /// then any not being downloaded for another screen.
    private func fromCache(for screen: ScreenID) async -> PhotoItem? {
        let seen = await history.ids
        for tier in 0..<3 {
            for _ in 0..<3 {
                let busy = busyIDs()
                let excluding = tier == 0 ? seen.union(busy) : tier == 1 ? busy : reserved
                guard let item = await cache.randomItem(sourceKey: sourceKey, excluding: excluding) else { break }
                if Task.isCancelled { return nil }
                // Another screen may have taken it while the cache was asked.
                if tier < 2, busyIDs().contains(item.metadata.id) { continue }
                await handOut(item.metadata.id, to: screen)
                return item
            }
        }
        return nil
    }

    // MARK: Bookkeeping

    private func busyIDs() -> Set<String> {
        reserved.union(onScreen.values)
    }

    private func isFree(_ id: String) -> Bool {
        !reserved.contains(id) && !onScreen.values.contains(id)
    }

    private func handOut(_ id: String, to screen: ScreenID) async {
        onScreen[screen] = id
        await history.record(id)
        unsavedCount += 1
        if unsavedCount >= Self.persistEvery {
            unsavedCount = 0
            try? await history.persist()
        }
    }
}

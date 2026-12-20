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
/// It never repeats a photo until the history resets, and never puts one photo on two screens at once
/// unless the pool is smaller than the number of screens. When nothing free is left, a screen shows its
/// own photo again (with a new Ken Burns path) rather than another screen's. While the source is
/// unreachable it plays photos from the cache at once; a single background task retries the source at
/// most once per `retryInterval`.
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
    /// The background reconnect attempt, if one is running.
    private var retryTask: Task<Void, Never>?
    private var unsavedCount = 0
    private var isShutDown = false

    /// True when the last source call failed for want of a network. An error that needs the user
    /// (`ImmichError.needsUser`) does not count: the server answered, and the queue asks it again on every call.
    public private(set) var isOffline = false

    /// The source or image error the latest `nextPhoto`/`next` call ran into, if any; cleared when a call
    /// starts. Informational: calls for several screens interleave, so act on `nextPhoto`'s outcome instead.
    public private(set) var lastSourceError: ImmichError?

    /// What one `nextPhoto` call produced.
    public enum Outcome: Sendable, Equatable {
        /// A photo, now on `screen`'s account and recorded as shown. `offline` tells whether it came from the
        /// cache because the source is out of reach.
        case photo(PhotoItem, offline: Bool)
        /// Nothing to show: neither source nor cache had a photo, or the call was cancelled or shut down.
        case nothing(offline: Bool)
        /// The server refused this call for a reason only the user can fix (`ImmichError.needsUser`).
        /// Nothing was handed out or recorded.
        case needsUser(ImmichError)
    }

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
    /// source fails. Nil when `nextPhoto` has no photo.
    public func next(for screen: ScreenID, maxPixelSize: Int, wantFaces: Bool) async -> PhotoItem? {
        if case .photo(let item, _) = await nextPhoto(for: screen, maxPixelSize: maxPixelSize, wantFaces: wantFaces) {
            return item
        }
        return nil
    }

    /// The next unseen photo that is not on another screen, loaded and cached; from the cache when the source
    /// is out of reach. When the server refuses the call for a reason only the user can fix, nothing is handed
    /// out (not even a cached photo) and nothing is recorded.
    public func nextPhoto(for screen: ScreenID, maxPixelSize: Int, wantFaces: Bool) async -> Outcome {
        lastSourceError = nil
        guard !isShutDown else { return .nothing(offline: isOffline) }
        await adoption.value
        guard !isShutDown else { return .nothing(offline: isOffline) }
        if isOffline {
            startRetryIfDue()
        } else {
            var attempts = 0
            loading: while attempts < Self.maxLoadAttempts, !Task.isCancelled, !isOffline {
                switch await pickFromSource(for: screen) {
                case .nothing:
                    break loading
                case .needsUser(let error):
                    lastSourceError = error
                    return .needsUser(error)
                case .keepOwn(let id):
                    if let item = await cache.item(id: id) { return await deliver(item, to: screen) }
                    break loading
                case .asset(let asset):
                    do {
                        let item = try await loader.load(
                            asset, sourceKey: sourceKey, maxPixelSize: maxPixelSize, wantFaces: wantFaces)
                        reserved.remove(asset.id)
                        return await deliver(item, to: screen)
                    } catch {
                        reserved.remove(asset.id)
                        if Task.isCancelled || error is CancellationError { return .nothing(offline: isOffline) }
                        if let immichError = error as? ImmichError, case .unreachable = immichError {
                            // The network is gone, not the photo: keep it for later and play from the cache.
                            lastSourceError = immichError
                            noteSourceFailure()
                            buffer.append(asset)
                            break loading
                        }
                        if let immichError = error as? ImmichError, immichError.needsUser {
                            // The server refuses us, not the photo: keep it for later and report the error.
                            lastSourceError = immichError
                            buffer.append(asset)
                            return .needsUser(immichError)
                        }
                        // A broken photo: skip it for the rest of this history cycle.
                        await history.record(asset.id)
                        attempts += 1
                    }
                }
            }
        }
        if Task.isCancelled { return .nothing(offline: isOffline) }
        return await fromCache(for: screen)
    }

    /// Frees the photo `screen` was showing.
    public func release(screen: ScreenID) {
        onScreen[screen] = nil
    }

    public func currentlyShown() -> Set<String> {
        Set(onScreen.values)
    }

    /// Stops handing out photos, cancels the background retry and persists the history.
    public func shutdown() async {
        isShutDown = true
        retryTask?.cancel()
        retryTask = nil
        await adoption.value
        unsavedCount = 0
        try? await history.persist()
    }

    // MARK: Source

    private enum Pick {
        /// An asset reserved for the screen.
        case asset(Asset)
        /// Nothing free: show the screen's own photo again.
        case keepOwn(String)
        case nothing
        /// The source refused the call for a reason only the user can fix.
        case needsUser(ImmichError)
    }

    /// What `screen` should show next from the source. Only called while online.
    private func pickFromSource(for screen: ScreenID) async -> Pick {
        var onScreenOnly: [Asset] = []
        var fetches = 0
        var exhausted = false
        while !Task.isCancelled {
            // Scanned again after every batch: another screen may have buffered free assets meanwhile.
            while let index = buffer.firstIndex(where: { isFree($0.id) }) {
                let asset = buffer.remove(at: index)
                reserved.insert(asset.id)
                if await history.contains(asset.id) {
                    reserved.remove(asset.id)
                    continue
                }
                return .asset(asset)
            }
            if exhausted { break }

            guard fetches < Self.maxFetchesPerCall else { break }
            let fetched = await fetchBatch()
            if case .needsUser(let error) = fetched { return .needsUser(error) }
            guard case .batch(let batch) = fetched, !batch.isEmpty else { break }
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
            // Unseen photos exist but all are on screens: the pool is no bigger than the screen count.
            if free.isEmpty, !unseen.isEmpty { exhausted = true }
        }
        guard !Task.isCancelled, !isOffline else { return .nothing }
        guard exhausted else { return .nothing }
        if let own = onScreen[screen] { return .keepOwn(own) }

        // This screen has no photo yet and the pool is smaller than the screen count:
        // share another screen's photo rather than stay blank.
        guard let pick = onScreenOnly.first(where: { !reserved.contains($0.id) }) else { return .nothing }
        reserved.insert(pick.id)
        return .asset(pick)
    }

    /// Starts one background attempt to reach the source again, at most once per `retryInterval`.
    /// On success the queue goes back online and the batch fills the buffer.
    private func startRetryIfDue() {
        guard retryTask == nil, !isShutDown else { return }
        if let lastSourceFailure, clock.now - lastSourceFailure < retryInterval { return }
        lastSourceFailure = clock.now
        let source = self.source
        let size = batchSize
        retryTask = Task {
            let outcome: Result<[Asset], any Error>
            do {
                try await source.reconnect()
                outcome = .success(try await source.randomBatch(size: size))
            } catch {
                outcome = .failure(error)
            }
            self.finishRetry(with: outcome)
        }
    }

    private func finishRetry(with outcome: Result<[Asset], any Error>) {
        retryTask = nil
        guard !isShutDown else { return }
        switch outcome {
        case .success(let batch):
            var known = Set(buffer.map(\.id))
            buffer.append(contentsOf: batch.filter { known.insert($0.id).inserted })
            isOffline = false
        case .failure(let error):
            if (error as? ImmichError)?.needsUser == true {
                // Reachable again, but refused: ask on every call, so each call reports the error itself.
                isOffline = false
            } else {
                lastSourceFailure = clock.now
            }
        }
    }

    private enum Fetch {
        case batch([Asset])
        /// Cancelled, or the source is out of reach (the queue is now offline).
        case failed
        case needsUser(ImmichError)
    }

    private func fetchBatch() async -> Fetch {
        do {
            let batch = try await source.randomBatch(size: batchSize)
            isOffline = false
            return .batch(batch)
        } catch is CancellationError {
            return .failed
        } catch {
            let immichError = error as? ImmichError
            if let immichError {
                lastSourceError = immichError
                if immichError.needsUser { return .needsUser(immichError) }
            }
            noteSourceFailure()
            return .failed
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
    /// then this screen's own photo again, then any not being downloaded for another screen.
    private func fromCache(for screen: ScreenID) async -> Outcome {
        let seen = await history.ids
        if let item = await randomCached(excluding: { seen.union(self.busyIDs()) }) {
            return await deliver(item, to: screen)
        }
        if let item = await randomCached(excluding: { self.busyIDs() }) {
            return await deliver(item, to: screen)
        }
        if let own = onScreen[screen], let item = await cache.item(id: own) {
            return await deliver(item, to: screen)
        }
        guard let item = await cache.randomItem(sourceKey: sourceKey, excluding: reserved) else {
            return .nothing(offline: isOffline)
        }
        return await deliver(item, to: screen)
    }

    /// A random cached photo outside `excluding()`, checked again after the await in case another
    /// screen took it meanwhile.
    private func randomCached(excluding: () -> Set<String>) async -> PhotoItem? {
        for _ in 0..<3 {
            guard let item = await cache.randomItem(sourceKey: sourceKey, excluding: excluding()) else { return nil }
            if !excluding().contains(item.metadata.id) { return item }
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

    /// Hands `item` to `screen` and records it as shown, unless the call was cancelled or the queue shut down
    /// meanwhile.
    private func deliver(_ item: PhotoItem, to screen: ScreenID) async -> Outcome {
        guard !Task.isCancelled, !isShutDown else { return .nothing(offline: isOffline) }
        await handOut(item.metadata.id, to: screen)
        return .photo(item, offline: isOffline)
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

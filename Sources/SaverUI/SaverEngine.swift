import AppKit
import Foundation
import ImageIO
import ImmichKit
import SaverCore
import ScreenSaver
import UniformTypeIdentifiers

/// What the engine is doing, for the screen with the most to say (the main saver over the preview).
public enum EngineState: Equatable, Sendable {
    /// No screen attached.
    case idle
    case notConfigured
    case connecting
    case running
    case offline
    case failed(ImmichError)
}

/// Runs the slideshows of all screens in the host process: one shared photo pipeline (client, history, cache,
/// queue, prefetcher) and one loop per attached screen.
///
/// The main saver and the System Settings preview get separate pipelines with their own cache directory and
/// history file, so the two processes never write the same files. The pipeline is built on the first attach
/// and torn down, with history and cache index persisted, when its last screen detaches.
///
/// `shared` is the engine the saver view attaches to. In the screen saver it reads settings and the API key
/// from `ScreenSaverDefaults` for the saver's bundle id. A host such as DevHost calls `configureShared(…)`
/// before anything touches `shared` to supply its own stores.
@MainActor
public final class SaverEngine {
    /// The `ScreenSaverDefaults` module name: the saver's bundle id, never derived from the host's bundle.
    public nonisolated static let moduleName = "io.github.mdoering.ImmichScreenSaver"
    nonisolated static let localMapFile = "map-local.png"
    nonisolated static let mapPointSize = MiniMapRenderer.defaultSize
    static let previewCacheLimit: Int64 = 200_000_000
    /// The Ken Burns move zooms in up to this factor, so photos are fetched large enough to cover the screen
    /// at this zoom.
    static let kenBurnsMaxZoom = 1.15

    static let notConfiguredMessage = ErrorMessages.notConfiguredOnScreen
    static let offlineMessage = ErrorMessages.offline
    static let noPhotosMessage = ErrorMessages.noPhotos

    // MARK: Shared instance

    private static var sharedInstance: SaverEngine?

    /// The process-wide engine; built for the screen saver on first use unless `configureShared` ran before.
    public static var shared: SaverEngine {
        if let sharedInstance { return sharedInstance }
        let defaults: UserDefaults =
            ScreenSaverDefaults(forModuleWithName: moduleName) ?? UserDefaults(suiteName: moduleName) ?? .standard
        let engine = SaverEngine(
            settingsStore: DefaultsSettingsStore(defaults: defaults), secretStore: makeSecretStore(defaults: defaults))
        sharedInstance = engine
        return engine
    }

    /// Makes `shared` use these stores. Call once, before the first saver view starts.
    public static func configureShared(settingsStore: any SettingsStore, secretStore: any SecretStore) {
        precondition(sharedInstance == nil, "configureShared must run before SaverEngine.shared is first used")
        sharedInstance = SaverEngine(settingsStore: settingsStore, secretStore: secretStore)
    }

    public nonisolated static var defaultCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "ImmichScreenSaver", directoryHint: .isDirectory)
    }

    public nonisolated static var defaultSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "ImmichScreenSaver", directoryHint: .isDirectory)
    }

    // MARK: State

    private struct Attachment {
        let controller: SlideshowController
        let isPreview: Bool
        let loop: Task<Void, Never>
    }

    /// The stores this engine reads; the Options sheet edits the same ones.
    public let settingsStore: any SettingsStore
    public let secretStore: any SecretStore
    private let cacheDirectory: URL
    private let supportDirectory: URL
    private let clientFactory: @Sendable (ServerEndpoint, String) -> ImmichClient

    /// Wait before asking the queue again after it had nothing.
    var retryDelay: Duration = .seconds(5)
    /// Replaces `secondsPerPhoto` between photos, which settings clamp to at least 5 s. For tests.
    var photoIntervalOverride: Double?
    /// Wait before trying another photo after one failed to decode.
    var decodeRetryDelay: Duration = .milliseconds(500)
    /// How long a screen's first photo waits for the server before a cached photo bridges the wait.
    var startupCacheGrace: Duration = .milliseconds(1500)

    /// Keyed by `isPreview`.
    private var pipelines: [Bool: Pipeline] = [:]
    private var attachments: [ScreenID: Attachment] = [:]
    /// Per `isPreview`: the latest release or teardown; a new pipeline of that kind starts after it.
    private var stopping: [Bool: Task<Void, Never>] = [:]
    /// Loops whose task has not returned yet, attached or not.
    private var liveLoops: Set<Int> = []
    private var nextLoopID = 0
    private var nextPipelineID = 0
    /// Screens `clear()` detached and will re-attach, with the controller to put back. A detach or attach of
    /// the same screen while the clear is suspended removes it, so a view that stopped is not revived.
    private var suspended: [ScreenID: SlideshowController] = [:]
    private static var atlasWarmed = false

    public var state: EngineState {
        (pipelines[false] ?? pipelines[true])?.state ?? .idle
    }

    /// Slideshow loops still running (a loop ends when cancelled, or when it has only a message to show).
    var activeLoopCount: Int { liveLoops.count }
    var pipelineCount: Int { pipelines.count }

    /// - Parameters:
    ///   - cacheDirectory: holds `main/` (the saver) and `preview/` (System Settings) photo caches.
    ///   - supportDirectory: holds `history.json` and `history-preview.json`.
    public init(
        settingsStore: any SettingsStore,
        secretStore: any SecretStore,
        cacheDirectory: URL = SaverEngine.defaultCacheDirectory,
        supportDirectory: URL = SaverEngine.defaultSupportDirectory,
        clientFactory: @escaping @Sendable (ServerEndpoint, String) -> ImmichClient = {
            ImmichClient(endpoint: $0, apiKey: $1)
        }
    ) {
        self.settingsStore = settingsStore
        self.secretStore = secretStore
        self.cacheDirectory = cacheDirectory
        self.supportDirectory = supportDirectory
        self.clientFactory = clientFactory
    }

    // MARK: Screens

    /// Starts a slideshow on `controller`. A screen that is already attached is detached first.
    public func attach(screen: ScreenID, controller: SlideshowController, isPreview: Bool) {
        suspended[screen] = nil
        if attachments[screen] != nil { detach(screen: screen) }
        let pipeline = pipelines[isPreview] ?? startPipeline(isPreview: isPreview, controller: controller)
        pipeline.screens.insert(screen)
        let loopID = nextLoopID
        nextLoopID += 1
        liveLoops.insert(loopID)
        let loop = Task { [weak self] in
            guard let self else { return }
            await self.run(screen: screen, controller: controller, pipeline: pipeline)
            self.liveLoops.remove(loopID)
        }
        attachments[screen] = Attachment(controller: controller, isPreview: isPreview, loop: loop)
    }

    /// Stops the screen's loop and clears its controller. The last screen of a pipeline tears it down.
    ///
    /// With `controller`, only that controller's attachment is detached: a stale view whose screen was taken
    /// over by a newer one cannot stop the newer slideshow.
    public func detach(screen: ScreenID, controller: SlideshowController? = nil) {
        guard let attachment = attachments[screen] else {
            if let held = suspended[screen], controller == nil || controller === held { suspended[screen] = nil }
            return
        }
        if let controller, attachment.controller !== controller { return }
        attachments[screen] = nil
        attachment.loop.cancel()
        attachment.controller.stop()
        let kind = attachment.isPreview
        guard let pipeline = pipelines[kind] else { return }
        pipeline.screens.remove(screen)
        let isLast = pipeline.screens.isEmpty
        if isLast {
            pipelines[kind] = nil
            pipeline.connection?.cancel()
            pipeline.prefetchStarter?.cancel()
        }
        let previous = stopping[kind]
        let parts = pipeline.parts
        let starter = isLast ? pipeline.prefetchStarter : nil
        let loop = attachment.loop
        stopping[kind] = Task {
            await previous?.value
            // Released only once the loop has returned, so it cannot claim a photo for the screen afterwards.
            await loop.value
            guard let parts = await parts?.value else { return }
            await parts.queue.release(screen: screen)
            guard isLast else { return }
            // Once the starter has finished, nothing can start the prefetcher again.
            await starter?.value
            await parts.queue.shutdown()
            await parts.prefetcher?.stop()
            try? await parts.cache.persist()
            try? await parts.history.persist()
        }
    }

    /// Rebuilds client, source, queue and prefetcher from the stored settings for the attached screens.
    public func reloadSettings() {
        let current = attachments
        for screen in current.keys { detach(screen: screen) }
        for (screen, attachment) in current {
            attach(screen: screen, controller: attachment.controller, isPreview: attachment.isPreview)
        }
    }

    // MARK: Cache control

    private var mainCacheDirectory: URL {
        cacheDirectory.appending(path: "main", directoryHint: .isDirectory)
    }

    /// Bytes in the main saver's photo cache: the running pipeline's cache, or what is on disk. The disk is only
    /// read: opening the cache would sweep it, and the saver may be running in another process.
    public func usageBytes() async -> Int64 {
        if let parts = pipelines[false]?.parts { return await parts.value.cache.usageBytes }
        let directory = mainCacheDirectory
        return await Task.detached(priority: .userInitiated) { ImageCache.diskUsage(directory: directory) }.value
    }

    /// Deletes every cached photo of the main saver. Running screens are detached first, so nothing writes
    /// to the cache meanwhile, and re-attached afterwards: they rebuild their pipeline and refill the cache.
    public func clear() async throws {
        let running = attachments.filter { !$0.value.isPreview }
        for (screen, attachment) in running { suspended[screen] = attachment.controller }
        for screen in running.keys { detach(screen: screen) }
        await waitUntilStopped()
        defer {
            for (screen, attachment) in running {
                // Only a screen nobody detached or re-attached meanwhile, and whose view is still the one.
                guard suspended[screen] === attachment.controller, attachments[screen] == nil else { continue }
                suspended[screen] = nil
                attach(screen: screen, controller: attachment.controller, isPreview: false)
            }
        }
        try await ImageCache(directory: mainCacheDirectory, limitBytes: settingsStore.load().cacheLimitBytes).clear()
    }

    /// Waits until every detached screen's loop has returned and its photo is released, and every torn down
    /// pipeline has persisted its state.
    public func waitUntilStopped() async {
        for task in Array(stopping.values) { await task.value }
    }

    /// The parts of the running pipeline of that kind, once built. For tests.
    func parts(isPreview: Bool) async -> PipelineParts? {
        guard let task = pipelines[isPreview]?.parts else { return nil }
        return await task.value
    }

    // MARK: Pipeline

    private func startPipeline(isPreview: Bool, controller: SlideshowController) -> Pipeline {
        let settings = settingsStore.load()
        nextPipelineID += 1
        guard let endpoint = settings.endpoint, let apiKey = secretStore.apiKey(), !apiKey.isEmpty else {
            let pipeline = Pipeline(
                id: nextPipelineID, settings: settings, state: .notConfigured, parts: nil, connection: nil)
            pipelines[isPreview] = pipeline
            return pipeline
        }

        let client = clientFactory(endpoint, apiKey)
        let source = SelectionSource(client: client, albumIDs: settings.albumIDs, favoritesOnly: settings.favoritesOnly)
        let config = PartsConfig(
            cacheDirectory: isPreview
                ? cacheDirectory.appending(path: "preview", directoryHint: .isDirectory) : mainCacheDirectory,
            cacheLimit: isPreview ? Self.previewCacheLimit : settings.cacheLimitBytes,
            historyURL: supportDirectory.appending(path: isPreview ? "history-preview.json" : "history.json"),
            sourceKey: settings.sourceKey(apiKey: apiKey),
            prefetchSizing: isPreview ? nil : prefetchSizing(for: controller))
        let previous = stopping[isPreview]
        let parts = Task {
            await previous?.value
            return await Self.buildParts(config, source: source, client: client)
        }
        let needsAlbums = !settings.albumIDs.isEmpty
        let connectTask = Task { await Self.connect(client, source: source, needsAlbums: needsAlbums) }
        let pipeline = Pipeline(
            id: nextPipelineID, settings: settings, state: .connecting, parts: parts, connection: connectTask)
        pipelines[isPreview] = pipeline

        Task { [weak self, weak pipeline] in
            let outcome = await connectTask.value
            guard !Task.isCancelled, let self, let pipeline else { return }
            self.apply(outcome, to: pipeline)
        }
        if !isPreview {
            pipeline.prefetchStarter = Task {
                if case .failed = await connectTask.value { return }
                let parts = await parts.value
                guard !Task.isCancelled else { return }
                await parts.prefetcher?.start()
            }
            if settings.showInfoLine, settings.showMiniMap { warmAtlas() }
        }
        return pipeline
    }

    /// Records the connect result. The loops do not wait for it; a failure stops every screen of the pipeline
    /// and leaves the message on it.
    private func apply(_ outcome: ConnectOutcome, to pipeline: Pipeline) {
        switch outcome {
        case .connected:
            if pipeline.state == .connecting { pipeline.state = .running }
        case .offline:
            if pipeline.state == .connecting { pipeline.state = .offline }
        case .failed(let error):
            pipeline.connectFailure = error
            pipeline.state = .failed(error)
            for screen in pipeline.screens {
                guard let attachment = attachments[screen] else { continue }
                attachment.loop.cancel()
                attachment.controller.stop()
                attachment.controller.showMessage(Self.message(for: error))
            }
        }
    }

    /// Sizes for the largest screen, in pixels: what the prefetcher downscales to, so a prefetched photo is
    /// sharp on any screen.
    private func prefetchSizing(for controller: SlideshowController) -> PhotoSizing {
        let screens = NSScreen.screens.map {
            CGSize(width: $0.frame.width * $0.backingScaleFactor, height: $0.frame.height * $0.backingScaleFactor)
        }
        let largest = (screens + [controller.screenPixelSize]).max { max($0.width, $0.height) < max($1.width, $1.height) }
        return .cover(screen: largest ?? controller.screenPixelSize, zoom: Self.kenBurnsMaxZoom)
    }

    /// Parses the country outlines in the background, so the first mini map does not stall.
    private func warmAtlas() {
        guard !Self.atlasWarmed else { return }
        Self.atlasWarmed = true
        Task.detached(priority: .utility) {
            _ = CountryAtlas.shared.worldPolygons
            _ = CountryAtlas.shared.country(containingLatitude: 0, longitude: 0)
        }
    }

    @concurrent
    private nonisolated static func buildParts(
        _ config: PartsConfig, source: SelectionSource, client: ImmichClient
    ) async -> PipelineParts {
        let cache = ImageCache(directory: config.cacheDirectory, limitBytes: config.cacheLimit)
        // Opening sweeps orphans but does not evict; a lowered limit takes effect here.
        await cache.setLimit(config.cacheLimit)
        let history = ShownHistory(fileURL: config.historyURL)
        let loader = ImageLoader(fetcher: client, cache: cache)
        let queue = PhotoQueue(source: source, history: history, cache: cache, loader: loader, sourceKey: config.sourceKey)
        let prefetcher = config.prefetchSizing.map {
            CachePrefetcher(source: source, loader: loader, cache: cache, sourceKey: config.sourceKey, sizing: $0)
        }
        return PipelineParts(cache: cache, history: history, queue: queue, prefetcher: prefetcher)
    }

    /// Probes the server, then checks the key with an authenticated call: the album list, which also gives the
    /// source its album weights. Unreachable servers, HTTP errors and undecodable answers (a captive portal)
    /// count as offline, and the queue retries; a too old server or a rejected key needs the user. A key
    /// without album permission only matters when albums are selected.
    @concurrent
    private nonisolated static func connect(
        _ client: ImmichClient, source: SelectionSource, needsAlbums: Bool
    ) async -> ConnectOutcome {
        do {
            _ = try await client.connect()
            let albums = try await client.albums()
            await source.provide(albums: albums)
            return .connected
        } catch let error as ImmichError {
            switch error {
            case .unreachable, .http, .decoding: return .offline
            case .forbidden where !needsAlbums: return .connected
            default: return .failed(error)
            }
        } catch {
            return .offline
        }
    }

    // MARK: Loop

    /// Shows photos on one screen until cancelled. It does not wait for the connect check, so a cached photo
    /// can show at once; when that check fails, `apply` cancels the loop and shows the message.
    ///
    /// Look-ahead: right after a photo goes on screen the loop asks the queue for the next one (reserved for
    /// this screen, recorded as shown only once it is on screen) and decodes it, then waits for its slot. So the
    /// change happens on time, at the scheduled moment or as soon as a late photo is ready.
    ///
    /// Startup: when the server has not produced the first photo within `startupCacheGrace` (a primary address
    /// that hangs, say), a cached photo goes up first and the request still in flight becomes the next photo.
    private func run(screen: ScreenID, controller: SlideshowController, pipeline: Pipeline) async {
        var pending: Task<PhotoQueue.Outcome, Never>?
        await loop(screen: screen, controller: controller, pipeline: pipeline, pending: &pending)
        // A request still in flight is cancelled and awaited, so nothing is handed out after the loop ends.
        if let pending {
            pending.cancel()
            _ = await pending.value
        }
    }

    private func loop(
        screen: ScreenID, controller: SlideshowController, pipeline: Pipeline,
        pending: inout Task<PhotoQueue.Outcome, Never>?
    ) async {
        guard let partsTask = pipeline.parts else {
            controller.showMessage(Self.notConfiguredMessage)
            return
        }
        let scheduler = SlideScheduler(
            secondsPerPhoto: photoIntervalOverride ?? pipeline.settings.secondsPerPhoto,
            crossfade: SaverSettings.crossfadeSeconds)
        let parts = await partsTask.value
        let queue = parts.queue
        // Per photo: a portrait photo on a landscape screen is fetched tall enough to cover the screen.
        let sizing = PhotoSizing.cover(screen: controller.screenPixelSize, zoom: Self.kenBurnsMaxZoom)
        /// When the photo on screen may give way to the next; nil until the first photo is up.
        var due: ContinuousClock.Instant?

        while !Task.isCancelled {
            if let failure = pipeline.connectFailure {
                controller.showMessage(Self.message(for: failure))
                return
            }
            let request =
                pending ?? Task { await queue.reserveNextPhoto(for: screen, sizing: sizing, wantFaces: true) }
            pending = request
            var bridging: PhotoQueue.Outcome?
            if due == nil, await Self.outcome(of: request, within: startupCacheGrace) == nil {
                // The server is slow to answer: bridge with a cached photo; the request becomes the next photo.
                let cached = await queue.reserveCachedPhoto(for: screen)
                if case .photo = cached { bridging = cached }
            }
            let outcome: PhotoQueue.Outcome
            if let bridging {
                outcome = bridging
            } else {
                outcome = await Self.outcome(of: request)
                pending = nil
            }
            guard !Task.isCancelled, pipeline.connectFailure == nil else { continue }

            let item: PhotoItem
            switch outcome {
            case .needsUser(let error):
                // A key revoked mid-run, say: show why rather than play on; keep asking in case it is fixed.
                pipeline.state = .failed(error)
                controller.showMessage(Self.message(for: error))
                guard await Self.sleep(for: retryDelay) else { return }
                continue
            case .nothing(let offline):
                if pipeline.state != .connecting { pipeline.state = offline ? .offline : .running }
                controller.showMessage(offline ? Self.offlineMessage : Self.noPhotosMessage)
                guard await Self.sleep(for: retryDelay) else { return }
                continue
            case .photo(let photo, let offline):
                if pipeline.state != .connecting { pipeline.state = offline ? .offline : .running }
                item = photo
            }

            let prepared: PreparedPhoto
            switch await controller.prepare(item, settings: pipeline.settings) {
            case .ready(let ready):
                prepared = ready
            case .undecodable, .discarded:
                // A broken file: drop it and try another soon rather than wait a whole interval.
                await queue.releaseUpcoming(item.metadata.id, on: screen)
                guard await Self.sleep(for: decodeRetryDelay) else { return }
                continue
            }

            // The first photo goes up as soon as it is ready; after that each screen changes on its own turn, so
            // several screens take turns instead of changing together.
            if let due {
                guard await Self.sleep(until: due) else { return }
            }
            guard !Task.isCancelled, pipeline.connectFailure == nil else { continue }

            let shownAt = ContinuousClock.now
            let anchor = pipeline.anchor ?? shownAt
            let turn = turn(of: screen, in: pipeline)
            let next = scheduler.nextChange(
                shownAt: Self.seconds(from: anchor, to: shownAt), slot: turn.slot, count: turn.count)
            let nextDue = anchor + .seconds(next)
            let timing = scheduler.staying(Self.seconds(from: shownAt, to: nextDue))

            controller.showMessage(nil)
            if controller.show(prepared, timing: timing) == .shown {
                if pipeline.anchor == nil { pipeline.anchor = shownAt }
                await queue.markShown(item.metadata.id, on: screen)
                due = nextDue
            } else {
                await queue.releaseUpcoming(item.metadata.id, on: screen)
            }
        }
    }

    /// This screen's place among the pipeline's screens, in display-number order, and how many there are.
    private func turn(of screen: ScreenID, in pipeline: Pipeline) -> (slot: Int, count: Int) {
        let ordered = pipeline.screens.sorted { $0.raw < $1.raw }
        return (ordered.firstIndex(of: screen) ?? 0, max(ordered.count, 1))
    }

    private static func seconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let parts = (end - start).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// False when cancelled.
    private static func sleep(for duration: Duration) async -> Bool {
        try? await Task.sleep(for: duration)
        return !Task.isCancelled
    }

    /// The queue request's outcome; cancelling the caller cancels the request.
    private static func outcome(of request: Task<PhotoQueue.Outcome, Never>) async -> PhotoQueue.Outcome {
        await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
    }

    /// The queue request's outcome if it comes within `timeout`, otherwise nil while the request keeps running.
    /// Cancelling the caller cancels the request.
    private static func outcome(of request: Task<PhotoQueue.Outcome, Never>, within timeout: Duration) async
        -> PhotoQueue.Outcome?
    {
        await withTaskCancellationHandler {
            await SlideshowController.value(of: request, within: timeout)
        } onCancel: {
            request.cancel()
        }
    }

    /// False when cancelled.
    private static func sleep(until deadline: ContinuousClock.Instant) async -> Bool {
        try? await Task.sleep(until: deadline, clock: .continuous)
        return !Task.isCancelled
    }

    /// What the screen says about `error`.
    static func message(for error: ImmichError) -> String {
        ErrorMessages.text(for: error, on: .screen)
    }

    // MARK: Mini map

    /// The map provider for a `SlideshowController`: 120×80 pt at the scale `scale` returns when asked.
    public nonisolated func mapProvider(
        scale: @escaping @MainActor @Sendable () -> CGFloat
    ) -> SlideshowController.MapProvider {
        { [weak self] metadata, level in
            let scaleFactor = await scale()
            guard let (cache, pipelineID) = await self?.mainCache() else {
                return await Self.mapImage(for: metadata, level: level, scale: scaleFactor, cache: nil)
            }
            return await Self.mapImage(
                for: metadata, level: level, scale: scaleFactor, cache: cache,
                isCurrent: { [weak self] in await self?.isMainPipeline(pipelineID) ?? false })
        }
    }

    private func mainCache() async -> (ImageCache, Int)? {
        guard let pipeline = pipelines[false], let task = pipeline.parts else { return nil }
        return (await task.value.cache, pipeline.id)
    }

    private func isMainPipeline(_ id: Int) -> Bool {
        pipelines[false]?.id == id
    }

    /// World and country maps are drawn from the bundled atlas every time. The local map is a MapKit snapshot,
    /// kept beside the photo in the cache as `map-local.png`; when there is no snapshot (offline), the country
    /// map stands in and nothing is cached. Nothing is stored either once the request was cancelled or
    /// `isCurrent` says the cache belongs to a pipeline that has been torn down.
    nonisolated static func mapImage(
        for metadata: PhotoMetadata, level: MapLevel, scale: CGFloat, cache: ImageCache?,
        renderer: MiniMapRenderer = MiniMapRenderer(), isCurrent: @Sendable () async -> Bool = { true }
    ) async -> CGImage? {
        guard let latitude = metadata.latitude, let longitude = metadata.longitude else { return nil }
        guard level == .local else {
            return await renderer.image(
                latitude: latitude, longitude: longitude, level: level, pointSize: mapPointSize, scale: scale)
        }
        if let cache, let url = await cache.attachmentURL(assetID: metadata.id, file: localMapFile),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let cached = CGImageSourceCreateImageAtIndex(source, 0, nil)
        {
            return cached
        }
        guard
            let image = await renderer.localImage(
                latitude: latitude, longitude: longitude, pointSize: mapPointSize, scale: scale)
        else {
            return await renderer.image(
                latitude: latitude, longitude: longitude, level: .country, pointSize: mapPointSize, scale: scale)
        }
        if let cache, !Task.isCancelled, await isCurrent(), let png = pngData(image) {
            _ = try? await cache.attach(assetID: metadata.id, file: localMapFile, data: png)
        }
        return image
    }

    private nonisolated static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - Pipeline pieces

/// The photo pipeline of one kind (main saver or preview).
@MainActor
private final class Pipeline {
    let id: Int
    let settings: SaverSettings
    var state: EngineState
    /// Set when the connect check failed for a reason only the user can fix; the loops stop.
    var connectFailure: ImmichError?
    /// Nil when not configured.
    let parts: Task<PipelineParts, Never>?
    let connection: Task<ConnectOutcome, Never>?
    /// Starts the prefetcher once connected; main saver only.
    var prefetchStarter: Task<Void, Never>?
    var screens: Set<ScreenID> = []
    /// When this pipeline's first photo went up: the shared starting point of every screen's turns.
    var anchor: ContinuousClock.Instant?

    init(
        id: Int, settings: SaverSettings, state: EngineState, parts: Task<PipelineParts, Never>?,
        connection: Task<ConnectOutcome, Never>?
    ) {
        self.id = id
        self.settings = settings
        self.state = state
        self.parts = parts
        self.connection = connection
    }
}

struct PipelineParts: Sendable {
    let cache: ImageCache
    let history: ShownHistory
    let queue: PhotoQueue
    /// Nil for the preview, which never prefetches.
    let prefetcher: CachePrefetcher?
}

private struct PartsConfig: Sendable {
    let cacheDirectory: URL
    let cacheLimit: Int64
    let historyURL: URL
    let sourceKey: String
    let prefetchSizing: PhotoSizing?
}

private enum ConnectOutcome: Sendable {
    case connected
    case offline
    case failed(ImmichError)
}

/// Random photos for the configured selection. The album list (for the album weights) comes from the engine's
/// key check or, failing that, is fetched on first use, so a saver that starts offline still weighs albums
/// correctly once the server is back.
actor SelectionSource: PhotoSource {
    private let client: ImmichClient
    private let albumIDs: [String]
    private let favoritesOnly: Bool
    private var resolved: ImmichPhotoSource?

    init(client: ImmichClient, albumIDs: [String], favoritesOnly: Bool) {
        self.client = client
        self.albumIDs = albumIDs
        self.favoritesOnly = favoritesOnly
    }

    func randomBatch(size: Int) async throws -> [Asset] {
        try await source().randomBatch(size: size)
    }

    func poolSize() async throws -> Int? {
        try await source().poolSize()
    }

    func reconnect() async throws {
        _ = try await client.connect()
    }

    /// Hands over an album list fetched elsewhere (the engine's key check), saving a request.
    func provide(albums: [Album]) {
        guard resolved == nil else { return }
        resolved = ImmichPhotoSource(client: client, albumIDs: albumIDs, favoritesOnly: favoritesOnly, albums: albums)
    }

    private func source() async throws -> ImmichPhotoSource {
        if let resolved { return resolved }
        let albums = albumIDs.isEmpty ? [] : try await client.albums()
        let source = ImmichPhotoSource(
            client: client, albumIDs: albumIDs, favoritesOnly: favoritesOnly, albums: albums)
        resolved = source
        return source
    }
}

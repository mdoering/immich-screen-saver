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
    /// The Ken Burns move zooms in up to this factor, so photos are fetched this much larger than the screen.
    static let kenBurnsMaxZoom = 1.15

    static let notConfiguredMessage = "Open Options to connect to your Immich server."
    static let offlineMessage = "Can't reach your Immich server. Retrying…"
    static let noPhotosMessage = "No photos to show. Check the albums and favorites filter in Options."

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

    private let settingsStore: any SettingsStore
    private let secretStore: any SecretStore
    private let cacheDirectory: URL
    private let supportDirectory: URL
    private let clientFactory: @Sendable (ServerEndpoint, String) -> ImmichClient

    /// Random start delay of each screen. Narrowed by tests.
    var initialOffsetRange: ClosedRange<Double> = 0...3
    /// Wait before asking the queue again after it had nothing.
    var retryDelay: Duration = .seconds(5)

    /// Keyed by `isPreview`.
    private var pipelines: [Bool: Pipeline] = [:]
    private var attachments: [ScreenID: Attachment] = [:]
    /// Per `isPreview`: the latest release or teardown; a new pipeline of that kind starts after it.
    private var stopping: [Bool: Task<Void, Never>] = [:]
    private static var atlasWarmed = false

    public var state: EngineState {
        (pipelines[false] ?? pipelines[true])?.state ?? .idle
    }

    /// Screens with a slideshow loop.
    var activeLoopCount: Int { attachments.count }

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
        if attachments[screen] != nil { detach(screen: screen) }
        let pipeline = pipelines[isPreview] ?? startPipeline(isPreview: isPreview, controller: controller)
        pipeline.screens.insert(screen)
        let loop = Task { [weak self] in
            guard let self else { return }
            await self.run(screen: screen, controller: controller, pipeline: pipeline)
        }
        attachments[screen] = Attachment(controller: controller, isPreview: isPreview, loop: loop)
    }

    /// Stops the screen's loop and clears its controller. The last screen of a pipeline tears it down.
    public func detach(screen: ScreenID) {
        guard let attachment = attachments.removeValue(forKey: screen) else { return }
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
        stopping[kind] = Task {
            await previous?.value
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

    /// Waits until every detached screen is released and every torn down pipeline has persisted its state.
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
        guard let endpoint = settings.endpoint, let apiKey = secretStore.apiKey(), !apiKey.isEmpty else {
            let pipeline = Pipeline(settings: settings, state: .notConfigured, parts: nil, connection: nil)
            pipelines[isPreview] = pipeline
            return pipeline
        }

        let client = clientFactory(endpoint, apiKey)
        let source = SelectionSource(client: client, albumIDs: settings.albumIDs, favoritesOnly: settings.favoritesOnly)
        let config = PartsConfig(
            cacheDirectory: cacheDirectory.appending(path: isPreview ? "preview" : "main", directoryHint: .isDirectory),
            cacheLimit: isPreview ? Self.previewCacheLimit : settings.cacheLimitBytes,
            historyURL: supportDirectory.appending(path: isPreview ? "history-preview.json" : "history.json"),
            sourceKey: settings.sourceKey,
            prefetchPixelSize: isPreview ? nil : prefetchPixelSize(for: controller))
        let previous = stopping[isPreview]
        let parts = Task {
            await previous?.value
            return await Self.buildParts(config, source: source, client: client)
        }
        let connectTask = Task { await Self.connect(client) }
        let pipeline = Pipeline(settings: settings, state: .connecting, parts: parts, connection: connectTask)
        pipelines[isPreview] = pipeline

        Task { [weak pipeline] in
            let outcome = await connectTask.value
            guard !Task.isCancelled, let pipeline, pipeline.state == .connecting else { return }
            switch outcome {
            case .connected: pipeline.state = .running
            case .offline: pipeline.state = .offline
            case .failed(let error): pipeline.state = .failed(error)
            }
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

    /// The largest screen's long edge in pixels, zoomed: what the prefetcher downscales to.
    private func prefetchPixelSize(for controller: SlideshowController) -> Int {
        let screens = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }
        let own = max(controller.screenPixelSize.width, controller.screenPixelSize.height)
        return Self.zoomedPixelSize(longEdge: max(own, screens.max() ?? 0))
    }

    static func zoomedPixelSize(longEdge: CGFloat) -> Int {
        max(1, Int((longEdge * kenBurnsMaxZoom).rounded(.up)))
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
        let prefetcher = config.prefetchPixelSize.map {
            CachePrefetcher(source: source, loader: loader, cache: cache, sourceKey: config.sourceKey, maxPixelSize: $0)
        }
        return PipelineParts(cache: cache, history: history, queue: queue, prefetcher: prefetcher)
    }

    /// Unreachable servers and HTTP errors count as offline (the queue retries); anything else needs the user.
    @concurrent
    private nonisolated static func connect(_ client: ImmichClient) async -> ConnectOutcome {
        do {
            _ = try await client.connect()
            return .connected
        } catch let error as ImmichError {
            switch error {
            case .unreachable, .http: return .offline
            default: return .failed(error)
            }
        } catch {
            return .offline
        }
    }

    // MARK: Loop

    private func run(screen: ScreenID, controller: SlideshowController, pipeline: Pipeline) async {
        guard let partsTask = pipeline.parts, let connection = pipeline.connection else {
            controller.showMessage(Self.notConfiguredMessage)
            return
        }
        let scheduler = SlideScheduler(
            secondsPerPhoto: pipeline.settings.secondsPerPhoto, crossfade: SaverSettings.crossfadeSeconds,
            initialOffsetRange: initialOffsetRange)
        var rng = SystemRandomNumberGenerator()
        let firstShow = ContinuousClock.now + .seconds(scheduler.firstShowDelay(rng: &rng))

        if case .failed(let error) = await connection.value {
            if !Task.isCancelled { controller.showMessage(Self.message(for: error)) }
            return
        }
        let parts = await partsTask.value
        guard await Self.sleep(until: firstShow) else { return }

        let maxPixelSize = Self.zoomedPixelSize(
            longEdge: max(controller.screenPixelSize.width, controller.screenPixelSize.height))
        var holdsPhoto = false
        while !Task.isCancelled {
            if holdsPhoto { await parts.queue.release(screen: screen) }
            let item = await parts.queue.next(for: screen, maxPixelSize: maxPixelSize, wantFaces: true)
            let offline = await parts.queue.isOffline
            guard !Task.isCancelled else { return }
            pipeline.state = offline ? .offline : .running
            guard let item else {
                holdsPhoto = false
                controller.showMessage(offline ? Self.offlineMessage : Self.noPhotosMessage)
                guard await Self.sleep(for: retryDelay) else { return }
                continue
            }
            controller.showMessage(nil)
            await controller.show(item, settings: pipeline.settings)
            holdsPhoto = true
            guard await Self.sleep(for: .seconds(scheduler.nextShowDelay())) else { return }
        }
    }

    /// False when cancelled.
    private static func sleep(for duration: Duration) async -> Bool {
        try? await Task.sleep(for: duration)
        return !Task.isCancelled
    }

    private static func sleep(until deadline: ContinuousClock.Instant) async -> Bool {
        try? await Task.sleep(until: deadline, clock: .continuous)
        return !Task.isCancelled
    }

    static func message(for error: ImmichError) -> String {
        switch error {
        case .insecureTransportBlocked:
            "This Mac's screen saver can't reach this server address. Use an HTTPS address for your Immich server."
        case .serverTooOld(let version):
            "Immich \(version.major).\(version.minor).\(version.patch) is too old. "
                + "This screen saver needs Immich 3.0 or later."
        case .unauthorized:
            "Your Immich server rejected the API key. Open Options to enter a valid key."
        case .forbidden(let permission):
            "The API key is missing the \(permission ?? "required") permission. Open Options to use another key."
        case .notConfigured:
            notConfiguredMessage
        case .unreachable, .http, .decoding:
            "Can't connect to your Immich server. Open Options to check the server address."
        }
    }

    // MARK: Mini map

    /// The map provider for a `SlideshowController`: 120×80 pt at the scale `scale` returns when asked.
    public nonisolated func mapProvider(
        scale: @escaping @MainActor @Sendable () -> CGFloat
    ) -> SlideshowController.MapProvider {
        { [weak self] metadata, level in
            let scaleFactor = await scale()
            let cache = await self?.mainCache()
            return await Self.mapImage(for: metadata, level: level, scale: scaleFactor, cache: cache)
        }
    }

    private func mainCache() async -> ImageCache? {
        guard let task = pipelines[false]?.parts else { return nil }
        return await task.value.cache
    }

    /// World and country maps are drawn from the bundled atlas every time. The local map is a MapKit snapshot,
    /// kept beside the photo in the cache as `map-local.png`; when there is no snapshot (offline), the country
    /// map stands in and nothing is cached.
    nonisolated static func mapImage(
        for metadata: PhotoMetadata, level: MapLevel, scale: CGFloat, cache: ImageCache?,
        renderer: MiniMapRenderer = MiniMapRenderer()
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
        if let cache, let png = pngData(image) {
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
    let settings: SaverSettings
    var state: EngineState
    /// Nil when not configured.
    let parts: Task<PipelineParts, Never>?
    let connection: Task<ConnectOutcome, Never>?
    /// Starts the prefetcher once connected; main saver only.
    var prefetchStarter: Task<Void, Never>?
    var screens: Set<ScreenID> = []

    init(
        settings: SaverSettings, state: EngineState, parts: Task<PipelineParts, Never>?,
        connection: Task<ConnectOutcome, Never>?
    ) {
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
    let prefetchPixelSize: Int?
}

private enum ConnectOutcome: Sendable {
    case connected
    case offline
    case failed(ImmichError)
}

/// Random photos for the configured selection. The album list (for the album weights) is fetched on first
/// use, so a saver that starts offline still weighs albums correctly once the server is back.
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

    private func source() async throws -> ImmichPhotoSource {
        if let resolved { return resolved }
        let albums = albumIDs.isEmpty ? [] : try await client.albums()
        let source = ImmichPhotoSource(
            client: client, albumIDs: albumIDs, favoritesOnly: favoritesOnly, albums: albums)
        resolved = source
        return source
    }
}

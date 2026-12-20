# Immich Screen Saver Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A native macOS 26+ `.saver` that shows random, non-repeating, full-screen Ken Burns photos from an Immich v3/v4 server, one independent slideshow per display, with an optional info line and mini map and an offline cache.

**Architecture:** A Swift package holds all logic in three libraries: `ImmichKit` (API client, models, version adapter), `SaverCore` (settings, history, queue, cache, loader, geo, Ken Burns planning; no AppKit), and `SaverUI` (layers, overlay, mini map, Options sheet, engine, lifecycle). An XcodeGen project builds two thin targets on top: the `ImmichScreenSaver.saver` bundle, whose principal class is a `ScreenSaverView`, and a `DevHost` app that opens one window per display hosting the same view for development. All screens in the host process share one `SaverEngine` singleton.

**Tech Stack:** Swift 6.4 (strict concurrency), macOS 26 SDK, Xcode 27.3, XcodeGen, ScreenSaver.framework, Core Animation, SwiftUI, MapKit, ImageIO, Swift Testing (`import Testing`), Docker (integration tests).

**Spec:** `docs/superpowers/specs/2026-12-20-immich-screensaver-design.md`

## Global Constraints

- Deployment target macOS 26.0. Swift language mode 6.
- Bundle identifiers: saver `io.github.mdoering.ImmichScreenSaver`, dev host `io.github.mdoering.ImmichScreenSaver.DevHost`. `ScreenSaverDefaults` module name is the saver bundle id.
- Supported Immich: v3.0 and later, detected via `GET /api/server/version`. Lower versions → `ImmichError.serverTooOld`.
- All API requests send `x-api-key`. Never log the key. Never commit a real server URL or key (fixtures use `https://immich.example.test`).
- Network traffic only to the configured Immich URLs and Apple Maps (`MKMapSnapshotter`).
- Random search always sends `type: "IMAGE"` and `visibility: "timeline"` (excludes videos, archived and locked photos; trashed are excluded by default).
- Defaults: 10 s per photo, 1.5 s crossfade, 2 GB cache (`2_000_000_000` bytes), Ken Burns zoom range 1.0–1.15, map thresholds 50 km and 1,500 km, info line on, mini map on.
- System Settings preview (`isPreview == true`): photos and Ken Burns, no info line, no prefetching.
- No work (timers, downloads, animations) continues after the saver stops.
- Version-specific API differences live only in `Sources/ImmichKit/APIVersionAdapter.swift`.
- Tests use Swift Testing. Unit tests never touch the network; `URLProtocol` stubs stand in for the server.
- Commit messages: conventional style (`feat:`, `test:`, `chore:`, `docs:`), no tool attribution lines.

## Review Focus

1. **Undecodable or failing images** (RAW variants, corrupt files, 404 on `fullsize`): the screen moves on to the next photo, never shows a black frame or stalls. Test: `PhotoQueueTests.skipsAssetsWhoseImageFailsToLoad` (Task 7).
2. **Network lost mid-session** (laptop leaves home, server restarts): the primary URL fails, the fallback URL is tried, then the cache plays, without a visible stall. Tests: `ImmichClientTests.fallsBackToSecondURL` (Task 3), `PhotoQueueTests.servesFromCacheWhenSourceFails` (Task 7).
3. **Pool smaller than the number of screens or the history** (an album with 1–3 photos, two displays): no deadlock or blank screen. History resets; when the pool is smaller than the screen count, duplicates across screens are allowed. Test: `PhotoQueueTests.tinyPoolNeverBlocks` (Task 7).
4. **Source changed in Options** (different albums or favorites only): photos from the old selection must not appear, including offline from the cache. Tests: `ImageCacheTests.randomItemRespectsSourceKey` (Task 6), `PhotoQueueTests.sourceChangeResetsHistory` (Task 7).
5. **Displays added or removed, or sleep/wake, while running**: each view releases its slot; the photo it held becomes available again; nothing keeps running for a detached view. Test: `SaverEngineTests.detachReleasesScreenAndStopsWhenLastDetaches` (Task 12).

---

### Task 1: Project scaffold

**Files:**
- Create: `Package.swift`, `Sources/ImmichKit/ImmichKit.swift`, `Sources/SaverCore/SaverCore.swift`, `Sources/SaverUI/SaverUI.swift`, `Tests/ImmichKitTests/SmokeTests.swift`
- Create: `project.yml`, `Saver/Info.plist`, `Saver/ImmichScreenSaverView.swift`, `DevHost/DevHostApp.swift`, `DevHost/Info.plist`
- Create: `Makefile`, `scripts/install-saver.sh`
- Modify: `.gitignore` (add `*.xcodeproj/`, `.build/`, `.swiftpm/`)

**Interfaces:**
- Produces: package products `ImmichKit`, `SaverCore` (depends on ImmichKit), `SaverUI` (depends on both); test targets `ImmichKitTests`, `SaverCoreTests`, `SaverUITests`, `IntegrationTests`, plus a non-test library target `TestSupport` (depends on ImmichKit; used by all test targets) for shared stubs. Make targets: `make test`, `make project`, `make saver`, `make devhost`, `make install`.
- `ImmichScreenSaverView: ScreenSaverView` (principal class, `NSPrincipalClass` in `Saver/Info.plist`); for now it fills black and draws "Immich Screen Saver" centred.

- [ ] **Step 1:** Write `Package.swift` (swift-tools-version 6.2, `.macOS(.v26)`, the three libraries and four test targets above; `IntegrationTests` depends on ImmichKit and SaverCore). Add `SmokeTests.swift` with `@Test func packageBuilds() { #expect(true) }`.
- [ ] **Step 2:** Run `swift test`. Expected: 1 test passed.
- [ ] **Step 3:** Write `project.yml`: target `ImmichScreenSaver` of type `bundle` with `WRAPPER_EXTENSION = saver`, linking `ScreenSaver.framework` and the `SaverUI` package product, ad-hoc signing (`CODE_SIGN_IDENTITY = "-"`); target `DevHost` (application) linking the same product. `DevHostApp` opens one borderless-ish window per `NSScreen` (sized to 1/2 of the screen for development) whose content view is `ImmichScreenSaverView(frame:isPreview:false)`, calling `startAnimation()`.
- [ ] **Step 4:** Write `Makefile`: `project` runs `xcodegen generate`; `saver` runs `xcodebuild -project ImmichScreenSaver.xcodeproj -scheme ImmichScreenSaver -configuration Release -derivedDataPath build build`; `install` runs `scripts/install-saver.sh`, which copies `build/Build/Products/Release/ImmichScreenSaver.saver` to `~/Library/Screen Savers/` (replacing the old copy) and runs `killall legacyScreenSaver 2>/dev/null || true` so the host reloads the bundle.
- [ ] **Step 5:** Run `make project saver devhost`. Expected: `** BUILD SUCCEEDED **` for both schemes, and `build/Build/Products/Release/ImmichScreenSaver.saver` exists.
- [ ] **Step 6:** Commit: `chore: scaffold Swift package, saver bundle and dev host`.

---

### Task 2: Host spike (throwaway; needs the owner at the Mac)

Establishes what works inside `legacyScreenSaver` on macOS 26. Its findings decide the secret store (Task 4), the reachability messages (Tasks 3 and 13) and the stop handling (Task 12).

**Files:**
- Create (temporary, removed in Step 6): `Spike/ProbeView.swift`, `Spike/Info.plist`, a `Probe` target in `project.yml`, `scripts/spike-servers.sh`
- Create (kept): `docs/host-findings.md`

**Interfaces:**
- Produces: `docs/host-findings.md` with a results table and three decisions: `SecretStoreChoice` (keychain | defaults), `ReachabilityMatrix` (which of the four URL kinds work), `StopSignal` (whether `stopAnimation` is called; whether `com.apple.screensaver.willstop` arrives; whether instances linger).

- [ ] **Step 1:** Write `scripts/spike-servers.sh`. It starts `python3 -m http.server 8765 --bind 0.0.0.0` serving a `version.json`, plus a self-signed HTTPS server on 8766 (a cert made with `openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=$(scutil --get LocalHostName).local`, served by a short inline Python `ssl` wrapper). It prints the four probe URLs: `http://<LAN-IP>:8765/version.json`, `http://<LocalHostName>.local:8765/version.json`, `https://<LocalHostName>.local:8766/version.json`, and a public HTTPS placeholder for the owner to replace with their server's `/api/server/version`.
- [ ] **Step 2:** Write `ProbeView: ScreenSaverView` with:
  - a `configureSheet` holding a SwiftUI text editor for probe URLs (one per line, saved to `ScreenSaverDefaults(forModuleWithName: "io.github.mdoering.ImmichScreenSaver.Probe")`) and a Done button;
  - on `startAnimation`, a GET to each URL with a 5 s timeout; on-screen results (status code or error domain/code); a Keychain round trip (`SecItemAdd` then `SecItemCopyMatching` for a generic password); `NSProcessInfo.processIdentifier` on screen;
  - an observer for the distributed notification `com.apple.screensaver.willstop`;
  - a log of every event (start, stop, willstop, each probe result, keychain result) with a timestamp to `FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]/probe.log`.
- [ ] **Step 3:** Build, install the Probe saver, run `scripts/spike-servers.sh`, open System Settings › Screen Saver. The owner selects Probe, opens Options, pastes the URLs, then starts the saver (hot corner or `open -a ScreenSaverEngine`), waits 30 s and dismisses it, twice. Then they run `pgrep -fl legacyScreenSaver` and copy `~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Caches/probe.log`.
- [ ] **Step 4:** Write `docs/host-findings.md` from the log: the results table for the four URL kinds, whether Options opened on the first, second and third try, the Keychain result, the stop signals and lingering processes, the actual container path, and the three decisions above. Do not include the owner's server URL.
- [ ] **Step 5:** If plain `http` or `.local` fails, add to the findings the exact user-facing message Task 13 shows for that case, e.g. "This Mac's screen saver can't reach plain-HTTP servers. Use an HTTPS address for your Immich server."
- [ ] **Step 6:** Remove `Spike/`, the Probe target and `scripts/spike-servers.sh`; regenerate the project. Commit: `docs: record screen saver host findings`.

---

### Task 3: ImmichKit — models, client, version adapter

**Files:**
- Create: `Sources/ImmichKit/Models.swift`, `Sources/ImmichKit/ImmichClient.swift`, `Sources/ImmichKit/APIVersionAdapter.swift`, `Sources/ImmichKit/ImmichError.swift`
- Create: `Tests/ImmichKitTests/ImmichClientTests.swift`, `Tests/TestSupport/StubURLProtocol.swift` (with `Tests/TestSupport/Fixtures/{v3,v4}/{server-version,albums,random,faces}.json` as resources, and `func stubbedSession() -> URLSession`)
- Delete: `Tests/ImmichKitTests/SmokeTests.swift`

**Interfaces:**
- Produces:
  - `struct ServerVersion: Codable, Comparable, Sendable { let major: Int; let minor: Int; let patch: Int }` with `static let minimumSupported = ServerVersion(major: 3, minor: 0, patch: 0)`.
  - `struct Album: Codable, Identifiable, Sendable, Hashable { let id: String; let albumName: String; let assetCount: Int; let shared: Bool; let albumThumbnailAssetId: String? }`
  - `enum AssetType: String, Codable, Sendable { case image = "IMAGE", video = "VIDEO", audio = "AUDIO", other = "OTHER" }`
  - `struct Exif: Codable, Sendable { let dateTimeOriginal: Date?; let timeZone: String?; let city: String?; let state: String?; let country: String?; let latitude: Double?; let longitude: Double?; let orientation: String?; let exifImageWidth: Int?; let exifImageHeight: Int? }`
  - `struct Asset: Codable, Sendable, Identifiable { let id: String; let type: AssetType; let localDateTime: Date?; let width: Int?; let height: Int?; let isFavorite: Bool; let exifInfo: Exif? }`
  - `struct FaceBox: Codable, Sendable { let boundingBoxX1, boundingBoxY1, boundingBoxX2, boundingBoxY2, imageWidth, imageHeight: Int; var normalizedRect: CGRect }` (unit coordinates, origin top-left).
  - `struct RandomSearchRequest: Encodable, Sendable, Equatable { var size: Int; var albumIds: [String]?; var isFavorite: Bool?; let type = "IMAGE"; let visibility = "timeline"; let withExif = true }`
  - `enum ImageVariant: Sendable { case preview, fullsize, original }`
  - `enum ImmichError: Error, Equatable, Sendable { case notConfigured, unreachable(underlying: String), insecureTransportBlocked, unauthorized, forbidden(permission: String?), serverTooOld(ServerVersion), http(status: Int), decoding(String) }`
  - `struct ServerEndpoint: Sendable, Equatable { let primary: URL; let fallback: URL? }`
  - `final class ImmichClient: Sendable` with `init(endpoint: ServerEndpoint, apiKey: String, session: URLSession = .immichDefault)` and:
    - `func connect() async throws -> ServerVersion` (picks the first URL that answers `/api/server/version`, remembers it as the active base URL, and enforces the minimum version)
    - `func albums() async throws -> [Album]` (calls `GET /api/albums` and `GET /api/albums?shared=true`, merges them, de-duplicates by id)
    - `func randomAssets(_ request: RandomSearchRequest) async throws -> [Asset]`
    - `func faces(assetID: String) async throws -> [FaceBox]`
    - `func imageData(assetID: String, variant: ImageVariant) async throws -> Data`
  - `enum APIVersionAdapter { static func imagePath(assetID: String, variant: ImageVariant, version: ServerVersion) -> (path: String, query: [URLQueryItem]) }`. preview → `/api/assets/{id}/thumbnail?size=preview`, fullsize → `/api/assets/{id}/thumbnail?size=fullsize`, original → `/api/assets/{id}/original`. The same for v3 and v4 today; this is the single place for future divergence.
  - `URLSession.immichDefault`: ephemeral configuration, request timeout 10 s, resource timeout 60 s.

- [ ] **Step 1:** Write fixtures. Shapes come from the Immich OpenAPI spec for v3.4.3 and v4.0.0. `random.json` holds one image with full exif (Lisbon, 38.7223 / -9.1393), one image with no GPS, and one video. v4 albums include `isPinned`; v3 assets include `resized`. Unknown keys must decode fine.
- [ ] **Step 2:** Write `ImmichClientTests`, using a `StubURLProtocol` that maps a path to (status, body) and records requests:
  - `decodesV3AndV4Fixtures` — for both versions, `albums()`, `randomAssets`, `faces` decode; the Lisbon asset has `exifInfo?.city == "Lisbon"`.
  - `sendsApiKeyHeaderOnEveryRequest` — every recorded request has `x-api-key == "k"`.
  - `randomSearchBodyExcludesHiddenAndVideos` — the decoded JSON body has `type == "IMAGE"`, `visibility == "timeline"`, `withExif == true`, `albumIds == ["a1"]`, `isFavorite == true` for `RandomSearchRequest(size: 50, albumIds: ["a1"], isFavorite: true)`; with `isFavorite: nil` the key is absent.
  - `connectRejectsOldServer` — version `2.5.0` throws `.serverTooOld(ServerVersion(major: 2, minor: 5, patch: 0))`; `3.0.0` and `4.0.0` succeed.
  - `fallsBackToSecondURL` — the primary fails with `NSURLErrorCannotConnectToHost`, the fallback answers; `connect()` succeeds and later requests go to the fallback host.
  - `mapsStatusCodes` — 401 → `.unauthorized`; 403 with body `{"message":"Missing required permission: asset.view"}` → `.forbidden(permission: "asset.view")`; 500 → `.http(status: 500)`.
  - `mapsATSFailure` — `NSURLErrorAppTransportSecurityRequiresSecureConnection` → `.insecureTransportBlocked`.
  - `albumsMergesOwnedAndShared` — the same album in both responses appears once.
  - `imagePathsPerVersion` — the adapter returns the three paths above for both 3.4.3 and 4.0.0.
  - `decodesImmichDates` — `"2019-08-14T15:32:10.000Z"` and `"2019-08-14T15:32:10Z"` both decode.
- [ ] **Step 3:** Run `swift test --filter ImmichKitTests`. Expected: failures (types not defined).
- [ ] **Step 4:** Implement the types and client listed in Interfaces. Use a `JSONDecoder` whose date strategy accepts ISO 8601 with and without fractional seconds. Keep the active base URL in a `Mutex<URL?>` (Synchronization module) so the class stays `Sendable`.
- [ ] **Step 5:** Run `swift test --filter ImmichKitTests`. Expected: all pass.
- [ ] **Step 6:** Commit: `feat(immichkit): API client with v3/v4 support and fallback URL`.

---

### Task 4: Settings and secret storage

**Files:**
- Create: `Sources/SaverCore/SaverSettings.swift`, `Sources/SaverCore/SettingsStore.swift`, `Sources/SaverCore/SecretStore.swift`
- Test: `Tests/SaverCoreTests/SettingsTests.swift`

**Interfaces:**
- Consumes: `ServerEndpoint` (Task 3); `SecretStoreChoice` from `docs/host-findings.md` (Task 2).
- Produces:
  - `struct HomeLocation: Codable, Equatable, Sendable { var latitude: Double; var longitude: Double; var label: String }`
  - `struct SaverSettings: Codable, Equatable, Sendable` with fields and defaults: `serverURL: URL? = nil`, `fallbackURL: URL? = nil`, `albumIDs: [String] = []` (empty = whole library), `favoritesOnly = false`, `secondsPerPhoto: Double = 10`, `showInfoLine = true`, `showMiniMap = true`, `home: HomeLocation? = nil`, `cacheLimitBytes: Int64 = 2_000_000_000`; plus `var endpoint: ServerEndpoint?` and `var sourceKey: String` (stable for the same sorted `albumIDs` and `favoritesOnly`, different otherwise). Constant `static let crossfadeSeconds: Double = 1.5`. `secondsPerPhoto` is clamped to 5...300 on decode.
  - `protocol SettingsStore: Sendable { func load() -> SaverSettings; func save(_ settings: SaverSettings) }` and `struct DefaultsSettingsStore: SettingsStore { init(defaults: UserDefaults) }`, which stores JSON under key `settings.v1`.
  - `protocol SecretStore: Sendable { func apiKey() -> String?; func setAPIKey(_ key: String?) }` with `KeychainSecretStore(service: "io.github.mdoering.ImmichScreenSaver")` and `DefaultsSecretStore(defaults: UserDefaults)` (key `apiKey`). `func makeSecretStore(defaults: UserDefaults) -> any SecretStore` returns the one the spike chose.

- [ ] **Step 1:** Write tests:
  - `defaultsMatchSpec` — a fresh `SaverSettings()` has 10 s, 2_000_000_000, infoLine and miniMap on, empty albums.
  - `roundTripsThroughDefaults` — save then load into a `UserDefaults(suiteName: UUID().uuidString)` gives equal settings.
  - `corruptStoredJSONFallsBackToDefaults` — garbage under `settings.v1` gives `SaverSettings()`.
  - `sourceKeyIgnoresAlbumOrderButNotContent` — keys for `["b","a"]` and `["a","b"]` are equal; adding favoritesOnly changes the key.
  - `secondsPerPhotoIsClamped` — stored 1 decodes to 5, stored 1000 to 300.
  - `defaultsSecretStoreRoundTrip` — set, read, then nil removes it.
- [ ] **Step 2:** Run `swift test --filter SettingsTests`. Expected: fail.
- [ ] **Step 3:** Implement as in Interfaces.
- [ ] **Step 4:** Run `swift test --filter SettingsTests`. Expected: pass.
- [ ] **Step 5:** Commit: `feat(core): settings and API key storage`.

---

### Task 5: Shown history

**Files:**
- Create: `Sources/SaverCore/ShownHistory.swift`
- Test: `Tests/SaverCoreTests/ShownHistoryTests.swift`

**Interfaces:**
- Produces: `actor ShownHistory` with:
  - `init(fileURL: URL)` (loads if present)
  - `func contains(_ id: String) -> Bool`, `func record(_ id: String)`, `var count: Int`, `func reset()`
  - `func shouldReset(poolSize: Int?, consecutiveFullySeenBatches: Int) -> Bool` — true when `poolSize` is known and `count >= max(1, Int(Double(poolSize) * 0.9))`, or when `consecutiveFullySeenBatches >= 3`
  - `func persist() throws` (atomic write)
  - `var sourceKey: String?` and `func adopt(sourceKey: String)`, which resets when the key differs.

- [ ] **Step 1:** Write tests: `recordsAndPersistsAcrossInstances`; `resetsAtNinetyPercentOfKnownPool` (pool 10: false at 8, true at 9); `resetsAfterThreeFullySeenBatchesWhenPoolUnknown`; `adoptingNewSourceKeyClears`; `missingOrCorruptFileStartsEmpty`.
- [ ] **Step 2:** Run `swift test --filter ShownHistoryTests`. Expected: fail.
- [ ] **Step 3:** Implement. Store as JSON `{ "sourceKey": ..., "ids": [...] }` in insertion order.
- [ ] **Step 4:** Run the tests. Expected: pass.
- [ ] **Step 5:** Commit: `feat(core): persistent shown history`.

---

### Task 6: Image cache and loader

**Files:**
- Create: `Sources/SaverCore/PhotoMetadata.swift`, `Sources/SaverCore/ImageCache.swift`, `Sources/SaverCore/ImageLoader.swift`, `Sources/SaverCore/Downscaler.swift`
- Test: `Tests/SaverCoreTests/ImageCacheTests.swift`, `Tests/SaverCoreTests/ImageLoaderTests.swift`

**Interfaces:**
- Consumes: `Asset`, `FaceBox`, `ImageVariant`, `ImmichClient` (Task 3).
- Produces:
  - `struct PhotoMetadata: Codable, Sendable, Equatable { let id: String; let sourceKey: String; let takenLocal: Date?; let city: String?; let state: String?; let country: String?; let latitude: Double?; let longitude: Double?; let pixelWidth: Int; let pixelHeight: Int; let faces: [CGRect] }`. `takenLocal` is Immich's `localDateTime`, a wall-clock time encoded as UTC, so it is formatted in UTC.
  - `struct PhotoItem: Sendable, Equatable { let metadata: PhotoMetadata; let fileURL: URL }`
  - `actor ImageCache` with:
    - `init(directory: URL, limitBytes: Int64)`
    - `func store(_ data: Data, metadata: PhotoMetadata) throws -> PhotoItem`
    - `func item(id: String) -> PhotoItem?` (marks it used)
    - `func randomItem(sourceKey: String, excluding: Set<String>) -> PhotoItem?`
    - `var usageBytes: Int64`, `var count: Int`
    - `func setLimit(_ bytes: Int64)`, `func clear() throws`
    - `func attach(assetID: String, file name: String, data: Data) throws -> URL` (for map images, stored beside the photo and evicted with it)
  - `protocol ImageFetching: Sendable { func imageData(assetID: String, variant: ImageVariant) async throws -> Data; func faces(assetID: String) async throws -> [FaceBox] }`; `ImmichClient` conforms through an extension in `SaverCore` (ImmichKit doesn't know SaverCore).
  - `struct ImageLoader: Sendable` with:
    - `init(fetcher: any ImageFetching, cache: ImageCache)`
    - `func load(_ asset: Asset, sourceKey: String, maxPixelSize: Int, wantFaces: Bool) async throws -> PhotoItem` — returns the cached item if present; else tries `.fullsize`, then `.original`, then `.preview`, moving on when a fetch throws or the data doesn't decode; downscales; fetches faces only when `wantFaces` and the photo's aspect differs from 16:10 by more than 25%; stores in the cache.
  - `enum Downscaler { static func downscale(_ data: Data, maxPixelSize: Int) throws -> (data: Data, width: Int, height: Int) }` using `CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceCreateThumbnailWithTransform` (orientation applied) and HEIC output at quality 0.85.

- [ ] **Step 1:** Write `ImageCacheTests`:
  - `storesAndReturnsItem`
  - `evictsLeastRecentlyUsedWhenOverLimit` (limit 2.5 items' worth: storing a 3rd evicts the oldest unused; an item read via `item(id:)` survives)
  - `randomItemRespectsSourceKey` (items stored under key "A" are never returned for "B")
  - `randomItemHonoursExclusions`
  - `clearRemovesEverything`
  - `indexSurvivesReopen` (a new actor on the same directory sees the items)
  - `attachedMapIsEvictedWithPhoto`
- [ ] **Step 2:** Write `ImageLoaderTests`, with a fake `ImageFetching` and test images generated in-memory with Core Graphics:
  - `downscaleRespectsMaxPixelSize` (a 4000×3000 JPEG at max 1000 gives 1000×750)
  - `downscaleAppliesOrientation` (EXIF orientation 6 on 400×300 gives 300 wide by 400 high)
  - `fallsBackFromFullsizeToOriginalToPreview` (fullsize throws `.http(status: 404)`, original returns undecodable bytes, preview works: the item is created and the fetcher saw all three in that order)
  - `allVariantsFailingThrows`
  - `servesFromCacheWithoutFetching`
  - `fetchesFacesOnlyForMismatchedAspect`
- [ ] **Step 3:** Run `swift test --filter "ImageCacheTests|ImageLoaderTests"`. Expected: fail.
- [ ] **Step 4:** Implement. Cache layout: `<dir>/photos/<id>.heic`, `<dir>/photos/<id>.json`, `<dir>/photos/<id>.<name>` for attachments, and `<dir>/index.json` holding last-used timestamps and sizes, rewritten at most every 5 s and on `persist`.
- [ ] **Step 5:** Run the tests. Expected: pass.
- [ ] **Step 6:** Commit: `feat(core): LRU image cache and loader with variant fallback`.

---

### Task 7: Photo source and shared queue

**Files:**
- Create: `Sources/SaverCore/PhotoSource.swift`, `Sources/SaverCore/PhotoQueue.swift`
- Test: `Tests/SaverCoreTests/PhotoSourceTests.swift`, `Tests/SaverCoreTests/PhotoQueueTests.swift`

**Interfaces:**
- Consumes: `ImmichClient`, `Album`, `Asset`, `RandomSearchRequest` (Task 3); `SaverSettings` (Task 4); `ShownHistory` (Task 5); `ImageCache`, `ImageLoader`, `PhotoItem` (Task 6).
- Produces:
  - `protocol PhotoSource: Sendable { func randomBatch(size: Int) async throws -> [Asset]; func poolSize() async throws -> Int? }`
  - `struct ImmichPhotoSource: PhotoSource` with `init(client: ImmichClient, albumIDs: [String], favoritesOnly: Bool, albums: [Album])`. With 0 albums it queries without `albumIds`. With 1 or more it picks one album per batch, at random weighted by `assetCount`, and queries with that single id; this is correct whether the server treats several `albumIds` as AND or OR. `poolSize()` is the sum of selected albums' `assetCount`, or nil for the whole library and for favorites-only. Assets with `type != .image` are dropped defensively.
  - `struct ScreenID: Hashable, Sendable { let raw: Int }`
  - `actor PhotoQueue` with:
    - `init(source: any PhotoSource, history: ShownHistory, cache: ImageCache, loader: ImageLoader, sourceKey: String, batchSize: Int = 50)`
    - `func next(for screen: ScreenID, maxPixelSize: Int, wantFaces: Bool) async -> PhotoItem?` — the next unseen photo not currently on another screen, loaded and cached. When the source fails it switches to `cache.randomItem(sourceKey:excluding:)`, where the exclusion set is on-screen ids plus history ids. If that is empty, it retries with on-screen exclusion only. It returns nil only when neither the source nor the cache has anything.
    - `func release(screen: ScreenID)` (frees the photo that screen was showing)
    - `var isOffline: Bool` (true when the last source call failed; retried at most every 60 s)
    - `func currentlyShown() -> Set<String>`
  - Records into history when an item is handed out, and persists history every 10 items and on `shutdown()`.
  - `func shutdown() async`.

- [ ] **Step 1:** Write `PhotoSourceTests`, with a client on `TestSupport.stubbedSession()`:
  - `wholeLibrarySendsNoAlbumIds`
  - `albumsAreWeightedByAssetCount` (albums of 900 and 100: over 1,000 batches with a seeded RNG, the first is chosen 850–950 times)
  - `poolSizeIsSumOfSelectedAlbums`
  - `dropsNonImageAssets`
- [ ] **Step 2:** Write `PhotoQueueTests`, with a fake `PhotoSource` and a fake `ImageFetching` returning a tiny valid JPEG:
  - `neverRepeatsUntilPoolExhausted` (pool 20, 18 `next` calls give 18 distinct ids)
  - `twoScreensNeverShareAPhoto` (interleaved calls for two screens: the on-screen sets are disjoint)
  - `tinyPoolNeverBlocks` (pool 1, two screens: both get non-nil, each call returns within 1 s)
  - `skipsAssetsWhoseImageFailsToLoad` (the first asset's every variant fails; `next` returns the second)
  - `servesFromCacheWhenSourceFails` (the source throws `.unreachable`; a cache holding 3 items for the source key yields them; `isOffline == true`)
  - `sourceChangeResetsHistory` (history adopted with key "A"; a queue built with key "B" starts with an empty history and never returns cached items from "A")
  - `releaseMakesPhotoAvailableAgain`
- [ ] **Step 3:** Run `swift test --filter "PhotoSourceTests|PhotoQueueTests"`. Expected: fail.
- [ ] **Step 4:** Implement. Keep an in-memory buffer of fetched-but-unshown assets. Count consecutive batches that came back fully seen, for `ShownHistory.shouldReset`. Inject the RNG (`any RandomNumberGenerator & Sendable`, default `SystemRandomNumberGenerator`) so the weighting test is deterministic.
- [ ] **Step 5:** Run the tests. Expected: pass.
- [ ] **Step 6:** Commit: `feat(core): weighted random source and shared non-repeating queue`.

---

### Task 8: Geo, info line text and Ken Burns planning

**Files:**
- Create: `Sources/SaverCore/Geo.swift`, `Sources/SaverCore/InfoLineFormatter.swift`, `Sources/SaverCore/KenBurnsPlanner.swift`
- Test: `Tests/SaverCoreTests/GeoTests.swift`, `Tests/SaverCoreTests/InfoLineFormatterTests.swift`, `Tests/SaverCoreTests/KenBurnsPlannerTests.swift`

**Interfaces:**
- Consumes: `PhotoMetadata` (Task 6), `HomeLocation` (Task 4).
- Produces:
  - `func distanceMeters(fromLatitude: Double, longitude: Double, toLatitude: Double, longitude: Double) -> Double` (haversine, radius 6_371_000 m)
  - `enum MapLevel: Sendable, Equatable { case local, country, world; static func forDistance(meters: Double?) -> MapLevel }`: `< 50_000` → local, `< 1_500_000` → country, otherwise world; nil (no home) → country.
  - `struct InfoLineFormatter: Sendable { init(locale: Locale = .current); func text(for metadata: PhotoMetadata, home: HomeLocation?) -> String? }`. Parts are joined with `" · "`: the date (`Date.FormatStyle(date: .long, time: .omitted, locale:)` in UTC), the place (`city, country`; or `state, country` if no city; or `country`), and the distance (`Measurement<UnitLength>` formatted with `.measurement(width: .abbreviated, usage: .road, numberFormatStyle: .number.precision(.fractionLength(0)))` in the locale), shown only when home and coordinates exist. Returns nil when there is no date and no place.
  - `struct KenBurnsPlan: Sendable, Equatable { let start: CGRect; let end: CGRect }`, crop rectangles in unit image coordinates (origin top-left)
  - `enum KenBurnsPlanner { static func plan(imageSize: CGSize, screenSize: CGSize, faces: [CGRect], rng: inout some RandomNumberGenerator) -> KenBurnsPlan }`:
    - Both rects have the screen's aspect ratio (in pixel terms) and lie inside the unit square.
    - The larger rect is the aspect-fill crop and the smaller one is that crop zoomed by a random factor in 1.05...1.15; which one is start is random.
    - The centres are chosen so the union of `faces` stays inside both rects when it fits; otherwise the largest face does; with no faces, the centres stay within the middle 30% of the free travel.

- [ ] **Step 1:** Write tests:
  - `distanceBerlinToLisbonIsAbout2310km` (52.52/13.405 → 38.7223/−9.1393, within 2,300–2,320 km)
  - `mapLevelThresholds` (49_999 → local, 50_000 → country, 1_499_999 → country, 1_500_000 → world, nil → country)
  - `infoLineEnglish` (locale en_US, home Berlin, Lisbon metadata on 2019-08-14: `"August 14, 2019 · Lisbon, Portugal · 1,435 mi"`; check the mile value against the formatter's actual rounding when writing the test)
  - `infoLineGermanUsesKilometres` (de_DE: contains `"14. August 2019"` and `"km"`)
  - `infoLineWithoutGPSShowsOnlyDate`, `infoLineWithoutHomeHasNoDistance`, `infoLineUsesWallClockDateNotMachineTimeZone` (`localDateTime` 2019-08-14T23:30Z formats as August 14 even with `TimeZone` set to Pacific/Auckland)
  - `kenBurnsRectsMatchScreenAspectAndStayInBounds` (500 random plans for portrait and landscape images on 16:10 and 21:9 screens)
  - `kenBurnsZoomWithinRange` (the area ratio of the two rects is in 1.05²...1.15²)
  - `kenBurnsKeepsFacesInFrame` (a portrait image with one face at y 0.1–0.25: the face is inside both rects in all 500 plans)
- [ ] **Step 2:** Run `swift test --filter "GeoTests|InfoLineFormatterTests|KenBurnsPlannerTests"`. Expected: fail.
- [ ] **Step 3:** Implement as in Interfaces.
- [ ] **Step 4:** Run the tests. Expected: pass.
- [ ] **Step 5:** Commit: `feat(core): distance, info line text and Ken Burns planner`.

---

### Task 9: Mini map

**Files:**
- Create: `Sources/SaverUI/Resources/ne_110m_countries.geojson`, `Sources/SaverUI/Resources/ne_50m_countries.geojson`, `Sources/SaverUI/Resources/NATURAL_EARTH_LICENSE.md`
- Create: `Sources/SaverUI/CountryAtlas.swift`, `Sources/SaverUI/MiniMapRenderer.swift`
- Modify: `Package.swift` (resources for SaverUI)
- Test: `Tests/SaverUITests/CountryAtlasTests.swift`, `Tests/SaverUITests/MiniMapRendererTests.swift`

**Interfaces:**
- Consumes: `MapLevel` (Task 8); `ImageCache.attach` (Task 6).
- Produces:
  - `final class CountryAtlas: Sendable` with:
    - `static let shared` (lazy-loads the bundled GeoJSON)
    - `func country(containingLatitude: Double, longitude: Double) -> Country?`
    - `struct Country: Sendable { let isoA2: String; let name: String; let polygons: [[CGPoint]]; let boundingBox: CGRect }` (lon/lat points)
    - `var worldPolygons: [[CGPoint]]` (from the 110m file)
  - `struct MiniMapRenderer: Sendable` with `init(atlas: CountryAtlas = .shared)` and `func image(latitude: Double, longitude: Double, level: MapLevel, pointSize: CGSize, scale: CGFloat) async -> CGImage?`:
    - world: all 110m outlines in an equirectangular projection cropped to latitudes −60...85.
    - country: the containing country from the 50m file, framed to its bounding box plus 15%, with neighbours in a lighter tone. Falls back to world when the point is in no country (sea).
    - local: `MKMapSnapshotter` with a 20 km span, `mapType = .mutedStandard`, dark appearance.
    - all levels: a 4 pt filled dot with a 1 pt white ring at the point, a translucent dark background, and 6 pt rounded corners.
  - Default size `CGSize(width: 120, height: 80)`.

- [ ] **Step 1:** Download Natural Earth `ne_110m_admin_0_countries` and `ne_50m_admin_0_countries` (public domain), keep only `ISO_A2`, `NAME` and the geometry, round coordinates to 3 decimals (with `jq` or a short Python script, not committed), and save as the two resources. Add the attribution note. Check the total size (expected under 5 MB) and record it in the commit message.
- [ ] **Step 2:** Write tests: `findsCountries` (Lisbon → "PT", Berlin → "DE", Honolulu → "US", 30.0/−40.0 mid-Atlantic → nil); `rendersWorldAndCountryAtRequestedSize` (120×80 pt at scale 2 → 240×160 px, not fully transparent); `seaPointAtCountryLevelFallsBackToWorld`. Local snapshots are not unit-tested (network); they get a DevHost check in Task 13.
- [ ] **Step 3:** Run `swift test --filter "CountryAtlasTests|MiniMapRendererTests"`. Expected: fail.
- [ ] **Step 4:** Implement. Point-in-polygon by ray casting over each polygon's outer ring, pre-filtered by bounding box.
- [ ] **Step 5:** Run the tests. Expected: pass.
- [ ] **Step 6:** Commit: `feat(ui): offline world/country mini map and local snapshot`.

---

### Task 10: Slideshow layers and info overlay

**Files:**
- Create: `Sources/SaverUI/SlideshowController.swift`, `Sources/SaverUI/SlideScheduler.swift`, `Sources/SaverUI/InfoOverlayView.swift`, `Sources/SaverUI/MessageView.swift`
- Test: `Tests/SaverUITests/SlideSchedulerTests.swift`

**Interfaces:**
- Consumes: `PhotoItem`, `PhotoMetadata` (Task 6); `KenBurnsPlanner`, `InfoLineFormatter`, `MapLevel`, `distanceMeters` (Task 8); `MiniMapRenderer` (Task 9); `SaverSettings` (Task 4).
- Produces:
  - `struct SlideScheduler: Sendable` with `init(secondsPerPhoto: Double, crossfade: Double, initialOffsetRange: ClosedRange<Double> = 0...3)`; `func firstShowDelay(rng:) -> Double` (a random value in the offset range); `func nextShowDelay() -> Double` (equals `secondsPerPhoto`); `var animationDuration: Double` (equals `secondsPerPhoto + crossfade`).
  - `@MainActor final class SlideshowController` with:
    - `init(hostLayer: CALayer, screenPixelSize: CGSize, showsOverlay: Bool)`
    - `func show(_ item: PhotoItem, settings: SaverSettings)`: decodes off the main actor, adds a new image layer above the old one, cross-fades over 1.5 s, animates the layer's `contentsRect` from `plan.start` to `plan.end` over `animationDuration` (linear timing), then removes the old layer.
    - `func showMessage(_ text: String?)` (nil hides it)
    - `func stop()` (removes all animations and layers)
    - `private(set) var lastShownID: String?` (read by tests and by the engine's release logic)
  - `InfoOverlayView: View` (SwiftUI, in an `NSHostingView` added as a subview): the info text in `.system(size: 13, weight: .medium)` white with a shadow, and the map image to its left when enabled, in the bottom-left corner with 24 pt padding.
  - `MessageView: View`: centred secondary text on black.

- [ ] **Step 1:** Write `SlideSchedulerTests`: `firstDelayIsWithinOffsetRange` (1,000 samples in 0...3, not all equal); `nextDelayEqualsSecondsPerPhoto`; `animationOutlastsDisplayByCrossfade`.
- [ ] **Step 2:** Run `swift test --filter SlideSchedulerTests`. Expected: fail.
- [ ] **Step 3:** Implement `SlideScheduler`, then `SlideshowController`, `InfoOverlayView` and `MessageView`. Use `contentsRect` animation (not frame changes) so the GPU does the Ken Burns work. Decode with `CGImageSourceCreateImageAtIndex` plus `kCGImageSourceShouldCacheImmediately` on a background task. The map image is computed with the item and attached to the cache via `ImageCache.attach(assetID:file:"map-<level>.png",data:)` for local level only.
- [ ] **Step 4:** Run `swift test --filter SlideSchedulerTests`. Expected: pass.
- [ ] **Step 5:** Commit: `feat(ui): Ken Burns slideshow layers and info overlay`.

---

### Task 11: Prefetcher

**Files:**
- Create: `Sources/SaverCore/CachePrefetcher.swift`
- Test: `Tests/SaverCoreTests/CachePrefetcherTests.swift`

**Interfaces:**
- Consumes: `PhotoSource` (Task 7), `ImageLoader`, `ImageCache` (Task 6).
- Produces: `actor CachePrefetcher` with:
  - `init(source: any PhotoSource, loader: ImageLoader, cache: ImageCache, sourceKey: String, maxPixelSize: Int, maxConcurrent: Int = 2, pause: Duration = .seconds(2))`
  - `func start()`, `func stop()`, `var isRunning: Bool`
  - It stops filling once `cache.usageBytes >= Int64(Double(limit) * 0.95)`, and pauses 60 s after a source error.

- [ ] **Step 1:** Write tests: `fillsUntilNinetyFivePercent`; `neverExceedsTwoConcurrentDownloads` (the fake fetcher counts in-flight calls); `stopCancelsInFlightWork` (after `stop()`, no fetch starts within 0.5 s); `backsOffAfterSourceError`.
- [ ] **Step 2:** Run `swift test --filter CachePrefetcherTests`. Expected: fail.
- [ ] **Step 3:** Implement with a `TaskGroup` bounded by `maxConcurrent`, cancelled by `stop()`.
- [ ] **Step 4:** Run the tests. Expected: pass.
- [ ] **Step 5:** Commit: `feat(core): throttled background cache prefetch`.

---

### Task 12: Engine, lifecycle and the screen saver view

**Files:**
- Create: `Sources/SaverUI/SaverEngine.swift`, `Sources/SaverUI/LifecycleGuard.swift`
- Modify: `Saver/ImmichScreenSaverView.swift`, `DevHost/DevHostApp.swift`
- Test: `Tests/SaverUITests/SaverEngineTests.swift`, `Tests/SaverUITests/LifecycleGuardTests.swift`

**Interfaces:**
- Consumes: everything from Tasks 3–11; `StopSignal` from `docs/host-findings.md` (Task 2).
- Produces:
  - `@MainActor final class SaverEngine` with:
    - `static let shared`
    - `init(settingsStore: any SettingsStore, secretStore: any SecretStore, cacheDirectory: URL, clientFactory: @Sendable (ServerEndpoint, String) -> ImmichClient)`
    - `func attach(screen: ScreenID, controller: SlideshowController, isPreview: Bool)`
    - `func detach(screen: ScreenID)`
    - `func reloadSettings()` (rebuilds client, source, queue and prefetcher; called after Options saves)
    - `var state: EngineState` with `enum EngineState: Equatable { case notConfigured, connecting, running, offline, failed(ImmichError) }`
  - On the first attach it builds the pipeline and calls `connect()`. Each attached screen gets its own loop: wait `firstShowDelay`, then repeatedly `queue.next` and `controller.show`, waiting `nextShowDelay`. When the last screen detaches it cancels the loops, stops the prefetcher, persists history and cache index, and returns to idle. The prefetcher runs only while at least one non-preview screen is attached.
  - Messages, set through `controller.showMessage`: `.notConfigured` → "Open Options to connect to your Immich server."; `.failed(.insecureTransportBlocked)` → the text from host findings; `.failed(.serverTooOld(v))` → "Immich \(v) is too old. This screen saver needs Immich 3.0 or later."; offline with an empty cache → "Can't reach your Immich server. Retrying…".
  - `final class LifecycleGuard` with `init(center: DistributedNotificationCenter = .default(), onStop: @escaping @MainActor () -> Void)`: observes `com.apple.screensaver.willstop`, plus `NSWorkspace.willSleepNotification` and `screensDidSleepNotification`, and calls `onStop`. It also applies whichever stale-instance workaround the host findings call for (e.g. `exit(0)` a few seconds after `willstop` when not in preview, if lingering instances were observed).
  - `ImmichScreenSaverView`: `init(frame:isPreview:)` sets `wantsLayer`, `animationTimeInterval = 1.0 / 2` (animation is layer-driven, not `animateOneFrame`), and creates its `SlideshowController` with `showsOverlay: !isPreview`. `startAnimation` attaches to `SaverEngine.shared` with a `ScreenID` from `window?.screen` (its `CGDirectDisplayID`; a fresh counter in preview). `stopAnimation` and `LifecycleGuard.onStop` detach. `hasConfigureSheet` is true.

- [ ] **Step 1:** Write `SaverEngineTests`, with an engine built from in-memory stores, a temp cache directory, a client factory pointing at `StubURLProtocol`, and `SlideshowController`s on bare `CALayer`s:
  - `notConfiguredShowsMessage`
  - `twoScreensShowDifferentPhotos` (within 4 s with `secondsPerPhoto` 5 and the offset range 0...3, both controllers' `lastShownID` are set and differ)
  - `detachReleasesScreenAndStopsWhenLastDetaches` (after detaching both, no loops run, the prefetcher is stopped, and history is persisted)
  - `previewDoesNotPrefetch`
  - `serverTooOldShowsMessage`
- [ ] **Step 2:** Write `LifecycleGuardTests`: `willStopNotificationTriggersOnStop` (post to a private `DistributedNotificationCenter`-compatible centre injected for the test).
- [ ] **Step 3:** Run `swift test --filter "SaverEngineTests|LifecycleGuardTests"`. Expected: fail.
- [ ] **Step 4:** Implement the engine, guard and view; update `DevHostApp` to read settings from the dev host's own defaults and show a small settings window (reusing the Options view from Task 13 once it exists; until then, settings via `defaults write io.github.mdoering.ImmichScreenSaver.DevHost settings.v1 '<json>'`).
- [ ] **Step 5:** Run the tests. Expected: pass.
- [ ] **Step 6:** Manual check in DevHost against a real server: photos change about every 10 s on each window, at different moments; Ken Burns motion is smooth; the info line and mini map appear. Note anything off in the commit message.
- [ ] **Step 7:** Commit: `feat: engine, lifecycle guard and screen saver view`.

---

### Task 13: Options sheet

**Files:**
- Create: `Sources/SaverUI/OptionsModel.swift`, `Sources/SaverUI/OptionsView.swift`, `Sources/SaverUI/OptionsWindowController.swift`
- Modify: `Saver/ImmichScreenSaverView.swift` (`configureSheet`), `DevHost/DevHostApp.swift` (settings window)
- Test: `Tests/SaverUITests/OptionsModelTests.swift`

**Interfaces:**
- Consumes: `ImmichClient`, `Album`, `ImmichError` (Task 3); `SaverSettings`, `SettingsStore`, `SecretStore` (Task 4); `ImageCache` (Task 6); `SaverEngine.reloadSettings()` (Task 12).
- Produces:
  - `@MainActor @Observable final class OptionsModel` with:
    - `init(store: any SettingsStore, secrets: any SecretStore, cache: ImageCache, clientFactory: @Sendable (ServerEndpoint, String) -> ImmichClient)`
    - editable `settings: SaverSettings` and `apiKey: String`
    - `func testConnection() async -> ConnectionResult`, where `enum ConnectionResult: Equatable { case ok(ServerVersion, albumCount: Int), failed(message: String) }`
    - `var albums: [Album]`, loaded on a successful test
    - `func searchHome(_ query: String) async -> [HomeLocation]` (via `MKLocalSearch`)
    - `var cacheUsageText: String`, `func clearCache() async`
    - `func save()` (validates, stores, calls `SaverEngine.shared.reloadSettings()`)
    - `var validationError: String?`
  - Messages (exact copy):
    - unreachable → "Can't reach the server. Check the address and that this Mac can reach it."
    - insecureTransportBlocked → the host-findings text
    - unauthorized → "The API key was rejected."
    - forbidden(p) → "The API key is missing the \"\(p ?? "required")\" permission."
    - serverTooOld(v) → "Immich \(v) is too old. This screen saver needs Immich 3.0 or later."
    - http(s) → "The server answered with error \(s)."
  - `OptionsView`: a SwiftUI `Form` with sections:
    - Server: URL, fallback URL, API key (secure field), Test Connection button with the result inline
    - Photos: whole library / selected albums, with a searchable multi-select list of albums showing name, count and a "shared" badge; Favorites only
    - Display: Seconds per photo (stepper 5–300), Show info line, Show mini map (disabled when the info line is off), Home location (search field and result list, current label, clear)
    - Cache: limit picker (500 MB, 1 GB, 2 GB, 5 GB, 10 GB), current usage, Clear Cache
    - Cancel and Save buttons; window size about 520×640
  - `OptionsWindowController.makeSheetWindow(model:) -> NSWindow`, which `configureSheet` returns. It is created fresh on every call (a known workaround for the unreliable Options button).

- [ ] **Step 1:** Write `OptionsModelTests`:
  - `saveRejectsMissingURLOrKey` (`validationError` set, nothing stored)
  - `saveRejectsNonHTTPScheme` (`ftp://x` is rejected)
  - `connectionMessagesMatchCopy` (each `ImmichError` case gives the exact string above)
  - `successfulTestLoadsAlbums`
  - `savePersistsSettingsAndKeySeparately` (the settings JSON doesn't contain the key)
  - `miniMapIsForcedOffWhenInfoLineOff` (on save)
- [ ] **Step 2:** Run `swift test --filter OptionsModelTests`. Expected: fail.
- [ ] **Step 3:** Implement the model, view and window controller; wire `configureSheet` and the DevHost settings window.
- [ ] **Step 4:** Run `swift test --filter OptionsModelTests`. Expected: pass.
- [ ] **Step 5:** Manual check: `make saver install`, open System Settings › Screen Saver, choose Immich, open Options three times in a row, connect to the owner's server, pick two albums, save, preview, then start the saver on both displays. If Options fails to open reliably, implement the spec's fallback (settings file in the host container plus a `defaults write` recipe in the README) and tell the owner; do not switch to a companion app.
- [ ] **Step 6:** Commit: `feat(ui): Options sheet with connection test and album picker`.

---

### Task 14: Integration tests against Immich v3 and v4

**Files:**
- Create: `docker/compose.yml`, `docker/.env.example`, `scripts/make-fixtures.swift`, `scripts/seed-immich.sh`, `scripts/integration.sh`
- Create: `Tests/IntegrationTests/LiveServerTests.swift`

**Interfaces:**
- Consumes: `ImmichClient` (Task 3); `ImmichPhotoSource` (Task 7).
- Produces:
  - `make integration`, which runs `scripts/integration.sh`: it starts both stacks, seeds them, runs `IMMICH_IT_V3_URL=… IMMICH_IT_V4_URL=… IMMICH_IT_V3_KEY=… IMMICH_IT_V4_KEY=… swift test --filter IntegrationTests`, then tears down. The tests are skipped (`.enabled(if:)`) when the variables are absent.

- [ ] **Step 1:** Write `docker/compose.yml` with two project profiles: `v3` (server `ghcr.io/immich-app/immich-server:v3.4.3` on host port 2284) and `v4` (`:v4.0.0` on 2283). Each has its own Postgres and Valkey, using the images and versions from that release's official `docker-compose.yml`. Machine learning is disabled (`IMMICH_MACHINE_LEARNING_ENABLED=false`).
- [ ] **Step 2:** Write `scripts/make-fixtures.swift` (run with `swift scripts/make-fixtures.swift <outdir>`). Using ImageIO it writes 8 JPEGs with distinct colours: 3 with GPS (Lisbon, Berlin, Honolulu), 2 without GPS, 1 portrait, plus `video.mp4` made with AVFoundation (1 s of black frames).
- [ ] **Step 3:** Write `scripts/seed-immich.sh <baseURL>`. It runs `POST /api/auth/admin-sign-up`, then `POST /api/auth/login`, then `POST /api/api-keys` with permissions `asset.read, asset.view, asset.download, album.read, face.read`. It uploads all fixtures (`POST /api/assets`) and creates album "Trip" with the 3 GPS photos and album "Empty". It marks one non-GPS photo archived (`PUT /api/assets` with `visibility: "archive"`), and one photo locked: set a PIN with `POST /api/auth/pin-code`, unlock with `POST /api/auth/session/unlock`, then `PUT /api/assets` with `visibility: "locked"`. It trashes one photo (`DELETE /api/assets`) and favourites the Berlin photo. It prints `URL KEY` and the hidden asset ids.
- [ ] **Step 4:** Write `LiveServerTests`, parameterised over v3 and v4:
  - `detectsVersion` (major 3 or 4)
  - `randomNeverReturnsHiddenOrVideo` (100 random batches of 20: no archived, locked or trashed id from the seed output, and no VIDEO)
  - `albumFilterReturnsOnlyAlbumAssets`
  - `favoritesOnlyReturnsBerlin`
  - `emptyAlbumYieldsNoAssetsWithoutError`
  - `imageVariantsDownload` (preview decodes; fullsize or original decodes)
  - `insufficientPermissionMapsToForbidden` (a second key with only `album.read` → `.forbidden`)
- [ ] **Step 5:** Run `make integration`. Expected: all LiveServerTests pass on both versions. If `fullsize` returns 404 on a default server, confirm the loader's fallback covers it (Task 6) and note it in the README.
- [ ] **Step 6:** Commit: `test: integration tests against Immich v3 and v4 in Docker`.

---

### Task 15: README and release notes

**Files:**
- Modify: `README.md`
- Create: `docs/RELEASING.md`

- [ ] **Step 1:** Write `README.md`:
  - what it does, with a screenshot from DevHost (no private photos; use the fixture images)
  - requirements: macOS 26+, Immich v3.0+
  - creating an API key, with the exact permission list
  - build and install (`make project saver install`) and first-run Options
  - reachability notes from `docs/host-findings.md` (which URL kinds work, and the HTTPS recommendation)
  - offline cache behaviour; privacy (talks only to your server and Apple Maps)
  - troubleshooting: "Options won't open" (the fallback recipe), lingering `legacyScreenSaver` (`killall legacyScreenSaver`), and the cache location
  - development: `swift test`, `make integration`, DevHost
  - licence (MIT; ask the owner before adding the file, since the repo is private for now)
- [ ] **Step 2:** Write `docs/RELEASING.md`: the Developer ID signing and notarization steps (`xcodebuild archive`, `codesign --options runtime`, `xcrun notarytool submit --wait`, `xcrun stapler staple`) and zipping the `.saver` for a GitHub release. Document only; no release is made in this plan.
- [ ] **Step 3:** Check that every command in the README works on a clean clone (`git clone` to a temp dir, `make project saver`, `swift test`).
- [ ] **Step 4:** Commit: `docs: README with setup, permissions and troubleshooting`.

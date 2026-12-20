# Immich Screen Saver — Design

Date: 2026-12-20
Status: draft, awaiting approval (builder check done)

## Intent

A native macOS screen saver that shows the photos of a self-hosted Immich server,
the way Apple's built-in Photos screen saver shows the iCloud Photo Library or
chosen folders. Built first for the owner's own Macs (a desktop on the home
network, and a laptop that is usually at home but sometimes travels), but meant to
be **reusable by other Immich users**: nothing may assume the owner's particular
server setup. tvOS is out
of scope: the existing Immich Gallery app covers the Apple TV.

## Goals

- Installable `.saver` bundle that appears in System Settings › Screen Saver.
- **Full-screen photos with a Ken Burns effect** (slow zoom and pan), crossfading
  from one photo to the next.
- **Every screen is independent**: on two displays each shows its own photo, on
  its own timing (not in lockstep).
- **Random order that never repeats**: photos are drawn at random, and a photo is
  not shown again until a large part of the selected pool has been shown. The
  history of shown photos persists across screen saver sessions. Two screens never
  show the same photo at the same moment.
- **Photos only**: videos are always skipped (live photos show their still image).
- **Configurable** in the screen saver's own Options sheet:
  - Immich server URL and API key
  - Source: whole library, or one or more **albums** (multi-select, loaded from
    the server)
  - Favorites only (on/off; combines with the album choice)
  - Time per photo (default 10 s)
  - Info line (on/off)
  - Home location (used for the distance in the info line)
  - Mini map (on/off; only meaningful while the info line is on)
  - Cache size (default 2 GB)
- **Info line** (optional), in a corner over the photo:
  - date the photo was taken, formatted for the system locale, in the photo's
    local time (e.g. "14 August 2019")
  - place as Immich reverse-geocoded it (e.g. "Lisbon, Portugal")
  - distance from home (e.g. "2,310 km"), units following the system locale
  - photos without GPS show only the date; with no home set, no distance
- **Mini map** (nice to have, its own on/off): a small map image next to the info
  line with a dot on the photo's location, its scale chosen by distance from home:
  - under ~50 km: local street-level map
  - under ~1,500 km: the country/region
  - farther: the world
- **Offline fallback**: an on-disk cache of recently loaded photos (and their map
  images), size-limited by the cache-size setting. When the server cannot be
  reached, the screen saver plays from the cache.

## Non-goals

- tvOS, iOS, or a companion app (menu bar or otherwise).
- Videos and live-photo motion.
- Other presentation styles (mosaics, tiles, panels). Ken Burns is the only style.
- Immich **Folders** view as a source, people, tags, date ranges, or search queries.
- Partner-shared photos ("show in timeline") in "whole library" (first version).
- Multiple servers or multiple accounts.
- iCloud Photos / PhotoKit.
- App Store distribution, localization beyond what the system formatters give
  for free.

## Anti-goals (failure even if it "works")

- **Showing photos the owner has hidden**: archived and Locked Folder photos must
  never appear; trashed ones neither.
- A screen saver that keeps running after it is dismissed, piles up instances, or
  burns CPU/GPU/battery noticeably (a known failure mode of third-party savers on
  recent macOS).
- Talking to anything other than the configured Immich server and Apple Maps
  (for local map snapshots). No analytics, no third-party tile servers.
- Storing the API key in the repo or in plain text where it can be avoided.
- Visible stutter in the Ken Burns motion, or black frames / spinners while the
  next photo loads.

## Constraints

- macOS 26 or later only. Swift 6, SwiftUI where it fits. Xcode 27.3 is available.
- The screen saver runs inside Apple's sandboxed `legacyScreenSaver` host process.
  Consequences the build must handle:
  - Its container, preferences (`ScreenSaverDefaults`) and caches are the host's
    sandbox container, not a normal app's.
  - Outgoing network access is available (other savers rely on it).
  - Known bugs on recent macOS: `stopAnimation` may not be called and the host
    may keep instances alive after dismissal; the Options button can be
    unreliable. Use the established workarounds (e.g. listen for the
    `com.apple.screensaver.willstop` distributed notification and shut down
    timers, downloads and rendering; terminate stale instances).
  - One `ScreenSaverView` instance per display, all in the same process, so
    shared state (the photo queue, the cache) can be an in-process singleton.
  - The small preview in System Settings is another instance (`isPreview`).
- Immich API (verified against the v4.0.0 OpenAPI spec, released 2026-12-18):
  - Auth header `x-api-key`. Required API key permissions: `asset.read`,
    `asset.view` (and `asset.download` if originals are fetched), `album.read`,
    and `face.read` if face-aware framing is used.
  - `POST /api/search/random` — body includes `size`, `type: "IMAGE"`,
    `albumIds`, `isFavorite`, `visibility`, `withExif`, `withPeople`.
    Use `visibility: "timeline"` to exclude archived and locked photos.
  - `GET /api/albums` — album list with `albumName`, `assetCount`,
    `albumThumbnailAssetId`.
  - `GET /api/assets/{id}/thumbnail?size=preview|fullsize` and
    `GET /api/assets/{id}/original`.
  - `exifInfo` carries `dateTimeOriginal`, `timeZone`, `city`, `state`,
    `country`, `latitude`, `longitude`, `orientation`; assets carry
    `localDateTime`, `width`, `height`.
  - Face bounding boxes: `AssetFaceResponseDto` (`boundingBoxX1..Y2`,
    `imageWidth`, `imageHeight`), via `GET /api/faces?id=…`.
  - **Supported servers: Immich v3.0 and later**, detected automatically with
    `GET /api/server/version` (no permission needed) on connect. The owner runs
    v4. Older servers get a clear "server too old" message from the connection
    test rather than undefined behaviour.
  - Compared against the v3.0.0 and v3.4.3 specs, every endpoint and field listed
    here exists unchanged in v3. Differences that matter: `size=original` on the
    thumbnail endpoint exists in v3 but is removed in v4 (always use
    `/api/assets/{id}/original` instead); v4 adds `filter` to `RandomSearchDto`
    and `isPinned` to albums (unused). Keep the version-specific code in one
    place so later breaking versions can be added there.
  - Integration tests run against both a v3 and a v4 Docker server.
- **Server reachability must be general**, because other users' setups differ.
  The owner's server is HTTPS with a public certificate and reachable from
  outside the home network, but the saver must also handle:
  - plain `http://` servers on a LAN IP or `.local` name — the saver runs inside
    Apple's `legacyScreenSaver` host, whose App Transport Security rules and Local
    Network permission the saver does not control. **First task: a spike that
    establishes what actually works from inside the host on macOS 26** (https
    public, https self-signed, http LAN IP, http `.local`). Supported cases get
    handled; unsupported ones get a clear message in Options and a README note
    (e.g. "use HTTPS with a hostname").
  - a different URL when away (e.g. a LAN URL at home and a public or Tailscale
    URL outside): an optional second server URL, tried when the first fails.
  - Reverse proxies that need their own auth (Cloudflare Access, Authelia, basic
    auth) and self-signed certificates are out of scope for the first version, but
    the spike result for self-signed should be documented.

## Approaches considered

**A. Self-contained `.saver` (chosen).** One bundle holds everything: Immich
client, shared random queue, Ken Burns renderer, info line and map, cache, and an
Options sheet with an album picker. One thing to install. Lives with the quirks of
Apple's screen saver host; the workarounds are built in from the start.

**B. `.saver` plus a menu-bar companion app.** The app owns settings and keeps
the cache filled in the background; the saver only displays. More robust
settings, but two things to build, sign and keep in step, and sharing a cache
between an app and a saver running in Apple's sandboxed host is fiddly. Not worth
it for a laptop that is usually at home. Kept as the fallback if the Options sheet
proves unworkable on macOS 26+.

**C. A web slideshow (Immich Kiosk / ImmichFrame / custom page) shown through
WebViewScreenSaver.** Rejected: not native, weak offline story, per-screen queues
and the mini map become awkward.

## Design

### Components

1. **Settings** — a value type persisted with `ScreenSaverDefaults`; the API key
   in the Keychain if the Keychain is reachable from the host sandbox, otherwise
   in the defaults (builder to verify which works and document it).
2. **Immich client** — async/await `URLSession` client for the endpoints above.
   Short timeouts; failures switch the app to offline mode rather than blocking.
3. **Photo pool and queue** (shared across all screens)
   - Fetches random batches from `/search/random` with the configured filters.
   - Skips any asset in the shown-history and any asset currently on another
     screen.
   - Shown-history persists on disk. When the pool's size is known (sum of
     selected albums' `assetCount`, or the library's photo count) and most of it
     has been shown, or random batches keep coming back fully seen, the history
     resets.
   - Multiple albums: verify whether `albumIds` with several ids means "in any"
     or "in all" of them. If it is "all", query per album and merge, weighting
     by album size so large albums are not under-represented.
   - Keeps a small prefetch buffer per screen (next photo already decoded and
     ready before its turn, so no black frames).
4. **Image loader and cache**
   - Downloads the best size for the screen it will be shown on: enough pixels
     to fill the display at the Ken Burns zoom maximum. Builder decides between
     `fullsize`/`original` (decoded and downscaled locally with ImageIO) and
     `preview`, based on what looks sharp on a Retina/5K screen and what the
     server provides.
   - Besides the photos queued for display, prefetches extra random photos while
     the saver runs and is online, throttled, until the cache is full.
   - Stores the downscaled image plus a small metadata record (date, timezone,
     place, coordinates, face boxes) in the cache directory.
   - LRU eviction to stay within the cache-size setting.
   - Offline: draws random cached photos, still avoiding recently shown ones as
     far as the cache allows.
5. **Renderer (per screen)** — Core Animation layers in the `ScreenSaverView`:
   - Ken Burns: each photo gets a random start and end rectangle (zoom roughly
     1.0–1.15, gentle pan) over its display time plus the crossfade.
   - Aspect fill. For photos whose aspect differs strongly from the screen
     (portrait on landscape), bias the start/end rectangles to keep detected
     faces in frame; with no faces, keep the motion near the centre.
   - Crossfade of about 1.5 s between photos.
   - Each screen's timer starts with a small random offset so screens drift apart.
6. **Info line overlay** — SwiftUI view hosted over the photo layer, lower corner,
   small type with a subtle shadow or translucent backing so it reads on any
   photo. Contents as in Goals.
7. **Mini map** — rendered to a small image (about 120×80 pt) next to the info
   line:
   - World and country levels: drawn locally from bundled public-domain country
     outlines (e.g. Natural Earth 1:110m / 1:50m), so they work offline. Country
     level shows the country containing the photo (point-in-polygon), framed with
     some margin.
   - Local level: `MKMapSnapshotter` image around the photo's coordinates; cached
     alongside the photo.
   - A dot marks the photo's location.
8. **Options sheet** — SwiftUI form: server URL, optional fallback URL, API key
   with a "Test connection" button (checks reachability, key permissions and
   server version, and says which one failed), source (whole library / albums with a searchable multi-select list),
   favorites only, time per photo, info line, home location (search by address
   via MapKit geocoding, or enter coordinates), mini map, cache size with current
   usage and a "Clear cache" button.
9. **Lifecycle guard** — handles start/stop, the `willstop` notification, sleep
   and wake, and display changes; stops all work promptly when the saver ends.

### Behaviour details

- First run without settings: show a centred message ("Open Options to connect
  to your Immich server") instead of a black screen.
- Server unreachable and cache empty: same kind of message, plus retrying in the
  background.
- System Settings preview (`isPreview`): shows photos with Ken Burns, no info line.

## Decided by the owner

- Full-screen photo per screen with Ken Burns; screens independent.
- Random, non-repeating order.
- Skip videos.
- Settings: albums (several), favorites only, time per photo, info line (date,
  place, distance), mini map with its own toggle, cache size.
- Approach A: a single self-contained `.saver`, no companion app.

## Calls made by the designer (the owner may override)

- Default 10 s per photo, ~1.5 s crossfade, 2 GB cache.
- Distance measured from a fixed home location set in Options (not the Mac's
  current location, which is unreliable inside the screen saver sandbox).
- Map scale thresholds: 50 km and 1,500 km.
- Archived, locked and trashed photos are excluded.
- Face-aware framing for photos that do not match the screen's aspect ratio.
- Units and date format follow the system locale.
- No info line in the System Settings preview.
- The album picker lists the user's own albums and albums shared with them.
  "Whole library" means the user's own timeline photos; partner-shared photos are
  left out of the first version.
- If the Options sheet proves unworkable on macOS 26+, the fallback is a settings
  file in the host's container (documented, with a `defaults write`-style recipe),
  not a companion app. Switching to approach B needs the owner's approval.
- Cache filling: while the saver runs and the server is reachable, it downloads
  extra random photos beyond those being shown (throttled, a few at a time) until
  the cache reaches its size limit, so the offline pool fills in hours rather than
  days. Nothing runs while the saver is not running.
- Testing: throwaway Immich v3 and v4 servers in Docker with sample photos (including archived,
  locked, trashed, favorite, GPS and no-GPS photos and videos) for integration
  tests; the owner's server for manual checks.

## Left to the builder

- Project layout. Suggested: the core logic (queue, history, cache, distance and
  map-level choice, API models) as a Swift package with unit tests, a thin
  `.saver` target, and a small development host app that embeds the
  `ScreenSaverView` in a window (one per display) for fast iteration without
  installing the saver each time.
- Choice of image size per screen, decoding pipeline, and memory budget.
- Exact visual styling of the info line and map.
- Signing and releases: ad-hoc signing is fine while developing. Because others
  should be able to use it, plan for a Developer ID signed and notarized release
  build (GitHub release) later, and document building from source meanwhile.
- Source of the country outline data and its size in the bundle.

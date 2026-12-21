# Immich Screen Saver

A native macOS screen saver that shows the photos of your self-hosted [Immich](https://immich.app) server, the way the built-in Photos screen saver shows your iCloud library.

**[⬇ Download the latest release](https://github.com/mdoering/immich-screen-saver/releases/latest)**: a signed and notarized `ImmichScreenSaver.saver` for macOS 26 or later, for Apple silicon and Intel Macs. Unzip it and double-click it to install, then see [First run](#first-run).

![A photo shown whole on black, with the info line and the country map in the corner](docs/screenshot.jpg)

- Photos crossfade from one to the next. A photo with the screen's shape fills it with a slow Ken Burns zoom and pan; any other photo (portrait, 4:3, 3:2, panorama) is shown whole on black, growing gently until it fits the screen, so nothing is cut off.
- Every display runs on its own, and the displays take turns: with two screens at 10 s per photo, one of them changes every 5 s.
- Random order that does not repeat. What has been shown is remembered between sessions, and each screen shows a different photo (unless your selection has fewer photos than screens).
- Photos only. Videos, archived photos, Locked Folder photos and trashed photos are never shown.
- Choose the whole library or selected albums, optionally favorites only.
- Optional info line with the date, the place (as Immich reverse-geocoded it) and the distance from a home location you set, plus a small map. World and country maps are drawn offline from bundled data; only the close-up street map comes from Apple Maps.
- Plays from an on-disk cache when the server cannot be reached.

## Requirements

- macOS 26 or later.
- Immich server v3.0 or later (v3 and v4 are tested). Older servers get a clear "too old" message.
- To build it yourself: Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

## Create an API key

In the Immich web UI, open **Account Settings > API Keys > New API Key** and tick exactly these permissions:

| Permission | What the saver uses it for |
|---|---|
| `asset.read` | picking random photos and reading their date and place |
| `asset.view` | downloading photo thumbnails and previews |
| `asset.download` | downloading original files when a sharper image is needed |
| `album.read` | listing your albums in Options and filtering by album |
| `face.read` | face positions, so photos that fill the screen keep the faces in view |

The saver never writes anything to your server. If a permission is missing, Test Connection and the saver itself name it (for example "The API key is missing the "asset.view" permission."). A missing `face.read` is not fatal, photos just show without face-aware framing; `album.read` is only needed when you pick albums.

## Install

Download `ImmichScreenSaver-<version>.zip` from the [latest release](https://github.com/mdoering/immich-screen-saver/releases/latest), unzip it and double-click `ImmichScreenSaver.saver`; macOS offers to install it for you, or copy it to `~/Library/Screen Savers/` yourself. The bundle is signed with a Developer ID and notarized by Apple, so it opens without a security warning. Then continue with [First run](#first-run).

To update, install the new version the same way; it replaces the old one.

## Build it yourself

```sh
git clone https://github.com/mdoering/immich-screen-saver.git
cd immich-screen-saver
make install
```

`make install` generates the Xcode project (XcodeGen), builds the `.saver` in Release and copies it to `~/Library/Screen Savers/ImmichScreenSaver.saver`, then stops any running `legacyScreenSaver` host so the new bundle is loaded. You can run the steps separately: `make project`, `make saver`, `make install`.

The build is signed ad hoc, which is fine for a bundle you built on the Mac that uses it. A signed and notarized build for other people is described in [docs/RELEASING.md](docs/RELEASING.md).

## First run

1. Open **System Settings > Wallpaper > Screen Saver...** and choose **ImmichScreenSaver**. On macOS 26 each display can have its own screen saver: with several displays, choose it for each one.
2. Click **Options...**. If nothing happens, quit System Settings (**⌘Q**, closing the window is not enough), open it again and click **Options...** once more: on macOS 26 the button often works only on the first click after System Settings starts. This is a macOS bug that other screen savers have too. Then fill in:
   - **Address**: your server, for example `https://immich.example.com`.
   - **Fallback address** (optional): tried when the first address cannot be reached, for example a different address when you are away from home.
   - **API key**: the key from above. Click **Test Connection**: it checks that the address answers and the server version, then, with the key, lists your albums (`album.read`), picks a random photo the way the saver does (`asset.read`) and loads its preview (`asset.view`). It names whatever fails. Without `album.read` it still says "Connected", with a note, as long as you show the whole library.
   - **Photos**: whole library or selected albums (loaded after a successful test), and favorites only.
   - **Display**: seconds per photo (default 10), info line, mini map, a home location (search for a place, or enter its latitude and longitude) and the cache size (default 2 GB).
3. Click **Save**. The preview in System Settings starts showing photos.
4. To try it right away: `open -a ScreenSaverEngine` starts the screen saver (move the mouse to stop it). A hot corner (**System Settings > Desktop & Dock > Hot Corners...**) is handy too.

Until the address and the key are both set, the saver shows "Open Options to connect to your Immich server." instead of a black screen.

## Server address

Tested on macOS 26 from inside the screen saver host (details in [docs/host-findings.md](docs/host-findings.md)):

| Address | Works |
|---|---|
| `https://` with a valid certificate, e.g. `https://immich.example.com` | yes |
| `http://` to a LAN IP, e.g. `http://192.168.1.20:2283` | yes |
| `http://` to a `.local` name, e.g. `http://nas.local:2283` | yes |
| `https://` with a self-signed certificate | no: macOS rejects the certificate |

- A good setup for a laptop: the HTTPS address as **Address** and the LAN address as **Fallback address**, or the other way round. The saver tries the first address, then the fallback, and remembers which one answered.
- With a self-signed certificate, use the plain `http://` LAN address instead, or give the server a real certificate (for example from Let's Encrypt through your reverse proxy).
- Should a future macOS block an address, the saver and the Options sheet show: "This Mac's screen saver can't reach this server address. Use an HTTPS address for your Immich server."
- Servers behind a login proxy (Cloudflare Access, Authelia, basic auth) are not supported.

## How it picks images

- Photos are drawn at random from the whole library or the selected albums (weighted by album size), always as `IMAGE` assets in the timeline: no videos, archived, locked or trashed photos.
- A photo is not repeated until a large part of the pool has been shown.
- Each photo is downloaded at the sharpest size that makes sense for its screen (up to the Ken Burns zoom for a photo that fills the screen, just fitting it for one shown whole), downscaled locally and cached. The loader tries `fullsize`, then the original, then the preview. A default Immich server has no separate fullsize files and answers the `fullsize` request with a redirect (302) to the original; the saver follows it. Redirects are followed only within your server (same host and port, or from `http` to `https`), so the API key never goes to another host.
- In the System Settings preview the saver shows photos with Ken Burns but no info line, and does not prefetch.

## Offline cache and history

- Photos are cached on disk, up to the limit set in Options (500 MB to 10 GB, default 2 GB; least recently used go first).
- While the saver runs and the server is reachable, it quietly downloads extra random photos (a few at a time) until the cache is full, so the offline pool fills over a few hours. Nothing runs while the saver is not running.
- When the server cannot be reached, the saver plays from the cache and retries in the background. With an empty cache it shows "Can't reach your Immich server. Retrying..." until it connects.
- When the server is slow to answer at start (an address that does not respond, say), a cached photo shows after about a second and a half, and the server's photos follow once it answers.
- Only photos cached for the current server and API key are played; after switching either, older cached photos are left to make room as new ones arrive.
- The Options sheet shows the current cache usage and has a **Clear Cache** button.

## Privacy

The saver talks only to your Immich server (the addresses you configure) and to Apple Maps, which provides the close-up map snapshot above the info line. The home location search in Options also asks Apple Maps; entering coordinates instead sends nothing. The world and country maps are drawn on your Mac from bundled public-domain data. There is no analytics and no other network traffic. Turn off the mini map and no map request is made at all.

The API key is kept in the Keychain when the screen saver host allows it, otherwise in the saver's preferences. It is sent only to your server, in the `x-api-key` header, and is never logged.

## Troubleshooting

### Another screen saver shows, or an old version keeps running

On macOS 26 the screen saver host (`legacyScreenSaver`) keeps running after the screen saver stops, with old saver instances still loaded inside it. It can even start the previously selected screen saver again. This saver ends its own host process a few seconds after it stops, so the next start loads fresh. Another screen saver that does not do this can leave a host behind; stop it and it restarts with the current selection:

```sh
killall legacyScreenSaver
```

`make install` does this for you.

### The second display shows Apple's screen saver

Each display has its own screen saver setting on macOS 26. Choose **ImmichScreenSaver** for every display in **System Settings > Wallpaper > Screen Saver...**.

### Options won't open

First try the fix from [First run](#first-run): quit System Settings with **⌘Q**, open it again and click **Options...** once. That works on macOS 26.

If it still does not open, you can write the settings from Terminal. The saver reads them from the screen saver host's own preferences, in its sandbox container, in a per-host file for the module `io.github.mdoering.ImmichScreenSaver`. This was checked on macOS 26:

```sh
PREFS=~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Preferences/ByHost
DOMAIN="$PREFS/io.github.mdoering.ImmichScreenSaver"   # defaults adds your Mac's hardware UUID itself
mkdir -p "$PREFS"

defaults write "$DOMAIN" settings.v1 -string '{
  "serverURL": "https://immich.example.com",
  "albumIDs": [],
  "favoritesOnly": false,
  "secondsPerPhoto": 10,
  "showInfoLine": true,
  "showMiniMap": true,
  "home": {"latitude": 52.52, "longitude": 13.405, "label": "Home"},
  "cacheLimitBytes": 2000000000
}'

killall legacyScreenSaver
```

Notes:

- Give the path without the UUID: in a `ByHost` folder `defaults` appends the hardware UUID to the file name by itself (`io.github.mdoering.ImmichScreenSaver.<UUID>.plist`). Adding it yourself gives a file with the UUID twice, which the saver never reads.
- The `-string` is required. Without it `defaults` cannot parse the JSON and refuses to write. The saver decodes the text the same way as the settings saved by the Options sheet.
- Every field is optional except `serverURL`; missing ones take their defaults. Other fields: `"fallbackURL"` (a second address), `"albumIDs"` (a list of album ids from Immich), `"favoritesOnly"`, `"cacheLimitBytes"`. `secondsPerPhoto` is limited to 5 to 300. Omit `"home"` for no distance.
- The API key is not part of this file. The saver keeps it in the Keychain (service `io.github.mdoering.ImmichScreenSaver`, account `apiKey`), which works inside the screen saver host on macOS 26, so it has to be entered once in **Options...**. A Keychain item created from Terminal with `security add-generic-password` is probably not readable by the sandboxed host; that has not been tested.
- To start over: `defaults delete "$DOMAIN"` and `killall legacyScreenSaver`.

If you are using DevHost (see below) instead of the installed saver, the domain is simply `io.github.mdoering.ImmichScreenSaver.DevHost`: `defaults write io.github.mdoering.ImmichScreenSaver.DevHost settings.v1 -string '<json>'`, and `apiKey` the same way (DevHost keeps the key in its preferences, not the Keychain).

### Where the cache and history are

The saver runs inside the host's container:

```
~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Caches/ImmichScreenSaver/
    main/       photos of the screen saver
    preview/    photos of the System Settings preview (200 MB)
~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Application Support/ImmichScreenSaver/
    history.json, history-preview.json    what has been shown
```

You can delete these folders at any time (or use **Clear Cache** in Options); the saver rebuilds them.

### Messages

| Message | What to do |
|---|---|
| "Open Options to connect to your Immich server." | Address or API key is not set. |
| "Your Immich server rejected the API key. Open Options to enter a valid key." | The key is wrong, revoked or from another server. |
| "The API key is missing the ... permission." | Create a key with the permissions above. |
| "Immich ... is too old. This screen saver needs Immich 3.0 or later." | Update your server. |
| "This Mac's screen saver can't reach this server address. ..." | See [Server address](#server-address). |
| "Can't reach your Immich server. Retrying..." | Server or network is down; the cache is empty, so there is nothing to show yet. |
| "No photos to show. Check the albums and favorites filter in Options." | The chosen albums or the favorites filter match no photos. |

## Development

Requirements: the Swift toolchain that ships with Xcode, XcodeGen (`brew install xcodegen`) and, for the integration tests, Docker.

```sh
swift test          # unit tests; no network
make integration    # starts throwaway Immich v3 and v4 servers in Docker, seeds them, runs the integration tests
make devhost        # builds DevHost, a small app that shows the saver in a window per display
```

- `make integration` uses ports 2283 (v4) and 2284 (v3) on 127.0.0.1. If they are taken, override them, for example `IMMICH_IT_V4_PORT=2285 IMMICH_IT_V3_PORT=2286 make integration`. `KEEP=1 make integration` leaves both stacks running afterwards for debugging. The stacks use dummy credentials from `docker/.env.example` and are removed on exit; nothing else in Docker is touched.
- DevHost opens one window per display and runs the same code as the saver, without installing it. Press Cmd-, to open the Settings window (the same form as Options). It keeps its settings in its own preferences domain, `io.github.mdoering.ImmichScreenSaver.DevHost`, so it never touches the installed saver. Run it from `build/Build/Products/Release/DevHost.app`.
- Code layout: `Sources/ImmichKit` (API client, version differences in `APIVersionAdapter.swift`), `Sources/SaverCore` (queue, history, cache, settings), `Sources/SaverUI` (engine, slideshow, info line, maps, Options), `Saver/` (the `.saver` target), `DevHost/`. The Xcode project is generated from `project.yml` and not committed.

## License

Apache License 2.0, see [LICENSE](LICENSE). The bundled Natural Earth country outlines are public domain (see `Sources/SaverUI/Resources/NATURAL_EARTH_LICENSE.md`).

# Screen saver host findings (macOS 26)

Third-party `.saver` bundles run inside Apple's sandboxed host `legacyScreenSaver`
(`com.apple.ScreenSaver.Engine.legacyScreenSaver`). What that host allows is not documented, so it was
measured with a throwaway probe saver on macOS 26 (December 2026). The probe made test requests, tried the
Keychain and logged every lifecycle call to a file in the host's container. This page records the
results and what the saver does about each.

## Network

| Request from inside the host | Result |
|---|---|
| `http://` to a LAN IP (`http://192.168.x.y:8765/…`) | HTTP 200 |
| `http://` to a `.local` name | HTTP 200 |
| `https://` to a `.local` name with a self-signed certificate | `NSURLErrorDomain -1202`, certificate invalid |
| `https://` to a public Immich server with a valid certificate | HTTP 200 |

App Transport Security does not block plain `http` or local addresses in this host. Only certificate
validation fails, as it should. The saver keeps default certificate checking and does not trust
self-signed certificates. The README recommends the plain LAN address or a real certificate instead.
`SaverEngine.insecureTransportMessage` stays in place in case a future macOS starts blocking.

## Keychain

| Keychain | Result |
|---|---|
| File-based login keychain (`SecItemAdd`/`SecItemCopyMatching` without `kSecUseDataProtectionKeychain`) | works: add 0, read 0 |
| Data-protection keychain (`kSecUseDataProtectionKeychain`) | add `-34018` (missing entitlement), read `-25300` |

`KeychainSecretStore` uses the file-based keychain, so the API key lives in the Keychain. `makeSecretStore`
still probes at runtime and falls back to the preferences if the Keychain stops working.

## Preferences

- `ScreenSaverDefaults(forModuleWithName:)` reads and writes the host container's
  `Library/Preferences/ByHost/<module>.<hardware UUID>.plist`.
- Writes reach disk only on `synchronize()`. Without it, settings saved in the Options sheet, which runs in
  the System Settings preview process, never reached the full-screen saver process. The settings and
  secret stores now call `synchronize()` after every write and before every read.
- Writing that file from Terminal works (`defaults write <container>/…/ByHost/<module> key -string …`).
  `defaults` appends the hardware UUID to a path inside `ByHost` by itself.

## Options sheet

- `configureSheet` is called on every click of **Options…**. The window only appears on the first click
  after System Settings is launched; later clicks show nothing. This was the same for the probe and for
  the real saver, whose sheet window is held strongly. Other projects report the same macOS 26 bug
  (cowsaver issue #1, Aerial issue #1396, WebViewScreenSaver), and none of them knows a code fix.
- Workaround, documented in the README: quit System Settings with ⌘Q, reopen it and click **Options…**
  once. A Terminal recipe for the settings is in the README as a last resort.

## Lifecycle

- The host process keeps running after the screen saver stops.
- Each start creates new view instances in the same process. Some old instances are never sent
  `stopAnimation` and never deallocated. At one point four probe instances ran their requests at once.
- The lingering process can start the previously selected screen saver again. After switching from the
  probe to this saver, the next start showed the probe.
- `com.apple.screensaver.willstop` arrives reliably, about one second before `stopAnimation`, and reaches
  every live instance (duplicates included). The System Settings preview instances get it too.
- On a Mac with two displays, one instance per display was created (1920×1080 and 1728×1117). Each display
  has its own screen saver selection on macOS 26.

What the saver does:

- `LifecycleGuard` stops all work on willstop, sleep and display sleep.
- The `.saver` bundle sets `LifecycleGuard.exitAfterWillStop`, so a full-screen host process ends
  3 s after willstop. That leaves time to persist the cache index and history. This never happens in the preview or in
  DevHost.
- `SaverEngine.attach` evicts an older instance on the same display, and `detach` is owner-checked, so a
  stale instance cannot stop the live one.

## Drawing

Sublayers added directly to the `ScreenSaverView`'s own AppKit-managed layer were hidden: the info line,
a subview above, showed, but the photos did not. The photos now go into a layer-hosting subview whose
layer tree AppKit leaves alone, and the view draws nothing itself.

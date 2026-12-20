import Foundation
import Testing
import ImmichKit
@testable import SaverCore

private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: UUID().uuidString)!
}

@Suite struct SettingsTests {
    @Test func defaultsMatchSpec() {
        let s = SaverSettings()
        #expect(s.secondsPerPhoto == 10)
        #expect(s.cacheLimitBytes == 2_000_000_000)
        #expect(s.showInfoLine)
        #expect(s.showMiniMap)
        #expect(s.albumIDs.isEmpty)
        #expect(!s.favoritesOnly)
        #expect(s.serverURL == nil && s.fallbackURL == nil && s.home == nil)
        #expect(SaverSettings.crossfadeSeconds == 1.5)
    }

    @Test func roundTripsThroughDefaults() {
        let store = DefaultsSettingsStore(defaults: freshDefaults())
        var s = SaverSettings()
        s.serverURL = URL(string: "https://immich.example.test")
        s.fallbackURL = URL(string: "http://192.0.2.10:2283")
        s.albumIDs = ["a", "b"]
        s.favoritesOnly = true
        s.secondsPerPhoto = 42
        s.showInfoLine = false
        s.showMiniMap = false
        s.home = HomeLocation(latitude: 52.5, longitude: 13.4, label: "Berlin")
        s.cacheLimitBytes = 500_000_000
        store.save(s)
        #expect(store.load() == s)
    }

    @Test func loadWithNothingStoredGivesDefaults() {
        #expect(DefaultsSettingsStore(defaults: freshDefaults()).load() == SaverSettings())
    }

    @Test func corruptStoredJSONFallsBackToDefaults() {
        let defaults = freshDefaults()
        defaults.set(Data("not json {".utf8), forKey: "settings.v1")
        #expect(DefaultsSettingsStore(defaults: defaults).load() == SaverSettings())
    }

    @Test func loadsJSONStoredAsString() {
        // `defaults write <domain> settings.v1 '<json>'` stores a string, not data.
        let defaults = freshDefaults()
        defaults.set(#"{"serverURL":"https://immich.example.test","secondsPerPhoto":20}"#, forKey: "settings.v1")
        let loaded = DefaultsSettingsStore(defaults: defaults).load()
        #expect(loaded.serverURL == URL(string: "https://immich.example.test"))
        #expect(loaded.secondsPerPhoto == 20)
    }

    @Test func sourceKeyIgnoresAlbumOrderButNotContent() {
        let server = URL(string: "https://immich.example.test")
        var a = SaverSettings(serverURL: server); a.albumIDs = ["b", "a"]
        var b = SaverSettings(serverURL: server); b.albumIDs = ["a", "b"]
        #expect(a.sourceKey(apiKey: "k") == b.sourceKey(apiKey: "k"))
        b.favoritesOnly = true
        #expect(a.sourceKey(apiKey: "k") != b.sourceKey(apiKey: "k"))
        var c = SaverSettings(serverURL: server); c.albumIDs = ["a"]
        #expect(c.sourceKey(apiKey: "k") != b.sourceKey(apiKey: "k"))
        #expect(a.sourceKey(apiKey: "k").hasSuffix(";albums=a,b;fav=0"))
    }

    @Test func sourceKeyIdentifiesServerAndAccount() {
        let settings = SaverSettings(serverURL: URL(string: "https://Immich.Example.test/photos"))
        let key = settings.sourceKey(apiKey: "secret-key")
        #expect(key == "server=immich.example.test:443;account=\(SaverSettings.accountTag(apiKey: "secret-key"));albums=;fav=0")
        #expect(SaverSettings.accountTag(apiKey: "secret-key").count == 8)
        #expect(!key.contains("secret-key"), "the key itself is never stored")
        #expect(settings.sourceKey(apiKey: "secret-key") == key, "stable for the same inputs")

        #expect(settings.sourceKey(apiKey: "other-key") != key, "another account")
        let otherHost = SaverSettings(serverURL: URL(string: "https://other.example.test"))
        #expect(otherHost.sourceKey(apiKey: "secret-key") != key, "another server")
        let otherPort = SaverSettings(serverURL: URL(string: "https://immich.example.test:8443"))
        #expect(otherPort.sourceKey(apiKey: "secret-key") != key, "another port")
        #expect(otherPort.sourceKey(apiKey: "secret-key").hasPrefix("server=immich.example.test:8443;"))
        let plain = SaverSettings(serverURL: URL(string: "http://immich.example.test"))
        #expect(plain.sourceKey(apiKey: "secret-key").hasPrefix("server=immich.example.test:80;"))
    }

    @Test func accountTagIsTheStartOfTheKeysSHA256() {
        // printf 'abc' | shasum -a 256 → ba7816bf8f01cfea…
        #expect(SaverSettings.accountTag(apiKey: "abc") == "ba7816bf")
    }

    @Test func secondsPerPhotoIsClamped() throws {
        func decode(_ seconds: Double) throws -> SaverSettings {
            try JSONDecoder().decode(SaverSettings.self, from: Data(#"{"secondsPerPhoto":\#(seconds)}"#.utf8))
        }
        #expect(try decode(1).secondsPerPhoto == 5)
        #expect(try decode(1000).secondsPerPhoto == 300)
        #expect(try decode(30).secondsPerPhoto == 30)
    }

    @Test func missingKeysFallBackToDefaults() throws {
        let s = try JSONDecoder().decode(
            SaverSettings.self, from: Data(#"{"serverURL":"https://immich.example.test"}"#.utf8))
        var expected = SaverSettings()
        expected.serverURL = URL(string: "https://immich.example.test")
        #expect(s == expected)
    }

    @Test func endpointFollowsURLs() {
        var s = SaverSettings()
        #expect(s.endpoint == nil)
        s.serverURL = URL(string: "https://immich.example.test")
        #expect(s.endpoint == ServerEndpoint(primary: s.serverURL!, fallback: nil))
        s.fallbackURL = URL(string: "http://192.0.2.10:2283")
        #expect(s.endpoint == ServerEndpoint(primary: s.serverURL!, fallback: s.fallbackURL))
    }

    @Test func defaultsSecretStoreRoundTrip() {
        let store = DefaultsSecretStore(defaults: freshDefaults())
        #expect(store.apiKey() == nil)
        store.setAPIKey("secret")
        #expect(store.apiKey() == "secret")
        store.setAPIKey("other")
        #expect(store.apiKey() == "other")
        store.setAPIKey(nil)
        #expect(store.apiKey() == nil)
    }

    @Test func makeSecretStoreRoundTrips() {
        // Throwaway service so the real production keychain item is never touched.
        let store = makeSecretStore(
            defaults: freshDefaults(),
            service: "io.github.mdoering.ImmichScreenSaver.tests.\(UUID().uuidString)")
        defer { store.setAPIKey(nil) }
        #expect(store.apiKey() == nil)
        store.setAPIKey("round-trip")
        #expect(store.apiKey() == "round-trip")
        store.setAPIKey(nil)
        #expect(store.apiKey() == nil)
    }
}

/// Skips the Keychain test where this process cannot write to the keychain.
private let keychainWritable = keychainWorks(
    service: "io.github.mdoering.ImmichScreenSaver.tests.probe.\(UUID().uuidString)")

@Suite struct KeychainSecretStoreTests {
    @Test(.enabled(if: keychainWritable, "Keychain not writable in this environment"))
    func keychainRoundTrip() {
        let store = KeychainSecretStore(service: "io.github.mdoering.ImmichScreenSaver.tests.\(UUID().uuidString)")
        defer { store.setAPIKey(nil) }
        #expect(store.apiKey() == nil)
        store.setAPIKey("secret")
        #expect(store.apiKey() == "secret")
        store.setAPIKey("other")
        #expect(store.apiKey() == "other")
        store.setAPIKey(nil)
        #expect(store.apiKey() == nil)
    }
}

import Foundation

public protocol SettingsStore: Sendable {
    func load() -> SaverSettings
    func save(_ settings: SaverSettings)
}

// UserDefaults is documented thread-safe but not annotated Sendable.
public struct DefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    static let key = "settings.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func load() -> SaverSettings {
        // ScreenSaverDefaults caches per process; pick up what the Options process wrote.
        defaults.synchronize()
        // A string holds JSON too: that is what `defaults write <domain> settings.v1 '<json>'` stores.
        guard let data = defaults.data(forKey: Self.key) ?? defaults.string(forKey: Self.key).map({ Data($0.utf8) }),
            let settings = try? JSONDecoder().decode(SaverSettings.self, from: data)
        else { return SaverSettings() }
        return settings
    }

    public func save(_ settings: SaverSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
        // ScreenSaverDefaults only reaches disk on synchronize; without it the saver process never sees it.
        defaults.synchronize()
    }
}

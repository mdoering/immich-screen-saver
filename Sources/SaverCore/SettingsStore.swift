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
        guard let data = defaults.data(forKey: Self.key),
            let settings = try? JSONDecoder().decode(SaverSettings.self, from: data)
        else { return SaverSettings() }
        return settings
    }

    public func save(_ settings: SaverSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

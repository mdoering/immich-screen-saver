import Foundation

/// Loads JSON fixtures shaped after the Immich OpenAPI specs (`v3`, `v4`).
public enum Fixture {
    public static func data(_ version: String, _ name: String) -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/\(version)"),
            let data = try? Data(contentsOf: url)
        else { fatalError("Missing fixture \(version)/\(name).json") }
        return data
    }
}

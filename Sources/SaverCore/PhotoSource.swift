import Foundation
import ImmichKit

/// Where random photos come from.
public protocol PhotoSource: Sendable {
    /// Up to `size` random images; may include photos already shown.
    func randomBatch(size: Int) async throws -> [Asset]
    /// How many photos the selection holds, or nil when unknown.
    func poolSize() async throws -> Int?
    /// Probes the server again (primary URL first), after the network was lost.
    func reconnect() async throws
}

/// Random photos from an Immich server: the whole library, or the selected albums, optionally favorites only.
public struct ImmichPhotoSource: PhotoSource {
    private let client: ImmichClient
    private let favoritesOnly: Bool
    private let wholeLibrary: Bool
    /// Selected albums that hold photos, with their asset counts as weights.
    private let weighted: [(id: String, count: Int)]
    private let selectedTotal: Int
    private let random: SharedRandom

    /// - Parameters:
    ///   - albumIDs: the selected albums; empty means the whole library.
    ///   - albums: the albums already fetched from the server, for their asset counts.
    public init(
        client: ImmichClient, albumIDs: [String], favoritesOnly: Bool, albums: [Album],
        rng: some RandomNumberGenerator & Sendable = SystemRandomNumberGenerator()
    ) {
        self.client = client
        self.favoritesOnly = favoritesOnly
        self.wholeLibrary = albumIDs.isEmpty
        let selectedIDs = Set(albumIDs)
        let selected = albums.filter { selectedIDs.contains($0.id) }
        self.selectedTotal = selected.reduce(0) { $0 + max(0, $1.assetCount) }
        self.weighted = selected.filter { $0.assetCount > 0 }.map { ($0.id, $0.assetCount) }
        self.random = SharedRandom(rng)
    }

    /// With albums selected, each batch comes from one album, picked at random weighted by its size.
    /// Querying a single id is correct whether the server combines several `albumIds` with AND or OR.
    public func randomBatch(size: Int) async throws -> [Asset] {
        var albumIDs: [String]?
        if !wholeLibrary {
            guard let album = pickAlbum() else { return [] }
            albumIDs = [album]
        }
        let request = RandomSearchRequest(size: size, albumIds: albumIDs, isFavorite: favoritesOnly ? true : nil)
        return try await client.randomAssets(request).filter { $0.type == .image }
    }

    /// The selected albums' total, or nil for the whole library and for favorites only.
    public func poolSize() async throws -> Int? {
        wholeLibrary || favoritesOnly ? nil : selectedTotal
    }

    public func reconnect() async throws {
        _ = try await client.connect()
    }

    private func pickAlbum() -> String? {
        guard selectedTotal > 0 else { return nil }
        var roll = random.int(below: selectedTotal)
        for album in weighted {
            if roll < album.count { return album.id }
            roll -= album.count
        }
        return weighted.last?.id
    }
}

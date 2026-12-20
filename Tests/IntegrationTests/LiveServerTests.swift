import CoreGraphics
import Foundation
import ImageIO
import ImmichKit
import SaverCore
import Testing

/// What `scripts/seed-immich.sh` put on a server, read from the JSON it writes.
private struct Seed: Decodable, Sendable {
    struct Hidden: Decodable, Sendable {
        let archived: String
        let locked: String
        let trashed: String
    }

    struct Albums: Decodable, Sendable {
        let trip: String
        let empty: String
    }

    let url: URL
    let key: String
    let limitedKey: String
    let hidden: Hidden
    let videoId: String
    let albums: Albums
    let berlinId: String
    let tripAssetIds: [String]
    let visibleImageIds: [String]

    var hiddenIDs: Set<String> { [hidden.archived, hidden.locked, hidden.trashed] }
}

/// A seeded throwaway server from `make integration`, named by the env variable holding its seed file.
struct LiveServer: Sendable, CustomTestStringConvertible {
    let major: Int
    let seedPath: String

    var testDescription: String { "Immich v\(major)" }

    /// The servers whose seed variable is set; empty outside `make integration`, so the tests are skipped.
    static let configured: [LiveServer] = [(3, "IMMICH_IT_V3_SEED"), (4, "IMMICH_IT_V4_SEED")].compactMap {
        major, variable in
        guard let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty else { return nil }
        return LiveServer(major: major, seedPath: path)
    }

    static var anyConfigured: Bool { !configured.isEmpty }

    fileprivate func seed() throws -> Seed {
        try JSONDecoder().decode(Seed.self, from: Data(contentsOf: URL(fileURLWithPath: seedPath)))
    }
}

private func client(_ seed: Seed, key: String? = nil) -> ImmichClient {
    ImmichClient(endpoint: ServerEndpoint(primary: seed.url), apiKey: key ?? seed.key)
}

/// The pixel size of the first image in `data`, or nil when it does not decode.
private func decodedSize(_ data: Data) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return (image.width, image.height)
}

@Suite(.enabled(if: LiveServer.anyConfigured, "needs a seeded server: run `make integration`"))
struct LiveServerTests {
    @Test(arguments: LiveServer.configured)
    func detectsVersion(server: LiveServer) async throws {
        let version = try await client(server.seed()).connect()
        #expect(version.major == server.major)
    }

    /// The production request (`type: IMAGE`, `visibility: timeline`) must never let a hidden photo or a video
    /// through, and must still reach every visible photo.
    @Test(arguments: LiveServer.configured)
    func randomNeverReturnsHiddenOrVideo(server: LiveServer) async throws {
        let seed = try server.seed()
        let immich = client(seed)
        var returned: [Asset] = []
        for _ in 0..<100 {
            returned += try await immich.randomAssets(RandomSearchRequest(size: 20))
        }
        let seen = Set(returned.map(\.id))
        #expect(seen.isDisjoint(with: seed.hiddenIDs), "hidden assets returned: \(seen.intersection(seed.hiddenIDs))")
        #expect(!seen.contains(seed.videoId), "the video was returned")
        #expect(returned.allSatisfy { $0.type == .image })
        #expect(seen == Set(seed.visibleImageIds))

        let source = ImmichPhotoSource(client: immich, albumIDs: [], favoritesOnly: false, albums: [])
        let batch = try await source.randomBatch(size: 20)
        #expect(!batch.isEmpty)
        #expect(Set(batch.map(\.id)).isSubset(of: Set(seed.visibleImageIds)))
    }

    @Test(arguments: LiveServer.configured)
    func albumFilterReturnsOnlyAlbumAssets(server: LiveServer) async throws {
        let seed = try server.seed()
        let immich = client(seed)
        let albums = try await immich.albums()
        #expect(albums.first { $0.id == seed.albums.trip }?.assetCount == 3)
        #expect(albums.first { $0.id == seed.albums.empty }?.assetCount == 0)

        let direct = try await immich.randomAssets(RandomSearchRequest(size: 20, albumIds: [seed.albums.trip]))
        #expect(Set(direct.map(\.id)) == Set(seed.tripAssetIds))

        let source = ImmichPhotoSource(
            client: immich, albumIDs: [seed.albums.trip], favoritesOnly: false, albums: albums)
        #expect(try await source.poolSize() == 3)
        for _ in 0..<10 {
            let batch = try await source.randomBatch(size: 20)
            #expect(!batch.isEmpty)
            #expect(Set(batch.map(\.id)).isSubset(of: Set(seed.tripAssetIds)))
        }
    }

    @Test(arguments: LiveServer.configured)
    func favoritesOnlyReturnsBerlin(server: LiveServer) async throws {
        let seed = try server.seed()
        let immich = client(seed)
        let direct = try await immich.randomAssets(RandomSearchRequest(size: 20, isFavorite: true))
        #expect(direct.map(\.id) == [seed.berlinId])
        #expect(direct.first?.exifInfo?.city == "Berlin")

        let source = ImmichPhotoSource(client: immich, albumIDs: [], favoritesOnly: true, albums: [])
        #expect(try await source.randomBatch(size: 20).map(\.id) == [seed.berlinId])
    }

    @Test(arguments: LiveServer.configured)
    func emptyAlbumYieldsNoAssetsWithoutError(server: LiveServer) async throws {
        let seed = try server.seed()
        let immich = client(seed)
        #expect(try await immich.randomAssets(RandomSearchRequest(size: 20, albumIds: [seed.albums.empty])).isEmpty)

        let source = ImmichPhotoSource(
            client: immich, albumIDs: [seed.albums.empty], favoritesOnly: false, albums: try await immich.albums())
        #expect(try await source.randomBatch(size: 20).isEmpty)
    }

    /// Preview and original decode. A default server has no fullsize files: it answers the fullsize request
    /// with a redirect to the original, which the client follows, so fullsize decodes as the original.
    /// The loader then gets a decodable photo, with faces asked for a portrait.
    @Test(arguments: LiveServer.configured)
    func imageVariantsDownload(server: LiveServer) async throws {
        let seed = try server.seed()
        let immich = client(seed)

        let preview = try await immich.imageData(assetID: seed.berlinId, variant: .preview)
        #expect(decodedSize(preview) != nil, "preview does not decode")
        let original = try await immich.imageData(assetID: seed.berlinId, variant: .original)
        #expect(decodedSize(original).map { [$0.width, $0.height] } == [1200, 800])
        let fullsize = try await immich.imageData(assetID: seed.berlinId, variant: .fullsize)
        #expect(fullsize == original, "fullsize is expected to redirect to the original on a default server")

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: "immich-it-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let loader = ImageLoader(fetcher: immich, cache: ImageCache(directory: cacheDirectory, limitBytes: 50_000_000))

        let assets = try await immich.randomAssets(RandomSearchRequest(size: 20))
        let berlin = try #require(assets.first { $0.id == seed.berlinId })
        let portrait = try #require(assets.first { ($0.height ?? 0) > ($0.width ?? 0) }, "no portrait photo")
        for asset in [berlin, portrait] {
            let item = try await loader.load(asset, sourceKey: "it", maxPixelSize: 1000, wantFaces: true)
            let data = try Data(contentsOf: item.fileURL)
            let size = try #require(decodedSize(data), "cached photo does not decode")
            #expect(max(size.width, size.height) == 1000)
            #expect(item.metadata.faces.isEmpty, "machine learning is off, so there are no faces")
        }
    }

    /// A key with only `album.read` can list albums but not search: Immich answers 403 naming the permission.
    @Test(arguments: LiveServer.configured)
    func insufficientPermissionMapsToForbidden(server: LiveServer) async throws {
        let seed = try server.seed()
        let limited = client(seed, key: seed.limitedKey)
        #expect(try await limited.albums().count == 2)
        await #expect(throws: ImmichError.forbidden(permission: "asset.read")) {
            try await limited.randomAssets(RandomSearchRequest(size: 20))
        }
    }
}

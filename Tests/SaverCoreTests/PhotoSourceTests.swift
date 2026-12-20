import Foundation
import ImmichKit
import Testing
import TestSupport
@testable import SaverCore

private func makeClient(_ server: StubServer) -> ImmichClient {
    ImmichClient(endpoint: ServerEndpoint(primary: server.baseURL), apiKey: "k", session: stubbedSession())
}

private func randomSearchBodies(_ server: StubServer) throws -> [[String: Any]] {
    try server.requests.filter { $0.path == "/api/search/random" }.map { request in
        let body = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
}

private func album(_ id: String, count: Int) -> Album {
    Album(id: id, albumName: id, assetCount: count, shared: false)
}

@Suite struct PhotoSourceTests {
    @Test func wholeLibrarySendsNoAlbumIds() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let source = ImmichPhotoSource(
            client: makeClient(server), albumIDs: [], favoritesOnly: true, albums: [album("a1", count: 5)])

        _ = try await source.randomBatch(size: 50)

        let bodies = try randomSearchBodies(server)
        #expect(bodies.count == 1)
        #expect(bodies[0]["albumIds"] == nil)
        #expect(bodies[0]["size"] as? Int == 50)
        #expect(bodies[0]["isFavorite"] as? Bool == true)
    }

    @Test func albumsAreWeightedByAssetCount() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/search/random", json: "[]")
        let source = ImmichPhotoSource(
            client: makeClient(server), albumIDs: ["big", "small", "empty"], favoritesOnly: false,
            albums: [album("big", count: 900), album("small", count: 100), album("empty", count: 0)],
            rng: SeededGenerator(seed: 42))

        for _ in 0..<1000 { _ = try await source.randomBatch(size: 10) }

        let chosen = try randomSearchBodies(server).map { $0["albumIds"] as? [String] ?? [] }
        #expect(chosen.count == 1000)
        #expect(chosen.allSatisfy { $0.count == 1 })
        let big = chosen.filter { $0 == ["big"] }.count
        let small = chosen.filter { $0 == ["small"] }.count
        #expect((850...950).contains(big), "big chosen \(big) times")
        #expect(big + small == 1000, "empty albums are never queried")
    }

    @Test func poolSizeIsSumOfSelectedAlbums() async throws {
        let client = makeClient(StubServer())
        let albums = [album("a1", count: 120), album("a2", count: 30), album("a3", count: 7)]

        let selected = ImmichPhotoSource(client: client, albumIDs: ["a1", "a3"], favoritesOnly: false, albums: albums)
        #expect(try await selected.poolSize() == 127)

        let library = ImmichPhotoSource(client: client, albumIDs: [], favoritesOnly: false, albums: albums)
        #expect(try await library.poolSize() == nil)

        let favorites = ImmichPhotoSource(client: client, albumIDs: ["a1"], favoritesOnly: true, albums: albums)
        #expect(try await favorites.poolSize() == nil)
    }

    @Test func allSelectedAlbumsEmptyGivesEmptyBatch() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let source = ImmichPhotoSource(
            client: makeClient(server), albumIDs: ["e"], favoritesOnly: false, albums: [album("e", count: 0)])

        #expect(try await source.randomBatch(size: 50).isEmpty)
        #expect(try randomSearchBodies(server).isEmpty)
    }

    @Test func dropsNonImageAssets() async throws {
        let server = StubServer()
        server.serve(version: "v4")  // the random fixture holds two images and one video
        let source = ImmichPhotoSource(client: makeClient(server), albumIDs: [], favoritesOnly: false, albums: [])

        let batch = try await source.randomBatch(size: 50)

        #expect(batch.map(\.id) == ["22222222-2222-4222-8222-222222222222", "33333333-3333-4333-8333-333333333333"])
        #expect(batch.allSatisfy { $0.type == .image })
    }

    @Test func seededGeneratorIsDeterministic() {
        var first = SeededGenerator(seed: 7)
        var second = SeededGenerator(seed: 7)
        let a = (0..<5).map { _ in first.next() }
        let b = (0..<5).map { _ in second.next() }
        #expect(a == b)
        #expect(Set(a).count == 5)
    }
}

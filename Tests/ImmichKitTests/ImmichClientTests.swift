import Foundation
import Synchronization
import Testing
import TestSupport

import ImmichKit

private func makeClient(
    _ server: StubServer, fallback: StubServer? = nil, key: String = "k", probeTimeout: Duration = .seconds(3)
) -> ImmichClient {
    ImmichClient(
        endpoint: ServerEndpoint(primary: server.baseURL, fallback: fallback?.baseURL),
        apiKey: key, session: stubbedSession(), probeTimeout: probeTimeout)
}

/// Set once by a background call when it returns.
private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

private func jsonBody(_ request: RecordedRequest) throws -> [String: Any] {
    let body = try #require(request.body)
    return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
}

struct ImmichClientTests {
    @Test(arguments: ["v3", "v4"])
    func decodesV3AndV4Fixtures(version: String) async throws {
        let server = StubServer()
        server.serve(version: version)
        let client = makeClient(server)

        let serverVersion = try await client.connect()
        #expect(serverVersion.major == (version == "v3" ? 3 : 4))

        let albums = try await client.albums()
        #expect(albums.map(\.id) == ["a1", "a2"])
        #expect(albums[0].albumName == "Holidays 2019")
        #expect(albums[0].albumThumbnailAssetId != nil)
        #expect(albums[1].albumThumbnailAssetId == nil)

        let assets = try await client.randomAssets(RandomSearchRequest(size: 3))
        #expect(assets.count == 3)
        let lisbon = try #require(assets.first)
        #expect(lisbon.exifInfo?.city == "Lisbon")
        #expect(lisbon.exifInfo?.latitude == 38.7223)
        #expect(lisbon.exifInfo?.longitude == -9.1393)
        #expect(lisbon.isFavorite)
        #expect(lisbon.localDateTime != nil)
        #expect(assets[1].exifInfo?.latitude == nil)
        #expect(assets[1].type == .image)
        #expect(assets[2].type == .video)
        #expect(assets[2].exifInfo == nil)

        let faces = try await client.faces(assetID: lisbon.id)
        #expect(faces.count == 1)
        #expect(faces[0].normalizedRect == CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25))
    }

    @Test func facesRequestPassesAssetIdAsIdQuery() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let client = makeClient(server)
        _ = try await client.faces(assetID: "asset-1")
        let request = try #require(server.requests.last)
        #expect(request.path == "/api/faces")
        #expect(request.query == "id=asset-1")
    }

    @Test func sendsApiKeyHeaderOnEveryAuthenticatedRequestButNotTheProbe() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/assets/x/thumbnail", body: Data([0xFF]))
        let client = makeClient(server)
        _ = try await client.connect()
        _ = try await client.albums()
        _ = try await client.randomAssets(RandomSearchRequest(size: 1))
        _ = try await client.faces(assetID: "x")
        _ = try await client.imageData(assetID: "x", variant: .preview)
        #expect(server.requests.count >= 6)
        let probes = server.requests.filter { $0.path == "/api/server/version" }
        #expect(probes.count == 1)
        #expect(probes.allSatisfy { $0.header("x-api-key") == nil }, "the version endpoint needs no key")
        #expect(server.requests.filter { $0.path != "/api/server/version" }.allSatisfy { $0.header("x-api-key") == "k" })
    }

    @Test func concurrentConnectsShareOneProbe() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/server/version", body: Fixture.data("v4", "server-version"), delay: .milliseconds(200))
        let client = makeClient(server)

        async let first = client.connect()
        async let second = client.connect()
        async let albums = client.albums()
        let versions = try await [first, second]
        #expect(versions.allSatisfy { $0.major == 4 })
        #expect(try await albums.count == 2)
        #expect(server.requests.filter { $0.path == "/api/server/version" }.count == 1)
    }

    @Test func aCancelledConnectReturnsAtOnceWhileOthersKeepWaiting() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/server/version", body: Fixture.data("v4", "server-version"), delay: .milliseconds(500))
        let client = makeClient(server)

        let cancelled = Task { try await client.connect() }
        let waiting = Task { try await client.connect() }
        try await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(ContinuousClock.now - started < .milliseconds(300))
        #expect(try await waiting.value.major == 4)
        #expect(server.requests.filter { $0.path == "/api/server/version" }.count == 1)
    }

    @Test func probeAbandonedByEveryCallerIsCancelled() async throws {
        let server = StubServer()
        server.hang("/api/server/version")
        let client = makeClient(server, probeTimeout: .seconds(30))

        let call = Task { try await client.connect() }
        try await Task.sleep(for: .milliseconds(50))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }

        // A new call starts a new probe rather than joining the abandoned one.
        server.serve(version: "v4")
        #expect(try await client.connect().major == 4)
        #expect(server.requests.filter { $0.path == "/api/server/version" }.count == 2)
    }

    @Test func hangingPrimaryFallsBackAfterTheProbeTimeout() async throws {
        let primary = StubServer()
        primary.hang("/api/server/version")
        let fallback = StubServer()
        fallback.serve(version: "v4")
        let client = makeClient(primary, fallback: fallback, probeTimeout: .milliseconds(300))

        let started = ContinuousClock.now
        #expect(try await client.connect().major == 4)
        #expect(ContinuousClock.now - started < .seconds(2))
        _ = try await client.albums()
        #expect(fallback.requests.contains { $0.path == "/api/albums" })
    }

    @Test func defaultProbeTimeoutIsShort() {
        #expect(ImmichClient.defaultProbeTimeout == .seconds(3))
    }

    @Test func crossHostRedirectIsRefusedAndTheKeyNotSent() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let elsewhere = StubServer()
        elsewhere.respond("/stolen", body: Data([0xFF]))
        server.redirect("/api/assets/x/thumbnail", to: elsewhere.baseURL.appending(path: "stolen"))
        let client = makeClient(server)

        await #expect(throws: ImmichError.http(status: 302)) {
            try await client.imageData(assetID: "x", variant: .fullsize)
        }
        #expect(elsewhere.requests.isEmpty, "the key must not travel to another host")
    }

    @Test func sameHostRedirectIsFollowedWithTheKey() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        // A default Immich server answers fullsize with a redirect to the original.
        server.redirect("/api/assets/x/thumbnail", to: server.baseURL.appending(path: "api/assets/x/original"))
        server.respond("/api/assets/x/original", body: Data([0xAB]))
        let client = makeClient(server)

        #expect(try await client.imageData(assetID: "x", variant: .fullsize) == Data([0xAB]))
        let original = try #require(server.requests.first { $0.path == "/api/assets/x/original" })
        #expect(original.header("x-api-key") == "k")
    }

    @Test(arguments: [
        ("https://immich.example.test/a", "https://immich.example.test/b", true),
        ("https://immich.example.test/a", "https://IMMICH.example.test:443/b", true),
        ("https://immich.example.test:8443/a", "https://immich.example.test:8443/b", true),
        ("http://immich.example.test/a", "https://immich.example.test/b", true),
        ("http://immich.example.test:2283/a", "https://immich.example.test/b", true),
        ("https://immich.example.test/a", "https://other.example.test/b", false),
        ("https://immich.example.test/a", "https://immich.example.test:8443/b", false),
        ("https://immich.example.test/a", "http://immich.example.test/b", false),
        ("http://immich.example.test:2283/a", "http://immich.example.test:80/b", false),
        ("https://immich.example.test/a", "ftp://immich.example.test/b", false),
    ])
    func redirectPolicy(from: String, to: String, allowed: Bool) throws {
        let source = try #require(URL(string: from))
        let target = try #require(URL(string: to))
        #expect(RedirectPolicy.allows(from: source, to: target) == allowed)
    }

    @Test func randomSearchBodyExcludesHiddenAndVideos() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let client = makeClient(server)

        _ = try await client.randomAssets(RandomSearchRequest(size: 50, albumIds: ["a1"], isFavorite: true))
        let request = try #require(server.requests.last { $0.path == "/api/search/random" })
        #expect(request.method == "POST")
        #expect(request.header("content-type") == "application/json")
        let json = try jsonBody(request)
        #expect(json["type"] as? String == "IMAGE")
        #expect(json["visibility"] as? String == "timeline")
        #expect(json["withExif"] as? Bool == true)
        #expect(json["albumIds"] as? [String] == ["a1"])
        #expect(json["isFavorite"] as? Bool == true)
        #expect(json["size"] as? Int == 50)

        _ = try await client.randomAssets(RandomSearchRequest(size: 5, isFavorite: nil))
        let second = try #require(server.requests.last { $0.path == "/api/search/random" })
        let secondJSON = try jsonBody(second)
        #expect(secondJSON["isFavorite"] == nil)
        #expect(secondJSON["albumIds"] == nil)
    }

    @Test(arguments: [("2.5.0", false), ("3.0.0", true), ("4.0.0", true)])
    func connectRejectsOldServer(version: String, accepted: Bool) async throws {
        let server = StubServer()
        let parts = version.split(separator: ".").compactMap { Int($0) }
        server.respond(
            "/api/server/version",
            json: #"{"major":\#(parts[0]),"minor":\#(parts[1]),"patch":\#(parts[2]),"featureLevel":1,"prerelease":null}"#)
        let client = makeClient(server)
        if accepted {
            let connected = try await client.connect()
            #expect(connected == ServerVersion(major: parts[0], minor: parts[1], patch: parts[2]))
        } else {
            await #expect(throws: ImmichError.serverTooOld(ServerVersion(major: 2, minor: 5, patch: 0))) {
                try await client.connect()
            }
        }
    }

    @Test func fallsBackToSecondURL() async throws {
        let primary = StubServer()
        primary.fail("/api/server/version", code: .cannotConnectToHost)
        let fallback = StubServer()
        fallback.serve(version: "v4")
        let client = makeClient(primary, fallback: fallback)

        let version = try await client.connect()
        #expect(version.major == 4)
        _ = try await client.albums()
        #expect(primary.requests.map(\.path) == ["/api/server/version"])
        #expect(fallback.requests.contains { $0.path == "/api/albums" })
    }

    @Test func connectAgainReprobesPrimaryAfterFallingBack() async throws {
        let primary = StubServer()
        primary.fail("/api/server/version", code: .cannotConnectToHost)
        let fallback = StubServer()
        fallback.serve(version: "v4")
        let client = makeClient(primary, fallback: fallback)
        _ = try await client.connect()

        primary.serve(version: "v4")  // back on the home network
        _ = try await client.connect()
        _ = try await client.albums()
        #expect(primary.requests.contains { $0.path == "/api/albums" })
        #expect(!fallback.requests.contains { $0.path == "/api/albums" })
    }

    @Test(arguments: [
        URLError.Code.timedOut, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .notConnectedToInternet,
    ])
    func connectionLevelFailuresFallBack(code: URLError.Code) async throws {
        let primary = StubServer()
        primary.fail("/api/server/version", code: code)
        let fallback = StubServer()
        fallback.serve(version: "v3")
        let version = try await makeClient(primary, fallback: fallback).connect()
        #expect(version.major == 3)
    }

    @Test func httpErrorFromReachablePrimaryDoesNotFallBack() async throws {
        let primary = StubServer()
        primary.respond("/api/server/version", status: 401, json: #"{"message":"Invalid API key"}"#)
        let fallback = StubServer()
        fallback.serve(version: "v4")
        let client = makeClient(primary, fallback: fallback)
        await #expect(throws: ImmichError.unauthorized) { try await client.connect() }
        #expect(fallback.requests.isEmpty)
    }

    @Test func bothUnreachableReportsUnreachable() async throws {
        let primary = StubServer()
        primary.fail("/api/server/version", code: .cannotConnectToHost)
        let fallback = StubServer()
        fallback.fail("/api/server/version", code: .timedOut)
        let client = makeClient(primary, fallback: fallback)
        do {
            _ = try await client.connect()
            Issue.record("expected failure")
        } catch let error as ImmichError {
            guard case .unreachable = error else { Issue.record("wrong error \(error)"); return }
        }
    }

    @Test func connectsLazilyOnFirstRequest() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let client = makeClient(server)
        let albums = try await client.albums()
        #expect(albums.count == 2)
        #expect(server.requests.first?.path == "/api/server/version")
    }

    @Test func mapsStatusCodes() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let client = makeClient(server)

        server.respond("/api/faces", status: 401, json: #"{"message":"Invalid API key","statusCode":401}"#)
        await #expect(throws: ImmichError.unauthorized) { try await client.faces(assetID: "x") }

        server.respond(
            "/api/faces", status: 403,
            json: #"{"message":"Missing required permission: asset.view","error":"Forbidden","statusCode":403}"#)
        await #expect(throws: ImmichError.forbidden(permission: "asset.view")) { try await client.faces(assetID: "x") }

        server.respond("/api/faces", status: 403, json: #"{"message":"Forbidden","statusCode":403}"#)
        await #expect(throws: ImmichError.forbidden(permission: nil)) { try await client.faces(assetID: "x") }

        server.respond("/api/faces", status: 500, json: "oops")
        await #expect(throws: ImmichError.http(status: 500)) { try await client.faces(assetID: "x") }
    }

    @Test func mapsUndecodableBodyToDecodingError() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        server.respond("/api/faces", json: #"{"not":"an array"}"#)
        let client = makeClient(server)
        do {
            _ = try await client.faces(assetID: "x")
            Issue.record("expected failure")
        } catch let error as ImmichError {
            guard case .decoding = error else { Issue.record("wrong error \(error)"); return }
        }
    }

    @Test func mapsATSFailure() async throws {
        let server = StubServer()
        server.fail("/api/server/version", code: .appTransportSecurityRequiresSecureConnection)
        let client = makeClient(server)
        await #expect(throws: ImmichError.insecureTransportBlocked) { try await client.connect() }
    }

    @Test func albumsMergesOwnedAndShared() async throws {
        let server = StubServer()
        server.serve(version: "v4")
        let both = #"{"id":"a1","albumName":"Both","assetCount":3,"shared":true,"albumThumbnailAssetId":null}"#
        let onlyShared = #"{"id":"a9","albumName":"Theirs","assetCount":1,"shared":true,"albumThumbnailAssetId":null}"#
        server.respond("/api/albums", json: "[\(both)]")
        server.respond("/api/albums?shared=true", json: "[\(both),\(onlyShared)]")
        let albums = try await makeClient(server).albums()
        #expect(albums.map(\.id) == ["a1", "a9"])
    }

    @Test func imageDataRequestsAdapterPath() async throws {
        let server = StubServer()
        server.serve(version: "v3")
        server.respond("/api/assets/abc/thumbnail", body: Data([1, 2, 3]))
        let client = makeClient(server)
        let data = try await client.imageData(assetID: "abc", variant: .fullsize)
        #expect(data == Data([1, 2, 3]))
        let request = try #require(server.requests.last)
        #expect(request.path == "/api/assets/abc/thumbnail")
        #expect(request.query == "size=fullsize")
    }

    @Test func keepsPathPrefixOfBaseURL() async throws {
        let server = StubServer()
        let prefixed = URL(string: server.baseURL.absoluteString + "/photos/")!
        server.respond("/photos/api/server/version", fixture: "v4", "server-version")
        let client = ImmichClient(
            endpoint: ServerEndpoint(primary: prefixed), apiKey: "k", session: stubbedSession())
        _ = try await client.connect()
        #expect(server.requests.last?.path == "/photos/api/server/version")
    }
}

struct AdapterAndModelTests {
    @Test(arguments: [ServerVersion(major: 3, minor: 4, patch: 3), ServerVersion(major: 4, minor: 0, patch: 0)])
    func imagePathsPerVersion(version: ServerVersion) {
        let preview = APIVersionAdapter.imagePath(assetID: "a", variant: .preview, version: version)
        #expect(preview.path == "/api/assets/a/thumbnail")
        #expect(preview.query == [URLQueryItem(name: "size", value: "preview")])
        let full = APIVersionAdapter.imagePath(assetID: "a", variant: .fullsize, version: version)
        #expect(full.path == "/api/assets/a/thumbnail")
        #expect(full.query == [URLQueryItem(name: "size", value: "fullsize")])
        let original = APIVersionAdapter.imagePath(assetID: "a", variant: .original, version: version)
        #expect(original.path == "/api/assets/a/original")
        #expect(original.query.isEmpty)
    }

    @Test func decodesImmichDates() throws {
        struct Wrapper: Decodable { let d: Date }
        let decoder = JSONDecoder.immich()
        let expected = Date(timeIntervalSince1970: 1_565_796_730)  // 2019-08-14T15:32:10Z
        let withFraction = try decoder.decode(Wrapper.self, from: Data(#"{"d":"2019-08-14T15:32:10.000Z"}"#.utf8))
        let without = try decoder.decode(Wrapper.self, from: Data(#"{"d":"2019-08-14T15:32:10Z"}"#.utf8))
        #expect(withFraction.d == expected)
        #expect(without.d == expected)
    }

    @Test func serverVersionOrdering() {
        #expect(ServerVersion(major: 2, minor: 9, patch: 9) < .minimumSupported)
        #expect(ServerVersion(major: 3, minor: 0, patch: 0) >= .minimumSupported)
        #expect(ServerVersion(major: 3, minor: 10, patch: 0) > ServerVersion(major: 3, minor: 9, patch: 5))
    }

    @Test func faceBoxHandlesZeroImageSize() {
        let box = FaceBox(
            boundingBoxX1: 0, boundingBoxY1: 0, boundingBoxX2: 10, boundingBoxY2: 10, imageWidth: 0, imageHeight: 0)
        #expect(box.normalizedRect == .zero)
    }

    @Test func defaultSessionTimeouts() {
        let configuration = URLSession.immichDefault.configuration
        #expect(configuration.timeoutIntervalForRequest == 10)
        #expect(configuration.timeoutIntervalForResource == 60)
    }
}

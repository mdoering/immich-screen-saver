import CoreGraphics
import Foundation
import ImageIO
import ImmichKit
import Testing
import UniformTypeIdentifiers
@testable import SaverCore

private func makeTempDir() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
}

/// A solid-colour JPEG generated in memory.
private func makeJPEG(width: Int, height: Int, orientation: Int? = nil) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = context.makeImage()!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    var properties: [CFString: Any] = [:]
    if let orientation { properties[kCGImagePropertyOrientation] = orientation }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func pixelSize(of data: Data) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    return (image.width, image.height)
}

/// Scripted fetcher recording every call.
private final class FakeFetcher: ImageFetching, @unchecked Sendable {
    enum Response {
        case data(Data)
        case failure(any Error)
    }

    private let lock = NSLock()
    private var variantCalls: [ImageVariant] = []
    private var faceCalls = 0
    let responses: [String: Response]  // keyed by variant name
    let faceBoxes: [FaceBox]
    let faceError: (any Error)?

    init(
        fullsize: Response, original: Response, preview: Response, faceBoxes: [FaceBox] = [],
        faceError: (any Error)? = nil
    ) {
        self.faceError = faceError
        responses = ["fullsize": fullsize, "original": original, "preview": preview]
        self.faceBoxes = faceBoxes
    }

    var variants: [ImageVariant] { lock.withLock { variantCalls } }
    var faceCallCount: Int { lock.withLock { faceCalls } }

    func imageData(assetID: String, variant: ImageVariant) async throws -> Data {
        lock.withLock { variantCalls.append(variant) }
        let key: String
        switch variant {
        case .fullsize: key = "fullsize"
        case .original: key = "original"
        case .preview: key = "preview"
        }
        switch responses[key]! {
        case .data(let data): return data
        case .failure(let error): throw error
        }
    }

    func faces(assetID: String) async throws -> [FaceBox] {
        lock.withLock { faceCalls += 1 }
        if let faceError { throw faceError }
        return faceBoxes
    }
}

private func loader(_ fetcher: FakeFetcher, dir: URL) -> (ImageLoader, ImageCache) {
    let cache = ImageCache(directory: dir, limitBytes: 100_000_000)
    return (ImageLoader(fetcher: fetcher, cache: cache), cache)
}

@Suite struct ImageLoaderTests {
    @Test func downscaleRespectsMaxPixelSize() throws {
        let result = try Downscaler.downscale(makeJPEG(width: 4000, height: 3000), maxPixelSize: 1000)
        #expect(result.width == 1000)
        #expect(result.height == 750)
        #expect(pixelSize(of: result.data)! == (1000, 750))
    }

    @Test func downscaleDoesNotUpscale() throws {
        let result = try Downscaler.downscale(makeJPEG(width: 400, height: 300), maxPixelSize: 1000)
        #expect(result.width == 400)
        #expect(result.height == 300)
    }

    @Test func downscaleAppliesOrientation() throws {
        let result = try Downscaler.downscale(makeJPEG(width: 400, height: 300, orientation: 6), maxPixelSize: 1000)
        #expect(result.width == 300)
        #expect(result.height == 400)
        #expect(pixelSize(of: result.data)! == (300, 400))
    }

    @Test func downscaleRejectsGarbage() {
        #expect(throws: (any Error).self) {
            _ = try Downscaler.downscale(Data("not an image".utf8), maxPixelSize: 100)
        }
    }

    @Test func fallsBackFromFullsizeToOriginalToPreview() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .failure(ImmichError.http(status: 404)),
            original: .data(Data("garbage".utf8)),
            preview: .data(makeJPEG(width: 800, height: 500)))
        let (loader, cache) = loader(fetcher, dir: dir)

        let asset = Asset(id: "a1", localDateTime: Date(timeIntervalSince1970: 1_700_000_000), width: 800, height: 500)
        let item = try await loader.load(asset, sourceKey: "K", maxPixelSize: 400, wantFaces: false)

        #expect(fetcher.variants == [.fullsize, .original, .preview])
        #expect(item.metadata.id == "a1")
        #expect(item.metadata.sourceKey == "K")
        #expect(item.metadata.pixelWidth == 400)
        #expect(item.metadata.pixelHeight == 250)
        #expect(await cache.item(id: "a1") == item)
        #expect(pixelSize(of: try Data(contentsOf: item.fileURL))! == (400, 250))
        #expect(item.fileURL.pathExtension == "heic")
    }

    @Test func allVariantsFailingThrowsLastError() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .failure(ImmichError.http(status: 500)),
            original: .failure(ImmichError.http(status: 404)),
            preview: .failure(ImmichError.http(status: 503)))
        let (loader, cache) = loader(fetcher, dir: dir)

        await #expect(throws: ImmichError.http(status: 503)) {
            _ = try await loader.load(Asset(id: "x"), sourceKey: "K", maxPixelSize: 400, wantFaces: false)
        }
        #expect(fetcher.variants == [.fullsize, .original, .preview])
        #expect(await cache.count == 0)
    }

    @Test func unreachableStopsFallback() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .failure(ImmichError.unreachable(underlying: "offline")),
            original: .data(makeJPEG(width: 100, height: 100)),
            preview: .data(makeJPEG(width: 100, height: 100)))
        let (loader, cache) = loader(fetcher, dir: dir)

        await #expect(throws: ImmichError.unreachable(underlying: "offline")) {
            _ = try await loader.load(Asset(id: "x"), sourceKey: "K", maxPixelSize: 400, wantFaces: false)
        }
        #expect(fetcher.variants == [.fullsize], "one timeout, not one per variant")
        #expect(await cache.count == 0)
    }

    @Test func cancellationStopsFallback() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .failure(CancellationError()),
            original: .data(makeJPEG(width: 100, height: 100)),
            preview: .data(makeJPEG(width: 100, height: 100)))
        let (loader, _) = loader(fetcher, dir: dir)

        await #expect(throws: CancellationError.self) {
            _ = try await loader.load(Asset(id: "x"), sourceKey: "K", maxPixelSize: 400, wantFaces: false)
        }
        #expect(fetcher.variants == [.fullsize])
    }

    @Test func urlSessionCancellationStopsFallback() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .failure(URLError(.cancelled)),
            original: .data(makeJPEG(width: 100, height: 100)),
            preview: .data(makeJPEG(width: 100, height: 100)))
        let (loader, _) = loader(fetcher, dir: dir)

        await #expect(throws: CancellationError.self) {
            _ = try await loader.load(Asset(id: "x"), sourceKey: "K", maxPixelSize: 400, wantFaces: false)
        }
        #expect(fetcher.variants == [.fullsize])
    }

    @Test(arguments: [0, 1])
    func cancelledFacesFetchPropagatesAndStoresNothing(kind: Int) async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = makeJPEG(width: 300, height: 300)
        let error: any Error = kind == 0 ? CancellationError() : URLError(.cancelled)
        let fetcher = FakeFetcher(
            fullsize: .data(image), original: .data(image), preview: .data(image), faceError: error)
        let (loader, cache) = loader(fetcher, dir: dir)

        await #expect(throws: CancellationError.self) {
            _ = try await loader.load(
                Asset(id: "p", width: 3000, height: 4000), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        }
        #expect(fetcher.faceCallCount == 1)
        #expect(await cache.count == 0)
    }

    @Test func failingFacesFetchStillShowsPhoto() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = makeJPEG(width: 300, height: 300)
        let fetcher = FakeFetcher(
            fullsize: .data(image), original: .data(image), preview: .data(image),
            faceError: ImmichError.http(status: 500))
        let (loader, _) = loader(fetcher, dir: dir)
        let item = try await loader.load(
            Asset(id: "p", width: 3000, height: 4000), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(item.metadata.faces.isEmpty)
    }

    @Test func servesFromCacheWithoutFetching() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetcher = FakeFetcher(
            fullsize: .data(makeJPEG(width: 600, height: 400)),
            original: .failure(ImmichError.http(status: 404)),
            preview: .failure(ImmichError.http(status: 404)))
        let (loader, _) = loader(fetcher, dir: dir)

        let asset = Asset(id: "cached", width: 600, height: 400)
        let first = try await loader.load(asset, sourceKey: "K", maxPixelSize: 300, wantFaces: false)
        let second = try await loader.load(asset, sourceKey: "K", maxPixelSize: 300, wantFaces: false)
        #expect(first == second)
        #expect(fetcher.variants == [.fullsize])
    }

    @Test func fetchesFacesOnlyForMismatchedAspect() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = FaceBox(
            boundingBoxX1: 100, boundingBoxY1: 200, boundingBoxX2: 300, boundingBoxY2: 600,
            imageWidth: 1000, imageHeight: 1000)
        let image = makeJPEG(width: 500, height: 500)
        let fetcher = FakeFetcher(
            fullsize: .data(image), original: .data(image), preview: .data(image), faceBoxes: [box])
        let (loader, _) = loader(fetcher, dir: dir)

        // 16:10 landscape: within 25%, no faces fetched.
        let wide = try await loader.load(
            Asset(id: "wide", width: 1600, height: 1000), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(fetcher.faceCallCount == 0)
        #expect(wide.metadata.faces.isEmpty)

        // 4:3 is 1.333, ratio to 1.6 is 0.83: still inside 25%.
        _ = try await loader.load(
            Asset(id: "fourThree", width: 4000, height: 3000), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(fetcher.faceCallCount == 0)

        // Portrait: faces fetched and mapped to normalized rects.
        let portrait = try await loader.load(
            Asset(id: "portrait", width: 3000, height: 4000), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(fetcher.faceCallCount == 1)
        #expect(portrait.metadata.faces == [CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.4)])

        // wantFaces == false suppresses the fetch even for a portrait.
        _ = try await loader.load(
            Asset(id: "portrait2", width: 3000, height: 4000), sourceKey: "K", maxPixelSize: 300, wantFaces: false)
        #expect(fetcher.faceCallCount == 1)

        // Unknown size: no faces fetch. Falls back to exif size when asset size is missing.
        _ = try await loader.load(Asset(id: "unknown"), sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(fetcher.faceCallCount == 1)
        let exifPortrait = Asset(id: "exif", exifInfo: Exif(exifImageWidth: 1000, exifImageHeight: 3000))
        _ = try await loader.load(exifPortrait, sourceKey: "K", maxPixelSize: 300, wantFaces: true)
        #expect(fetcher.faceCallCount == 2)
    }

    @Test func metadataMapsFromAsset() {
        let taken = Date(timeIntervalSince1970: 1_700_000_000)
        let asset = Asset(
            id: "m", localDateTime: taken,
            exifInfo: Exif(city: "Berlin", state: "BE", country: "Germany", latitude: 52.5, longitude: 13.4))
        let meta = PhotoMetadata(asset: asset, sourceKey: "K", pixelWidth: 640, pixelHeight: 480, faces: [])
        #expect(meta == PhotoMetadata(
            id: "m", sourceKey: "K", takenLocal: taken, city: "Berlin", state: "BE", country: "Germany",
            latitude: 52.5, longitude: 13.4, pixelWidth: 640, pixelHeight: 480, faces: []))
    }
}

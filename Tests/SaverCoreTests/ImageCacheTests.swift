import CoreGraphics
import Foundation
import Testing
@testable import SaverCore

private func makeTempDir() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
}

private func metadata(_ id: String, key: String = "A") -> PhotoMetadata {
    PhotoMetadata(
        id: id, sourceKey: key, takenLocal: Date(timeIntervalSince1970: 1_700_000_000),
        city: "Berlin", state: nil, country: "Germany", latitude: 52.5, longitude: 13.4,
        pixelWidth: 100, pixelHeight: 80, faces: [CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)])
}

private func indexedIDs(in dir: URL) throws -> Set<String> {
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "index.json")))
    let entries = (json as? [String: Any])?["entries"] as? [String: Any] ?? [:]
    return Set(entries.keys)
}

private func blob(_ size: Int) -> Data { Data(repeating: 7, count: size) }

@Suite struct ImageCacheTests {
    @Test func storesAndReturnsItem() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)

        let stored = try await cache.store(blob(1000), metadata: metadata("one"))
        #expect(stored.metadata == metadata("one"))
        #expect(try Data(contentsOf: stored.fileURL) == blob(1000))
        #expect(stored.fileURL.pathExtension == "heic")

        let fetched = await cache.item(id: "one")
        #expect(fetched == stored)
        #expect(await cache.item(id: "missing") == nil)
        #expect(await cache.count == 1)
        #expect(await cache.usageBytes > 1000)
    }

    @Test func containsDoesNotTouchRecency() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let probe = ImageCache(directory: dir.appending(path: "probe"), limitBytes: 1_000_000)
        _ = try await probe.store(blob(1000), metadata: metadata("x"))
        let perItem = await probe.usageBytes

        let cache = ImageCache(directory: dir.appending(path: "real"), limitBytes: perItem * 5 / 2)
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        _ = try await cache.store(blob(1000), metadata: metadata("b"))
        #expect(await cache.contains(id: "a"))
        #expect(await !cache.contains(id: "missing"))
        _ = try await cache.store(blob(1000), metadata: metadata("c"))

        // contains(id:) did not make a more recent than b, so a is the one evicted.
        #expect(await !cache.contains(id: "a"))
        #expect(await cache.contains(id: "b"))
        #expect(await cache.limitBytes == perItem * 5 / 2)
    }

    @Test func evictsLeastRecentlyUsedWhenOverLimit() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Probe the per-item footprint (image + metadata JSON), then allow 2.5 items.
        let probe = ImageCache(directory: dir.appending(path: "probe"), limitBytes: 1_000_000)
        _ = try await probe.store(blob(1000), metadata: metadata("x"))
        let perItem = await probe.usageBytes

        let cache = ImageCache(directory: dir.appending(path: "real"), limitBytes: perItem * 5 / 2)
        let first = try await cache.store(blob(1000), metadata: metadata("a"))
        _ = try await cache.store(blob(1000), metadata: metadata("b"))
        #expect(await cache.item(id: "a") != nil)  // a is now more recent than b
        _ = try await cache.store(blob(1000), metadata: metadata("c"))

        #expect(await cache.item(id: "b") == nil)
        #expect(await cache.item(id: "a") != nil)
        #expect(await cache.item(id: "c") != nil)
        #expect(await cache.count == 2)
        #expect(await cache.usageBytes <= perItem * 5 / 2)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "real/photos/b.heic").path))
        #expect(FileManager.default.fileExists(atPath: first.fileURL.path))
    }

    @Test func neverEvictsTheItemJustStored() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 10)
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        #expect(await cache.item(id: "a") != nil)
        _ = try await cache.store(blob(1000), metadata: metadata("b"))
        #expect(await cache.item(id: "a") == nil)
        #expect(await cache.item(id: "b") != nil)
    }

    @Test func setLimitEvicts() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        _ = try await cache.store(blob(1000), metadata: metadata("b"))
        await cache.setLimit(0)
        #expect(await cache.count == 0)
        #expect(await cache.usageBytes == 0)
    }

    @Test func randomItemRespectsSourceKey() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        for id in ["a1", "a2", "a3"] { _ = try await cache.store(blob(10), metadata: metadata(id, key: "A")) }
        _ = try await cache.store(blob(10), metadata: metadata("b1", key: "B"))

        for _ in 0..<30 {
            let pickA = await cache.randomItem(sourceKey: "A", excluding: [])
            #expect(pickA?.metadata.sourceKey == "A")
        }
        #expect(await cache.randomItem(sourceKey: "B", excluding: [])?.metadata.id == "b1")
        #expect(await cache.randomItem(sourceKey: "C", excluding: []) == nil)
    }

    @Test func randomItemHonoursExclusions() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        for id in ["a", "b", "c"] { _ = try await cache.store(blob(10), metadata: metadata(id)) }

        for _ in 0..<30 {
            let pick = await cache.randomItem(sourceKey: "A", excluding: ["a", "b"])
            #expect(pick?.metadata.id == "c")
        }
        #expect(await cache.randomItem(sourceKey: "A", excluding: ["a", "b", "c"]) == nil)
    }

    @Test func clearRemovesEverything() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        let item = try await cache.store(blob(100), metadata: metadata("a"))
        _ = try await cache.attach(assetID: "a", file: "map.png", data: blob(50))
        try await cache.persist()
        try await cache.clear()

        #expect(await cache.count == 0)
        #expect(await cache.usageBytes == 0)
        #expect(await cache.item(id: "a") == nil)
        #expect(!FileManager.default.fileExists(atPath: item.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "index.json").path))

        // Still usable afterwards.
        _ = try await cache.store(blob(100), metadata: metadata("b"))
        #expect(await cache.count == 1)
    }

    @Test func indexSurvivesReopen() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a", key: "A"))
        _ = try await cache.store(blob(100), metadata: metadata("b", key: "B"))
        let usage = await cache.usageBytes
        try await cache.persist()

        let reopened = ImageCache(directory: dir, limitBytes: 1_000_000)
        #expect(await reopened.count == 2)
        #expect(await reopened.usageBytes == usage)
        #expect(await reopened.item(id: "a")?.metadata == metadata("a", key: "A"))
        #expect(await reopened.randomItem(sourceKey: "B", excluding: [])?.metadata.id == "b")
    }

    @Test func indexWritesAreThrottledUntilPersist() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a"))  // first write is immediate
        _ = try await cache.store(blob(100), metadata: metadata("b"))  // within 5 s: deferred
        #expect(try indexedIDs(in: dir) == ["a"])
        try await cache.persist()
        #expect(try indexedIDs(in: dir) == ["a", "b"])
    }

    @Test func reopenReclaimsStrayFilesAndKeepsUsage() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a"))
        let map = try await cache.attach(assetID: "a", file: "map.png", data: blob(20))
        try await cache.persist()
        let usage = await cache.usageBytes

        let photos = dir.appending(path: "photos")
        let strayImage = photos.appending(path: "ghost.heic")  // image without JSON
        let strayFile = photos.appending(path: "leftover.tmp")
        try blob(500).write(to: strayImage)
        try blob(500).write(to: strayFile)

        let reopened = ImageCache(directory: dir, limitBytes: 1_000_000)
        #expect(!FileManager.default.fileExists(atPath: strayImage.path))
        #expect(!FileManager.default.fileExists(atPath: strayFile.path))
        #expect(FileManager.default.fileExists(atPath: map.path))
        #expect(await reopened.usageBytes == usage)
        #expect(await reopened.count == 1)
        #expect(await reopened.item(id: "a") != nil)
    }

    @Test func reopenReindexesPhotoMissingFromIndex() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a", key: "K"))
        _ = try await cache.attach(assetID: "a", file: "map.png", data: blob(20))
        let usage = await cache.usageBytes
        try FileManager.default.removeItem(at: dir.appending(path: "index.json"))

        let reopened = ImageCache(directory: dir, limitBytes: 1_000_000)
        #expect(await reopened.count == 1)
        #expect(await reopened.usageBytes == usage)
        #expect(await reopened.randomItem(sourceKey: "K", excluding: [])?.metadata.id == "a")
        await reopened.setLimit(0)  // the attachment travels with the re-indexed photo
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "photos/a.map.png").path))
    }

    /// `Downscaler.fileExtension` names JPEG files "jpeg"; such a photo is re-indexed like any other.
    @Test(arguments: ["heic", "jpg", "jpeg"])
    func reopenReindexesEveryImageExtensionTheLoaderWrites(ext: String) async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a", key: "K"), fileExtension: ext)
        try FileManager.default.removeItem(at: dir.appending(path: "index.json"))

        let reopened = ImageCache(directory: dir, limitBytes: 1_000_000)
        #expect(await reopened.randomItem(sourceKey: "K", excluding: [])?.fileURL.pathExtension == ext)
    }

    @Test func missingImageFileDropsEntry() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        let a = try await cache.store(blob(100), metadata: metadata("a"))
        _ = try await cache.store(blob(100), metadata: metadata("b"))
        try FileManager.default.removeItem(at: a.fileURL)

        #expect(await cache.randomItem(sourceKey: "A", excluding: ["b"]) == nil)
        #expect(await cache.item(id: "a") == nil)
        #expect(await cache.count == 1)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "photos/a.json").path))
        #expect(await cache.item(id: "b") != nil)
    }

    @Test func attachedMapIsEvictedWithPhoto() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a"))
        let before = await cache.usageBytes
        let mapURL = try await cache.attach(assetID: "a", file: "map.png", data: blob(500))
        #expect(try Data(contentsOf: mapURL) == blob(500))
        #expect(await cache.usageBytes == before + 500)

        await cache.setLimit(0)
        #expect(!FileManager.default.fileExists(atPath: mapURL.path))
        #expect(await cache.usageBytes == 0)
    }

    @Test func attachmentURLFindsOnlyStoredAttachments() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(100), metadata: metadata("a"))
        #expect(await cache.attachmentURL(assetID: "a", file: "map-local.png") == nil)
        #expect(await cache.attachmentURL(assetID: "missing", file: "map-local.png") == nil)

        let stored = try await cache.attach(assetID: "a", file: "map-local.png", data: blob(50))
        #expect(await cache.attachmentURL(assetID: "a", file: "map-local.png") == stored)
        #expect(await cache.attachmentURL(assetID: "a", file: "map-world.png") == nil)

        // A file deleted behind the cache's back is not reported.
        try FileManager.default.removeItem(at: stored)
        #expect(await cache.attachmentURL(assetID: "a", file: "map-local.png") == nil)
    }

    @Test func attachToUnknownAssetThrows() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        await #expect(throws: (any Error).self) {
            _ = try await cache.attach(assetID: "nope", file: "map.png", data: blob(5))
        }
    }

    @Test func storingSameIDReplacesWithoutDoubleCounting() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        let once = await cache.usageBytes
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        #expect(await cache.usageBytes == once)
        #expect(await cache.count == 1)
    }

    /// The prefetcher and a screen can load the same photo at once; the second store must not leave a moment
    /// in which the image a screen is about to decode is missing.
    /// Options reads the usage from another process: it must not open the cache, which would sweep orphans.
    @Test func diskUsageReadsWithoutTouchingFiles() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ImageCache.diskUsage(directory: dir) == 0)
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        _ = try await cache.store(blob(1000), metadata: metadata("a"))
        try await cache.persist()
        let stray = dir.appending(path: "photos/stray.heic")
        try blob(500).write(to: stray)

        let usage = ImageCache.diskUsage(directory: dir)
        #expect(usage == (await cache.usageBytes) + 500)
        #expect(FileManager.default.fileExists(atPath: stray.path), "nothing is swept")
    }

    /// Photos cached under an earlier source key (another account, or the key format before the server and
    /// account were part of it) are no longer played, but still take part in LRU eviction.
    @Test func photosOfAnOldSourceKeyAreStillEvicted() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let probe = ImageCache(directory: makeTempDir(), limitBytes: .max)
        _ = try await probe.store(blob(1000), metadata: metadata("x", key: "albums=;fav=0"))
        let entrySize = await probe.usageBytes

        // Room for two entries (the longer key makes the new ones slightly bigger), not three.
        let cache = ImageCache(directory: dir, limitBytes: entrySize * 2 + 200)
        _ = try await cache.store(blob(1000), metadata: metadata("old", key: "albums=;fav=0"))
        _ = try await cache.store(blob(1000), metadata: metadata("new1", key: "server=a:443;account=1;albums=;fav=0"))
        _ = try await cache.store(blob(1000), metadata: metadata("new2", key: "server=a:443;account=1;albums=;fav=0"))

        #expect(await !cache.contains(id: "old"))
        #expect(await cache.count == 2)
        #expect(await cache.randomItem(sourceKey: "server=a:443;account=1;albums=;fav=0", excluding: []) != nil)
    }

    @Test func restoringSamePhotoNeverRemovesItsImageFile() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 100_000_000)
        let item = try await cache.store(blob(200_000), metadata: metadata("a"), fileExtension: "jpg")
        let path = item.fileURL.path

        let watcher = Task.detached {
            var missing = 0
            while !Task.isCancelled {
                if !FileManager.default.fileExists(atPath: path) { missing += 1 }
            }
            return missing
        }
        for _ in 0..<200 {
            _ = try await cache.store(blob(200_000), metadata: metadata("a"), fileExtension: "jpg")
        }
        watcher.cancel()
        #expect(await watcher.value == 0)
        #expect(await cache.count == 1)
    }

    @Test func restoringWithAnotherFormatDropsTheOldImageAndAttachments() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, limitBytes: 1_000_000)
        let old = try await cache.store(blob(100), metadata: metadata("a"), fileExtension: "jpg")
        let map = try await cache.attach(assetID: "a", file: "map.png", data: blob(10))
        let new = try await cache.store(blob(100), metadata: metadata("a"), fileExtension: "heic")

        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: map.path))
        #expect(FileManager.default.fileExists(atPath: new.fileURL.path))
        #expect(await cache.usageBytes == Int64(100 + (try Data(contentsOf: dir.appending(path: "photos/a.json")).count)))
    }
}

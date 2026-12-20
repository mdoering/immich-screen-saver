import Foundation

/// A size-limited, least-recently-used cache of downscaled photos on disk.
///
/// Layout: `<dir>/photos/<id>.<ext>` (image), `<dir>/photos/<id>.json` (metadata),
/// `<dir>/photos/<id>.<name>` (attachments such as map images) and `<dir>/index.json`
/// with last-used stamps and sizes. The index is rewritten at most every 5 seconds
/// while storing or touching items, and always on `persist()`.
public actor ImageCache {
    private struct Entry: Codable {
        var sourceKey: String
        var lastUsed: Double
        var size: Int64
        var fileExtension: String
        var attachments: [String]
    }

    private struct Index: Codable {
        var entries: [String: Entry]
    }

    private static let indexWriteInterval: TimeInterval = 5

    private let directory: URL
    private let photosDirectory: URL
    private let indexURL: URL
    private var limitBytes: Int64
    private var entries: [String: Entry] = [:]
    private var total: Int64 = 0
    private var lastStamp: Double = 0
    private var indexDirty = false
    private var lastIndexWrite: Date?

    public init(directory: URL, limitBytes: Int64) {
        self.directory = directory
        self.photosDirectory = directory.appending(path: "photos", directoryHint: .isDirectory)
        self.indexURL = directory.appending(path: "index.json")
        self.limitBytes = limitBytes
        if let data = try? Data(contentsOf: indexURL),
            let index = try? JSONDecoder().decode(Index.self, from: data)
        {
            let fileManager = FileManager.default
            for (id, entry) in index.entries {
                let image = photosDirectory.appending(path: "\(id).\(entry.fileExtension)")
                guard fileManager.fileExists(atPath: image.path) else { continue }
                entries[id] = entry
                total += entry.size
                lastStamp = max(lastStamp, entry.lastUsed)
            }
        }
    }

    public var usageBytes: Int64 { total }
    public var count: Int { entries.count }

    /// Stores a downscaled image with its metadata, then evicts least recently used
    /// photos until the cache fits its limit (never the one just stored).
    public func store(_ data: Data, metadata: PhotoMetadata, fileExtension: String = "heic") throws -> PhotoItem {
        let id = metadata.id
        try Self.validate(id)
        let metadataData = try JSONEncoder().encode(metadata)
        try FileManager.default.createDirectory(at: photosDirectory, withIntermediateDirectories: true)

        if entries[id] != nil { remove(id) }
        let imageURL = photosDirectory.appending(path: "\(id).\(fileExtension)")
        try data.write(to: imageURL, options: .atomic)
        try metadataData.write(to: photosDirectory.appending(path: "\(id).json"), options: .atomic)

        entries[id] = Entry(
            sourceKey: metadata.sourceKey, lastUsed: nextStamp(),
            size: Int64(data.count + metadataData.count), fileExtension: fileExtension, attachments: [])
        total += Int64(data.count + metadataData.count)
        evict(protecting: id)
        markDirty()
        return PhotoItem(metadata: metadata, fileURL: imageURL)
    }

    /// The cached photo for `id`, marked as just used.
    public func item(id: String) -> PhotoItem? {
        guard let item = loadItem(id: id) else { return nil }
        touch(id)
        return item
    }

    /// A random cached photo for `sourceKey` that is not in `excluding`, marked as just used.
    public func randomItem(sourceKey: String, excluding: Set<String>) -> PhotoItem? {
        let candidates = entries.filter { $0.value.sourceKey == sourceKey && !excluding.contains($0.key) }
        for id in candidates.keys.shuffled() {
            if let item = loadItem(id: id) {
                touch(id)
                return item
            }
        }
        return nil
    }

    public func setLimit(_ bytes: Int64) {
        limitBytes = bytes
        evict(protecting: nil)
        markDirty()
    }

    /// Deletes every cached photo and the index.
    public func clear() throws {
        entries.removeAll()
        total = 0
        indexDirty = false
        lastIndexWrite = nil
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: photosDirectory.path) { try fileManager.removeItem(at: photosDirectory) }
        if fileManager.fileExists(atPath: indexURL.path) { try fileManager.removeItem(at: indexURL) }
    }

    /// Stores `data` beside the photo `assetID` as `<id>.<name>`; it is evicted with the photo.
    public func attach(assetID: String, file name: String, data: Data) throws -> URL {
        guard var entry = entries[assetID] else { throw CocoaError(.fileNoSuchFile) }
        try Self.validate(name)
        let url = photosDirectory.appending(path: "\(assetID).\(name)")
        try data.write(to: url, options: .atomic)
        if entry.attachments.contains(name) {
            // Replacing: the old size is unknown here, so recompute from disk below.
            total -= entry.size
            entry.size = Self.fileSizes(of: files(for: assetID, entry: entry))
            total += entry.size
        } else {
            entry.attachments.append(name)
            entry.size += Int64(data.count)
            total += Int64(data.count)
        }
        entries[assetID] = entry
        evict(protecting: assetID)
        markDirty()
        return url
    }

    /// Writes the index now, whatever the throttle says.
    public func persist() throws {
        try writeIndex()
    }

    // MARK: Internals

    private static func validate(_ component: String) throws {
        guard !component.isEmpty, !component.contains("/"), component != ".", component != ".." else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    private static func fileSizes(of urls: [URL]) -> Int64 {
        urls.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }
    }

    private func files(for id: String, entry: Entry) -> [URL] {
        var urls = [
            photosDirectory.appending(path: "\(id).\(entry.fileExtension)"),
            photosDirectory.appending(path: "\(id).json"),
        ]
        urls += entry.attachments.map { photosDirectory.appending(path: "\(id).\($0)") }
        return urls
    }

    private func loadItem(id: String) -> PhotoItem? {
        guard let entry = entries[id],
            let data = try? Data(contentsOf: photosDirectory.appending(path: "\(id).json")),
            let metadata = try? JSONDecoder().decode(PhotoMetadata.self, from: data)
        else { return nil }
        return PhotoItem(
            metadata: metadata, fileURL: photosDirectory.appending(path: "\(id).\(entry.fileExtension)"))
    }

    /// A strictly increasing last-used stamp, so quick successive calls still order correctly.
    private func nextStamp() -> Double {
        lastStamp = max(Date().timeIntervalSince1970, lastStamp + 0.000_001)
        return lastStamp
    }

    private func touch(_ id: String) {
        entries[id]?.lastUsed = nextStamp()
        markDirty()
    }

    private func remove(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        total -= entry.size
        for url in files(for: id, entry: entry) { try? FileManager.default.removeItem(at: url) }
    }

    private func evict(protecting protected: String?) {
        guard total > limitBytes else { return }
        let oldestFirst = entries.filter { $0.key != protected }.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (id, _) in oldestFirst {
            if total <= limitBytes { break }
            remove(id)
        }
    }

    private func markDirty() {
        indexDirty = true
        if lastIndexWrite.map({ Date().timeIntervalSince($0) >= Self.indexWriteInterval }) ?? true {
            try? writeIndex()
        }
    }

    private func writeIndex() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(Index(entries: entries)).write(to: indexURL, options: .atomic)
        indexDirty = false
        lastIndexWrite = Date()
    }
}

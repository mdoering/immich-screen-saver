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
    /// The size limit; the least recently used photos are evicted beyond it.
    public private(set) var limitBytes: Int64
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
        var entries: [String: Entry] = [:]
        var total: Int64 = 0
        var lastStamp: Double = 0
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
        Self.reclaimOrphans(in: photosDirectory, entries: &entries, total: &total)
        self.entries = entries
        self.total = total
        self.lastStamp = lastStamp
    }

    public var usageBytes: Int64 { total }

    /// Bytes of photos, metadata and attachments on disk under `directory`, read without opening the cache:
    /// nothing is swept or rewritten, so another process (the Options sheet) can ask while the saver runs.
    public nonisolated static func diskUsage(directory: URL) -> Int64 {
        let photos = directory.appending(path: "photos", directoryHint: .isDirectory)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: photos.path) else { return 0 }
        return fileSizes(of: names.map { photos.appending(path: $0) })
    }
    public var count: Int { entries.count }

    /// Stores a downscaled image with its metadata, then evicts least recently used
    /// photos until the cache fits its limit (never the one just stored).
    public func store(_ data: Data, metadata: PhotoMetadata, fileExtension: String = "heic") throws -> PhotoItem {
        let id = metadata.id
        try Self.validate(id)
        let metadataData = try JSONEncoder().encode(metadata)
        try FileManager.default.createDirectory(at: photosDirectory, withIntermediateDirectories: true)

        // Replacing a photo (the prefetcher and a screen loaded it at once) writes over the old files atomically
        // rather than deleting them first, so a screen decoding the image never finds it missing.
        let previous = entries.removeValue(forKey: id)
        if let previous { total -= previous.size }
        let imageURL = photosDirectory.appending(path: "\(id).\(fileExtension)")
        try data.write(to: imageURL, options: .atomic)
        try metadataData.write(to: photosDirectory.appending(path: "\(id).json"), options: .atomic)
        if let previous {
            var stale = previous.attachments.map { photosDirectory.appending(path: "\(id).\($0)") }
            if previous.fileExtension != fileExtension {
                stale.append(photosDirectory.appending(path: "\(id).\(previous.fileExtension)"))
            }
            for url in stale { try? FileManager.default.removeItem(at: url) }
        }

        entries[id] = Entry(
            sourceKey: metadata.sourceKey, lastUsed: nextStamp(),
            size: Int64(data.count + metadataData.count), fileExtension: fileExtension, attachments: [])
        total += Int64(data.count + metadataData.count)
        evict(protecting: id)
        markDirty()
        return PhotoItem(metadata: metadata, fileURL: imageURL)
    }

    /// Whether `id` is cached, without marking it as used.
    public func contains(id: String) -> Bool { entries[id] != nil }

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
            entry.size = Self.fileSizes(of: Self.files(for: assetID, entry: entry, in: photosDirectory))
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

    /// The file stored with `attach(assetID:file:data:)`, or nil when there is none (or it vanished).
    public func attachmentURL(assetID: String, file name: String) -> URL? {
        guard let entry = entries[assetID], entry.attachments.contains(name) else { return nil }
        let url = photosDirectory.appending(path: "\(assetID).\(name)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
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

    private static func files(for id: String, entry: Entry, in photosDirectory: URL) -> [URL] {
        var urls = [
            photosDirectory.appending(path: "\(id).\(entry.fileExtension)"),
            photosDirectory.appending(path: "\(id).json"),
        ]
        urls += entry.attachments.map { photosDirectory.appending(path: "\(id).\($0)") }
        return urls
    }

    /// The item for `id`, or nil. An entry whose image or metadata file has vanished is dropped.
    private func loadItem(id: String) -> PhotoItem? {
        guard let entry = entries[id] else { return nil }
        let imageURL = photosDirectory.appending(path: "\(id).\(entry.fileExtension)")
        guard FileManager.default.fileExists(atPath: imageURL.path),
            let data = try? Data(contentsOf: photosDirectory.appending(path: "\(id).json")),
            let metadata = try? JSONDecoder().decode(PhotoMetadata.self, from: data)
        else {
            remove(id)
            markDirty()
            return nil
        }
        return PhotoItem(metadata: metadata, fileURL: imageURL)
    }

    /// Deletes files in `photos/` that no index entry accounts for. A photo whose image and
    /// metadata JSON are both present but whose index entry is missing (a crash inside the
    /// index write throttle, or a lost index) is re-indexed as the least recently used item.
    private static func reclaimOrphans(in photosDirectory: URL, entries: inout [String: Entry], total: inout Int64) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: photosDirectory.path) else { return }
        var known = Set<String>()
        for (id, entry) in entries { known.formUnion(files(for: id, entry: entry, in: photosDirectory).map(\.lastPathComponent)) }

        var groups: [String: [String]] = [:]
        for name in names where !known.contains(name) {
            let id = String(name.prefix { $0 != "." })
            groups[id, default: []].append(name)
        }
        for (id, group) in groups {
            let json = "\(id).json"
            let images = group.filter { $0 != json && ["heic", "jpg", "jpeg"].contains(($0 as NSString).pathExtension) }
            if entries[id] == nil, group.contains(json), images.count == 1,
                let data = try? Data(contentsOf: photosDirectory.appending(path: json)),
                let metadata = try? JSONDecoder().decode(PhotoMetadata.self, from: data), metadata.id == id
            {
                let attachments = group.filter { $0 != json && $0 != images[0] }
                let urls = group.map { photosDirectory.appending(path: $0) }
                let size = fileSizes(of: urls)
                entries[id] = Entry(
                    sourceKey: metadata.sourceKey, lastUsed: 0, size: size,
                    fileExtension: (images[0] as NSString).pathExtension,
                    attachments: attachments.map { String($0.dropFirst(id.count + 1)) })
                total += size
            } else {
                for name in group { try? fileManager.removeItem(at: photosDirectory.appending(path: name)) }
            }
        }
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
        for url in Self.files(for: id, entry: entry, in: photosDirectory) { try? FileManager.default.removeItem(at: url) }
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

import Foundation

/// Remembers which photo ids were already shown, across sessions, so the
/// shared queue can avoid repeats. Persisted as JSON `{ "sourceKey", "ids" }`
/// with ids in insertion order.
public actor ShownHistory {
    private struct Stored: Codable {
        var sourceKey: String?
        var ids: [String]
    }

    private let fileURL: URL
    private var orderedIDs: [String] = []
    private var idSet: Set<String> = []
    public private(set) var sourceKey: String?

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
            let stored = try? JSONDecoder().decode(Stored.self, from: data)
        {
            var seen = Set<String>()
            orderedIDs = stored.ids.filter { seen.insert($0).inserted }
            idSet = seen
            sourceKey = stored.sourceKey
        }
    }

    public var count: Int { orderedIDs.count }

    /// Every id shown since the last reset.
    public var ids: Set<String> { idSet }

    public func contains(_ id: String) -> Bool { idSet.contains(id) }

    public func record(_ id: String) {
        guard idSet.insert(id).inserted else { return }
        orderedIDs.append(id)
    }

    public func reset() {
        orderedIDs.removeAll()
        idSet.removeAll()
    }

    /// True once the known pool is (almost) exhausted, or when several
    /// consecutive batches contained only already-seen photos.
    public func shouldReset(poolSize: Int?, consecutiveFullySeenBatches: Int) -> Bool {
        if let poolSize, count >= max(1, Int(Double(poolSize) * 0.9)) { return true }
        return consecutiveFullySeenBatches >= 3
    }

    /// Switches to `sourceKey`, clearing the history if it differs from the stored key.
    public func adopt(sourceKey newKey: String) {
        guard sourceKey != newKey else { return }
        reset()
        sourceKey = newKey
    }

    public func persist() throws {
        let data = try JSONEncoder().encode(Stored(sourceKey: sourceKey, ids: orderedIDs))
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}

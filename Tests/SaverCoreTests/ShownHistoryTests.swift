import Foundation
import Testing
@testable import SaverCore

private func makeTempDir() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
}

@Suite struct ShownHistoryTests {
    @Test func recordsAndPersistsAcrossInstances() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "nested/history.json")

        let first = ShownHistory(fileURL: url)
        await first.adopt(sourceKey: "server|albums")
        await first.record("a")
        await first.record("b")
        await first.record("a")  // duplicate is a no-op
        #expect(await first.count == 2)
        try await first.persist()

        let second = ShownHistory(fileURL: url)
        #expect(await second.contains("a"))
        #expect(await second.contains("b"))
        #expect(await !second.contains("c"))
        #expect(await second.count == 2)
        #expect(await second.ids == ["a", "b"])
        #expect(await second.sourceKey == "server|albums")
    }

    @Test func resetsAtNinetyPercentOfKnownPool() async {
        let history = ShownHistory(fileURL: makeTempDir().appending(path: "h.json"))
        for i in 0..<8 { await history.record("id\(i)") }
        #expect(await !history.shouldReset(poolSize: 10, consecutiveFullySeenBatches: 0))
        await history.record("id8")
        #expect(await history.shouldReset(poolSize: 10, consecutiveFullySeenBatches: 0))
    }

    @Test func resetsAfterThreeFullySeenBatchesWhenPoolUnknown() async {
        let history = ShownHistory(fileURL: makeTempDir().appending(path: "h.json"))
        await history.record("x")
        #expect(await !history.shouldReset(poolSize: nil, consecutiveFullySeenBatches: 2))
        #expect(await history.shouldReset(poolSize: nil, consecutiveFullySeenBatches: 3))
    }

    @Test func adoptingNewSourceKeyClears() async {
        let history = ShownHistory(fileURL: makeTempDir().appending(path: "h.json"))
        await history.adopt(sourceKey: "one")
        await history.record("a")
        await history.adopt(sourceKey: "one")
        #expect(await history.count == 1)
        await history.adopt(sourceKey: "two")
        #expect(await history.count == 0)
        #expect(await !history.contains("a"))
        #expect(await history.sourceKey == "two")
    }

    @Test func missingOrCorruptFileStartsEmpty() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = ShownHistory(fileURL: dir.appending(path: "none.json"))
        #expect(await missing.count == 0)
        #expect(await missing.sourceKey == nil)

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let corrupt = dir.appending(path: "bad.json")
        try Data("not json {".utf8).write(to: corrupt)
        let history = ShownHistory(fileURL: corrupt)
        #expect(await history.count == 0)
        #expect(await history.sourceKey == nil)
    }
}

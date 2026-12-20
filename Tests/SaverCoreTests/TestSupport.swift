import CoreGraphics
import Foundation
import ImageIO
import ImmichKit
import Synchronization
import UniformTypeIdentifiers
@testable import SaverCore

/// An 8x8 JPEG generated in memory.
let tinyJPEG: Data = {
    let context = CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}()

/// A photo source over a fixed pool. Batches follow `script` call by call, then are seeded shuffles of the pool.
/// With `holdReconnect`, `reconnect()` suspends until `releaseReconnect()`.
final class FakeSource: PhotoSource {
    private struct State {
        var failing: Bool
        var failure: ImmichError = .unreachable(underlying: "test")
        var batchCalls = 0
        var reconnectCalls = 0
        var rng: SeededGenerator
        var holdReconnect = false
        var reconnectGate: CheckedContinuation<Void, Never>?
    }

    private let ids: [String]
    private let script: [[String]]
    private let reportedPoolSize: Int?
    private let state: Mutex<State>

    init(ids: [String], script: [[String]] = [], failing: Bool = false) {
        self.ids = ids
        self.script = script
        self.reportedPoolSize = ids.count
        self.state = Mutex(State(failing: failing, rng: SeededGenerator(seed: 1)))
    }

    var batchCalls: Int { state.withLock { $0.batchCalls } }
    var reconnectCalls: Int { state.withLock { $0.reconnectCalls } }
    func setFailing(_ failing: Bool, with error: ImmichError = .unreachable(underlying: "test")) {
        state.withLock { state in
            state.failing = failing
            state.failure = error
        }
    }
    func setHoldReconnect(_ hold: Bool) { state.withLock { $0.holdReconnect = hold } }
    var isReconnectWaiting: Bool { state.withLock { $0.reconnectGate != nil } }
    func releaseReconnect() {
        state.withLock { state in
            state.reconnectGate?.resume()
            state.reconnectGate = nil
        }
    }

    func randomBatch(size: Int) async throws -> [Asset] {
        try state.withLock { state in
            let call = state.batchCalls
            state.batchCalls += 1
            if state.failing { throw state.failure }
            let batch = call < script.count ? script[call] : Array(ids.shuffled(using: &state.rng).prefix(size))
            return batch.map { Asset(id: $0) }
        }
    }

    func poolSize() async throws -> Int? { reportedPoolSize }

    func reconnect() async throws {
        let hold = state.withLock { state in
            state.reconnectCalls += 1
            return state.holdReconnect
        }
        if hold {
            await withCheckedContinuation { gate in state.withLock { $0.reconnectGate = gate } }
        }
        try state.withLock { state in
            if state.failing { throw state.failure }
        }
    }
}

/// Polls `condition` every 5 ms until it holds or `timeout` passes.
func eventually(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}


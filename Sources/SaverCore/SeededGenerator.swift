import Synchronization

/// A small deterministic random number generator (SplitMix64), for reproducible tests.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A random number generator shared by copies of a value type, safe to use from any task.
final class SharedRandom: Sendable {
    private let generator: Mutex<any RandomNumberGenerator & Sendable>

    init(_ generator: some RandomNumberGenerator & Sendable) {
        self.generator = Mutex(generator)
    }

    /// A uniformly random integer in `0..<upperBound`.
    func int(below upperBound: Int) -> Int {
        generator.withLock { generator in Int.random(in: 0..<upperBound, using: &generator) }
    }
}

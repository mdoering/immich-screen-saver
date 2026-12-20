/// Timing of one screen's slideshow. Displays start at a random offset so several screens do not change in step.
public struct SlideScheduler: Sendable {
    public let secondsPerPhoto: Double
    public let crossfade: Double
    public let initialOffsetRange: ClosedRange<Double>

    public init(secondsPerPhoto: Double, crossfade: Double, initialOffsetRange: ClosedRange<Double> = 0...3) {
        self.secondsPerPhoto = secondsPerPhoto
        self.crossfade = crossfade
        self.initialOffsetRange = initialOffsetRange
    }

    /// Delay before the first photo: a random value in the offset range.
    public func firstShowDelay(rng: inout some RandomNumberGenerator) -> Double {
        Double.random(in: initialOffsetRange, using: &rng)
    }

    /// Delay between two photos.
    public func nextShowDelay() -> Double {
        secondsPerPhoto
    }

    /// How long the Ken Burns move keeps going past the planned change, so a photo whose successor is late
    /// (a slow download) keeps moving instead of freezing until the successor has faded in.
    public static let lateHeadroom: Double = 3

    /// How long one photo's Ken Burns move lasts: it keeps moving while the next photo fades in over it, and
    /// for `lateHeadroom` more in case the next photo comes late.
    public var animationDuration: Double {
        secondsPerPhoto + crossfade + Self.lateHeadroom
    }
}

/// Timing of one screen's slideshow. Each screen's first photo stays a random extra while, so several screens do
/// not change in step.
public struct SlideScheduler: Sendable {
    public let secondsPerPhoto: Double
    public let crossfade: Double
    public let initialOffsetRange: ClosedRange<Double>

    public init(secondsPerPhoto: Double, crossfade: Double, initialOffsetRange: ClosedRange<Double> = 0...3) {
        self.secondsPerPhoto = secondsPerPhoto
        self.crossfade = crossfade
        self.initialOffsetRange = initialOffsetRange
    }

    /// How much longer than `secondsPerPhoto` the first photo stays: a random value in the offset range. The
    /// first photo itself goes up as soon as it is ready.
    public func firstPhotoExtraSeconds(rng: inout some RandomNumberGenerator) -> Double {
        Double.random(in: initialOffsetRange, using: &rng)
    }

    /// The timing of a photo that stays `extra` seconds longer than usual.
    public func extended(by extra: Double) -> SlideScheduler {
        SlideScheduler(secondsPerPhoto: secondsPerPhoto + extra, crossfade: crossfade, initialOffsetRange: initialOffsetRange)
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

/// Timing of one screen's slideshow. Several screens take turns: with `count` screens, screen `slot` changes
/// `slot / count` of an interval after the others' shared starting point, so changes are spread evenly instead of
/// happening together.
public struct SlideScheduler: Sendable {
    public let secondsPerPhoto: Double
    public let crossfade: Double

    /// A photo shown late (the first one, a slow download) still stays at least this share of an interval
    /// before its screen's next turn.
    public static let minimumStayFraction = 0.4

    public init(secondsPerPhoto: Double, crossfade: Double) {
        self.secondsPerPhoto = secondsPerPhoto
        self.crossfade = crossfade
    }

    /// The timing of a photo that stays `seconds` before the next one.
    public func staying(_ seconds: Double) -> SlideScheduler {
        SlideScheduler(secondsPerPhoto: seconds, crossfade: crossfade)
    }

    /// When the photo shown at `shownAt` gives way, in seconds since the shared starting point: the first of
    /// this screen's turns (`anchor + slot/count · interval + k · interval`) at least `minimumStayFraction` of an
    /// interval after `shownAt`. On time, that is exactly one interval later.
    public func nextChange(shownAt: Double, slot: Int, count: Int) -> Double {
        let interval = secondsPerPhoto
        let phase = count > 1 ? Double(min(max(slot, 0), count - 1)) / Double(count) * interval : 0
        let earliest = shownAt + Self.minimumStayFraction * interval
        // Small tolerance so a photo shown exactly on its turn gets the following turn, one interval later.
        let turns = ((earliest - phase) / interval - 1e-9).rounded(.up)
        return phase + max(turns, 0) * interval
    }

    /// Delay between two photos.
    public func nextShowDelay() -> Double {
        secondsPerPhoto
    }

    /// How long the Ken Burns move keeps going past the planned change, so a photo whose successor is late
    /// (a slow download) keeps moving instead of freezing until the successor has faded in.
    public static let lateHeadroom: Double = 3

    /// How long the planned Ken Burns path takes: the photo's time on screen plus the fade into the next one.
    public var plannedMoveDuration: Double {
        secondsPerPhoto + crossfade
    }

    /// How long one photo's Ken Burns move lasts: it keeps moving while the next photo fades in over it, and
    /// for `lateHeadroom` more in case the next photo comes late.
    public var animationDuration: Double {
        secondsPerPhoto + crossfade + Self.lateHeadroom
    }
}

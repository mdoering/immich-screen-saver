import Testing

import SaverCore

@testable import SaverUI

struct SlideSchedulerTests {
    @Test func firstPhotoExtraIsWithinOffsetRange() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5)
        var rng = SeededGenerator(seed: 42)
        let delays = (0..<1_000).map { _ in scheduler.firstPhotoExtraSeconds(rng: &rng) }
        #expect(delays.allSatisfy { (0...3).contains($0) })
        #expect(Set(delays).count > 1)
    }

    @Test func extendedTimingStaysLongerAndMovesLonger() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5).extended(by: 2)
        #expect(scheduler.nextShowDelay() == 12)
        #expect(scheduler.animationDuration == 13.5 + SlideScheduler.lateHeadroom)
    }

    @Test func nextDelayEqualsSecondsPerPhoto() {
        let scheduler = SlideScheduler(secondsPerPhoto: 12, crossfade: 1.5)
        #expect(scheduler.nextShowDelay() == 12)
    }

    @Test func animationOutlastsDisplayByCrossfadeAndHeadroom() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5)
        #expect(SlideScheduler.lateHeadroom >= 2, "covers a successor a couple of seconds late")
        #expect(scheduler.animationDuration == 11.5 + SlideScheduler.lateHeadroom)
        #expect(scheduler.animationDuration > scheduler.nextShowDelay() + scheduler.crossfade)
    }
}

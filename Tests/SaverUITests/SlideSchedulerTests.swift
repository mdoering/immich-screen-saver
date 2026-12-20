import Testing

import SaverCore

@testable import SaverUI

struct SlideSchedulerTests {
    @Test func stayingTimingSetsTheStayAndTheMove() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5).staying(12)
        #expect(scheduler.nextShowDelay() == 12)
        #expect(scheduler.animationDuration == 13.5 + SlideScheduler.lateHeadroom)
    }

    @Test func aPhotoShownOnItsTurnStaysOneInterval() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5)
        #expect(scheduler.nextChange(shownAt: 0, slot: 0, count: 1) == 10)
        #expect(scheduler.nextChange(shownAt: 20, slot: 0, count: 2) == 30)
        #expect(scheduler.nextChange(shownAt: 15, slot: 1, count: 2) == 25)
    }

    @Test func screensTakeEvenlySpacedTurns() {
        let scheduler = SlideScheduler(secondsPerPhoto: 12, crossfade: 1.5)
        // Three screens starting together then change 4 s apart (at 8, 12, 16, 20, 24, 28, ...). The second
        // screen's turn at 4 s is too soon after its first photo (at least 4.8 s), so it takes the one at 16 s.
        let turns = (0..<3).map { scheduler.nextChange(shownAt: 0, slot: $0, count: 3) }
        #expect(turns == [12, 16, 8])
        #expect(scheduler.nextChange(shownAt: 16, slot: 1, count: 3) == 28)
    }

    @Test func aLatePhotoStillStaysAWhileBeforeTheNextTurn() {
        let scheduler = SlideScheduler(secondsPerPhoto: 10, crossfade: 1.5)
        // Second of two screens; its turn at 5 s is too soon after a photo shown at 2 s, so it waits for 15 s.
        #expect(scheduler.nextChange(shownAt: 2, slot: 1, count: 2) == 15)
        // Shown just after its turn (a slow download): the next turn, at least 4 s away.
        #expect(scheduler.nextChange(shownAt: 25.5, slot: 1, count: 2) == 35)
        #expect(scheduler.nextChange(shownAt: 0.5, slot: 1, count: 2) == 5)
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

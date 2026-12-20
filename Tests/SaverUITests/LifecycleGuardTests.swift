import AppKit
import Foundation
import Testing

@testable import SaverUI

@MainActor
private final class Counter {
    var value = 0
}

@MainActor
struct LifecycleGuardTests {
    private let center = NotificationCenter()
    private let workspaceCenter = NotificationCenter()

    private func makeGuard(isPreview: Bool = false, counter: Counter) -> LifecycleGuard {
        LifecycleGuard(center: center, workspaceCenter: workspaceCenter, isPreview: isPreview) { counter.value += 1 }
    }

    @Test func willStopNotificationTriggersOnStop() {
        let counter = Counter()
        let lifecycle = makeGuard(counter: counter)
        center.post(name: LifecycleGuard.willStopNotification, object: nil)
        #expect(counter.value == 1)
        withExtendedLifetime(lifecycle) {}
    }

    @Test func sleepAndDisplaySleepTriggerOnStop() {
        let counter = Counter()
        let lifecycle = makeGuard(counter: counter)
        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(counter.value == 2)
        withExtendedLifetime(lifecycle) {}
    }

    @Test func otherNotificationsAndCentresAreIgnored() {
        let counter = Counter()
        let lifecycle = makeGuard(counter: counter)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.post(name: LifecycleGuard.willStopNotification, object: nil)
        center.post(name: Notification.Name("com.apple.screensaver.didstart"), object: nil)
        #expect(counter.value == 0)
        withExtendedLifetime(lifecycle) {}
    }

    @Test func stopsObservingWhenReleased() {
        let counter = Counter()
        var lifecycle: LifecycleGuard? = makeGuard(counter: counter)
        withExtendedLifetime(lifecycle) {}
        lifecycle = nil
        center.post(name: LifecycleGuard.willStopNotification, object: nil)
        #expect(counter.value == 0)
    }

    @Test func exitWorkaroundIsOffByDefault() async {
        #expect(LifecycleGuard.exitAfterWillStop == false)
        let counter = Counter()
        let lifecycle = makeGuard(counter: counter)
        var exited = false
        lifecycle.exitDelay = .milliseconds(20)
        lifecycle.exitAction = { exited = true }
        center.post(name: LifecycleGuard.willStopNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!exited)
        #expect(counter.value == 1)
    }

    @Test func exitWorkaroundExitsAfterWillStopWhenEnabled() async {
        let counter = Counter()
        let lifecycle = makeGuard(counter: counter)
        var exited = false
        lifecycle.exitAfterWillStop = true
        lifecycle.exitDelay = .milliseconds(20)
        lifecycle.exitAction = { exited = true }
        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!exited, "only willstop schedules the exit")

        center.post(name: LifecycleGuard.willStopNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while !exited, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(exited)
    }

    @Test func exitWorkaroundNeverExitsThePreview() async {
        let counter = Counter()
        let lifecycle = makeGuard(isPreview: true, counter: counter)
        var exited = false
        lifecycle.exitAfterWillStop = true
        lifecycle.exitDelay = .milliseconds(20)
        lifecycle.exitAction = { exited = true }
        center.post(name: LifecycleGuard.willStopNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!exited)
        #expect(counter.value == 1)
    }
}

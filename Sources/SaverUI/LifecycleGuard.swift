import AppKit
import Foundation

/// Stops the slideshow when the system says the screen saver is over: `com.apple.screensaver.willstop`,
/// the Mac going to sleep, or the displays going to sleep. Observing stops when the guard is released.
///
/// The screen saver host keeps stale saver instances alive after the saver stops (docs/host-findings.md).
/// With `exitAfterWillStop` true, a non-preview guard ends the process `exitDelay` after willstop. The saver
/// bundle turns it on; it is off by default so DevHost and tests never exit.
@MainActor
public final class LifecycleGuard {
    public static let willStopNotification = Notification.Name("com.apple.screensaver.willstop")
    /// Ends a non-preview host process shortly after willstop. Read when a guard is created.
    public static var exitAfterWillStop = false

    /// Whether this guard applies the exit workaround; starts as `exitAfterWillStop`.
    var exitAfterWillStop: Bool
    /// How long after willstop the process ends, when the workaround is on.
    var exitDelay: Duration = .seconds(3)
    /// Replaceable so tests can observe the exit.
    var exitAction: @MainActor () -> Void = { exit(0) }

    private let isPreview: Bool
    private let onStop: @MainActor () -> Void
    private var observations: [(NotificationCenter, any NSObjectProtocol)] = []
    private var exitTask: Task<Void, Never>?

    /// - Parameters:
    ///   - center: where willstop arrives; a plain `NotificationCenter` in tests.
    ///   - workspaceCenter: where sleep notifications arrive.
    ///   - isPreview: a preview never applies the exit workaround.
    public init(
        center: NotificationCenter = DistributedNotificationCenter.default(),
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        isPreview: Bool = false,
        onStop: @escaping @MainActor () -> Void
    ) {
        self.isPreview = isPreview
        self.onStop = onStop
        self.exitAfterWillStop = Self.exitAfterWillStop
        observe(Self.willStopNotification, on: center)
        observe(NSWorkspace.willSleepNotification, on: workspaceCenter)
        observe(NSWorkspace.screensDidSleepNotification, on: workspaceCenter)
    }

    isolated deinit {
        exitTask?.cancel()
        for (center, token) in observations { center.removeObserver(token) }
    }

    /// Calls off an exit scheduled by willstop, for when the saver starts again before it happens.
    public func cancelPendingExit() {
        exitTask?.cancel()
        exitTask = nil
    }

    private func observe(_ name: Notification.Name, on center: NotificationCenter) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            // Posted on the main thread in practice; hop there if not.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handle(name) }
            } else {
                Task { @MainActor in self?.handle(name) }
            }
        }
        observations.append((center, token))
    }

    private func handle(_ name: Notification.Name) {
        onStop()
        guard name == Self.willStopNotification, exitAfterWillStop, !isPreview, exitTask == nil else { return }
        let delay = exitDelay
        exitTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.exitAction()
        }
    }
}

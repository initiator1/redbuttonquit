import AppKit
import ApplicationServices

// Seams that let `AccessibilityMonitor`'s wiring be tested without the Accessibility API: what it
// reports to the quit logic, how it lists an app's windows, and how it starts observing an app.
// Production conformances live here, except the AXObserver one, which needs the C callback in
// AccessibilityMonitor.swift. `AccessibilityMonitorWiringTests` replaces all three with fakes.

// MARK: - Handler

/// What the monitor reports to the quit logic. `WindowEventHandler` conforms.
protocol WindowEventHandling: AnyObject {
    func handleWindowsDiscovered(for app: QuitTargetApp, windowIDs: [AnyHashable])
    func handleWindowCreated(
        for app: QuitTargetApp,
        windowID: AnyHashable,
        kind: WindowInspector.WindowElementKind
    )
    func handleWindowDestroyed(for app: QuitTargetApp, windowID: AnyHashable)
    func forgetApp(processIdentifier: pid_t)
}

extension WindowEventHandler: WindowEventHandling {}

// MARK: - Window Enumeration

/// Lists an app's standard windows.
protocol WindowEnumerating {
    /// IDs of the app's standard windows that Accessibility lists right now, which is the
    /// current Space only. Nil when Accessibility could not answer.
    func standardWindowIDs(for app: QuitTargetApp) -> [AnyHashable]?
}

/// Production enumeration: `kAXWindowsAttribute`, each query bounded by
/// `WindowInspector.messagingTimeout`. Windows that did not answer in time are left out; a later
/// enumeration picks them up, and the tracked set never shrinks from enumeration.
struct AccessibilityWindowEnumerator: WindowEnumerating {
    func standardWindowIDs(for app: QuitTargetApp) -> [AnyHashable]? {
        WindowInspector.enumerateWindows(of: app)?.standardWindows.map { AnyHashable(AXWindowID($0)) }
    }
}

// MARK: - Observation

/// A running observation of one app.
protocol AppObservation: AnyObject {
    /// Stops delivering notifications. The monitor calls it on the main thread before it
    /// releases the observation's context, which the notifications carry unretained.
    func stop()
}

/// Starts observing one app's Accessibility notifications. Production: `AXObservationStarter`.
protocol AppObservationStarting {
    /// Delivers `notifications` of the app with `pid` to the monitor, carrying `context`.
    /// Returns nil when the observer could not be created.
    func startObservation(
        of pid: pid_t,
        notifications: [String],
        context: AccessibilityMonitor.ObserverContext
    ) -> AppObservation?
}

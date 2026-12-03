import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import RedButtonQuit

// How AccessibilityMonitor wires Accessibility and workspace events to the quit logic. The handler,
// window enumeration, observer creation and the workspace notification center are fakes, so no
// Accessibility call is made (KI-007), no AXObserver is created and no real app is touched.
// Workspace notifications are posted to a private NotificationCenter with fake apps as payload.

// MARK: - Fakes

/// Records what the monitor reports, and for which app instance.
final class FakeWindowEventHandler: WindowEventHandling {
    enum Call: Equatable {
        case discovered(pid_t, [AnyHashable])
        case created(pid_t, AnyHashable, WindowInspector.WindowElementKind)
        case destroyed(pid_t, AnyHashable)
        case forgot(pid_t)
    }

    private(set) var calls: [Call] = []
    /// The app each call carried; nil for `forgetApp`, which only gets a PID.
    private(set) var apps: [QuitTargetApp?] = []

    func handleWindowsDiscovered(for app: QuitTargetApp, windowIDs: [AnyHashable]) {
        record(.discovered(app.processIdentifier, windowIDs), app: app)
    }

    func handleWindowCreated(for app: QuitTargetApp, windowID: AnyHashable, kind: WindowInspector.WindowElementKind) {
        record(.created(app.processIdentifier, windowID, kind), app: app)
    }

    func handleWindowDestroyed(for app: QuitTargetApp, windowID: AnyHashable) {
        record(.destroyed(app.processIdentifier, windowID), app: app)
    }

    func forgetApp(processIdentifier: pid_t) {
        record(.forgot(processIdentifier), app: nil)
    }

    private func record(_ call: Call, app: QuitTargetApp?) {
        calls.append(call)
        apps.append(app)
    }
}

final class FakeWindowEnumerator: WindowEnumerating {
    /// What enumeration lists per PID. Missing PIDs list no windows.
    var windowIDs: [pid_t: [AnyHashable]] = [:]
    private(set) var enumeratedPIDs: [pid_t] = []

    func standardWindowIDs(for app: QuitTargetApp) -> [AnyHashable]? {
        enumeratedPIDs.append(app.processIdentifier)
        return windowIDs[app.processIdentifier] ?? []
    }
}

final class FakeObservationStarter: AppObservationStarting {
    final class Observation: AppObservation {
        let pid: pid_t
        let notifications: [String]
        let context: AccessibilityMonitor.ObserverContext
        private(set) var isStopped = false

        init(pid: pid_t, notifications: [String], context: AccessibilityMonitor.ObserverContext) {
            self.pid = pid
            self.notifications = notifications
            self.context = context
        }

        func stop() {
            isStopped = true
        }
    }

    /// PIDs for which creating the observer fails, as AXObserverCreate can.
    var failingPIDs: Set<pid_t> = []
    private(set) var observations: [Observation] = []

    func startObservation(
        of pid: pid_t,
        notifications: [String],
        context: AccessibilityMonitor.ObserverContext
    ) -> AppObservation? {
        guard !failingPIDs.contains(pid) else { return nil }
        let observation = Observation(pid: pid, notifications: notifications, context: context)
        observations.append(observation)
        return observation
    }
}

// MARK: - Tests

@Suite("AccessibilityMonitor wiring")
@MainActor
final class AccessibilityMonitorWiringTests {
    static let destroyed = kAXUIElementDestroyedNotification as String
    static let created = kAXWindowCreatedNotification as String
    static let focusedWindowChanged = kAXFocusedWindowChangedNotification as String

    let handler = FakeWindowEventHandler()
    let enumerator = FakeWindowEnumerator()
    let starter = FakeObservationStarter()
    /// Stands in for NSWorkspace's notification center.
    let workspaceCenter = NotificationCenter()
    let monitor: AccessibilityMonitor
    let app = FakeApp(processIdentifier: 4242)

    init() {
        monitor = AccessibilityMonitor(
            eventHandler: handler,
            windowEnumerator: enumerator,
            observationStarter: starter,
            notificationCenter: workspaceCenter
        )
    }

    // MARK: Helpers

    /// The context the monitor handed the observer of `pid` most recently.
    private func context(for pid: pid_t) throws -> AccessibilityMonitor.ObserverContext {
        try #require(starter.observations.last { $0.pid == pid }).context
    }

    /// What the C callback does on the main queue for one notification.
    private func deliver(
        _ notification: String,
        elementPID: pid_t?,
        from context: AccessibilityMonitor.ObserverContext,
        windowID: AnyHashable = "window",
        kind: WindowInspector.WindowElementKind = .standard
    ) {
        monitor.handleNotification(
            notification,
            elementPID: elementPID,
            from: context,
            windowID: windowID,
            kind: { kind }
        )
    }

    /// Posts a workspace notification from a main-queue block, as NSWorkspace does. The monitor
    /// observes on the main operation queue; posting from a Swift concurrency job instead would
    /// make the center wait for a main-queue operation the job itself blocks.
    private func postWorkspaceNotification(_ name: Notification.Name, for app: QuitTargetApp) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                self.workspaceCenter.post(
                    name: name,
                    object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: app]
                )
                continuation.resume()
            }
        }
        // Let anything the center enqueued on the main queue run before the test looks.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    // MARK: Observed notifications

    @Test func observedNotificationsAreDestroyedCreatedAndFocusedWindowChanged() {
        #expect(Set(AccessibilityMonitor.observedNotifications) == [
            Self.destroyed, Self.created, Self.focusedWindowChanged
        ])
    }

    @Test func observingAnAppRegistersEveryObservedNotification() throws {
        monitor.startObserving(app)

        let observation = try #require(starter.observations.first)
        #expect(observation.pid == app.processIdentifier)
        #expect(observation.notifications == AccessibilityMonitor.observedNotifications)
        #expect(observation.context.app === app)
    }

    // MARK: Discovery

    /// Only a known window's close can quit an app, so its windows are learned when it is
    /// first observed.
    @Test func observingAnAppDiscoversItsWindows() {
        enumerator.windowIDs[app.processIdentifier] = ["A", "B"]

        monitor.startObserving(app)

        #expect(handler.calls == [.discovered(app.processIdentifier, ["A", "B"])])
        #expect(handler.apps.first.flatMap { $0 } === app)
    }

    @Test func appWhoseObserverCannotBeCreatedIsNotObserved() {
        starter.failingPIDs = [app.processIdentifier]

        monitor.startObserving(app)

        #expect(enumerator.enumeratedPIDs.isEmpty)
        #expect(handler.calls.isEmpty)
    }

    @Test func observingAnAppTwiceKeepsTheFirstObserver() {
        monitor.startObserving(app)
        monitor.startObserving(app)

        #expect(starter.observations.count == 1)
    }

    /// Switching Spaces or windows moves focus; windows that were on another Space when the app
    /// was first enumerated become visible to enumeration then.
    @Test func focusedWindowChangeReEnumeratesTheApp() throws {
        enumerator.windowIDs[app.processIdentifier] = ["A"]
        monitor.startObserving(app)
        enumerator.windowIDs[app.processIdentifier] = ["A", "fullscreen"]

        deliver(Self.focusedWindowChanged, elementPID: app.processIdentifier, from: try context(for: app.processIdentifier))

        #expect(enumerator.enumeratedPIDs == [app.processIdentifier, app.processIdentifier])
        #expect(handler.calls.last == .discovered(app.processIdentifier, ["A", "fullscreen"]))
        #expect(handler.apps.last.flatMap { $0 } === app)
    }

    /// Activating an app shows its windows on the now-current Space to enumeration.
    @Test func activationReEnumeratesAnObservedApp() async throws {
        monitor.beginMonitoring(runningApplications: [])
        monitor.startObserving(app)
        enumerator.windowIDs[app.processIdentifier] = ["fullscreen"]

        // The notification carries its own app object; the handler still gets the observed one.
        let activated = FakeApp(processIdentifier: app.processIdentifier)
        await postWorkspaceNotification(NSWorkspace.didActivateApplicationNotification, for: activated)

        #expect(enumerator.enumeratedPIDs == [app.processIdentifier, app.processIdentifier])
        #expect(handler.calls.last == .discovered(app.processIdentifier, ["fullscreen"]))
        #expect(handler.apps.last.flatMap { $0 } === app)
    }

    /// Enumeration is a synchronous Accessibility round trip; unobserved apps never need one.
    @Test func activationOfAnUnobservedAppEnumeratesNothing() async {
        monitor.beginMonitoring(runningApplications: [])

        await postWorkspaceNotification(NSWorkspace.didActivateApplicationNotification, for: app)

        #expect(enumerator.enumeratedPIDs.isEmpty)
        #expect(handler.calls.isEmpty)
    }

    // MARK: Window events

    /// The handler gets the observed app instance itself, never one resolved from a PID (KI-009).
    @Test func destroyedWindowReachesTheHandlerWithTheObservedApp() throws {
        monitor.startObserving(app)

        deliver(Self.destroyed, elementPID: app.processIdentifier, from: try context(for: app.processIdentifier), windowID: "A")

        #expect(handler.calls.last == .destroyed(app.processIdentifier, "A"))
        #expect(handler.apps.last.flatMap { $0 } === app)
    }

    @Test(arguments: [
        WindowInspector.WindowElementKind.standard,
        .otherWindow,
        .nonWindow,
        .unknown
    ])
    func createdWindowReachesTheHandlerWithItsKind(kind: WindowInspector.WindowElementKind) throws {
        monitor.startObserving(app)

        deliver(Self.created, elementPID: app.processIdentifier, from: try context(for: app.processIdentifier), windowID: "B", kind: kind)

        #expect(handler.calls.last == .created(app.processIdentifier, "B", kind))
        #expect(handler.apps.last.flatMap { $0 } === app)
    }

    /// Bug 5: the Open and Save Panel Service's elements arrive at Brave's observer. They must
    /// not reach the handler, and the element is not even inspected.
    @Test func remoteHostedElementNeverReachesTheHandler() throws {
        monitor.startObserving(app)
        let callsAfterDiscovery = handler.calls
        var inspected = false

        for notification in [Self.destroyed, Self.created, Self.focusedWindowChanged] {
            monitor.handleNotification(
                notification,
                elementPID: 5151,
                from: try context(for: app.processIdentifier),
                windowID: { inspected = true; return "panel" }(),
                kind: { inspected = true; return .standard }
            )
        }

        #expect(handler.calls == callsAfterDiscovery)
        #expect(enumerator.enumeratedPIDs == [app.processIdentifier], "No re-enumeration either")
        #expect(!inspected)
    }

    @Test func notificationWhosePIDCouldNotBeReadIsDropped() throws {
        monitor.startObserving(app)
        let callsAfterDiscovery = handler.calls

        deliver(Self.destroyed, elementPID: nil, from: try context(for: app.processIdentifier))

        #expect(handler.calls == callsAfterDiscovery)
    }

    /// Notifications can still be queued when an observer is removed. A relaunch can reuse the
    /// PID; the old observer's notifications must not be reported for the new app.
    @Test func notificationOfARemovedObserverIsDropped() throws {
        monitor.startObserving(app)
        let oldContext = try context(for: app.processIdentifier)
        monitor.stopObserving(processIdentifier: app.processIdentifier)

        deliver(Self.destroyed, elementPID: app.processIdentifier, from: oldContext, windowID: "A")
        #expect(handler.calls.last == .forgot(app.processIdentifier), "Removed: dropped")

        let relaunched = FakeApp(processIdentifier: app.processIdentifier)
        monitor.startObserving(relaunched)
        deliver(Self.destroyed, elementPID: app.processIdentifier, from: oldContext, windowID: "A")
        #expect(handler.calls.last == .discovered(app.processIdentifier, []), "Replaced: dropped")

        deliver(Self.destroyed, elementPID: app.processIdentifier, from: try context(for: app.processIdentifier), windowID: "A")
        #expect(handler.calls.last == .destroyed(app.processIdentifier, "A"))
        #expect(handler.apps.last.flatMap { $0 } === relaunched)
    }

    // MARK: Removing observers

    @Test func stoppingObservationStopsTheObserverAndForgetsTheApp() throws {
        monitor.startObserving(app)

        monitor.stopObserving(processIdentifier: app.processIdentifier)

        #expect(try #require(starter.observations.first).isStopped)
        #expect(handler.calls.last == .forgot(app.processIdentifier))
    }

    @Test func terminatedAppIsForgotten() async throws {
        monitor.beginMonitoring(runningApplications: [])
        monitor.startObserving(app)

        await postWorkspaceNotification(NSWorkspace.didTerminateApplicationNotification, for: app)

        #expect(try #require(starter.observations.first).isStopped)
        #expect(handler.calls.last == .forgot(app.processIdentifier))
    }

    @Test func stoppingMonitoringForgetsEveryAppAndIgnoresTheWorkspace() async throws {
        let other = FakeApp(processIdentifier: 5151)
        monitor.beginMonitoring(runningApplications: [])
        monitor.startObserving(app)
        monitor.startObserving(other)

        monitor.stopMonitoring()

        #expect(starter.observations.allSatisfy { $0.isStopped })
        #expect(Set(handler.calls.suffix(2)) == [.forgot(app.processIdentifier), .forgot(other.processIdentifier)])

        let callCount = handler.calls.count
        await postWorkspaceNotification(NSWorkspace.didActivateApplicationNotification, for: app)
        await postWorkspaceNotification(NSWorkspace.didTerminateApplicationNotification, for: other)
        #expect(handler.calls.count == callCount)
    }

    // MARK: Ownership

    /// The monitor owns each app's observer context (through its observer record) and hands it
    /// to Accessibility as an unretained pointer. The context must not own the monitor back.
    @Test func observerContextDoesNotKeepTheMonitorAlive() {
        var monitor: AccessibilityMonitor? = AccessibilityMonitor(
            eventHandler: handler,
            windowEnumerator: enumerator,
            observationStarter: starter,
            notificationCenter: workspaceCenter
        )
        let context = AccessibilityMonitor.ObserverContext(app: app, monitor: monitor)
        #expect(context.pid == app.processIdentifier)
        #expect(context.app === app)
        #expect(context.monitor === monitor)

        monitor = nil
        #expect(context.monitor == nil)
    }
}

extension FakeWindowEventHandler.Call: Hashable {}

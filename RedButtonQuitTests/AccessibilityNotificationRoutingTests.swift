import ApplicationServices
import Foundation
import Testing
@testable import RedButtonQuit

// Which Accessibility notifications reach the handler, and for which app (bug 5, KI-009). Routing
// is a pure function of the notification name, the element's PID and two observer contexts, so it
// is tested without any Accessibility call (KI-007). The constants below are plain strings.

@Suite("Accessibility notification routing")
struct AccessibilityNotificationRoutingTests {
    typealias Route = AccessibilityMonitor.NotificationRoute
    typealias ObserverContext = AccessibilityMonitor.ObserverContext

    static let destroyed = kAXUIElementDestroyedNotification as String
    static let created = kAXWindowCreatedNotification as String
    static let focusedWindowChanged = kAXFocusedWindowChangedNotification as String

    let observedApp = FakeApp(processIdentifier: 4242, bundleIdentifier: "com.brave.Browser", localizedName: "Brave Browser")

    // MARK: PID predicate

    @Test func notificationForAnElementOfTheObservedAppIsForwarded() {
        #expect(AccessibilityMonitor.shouldForwardNotification(elementPID: 4242, observedPID: 4242))
    }

    struct RemoteHostedElement: Sendable, CustomTestStringConvertible {
        let observedApp: String
        let observedPID: pid_t
        let host: String
        let elementPID: pid_t

        var testDescription: String { "\(host) inside \(observedApp)" }
    }

    static let remoteHostedElements = [
        RemoteHostedElement(
            observedApp: "Brave Browser", observedPID: 4242,
            host: "Open and Save Panel Service", elementPID: 5151
        ),
        RemoteHostedElement(
            observedApp: "System Settings", observedPID: 700,
            host: "Displays extension", elementPID: 701
        ),
        RemoteHostedElement(
            observedApp: "System Settings", observedPID: 700,
            host: "General extension", elementPID: 702
        )
    ]

    /// Bug 5: remote-hosted UI reports its host process's PID. Resolving that PID made the helper
    /// the app to quit: "Open and Save Panel Service (Brave Browser)", "Displays (System
    /// Settings)", "General (System Settings)".
    @Test(arguments: remoteHostedElements)
    func notificationForAnElementOfAnotherProcessIsIgnored(_ element: RemoteHostedElement) {
        #expect(!AccessibilityMonitor.shouldForwardNotification(
            elementPID: element.elementPID,
            observedPID: element.observedPID
        ))
    }

    /// `nil`: `AXUIElementGetPid` failed. 0 and -1 name no process.
    @Test(arguments: [nil, 0, -1] as [pid_t?])
    func notificationWithoutAValidElementPIDIsIgnored(elementPID: pid_t?) {
        #expect(!AccessibilityMonitor.shouldForwardNotification(elementPID: elementPID, observedPID: 4242))
    }

    /// An observer always watches a real process; equal invalid PIDs prove nothing.
    @Test(arguments: [0, -1] as [pid_t])
    func observerWithoutAValidPIDForwardsNothing(pid: pid_t) {
        #expect(!AccessibilityMonitor.shouldForwardNotification(elementPID: pid, observedPID: pid))
    }

    // MARK: Route

    /// Bug 5 end to end: the observer of Brave delivers an element of the Open and Save Panel
    /// Service. It must not reach the handler at all.
    @Test(arguments: remoteHostedElements)
    func remoteHostedElementIsDropped(_ element: RemoteHostedElement) {
        let app = FakeApp(processIdentifier: element.observedPID)
        let context = ObserverContext(app: app, monitor: nil)

        for notification in [Self.destroyed, Self.created, Self.focusedWindowChanged] {
            let route = AccessibilityMonitor.route(
                notification: notification,
                elementPID: element.elementPID,
                deliveredBy: context,
                registered: context
            )
            #expect(route.isDrop, "\(notification) of \(element.host)")
        }
    }

    @Test(arguments: [nil, 0, -1] as [pid_t?])
    func notificationWithoutAValidElementPIDIsDropped(elementPID: pid_t?) {
        let context = ObserverContext(app: observedApp, monitor: nil)

        let route = AccessibilityMonitor.route(
            notification: Self.destroyed,
            elementPID: elementPID,
            deliveredBy: context,
            registered: context
        )

        #expect(route.isDrop)
    }

    /// The handler gets the app the observer was created for, the identical instance. Nothing
    /// may look an app up by the element's PID (KI-009).
    @Test func matchingNotificationReachesTheHandlerWithTheObservedAppItself() throws {
        let context = ObserverContext(app: observedApp, monitor: nil)

        let route = AccessibilityMonitor.route(
            notification: Self.destroyed,
            elementPID: observedApp.processIdentifier,
            deliveredBy: context,
            registered: context
        )

        let delivered = try #require(route.delivery)
        #expect(delivered.app === observedApp)
        #expect(delivered.call == .windowDestroyed)
    }

    /// A notification can still be queued when its observer was removed (app terminated,
    /// monitoring stopped) or replaced (PID reused by a relaunch). Only the observer currently
    /// registered for the PID may report for it.
    @Test func notificationOfAStaleObserverIsDropped() {
        let oldContext = ObserverContext(app: observedApp, monitor: nil)
        let relaunched = FakeApp(processIdentifier: observedApp.processIdentifier)
        let currentContext = ObserverContext(app: relaunched, monitor: nil)

        for registered in [currentContext, nil] as [ObserverContext?] {
            let route = AccessibilityMonitor.route(
                notification: Self.destroyed,
                elementPID: observedApp.processIdentifier,
                deliveredBy: oldContext,
                registered: registered
            )
            #expect(route.isDrop, "registered: \(registered == nil ? "none" : "a newer observer")")
        }
    }

    struct NotificationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let call: Route.Call

        var testDescription: String { name }
    }

    @Test(arguments: [
        NotificationCase(name: destroyed, call: .windowDestroyed),
        NotificationCase(name: created, call: .windowCreated),
        NotificationCase(name: focusedWindowChanged, call: .focusedWindowChanged)
    ])
    func eachObservedNotificationMapsToItsHandlerCall(_ notification: NotificationCase) throws {
        let context = ObserverContext(app: observedApp, monitor: nil)

        let route = AccessibilityMonitor.route(
            notification: notification.name,
            elementPID: observedApp.processIdentifier,
            deliveredBy: context,
            registered: context
        )

        let delivered = try #require(route.delivery)
        #expect(delivered.call == notification.call)
        #expect(delivered.app === observedApp)
    }

    @Test func notificationTheMonitorDoesNotHandleIsDropped() {
        let context = ObserverContext(app: observedApp, monitor: nil)

        let route = AccessibilityMonitor.route(
            notification: kAXTitleChangedNotification as String,
            elementPID: observedApp.processIdentifier,
            deliveredBy: context,
            registered: context
        )

        #expect(route.isDrop)
    }
}

extension AccessibilityMonitor.NotificationRoute {
    var isDrop: Bool {
        if case .drop = self { return true }
        return false
    }

    var delivery: (call: Call, app: QuitTargetApp)? {
        if case .deliver(let call, let app) = self { return (call, app) }
        return nil
    }
}

import AppKit
import ApplicationServices
import XCTest
@testable import RedButtonQuit

final class AccessibilityMonitorTests: XCTestCase {

    func testObservationFilterAcceptsRegularApplicationBundle() {
        XCTAssertTrue(AccessibilityMonitor.isEligibleForObservation(
            activationPolicy: .regular,
            bundleURL: URL(fileURLWithPath: "/Applications/Example.app"),
            executableURL: URL(fileURLWithPath: "/Applications/Example.app/Contents/MacOS/Example"),
            packageType: "APPL"
        ))
    }

    func testObservationFilterRejectsNonRegularProcesses() {
        for policy in [NSApplication.ActivationPolicy.accessory, .prohibited] {
            XCTAssertFalse(AccessibilityMonitor.isEligibleForObservation(
                activationPolicy: policy,
                bundleURL: URL(fileURLWithPath: "/Applications/Example.app"),
                executableURL: URL(fileURLWithPath: "/Applications/Example.app/Contents/MacOS/Example"),
                packageType: "APPL"
            ))
        }
    }

    func testObservationFilterRejectsExtensionAndXPCBundleLocations() {
        let locations = [
            "/System/Library/ExtensionKit/Extensions/Settings.appex",
            "/Applications/Example.app/Contents/PlugIns/Widget.appex",
            "/System/Library/Frameworks/AppKit.framework/XPCServices/Panel.xpc"
        ]

        for path in locations {
            XCTAssertFalse(AccessibilityMonitor.isEligibleForObservation(
                activationPolicy: .regular,
                bundleURL: URL(fileURLWithPath: path),
                executableURL: URL(fileURLWithPath: path + "/Contents/MacOS/Helper"),
                packageType: "APPL"
            ), "Should reject helper bundle at \(path)")
        }
    }

    func testObservationFilterRejectsNonApplicationPackageAndFrameworkExecutable() {
        XCTAssertFalse(AccessibilityMonitor.isEligibleForObservation(
            activationPolicy: .regular,
            bundleURL: URL(fileURLWithPath: "/Applications/Example.app"),
            executableURL: URL(fileURLWithPath: "/Applications/Example.app/Contents/MacOS/Example"),
            packageType: "XPC!"
        ))
        XCTAssertFalse(AccessibilityMonitor.isEligibleForObservation(
            activationPolicy: .regular,
            bundleURL: URL(fileURLWithPath: "/Applications/Example.app"),
            executableURL: URL(fileURLWithPath: "/System/Library/Frameworks/WebKit.framework/XPCServices/WebContent.xpc/Contents/MacOS/WebContent"),
            packageType: "APPL"
        ))
        XCTAssertFalse(AccessibilityMonitor.isEligibleForObservation(
            activationPolicy: .regular,
            bundleURL: nil,
            executableURL: nil,
            packageType: nil
        ))
    }

    // MARK: - Permission Check Tests

    func testTestHostStaysOutOfAccessibilityByDefault() throws {
        try XCTSkipIf(AccessibilityMonitor.liveAccessibilityTestsEnabled, "Live Accessibility run")
        XCTAssertTrue(AccessibilityMonitor.isHostedByXcode)
        XCTAssertFalse(AccessibilityMonitor.isAccessibilityEnabled())
    }

    // MARK: - Window Type Detection Tests
    // Note: These tests require running apps and accessibility permission

    func testGetWindowCountForFinderReturnsNonNegative() throws {
        try XCTSkipUnless(
            AccessibilityMonitor.liveAccessibilityTestsEnabled,
            "Set TEST_RUNNER_RBQ_LIVE_AX_TESTS=1 to run against real Accessibility"
        )
        guard AccessibilityMonitor.isAccessibilityEnabled() else {
            throw XCTSkip("Accessibility permission not granted")
        }

        guard let finder = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.finder"
        ).first else {
            XCTFail("Finder should be running")
            return
        }

        // Create a temporary monitor for testing
        let handler = WindowEventHandler(terminationService: AppTerminationService())
        let monitor = AccessibilityMonitor(eventHandler: handler)

        let windowCount = monitor.getWindowCount(for: finder)

        XCTAssertGreaterThanOrEqual(
            windowCount,
            0,
            "Window count should be non-negative"
        )
    }

    /// KI-008 rests on assumptions no unit test can check: one window's Accessibility identity
    /// (`CFEqual`) is the same across element references, including the element its destroyed
    /// notification carries, and the liveness probe reports a closed window as gone. This checks
    /// both on a window this test process owns; no other app is touched. Opt in like the Finder
    /// test above (KI-007). Accessibility calls into the own process run on a background queue
    /// while the main thread keeps its run loop turning: the main thread is the one that answers.
    func testLiveOwnWindowKeepsItsIdentityAndIsGoneAfterClose() throws {
        try XCTSkipUnless(
            AccessibilityMonitor.liveAccessibilityTestsEnabled,
            "Set TEST_RUNNER_RBQ_LIVE_AX_TESTS=1 to run against real Accessibility"
        )
        guard AccessibilityMonitor.isAccessibilityEnabled() else {
            throw XCTSkip("Accessibility permission not granted")
        }

        let ownApp = NSRunningApplication.current
        let title = "RedButtonQuit live AX test \(UUID().uuidString)"
        var window: NSWindow? = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 320, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window?.isReleasedWhenClosed = false
        window?.animationBehavior = .none
        window?.title = title
        window?.orderFrontRegardless()
        weak var closedWindow: NSWindow?
        closedWindow = window
        spinMainRunLoop(for: 0.5)

        // The production enumeration, twice: two element references for the same window.
        let findWindow = { () -> AXUIElement? in
            WindowInspector.enumerateWindows(of: ownApp)?.standardWindows.first {
                Self.title(of: $0) == title
            }
        }
        let element = try XCTUnwrap(
            offMainThread(findWindow) ?? nil,
            "The test window is not among the app's standard Accessibility windows"
        )
        let recreated = try XCTUnwrap(offMainThread(findWindow) ?? nil, "Second enumeration lost the window")
        XCTAssertEqual(AXWindowID(recreated), AXWindowID(element), "A re-created element must match via CFEqual")
        XCTAssertEqual(offMainThread { WindowInspector.isElementAlive(element) }, true, "Open window reads as alive")

        let recorder = DestroyedElementRecorder()
        let isObserving = offMainThread { recorder.startObserving(pid: ownApp.processIdentifier) }
        XCTAssertEqual(isObserving, true, "Could not observe this process's destroyed notifications")
        defer { _ = offMainThread { recorder.stop() } }

        // Close and release the window, as an app does.
        window?.close()
        window = nil
        let windowID = AXWindowID(element)
        spinMainRunLoop(for: 3) {
            closedWindow == nil && recorder.destroyedElements.contains { AXWindowID($0) == windowID }
        }

        XCTAssertNil(closedWindow, "The closed window was not released")
        XCTAssertTrue(
            recorder.destroyedElements.contains { AXWindowID($0) == windowID },
            "No destroyed notification carried an element CFEqual to the enumerated window " +
                "(\(recorder.destroyedElements.count) destroyed elements seen)"
        )
        XCTAssertEqual(offMainThread { WindowInspector.isElementAlive(element) }, false, "Closed window reads as gone")
    }

    // MARK: - Live test helpers

    private static func title(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    /// Turns the main run loop until `condition` holds or `seconds` passed.
    private func spinMainRunLoop(for seconds: TimeInterval, until condition: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    /// Runs `work` on a background queue while the main run loop keeps turning. Nil on timeout.
    private func offMainThread<T>(timeout: TimeInterval = 5, _ work: @escaping () -> T) -> T? {
        var result: T?
        var finished = false
        DispatchQueue.global(qos: .userInitiated).async {
            let value = work()
            DispatchQueue.main.async {
                result = value
                finished = true
            }
        }
        spinMainRunLoop(for: timeout) { finished }
        return result
    }

    /// A fullscreen or playback window can use a nonstandard AX subrole for a moment; the
    /// CoreGraphics count still sees it, so the snapshot cannot prove the app has no windows.
    func testOnScreenWindowWithoutStandardAXWindowPreventsProofOfNoWindows() {
        let snapshot = WindowInspector.AppWindowSnapshot(
            accessibilityStandardWindowCount: 0,
            onScreenWindowCount: 1
        )

        XCTAssertFalse(snapshot.canProveNoUserFacingWindows)
    }

    func testUnavailableWindowAPIStateCannotProveLastWindowClosed() {
        let snapshot = WindowInspector.AppWindowSnapshot(
            accessibilityStandardWindowCount: nil,
            onScreenWindowCount: 0
        )

        XCTAssertFalse(snapshot.canProveNoUserFacingWindows)
    }

    func testOnlyConfirmedZeroWindowCountsProveLastWindowClosed() {
        let snapshot = WindowInspector.AppWindowSnapshot(
            accessibilityStandardWindowCount: 0,
            onScreenWindowCount: 0
        )

        XCTAssertTrue(snapshot.canProveNoUserFacingWindows)
    }

    /// Only real windows can be replacement windows for a pending quit (WindowEventHandler).
    func testStandardAndOtherAXWindowsAreWindowsButOtherElementsAreNot() {
        XCTAssertTrue(WindowInspector.WindowElementKind.standard.isWindow)
        XCTAssertTrue(WindowInspector.WindowElementKind.otherWindow.isWindow)
        XCTAssertFalse(WindowInspector.WindowElementKind.nonWindow.isWindow)
        XCTAssertFalse(WindowInspector.WindowElementKind.unknown.isWindow)
    }

    func testCoreGraphicsLayerZeroWindowIsUserFacing() {
        let ownerPID = pid_t(4242)
        let window: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: ownerPID),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowIsOnscreen as String: NSNumber(value: true),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowBounds as String: [
                "Width": NSNumber(value: 1496),
                "Height": NSNumber(value: 967)
            ]
        ]

        XCTAssertTrue(
            WindowInspector.isUserFacingOnScreenWindow(window, ownerPID: ownerPID)
        )
    }

    func testCoreGraphicsOverlayIsNotUserFacing() {
        let ownerPID = pid_t(4242)
        let window: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: ownerPID),
            kCGWindowLayer as String: NSNumber(value: 8),
            kCGWindowIsOnscreen as String: NSNumber(value: true),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowBounds as String: [
                "Width": NSNumber(value: 483),
                "Height": NSNumber(value: 84)
            ]
        ]

        XCTAssertFalse(
            WindowInspector.isUserFacingOnScreenWindow(window, ownerPID: ownerPID)
        )
    }
}

/// Collects the elements of one process's destroyed notifications, delivered on the main run loop.
private final class DestroyedElementRecorder {
    private(set) var destroyedElements: [AXUIElement] = []
    private var observer: AXObserver?
    private var appElement: AXUIElement?

    /// Call off the main thread when observing the own process.
    func startObserving(pid: pid_t) -> Bool {
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            Unmanaged<DestroyedElementRecorder>.fromOpaque(refcon).takeUnretainedValue()
                .destroyedElements.append(element)
        }
        var created: AXObserver?
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return false }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(
            created,
            appElement,
            kAXUIElementDestroyedNotification as CFString,
            refcon
        ) == .success else { return false }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
        self.appElement = appElement
        return true
    }

    /// Call off the main thread when observing the own process.
    func stop() {
        guard let observer, let appElement else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        AXObserverRemoveNotification(observer, appElement, kAXUIElementDestroyedNotification as CFString)
        self.observer = nil
    }
}

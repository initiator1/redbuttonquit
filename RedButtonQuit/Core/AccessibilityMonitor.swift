import AppKit
import ApplicationServices
import Combine

/// Monitors window events across all applications using the Accessibility API
final class AccessibilityMonitor {
    // MARK: - Types

    /// The observation of one app.
    private struct AppObserver {
        /// Passed unretained as the notifications' refcon. Owning it here keeps it alive for as
        /// long as the observation runs. It also holds the observed app.
        let context: ObserverContext
        let observation: AppObservation
    }

    /// The refcon of one app's notifications: which app the observer watches, and the monitor
    /// to report to. The monitor owns the context, so the context holds the monitor weakly.
    final class ObserverContext {
        let pid: pid_t
        /// The observed app. The handler only ever receives this instance, never an app
        /// resolved from an element's PID (KI-009).
        let app: QuitTargetApp
        weak var monitor: AccessibilityMonitor?

        init(app: QuitTargetApp, monitor: AccessibilityMonitor?) {
            self.pid = app.processIdentifier
            self.app = app
            self.monitor = monitor
        }
    }

    /// What to do with one Accessibility notification.
    enum NotificationRoute {
        /// The handler call a notification leads to.
        enum Call: Equatable {
            case windowDestroyed
            case windowCreated
            case focusedWindowChanged
        }

        case drop
        case deliver(Call, to: QuitTargetApp)
    }

    // MARK: - Properties

    /// Registered on every observed app and removed with exactly the same list.
    static let observedNotifications: [String] = [
        kAXUIElementDestroyedNotification as String,
        kAXWindowCreatedNotification as String,
        // Focus moves when the user switches Spaces or windows; re-enumerating then picks up
        // windows that were on another Space when the app was first enumerated.
        kAXFocusedWindowChangedNotification as String
    ]

    private weak var eventHandler: WindowEventHandling?
    private let windowEnumerator: WindowEnumerating
    private let observationStarter: AppObservationStarting
    /// NSWorkspace's notification center in production.
    private let notificationCenter: NotificationCenter
    private var appObservers: [pid_t: AppObserver] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isMonitoring = false

    // MARK: - Initialization

    /// The defaults are the production Accessibility and workspace implementations; tests
    /// replace them (see AccessibilityMonitorDependencies.swift).
    init(
        eventHandler: WindowEventHandling,
        windowEnumerator: WindowEnumerating = AccessibilityWindowEnumerator(),
        observationStarter: AppObservationStarting = AXObservationStarter(),
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.eventHandler = eventHandler
        self.windowEnumerator = windowEnumerator
        self.observationStarter = observationStarter
        self.notificationCenter = notificationCenter
    }

    deinit {
        stopMonitoring()
    }

    // MARK: - Static Methods

    /// True when Xcode launched this process as a test host or a SwiftUI preview host rather
    /// than a user launching the app. Xcode relaunches the preview host after every edit.
    static var isHostedByXcode: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    /// Test runs opt in to real Accessibility calls with `TEST_RUNNER_RBQ_LIVE_AX_TESTS=1`.
    static var liveAccessibilityTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["RBQ_LIVE_AX_TESTS"] == "1"
    }

    /// Check if accessibility permission is granted
    /// Uses actual API test instead of AXIsProcessTrusted() which can return stale cached results
    static func isAccessibilityEnabled() -> Bool {
        // Test and preview hosts relaunch constantly, and any Accessibility call from them
        // registers with TCC and prompts the user. Stay out of TCC unless a live test run asked.
        if isHostedByXcode && !liveAccessibilityTestsEnabled {
            return false
        }
        // First try the real functionality test - this is the most reliable
        if isAccessibilityActuallyWorking() {
            return true
        }
        // Fall back to system check (may be stale but better than nothing)
        return AXIsProcessTrusted()
    }

    /// Tests actual accessibility functionality by attempting to query Finder's UI elements
    /// This provides real-time verification instead of relying on cached AXIsProcessTrusted() results
    static func isAccessibilityActuallyWorking() -> Bool {
        // Get Finder process - it's always running on macOS
        guard let finder = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.finder"
        ).first else {
            #if DEBUG
            print("AccessibilityMonitor: Finder not found, falling back to AXIsProcessTrusted")
            #endif
            return AXIsProcessTrusted()
        }

        let finderPID = finder.processIdentifier
        guard finderPID > 0 else {
            return AXIsProcessTrusted()
        }

        // Create AXUIElement for Finder and try to read its attributes
        // This will fail if accessibility permission is not granted
        let finderElement = AXUIElementCreateApplication(finderPID)

        // Try to read attribute names - this is a lightweight operation
        // that requires actual accessibility permission to succeed
        var attributeNames: CFArray?
        let result = AXUIElementCopyAttributeNames(finderElement, &attributeNames)

        #if DEBUG
        if result == .success {
            print("AccessibilityMonitor: Real AX test PASSED (queried Finder attributes)")
        } else {
            print("AccessibilityMonitor: Real AX test FAILED with error: \(result.rawValue)")
        }
        #endif

        // .success means we have permission
        // .apiDisabled or .cannotComplete means permission denied
        return result == .success
    }

    /// Prompt user for accessibility permission
    static func requestAccessibilityPermission() {
        guard !isHostedByXcode else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    /// Open System Settings to Accessibility pane
    static func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Launch argument telling a relaunched instance to walk the user through granting permission.
    static let permissionRequestArgument = "--request-accessibility"

    /// Re-register with TCC, then open the Accessibility pane.
    ///
    /// Opening the pane on its own strands the user whenever the app has no row in the
    /// Accessibility list — deleted by hand, or dropped when a rebuild changed the signature.
    /// The trusted-check call is what recreates the row, so it has to run first.
    static func presentAccessibilityRequest() {
        requestAccessibilityPermission()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            openAccessibilitySettings()
        }
    }

    /// The single recovery path offered to the user: relaunch, then request permission.
    ///
    /// macOS pins a process's accessibility verdict for its lifetime, so an app that lost its
    /// entry while running can never recover in place — asking again from the same process is
    /// silently ignored. Relaunching first makes one action work from every state, which is why
    /// the UI offers no separate "restart" choice.
    static func beginPermissionRecovery() {
        let bundlePath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier

        // Wait for this process to actually exit before relaunching. `open` would otherwise
        // just reactivate the dying instance and leave the user with no app at all.
        let script = """
        for _ in $(seq 1 50); do
            kill -0 \(pid) 2>/dev/null || break
            sleep 0.1
        done
        /usr/bin/open -n "\(bundlePath)" --args \(permissionRequestArgument)
        """

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        try? task.run()

        NSApplication.shared.terminate(nil)
    }

    // MARK: - Public Methods

    /// Start monitoring window events for all applications
    func startMonitoring() {
        guard !isMonitoring else { return }
        guard Self.isAccessibilityEnabled() else {
            #if DEBUG
            print("Accessibility permission not granted")
            #endif
            return
        }

        beginMonitoring(runningApplications: NSWorkspace.shared.runningApplications)
    }

    /// What `startMonitoring` does once permission is granted: observe the running apps and
    /// follow launches, terminations and activations.
    func beginMonitoring(runningApplications: [NSRunningApplication]) {
        guard !isMonitoring else { return }
        isMonitoring = true

        for app in runningApplications {
            createObserver(for: app)
        }

        setupWorkspaceObservers()
    }

    /// Stop all monitoring
    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false

        for pid in Array(appObservers.keys) {
            stopObserving(processIdentifier: pid)
        }

        for observer in workspaceObservers {
            notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - Private Methods

    private func setupWorkspaceObservers() {
        let center = notificationCenter

        // App launched
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self?.createObserver(for: app)
        }
        workspaceObservers.append(launchObserver)

        // App terminated
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = Self.app(of: notification) else { return }
            self?.stopObserving(processIdentifier: app.processIdentifier)
        }
        workspaceObservers.append(terminateObserver)

        // App activated: its windows on the now-current Space become visible to enumeration.
        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = Self.app(of: notification) else { return }
            self?.discoverWindows(forPID: app.processIdentifier)
        }
        workspaceObservers.append(activateObserver)
    }

    /// The app a workspace notification is about. Terminations and activations only need its
    /// PID; the observed app instance is looked up from that.
    private static func app(of notification: Notification) -> QuitTargetApp? {
        notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? QuitTargetApp
    }

    private func createObserver(for app: NSRunningApplication) {
        guard Self.isEligibleForObservation(
            activationPolicy: app.activationPolicy,
            bundleURL: app.bundleURL,
            executableURL: app.executableURL,
            packageType: app.bundleURL.flatMap { Bundle(url: $0) }
                .flatMap { $0.object(forInfoDictionaryKey: "CFBundlePackageType") as? String }
        ) else { return }

        // Skip our own app
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return }

        startObserving(app)
    }

    /// Observes an app that passed the eligibility check, then learns its existing windows.
    func startObserving(_ app: QuitTargetApp) {
        let pid = app.processIdentifier
        guard pid > 0, appObservers[pid] == nil else { return }

        // The callback learns from the context which app this observer watches (KI-009).
        // `appObservers` owns it; the pointer stays valid until `stopObserving` stops the
        // observation.
        let context = ObserverContext(app: app, monitor: self)
        guard let observation = observationStarter.startObservation(
            of: pid,
            notifications: Self.observedNotifications,
            context: context
        ) else {
            #if DEBUG
            print("Failed to observe \(app.localizedName ?? "unknown")")
            #endif
            return
        }

        appObservers[pid] = AppObserver(context: context, observation: observation)

        // Only a known window's close can quit the app, so learn the existing ones now.
        discoverWindows(forPID: pid)
    }

    static func isEligibleForObservation(
        activationPolicy: NSApplication.ActivationPolicy,
        bundleURL: URL?,
        executableURL: URL?,
        packageType: String?
    ) -> Bool {
        guard activationPolicy == .regular,
              let bundleURL,
              packageType == "APPL" else {
            return false
        }

        let bundlePath = bundleURL.standardizedFileURL.path
        let pathComponents = bundleURL.standardizedFileURL.pathComponents

        // App extensions and XPC services can expose app-like identifiers and
        // window events, but they are not user-launched applications.
        if pathComponents.contains(where: { component in
            let lowercased = component.lowercased()
            return lowercased == "xpcservices" || lowercased == "plugins" ||
                lowercased.hasSuffix(".appex") || lowercased.hasSuffix(".xpc")
        }) {
            return false
        }

        let systemFrameworkRoots = [
            "/System/Library/Frameworks/",
            "/System/Library/PrivateFrameworks/",
            "/System/Library/ExtensionKit/Extensions/"
        ]
        let paths = [bundlePath, executableURL?.standardizedFileURL.path ?? ""]
        guard !paths.contains(where: { path in
            systemFrameworkRoots.contains(where: path.hasPrefix)
        }) else {
            return false
        }

        return true
    }

    /// Whether a notification delivered by the observer of `observedPID` belongs to that app.
    ///
    /// Remote-hosted UI reaches the app's observer with elements owned by another process: the
    /// Open and Save Panel Service inside a browser, a settings extension inside System
    /// Settings. Their element PID names the helper, which must never become the app to quit
    /// (KI-009). `elementPID` is nil when `AXUIElementGetPid` failed.
    static func shouldForwardNotification(elementPID: pid_t?, observedPID: pid_t) -> Bool {
        guard let elementPID, elementPID > 0, observedPID > 0 else { return false }
        return elementPID == observedPID
    }

    /// Decides what one notification leads to. Pure, so the KI-009 rules are unit-tested.
    ///
    /// - Parameters:
    ///   - elementPID: The PID `AXUIElementGetPid` read from the element in the callback, or nil
    ///     when it failed.
    ///   - context: The refcon the notification arrived with.
    ///   - registered: The context of the observer currently registered for `context.pid`.
    /// - Returns: `.drop`, or the handler call to make for `context.app`, the observed app itself.
    static func route(
        notification: String,
        elementPID: pid_t?,
        deliveredBy context: ObserverContext,
        registered: ObserverContext?
    ) -> NotificationRoute {
        // Only the observer currently registered for the app may report for it. This drops
        // notifications still queued from a removed observer (app terminated, monitoring
        // stopped, PID reused by a relaunch).
        guard let registered, registered === context else { return .drop }

        // Remote-hosted UI reports its helper's PID; it must never reach the handler (KI-009).
        guard shouldForwardNotification(elementPID: elementPID, observedPID: context.pid) else {
            return .drop
        }

        let call: NotificationRoute.Call
        switch notification {
        case String(kAXUIElementDestroyedNotification):
            call = .windowDestroyed
        case String(kAXWindowCreatedNotification):
            call = .windowCreated
        case String(kAXFocusedWindowChangedNotification):
            call = .focusedWindowChanged
        default:
            return .drop
        }
        return .deliver(call, to: context.app)
    }

    /// Stops observing the app and makes the handler forget it.
    func stopObserving(processIdentifier pid: pid_t) {
        guard let appObserver = appObservers.removeValue(forKey: pid) else { return }
        // Stops the notifications before the record, and with it the context, is released.
        appObserver.observation.stop()

        // Without an observer the handler would miss this app's window events, and a
        // terminated app's state would leak.
        eventHandler?.forgetApp(processIdentifier: pid)
    }

    /// Tells the handler about the observed app's standard windows on the current Space.
    /// Unobserved apps are skipped: enumeration is a synchronous Accessibility round trip.
    private func discoverWindows(forPID pid: pid_t) {
        guard let app = appObservers[pid]?.context.app, let handler = eventHandler,
              let windowIDs = windowEnumerator.standardWindowIDs(for: app) else { return }

        handler.handleWindowsDiscovered(for: app, windowIDs: windowIDs)
    }

    // MARK: - Callback Handling

    /// Acts on one notification, on the main queue. The callback read `elementPID` from the
    /// element synchronously; `windowID` and `kind` are evaluated only when the route needs them.
    func handleNotification(
        _ notification: String,
        elementPID: pid_t?,
        from context: ObserverContext,
        windowID: @autoclosure () -> AnyHashable,
        kind: () -> WindowInspector.WindowElementKind
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        let route = Self.route(
            notification: notification,
            elementPID: elementPID,
            deliveredBy: context,
            registered: appObservers[context.pid]?.context
        )
        guard case .deliver(let call, let app) = route else {
            #if DEBUG
            print(
                "AccessibilityMonitor: dropped \(notification) for PID \(context.pid), " +
                    "element PID \(elementPID.map(String.init) ?? "unknown")"
            )
            #endif
            return
        }

        guard let handler = eventHandler else {
            #if DEBUG
            print("AccessibilityMonitor: eventHandler is nil, ignoring notification")
            #endif
            return
        }

        switch call {
        case .windowDestroyed:
            // The element is already gone, so it cannot be queried; its identity still
            // matches the tracked window via CFEqual.
            handler.handleWindowDestroyed(for: app, windowID: windowID())

        case .windowCreated:
            handler.handleWindowCreated(for: app, windowID: windowID(), kind: kind())

        case .focusedWindowChanged:
            discoverWindows(forPID: app.processIdentifier)
        }
    }

    /// Get the current window count for an application
    func getWindowCount(for app: NSRunningApplication) -> Int {
        WindowInspector.snapshot(for: app).accessibilityStandardWindowCount ?? 0
    }

    /// Check if an AXUIElement is a standard window
    func isStandardWindow(_ element: AXUIElement) -> Bool {
        WindowInspector.isStandardWindow(element)
    }
}

// MARK: - AXObserver

/// One app's `AXObserver`, installed on the main run loop.
private final class AXAppObservation: AppObservation {
    private let observer: AXObserver
    private let element: AXUIElement
    private let notifications: [String]

    init(observer: AXObserver, element: AXUIElement, notifications: [String]) {
        self.observer = observer
        self.element = element
        self.notifications = notifications
    }

    func stop() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        for notification in notifications {
            AXObserverRemoveNotification(observer, element, notification as CFString)
        }
    }
}

/// Production observation: an `AXObserver` on the main run loop, with `accessibilityCallback`
/// and the context as refcon.
struct AXObservationStarter: AppObservationStarting {
    func startObservation(
        of pid: pid_t,
        notifications: [String],
        context: AccessibilityMonitor.ObserverContext
    ) -> AppObservation? {
        let appElement = AXUIElementCreateApplication(pid)

        var observer: AXObserver?
        let result = AXObserverCreate(pid, accessibilityCallback, &observer)
        guard result == .success, let observer else {
            #if DEBUG
            print("Failed to create observer for PID \(pid): \(result)")
            #endif
            return nil
        }

        // Unretained: the monitor's observer record owns the context and stops this
        // observation before releasing it.
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        for notification in notifications {
            AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)

        return AXAppObservation(observer: observer, element: appElement, notifications: notifications)
    }
}

// MARK: - C Callback

/// Untestable glue: recovers the context, reads the element's PID and hops to the main queue.
/// Every decision is in `AccessibilityMonitor.route` and `handleNotification`.
private func accessibilityCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }

    // Valid here: the callback runs on the main run loop, and the observer record that owns the
    // context stops the observation on the main thread before it releases the context.
    let context = Unmanaged<AccessibilityMonitor.ObserverContext>.fromOpaque(refcon)
        .takeUnretainedValue()

    // Read the element's PID synchronously: it is stored in the element, so this works for a
    // destroyed element too. Remote-hosted UI reports its helper's PID, and the route drops it
    // (KI-009).
    var pid: pid_t = 0
    let elementPID: pid_t? = AXUIElementGetPid(element, &pid) == .success ? pid : nil

    // Capture notification as String before async
    let notificationName = notification as String

    DispatchQueue.main.async { [weak monitor = context.monitor] in
        monitor?.handleNotification(
            notificationName,
            elementPID: elementPID,
            from: context,
            windowID: AXWindowID(element),
            kind: { WindowInspector.windowElementKind(element) }
        )
    }
}

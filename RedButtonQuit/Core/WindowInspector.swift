import AppKit
import ApplicationServices

/// Shared window inspection helpers for Accessibility and CoreGraphics state.
enum WindowInspector {
    /// Longest wait, in seconds, for one Accessibility answer when enumerating windows or probing
    /// whether a window still exists. Both run synchronously on the main thread: enumeration for
    /// every app at startup and again on every activation and focus change, liveness probes at
    /// every quit decision. Without it a hung app blocks RedButtonQuit for the system default of
    /// about 6 s per query. A responsive app answers in milliseconds, and 0.3 s leaves room for one
    /// busy with a fullscreen transition. A query that runs out of time fails with
    /// `.cannotComplete`, which counts as "still alive" and makes a window count unknown, so a
    /// timeout can delay or prevent a quit but never cause one. Must stay above 0:
    /// `AXUIElementSetMessagingTimeout` treats 0 as "use the global default".
    static let messagingTimeout: Float = 0.3

    enum WindowElementKind: Equatable {
        case standard
        case otherWindow
        case nonWindow
        case unknown

        var isWindow: Bool {
            switch self {
            case .standard, .otherWindow:
                return true
            case .nonWindow, .unknown:
                return false
            }
        }
    }

    struct AppWindowSnapshot {
        let accessibilityStandardWindowCount: Int?
        let onScreenWindowCount: Int?

        /// Both APIs answered and both counted zero. They only see the current Space.
        var canProveNoUserFacingWindows: Bool {
            accessibilityStandardWindowCount == 0 && onScreenWindowCount == 0
        }
    }

    static func snapshot(for app: QuitTargetApp) -> AppWindowSnapshot {
        AppWindowSnapshot(
            accessibilityStandardWindowCount: accessibilityStandardWindowCount(for: app),
            onScreenWindowCount: onScreenWindowCount(for: app)
        )
    }

    /// Proven only when every listed window answered (see `WindowEnumeration`).
    static func accessibilityStandardWindowCount(for app: QuitTargetApp) -> Int? {
        enumerateWindows(of: app)?.provenStandardWindowCount
    }

    /// An app's windows as Accessibility listed them, classified.
    struct WindowEnumeration<Window> {
        /// The listed windows that are standard windows.
        let standardWindows: [Window]
        /// False when a listed window did not answer (busy or hung app, messaging timeout), so
        /// `standardWindows` may miss some.
        let isComplete: Bool

        /// The number of standard windows, only when it is known: a window that did not answer
        /// must never make the count read lower.
        var provenStandardWindowCount: Int? {
            isComplete ? standardWindows.count : nil
        }
    }

    /// The app's windows as Accessibility lists them: current Space only. Nil when the list itself
    /// could not be read. Every query waits at most `messagingTimeout`.
    static func enumerateWindows(of app: QuitTargetApp) -> WindowEnumeration<AXUIElement>? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)

        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsRef
        )

        guard result == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return nil
        }

        return enumeration(of: windows) { window in
            AXUIElementSetMessagingTimeout(window, messagingTimeout)
            return classify(window)
        }
    }

    /// Sorts listed windows by their classification. Pure, so the timeout rules are unit-tested.
    static func enumeration<Window>(
        of windows: [Window],
        classify: (Window) -> (kind: WindowElementKind, roleQueryResult: AXError)
    ) -> WindowEnumeration<Window> {
        var standardWindows: [Window] = []
        var isComplete = true

        for window in windows {
            let classification = classify(window)
            if classification.kind == .standard {
                standardWindows.append(window)
            } else if classification.roleQueryResult != .success,
                      isAlive(roleQueryResult: classification.roleQueryResult) {
                // No answer: it may well be a standard window.
                isComplete = false
            }
            // Anything else is not a standard window, or closed since it was listed.
        }

        return WindowEnumeration(standardWindows: standardWindows, isComplete: isComplete)
    }

    /// Only an invalid element is known to be gone. Any other result, including the
    /// `.cannotComplete` of a busy or hung app or of the messaging timeout, keeps the window
    /// alive: treating an unanswered window as gone could quit its app.
    static func isAlive(roleQueryResult result: AXError) -> Bool {
        result != .invalidUIElement
    }

    /// Cheap liveness probe that also works for windows on other Spaces.
    static func isElementAlive(_ element: AXUIElement) -> Bool {
        isAlive(roleQueryResult: roleQueryResult(of: element))
    }

    /// Queries the element's role, waiting at most `messagingTimeout`, for its result code.
    static func roleQueryResult(of element: AXUIElement) -> AXError {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var roleRef: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
    }

    static func isStandardWindow(_ element: AXUIElement) -> Bool {
        windowElementKind(element) == .standard
    }

    /// Used for created windows with the element's default messaging timeout: a created window
    /// that timed out would read `.unknown`, and a missed replacement window could let
    /// "Quit on Any Window Close" quit an app that just went fullscreen.
    static func windowElementKind(_ element: AXUIElement) -> WindowElementKind {
        classify(element).kind
    }

    /// The element's kind, plus the result code that decided it: `.invalidUIElement` when the
    /// element is gone, another failure when it did not answer, `.success` otherwise.
    static func classify(_ element: AXUIElement) -> (kind: WindowElementKind, roleQueryResult: AXError) {
        var roleRef: CFTypeRef?
        let roleResult = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)

        guard roleResult == .success, let role = roleRef as? String else {
            return (.unknown, roleResult)
        }

        if role == kAXApplicationRole as String {
            return (.unknown, roleResult)
        }

        guard role == kAXWindowRole as String else {
            return (.nonWindow, roleResult)
        }

        var subroleRef: CFTypeRef?
        let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)

        switch subroleResult {
        case .success:
            if let subrole = subroleRef as? String {
                return (subrole == kAXStandardWindowSubrole as String ? .standard : .otherWindow, roleResult)
            }
            return (.standard, roleResult)
        case .cannotComplete, .invalidUIElement:
            // Did not answer, or gone: the window's kind is unknown.
            return (.unknown, subroleResult)
        default:
            // A window without a subrole.
            return (.standard, roleResult)
        }
    }

    static func onScreenWindowCount(for app: QuitTargetApp) -> Int? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        return windows.filter {
            isUserFacingOnScreenWindow($0, ownerPID: app.processIdentifier)
        }.count
    }

    static func isUserFacingOnScreenWindow(_ windowInfo: [String: Any], ownerPID: pid_t) -> Bool {
        guard let pid = windowInfo[kCGWindowOwnerPID as String] as? NSNumber,
              pid.int32Value == ownerPID else {
            return false
        }

        guard let layer = windowInfo[kCGWindowLayer as String] as? NSNumber,
              layer.intValue == 0 else {
            return false
        }

        if let isOnscreen = windowInfo[kCGWindowIsOnscreen as String] as? NSNumber,
           !isOnscreen.boolValue {
            return false
        }

        if let alpha = windowInfo[kCGWindowAlpha as String] as? NSNumber,
           alpha.doubleValue <= 0 {
            return false
        }

        guard let bounds = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let width = bounds["Width"] as? NSNumber,
              let height = bounds["Height"] as? NSNumber else {
            return false
        }

        return width.doubleValue > 1 && height.doubleValue > 1
    }
}

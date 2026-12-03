import ApplicationServices
import Foundation
import Testing
@testable import RedButtonQuit

// How Accessibility results map to window liveness and window counts. Only result codes and
// stand-in objects are used; no Accessibility function is called (KI-007).

@Suite("Window liveness and enumeration")
struct WindowInspectorTests {
    typealias Classification = (kind: WindowInspector.WindowElementKind, roleQueryResult: AXError)

    // MARK: Liveness

    /// A destroyed element is `.invalidUIElement`. That is the only proof a window is gone.
    @Test func onlyAnInvalidElementIsGone() {
        #expect(!WindowInspector.isAlive(roleQueryResult: .invalidUIElement))
    }

    /// `.cannotComplete` is what a busy or hung app, or the messaging timeout, produces. A window
    /// that did not answer may still exist, and treating it as gone could quit its app.
    @Test(arguments: [AXError.success, .cannotComplete, .attributeUnsupported, .noValue, .failure])
    func everyOtherRoleQueryResultKeepsTheWindowAlive(_ result: AXError) {
        #expect(WindowInspector.isAlive(roleQueryResult: result))
    }

    /// Window IDs that are not Accessibility windows cannot be probed; they stay alive.
    @Test func systemProviderKeepsAWindowItCannotProbe() {
        #expect(SystemWindowStateProvider().isWindowAlive("not an Accessibility window"))
    }

    struct LivenessCase: Sendable, CustomTestStringConvertible {
        let result: AXError
        let isAlive: Bool

        var testDescription: String { "\(result.rawValue) -> \(isAlive ? "alive" : "gone")" }
    }

    /// The production provider's path for Accessibility window IDs, with a stand-in element type
    /// (an NSMutableString, compared with CFEqual like an AXUIElement) and a stubbed role query.
    @Test(arguments: [
        LivenessCase(result: .success, isAlive: true),
        LivenessCase(result: .cannotComplete, isAlive: true),
        LivenessCase(result: .attributeUnsupported, isAlive: true),
        LivenessCase(result: .invalidUIElement, isAlive: false)
    ])
    func systemProviderProbesAWindowWithItsRoleQuery(_ liveness: LivenessCase) {
        let element = NSMutableString(string: "window")
        var probed: [NSMutableString] = []

        let isAlive = SystemWindowStateProvider.isWindowAlive(
            AnyHashable(CFObjectKey(element)),
            roleQueryResult: { (probedElement: NSMutableString) in
                probed.append(probedElement)
                return liveness.result
            }
        )

        #expect(isAlive == liveness.isAlive)
        #expect(probed.count == 1 && probed.first === element, "Probes the window's own element once")
    }

    // MARK: Messaging timeout

    /// 0 would not mean "no wait": AXUIElementSetMessagingTimeout treats it as "use the global
    /// default" (about 6 s), which is exactly the main-thread stall the timeout prevents.
    @Test func messagingTimeoutIsShortButNotZero() {
        #expect(WindowInspector.messagingTimeout > 0)
        #expect(WindowInspector.messagingTimeout <= 0.5)
    }

    // MARK: Enumeration

    @Test func enumerationKeepsOnlyStandardWindows() {
        let listed: [String: Classification] = [
            "main": (.standard, .success),
            "palette": (.otherWindow, .success),
            "toolbar": (.nonWindow, .success)
        ]

        let enumeration = WindowInspector.enumeration(of: ["main", "palette", "toolbar"]) { listed[$0]! }

        #expect(enumeration.standardWindows == ["main"])
        #expect(enumeration.isComplete)
        #expect(enumeration.provenStandardWindowCount == 1)
    }

    /// A window that closed between listing and classifying is simply gone.
    @Test func windowClosedWhileEnumeratingIsSkipped() {
        let listed: [String: Classification] = [
            "main": (.standard, .success),
            "closing": (.unknown, .invalidUIElement)
        ]

        let enumeration = WindowInspector.enumeration(of: ["main", "closing"]) { listed[$0]! }

        #expect(enumeration.standardWindows == ["main"])
        #expect(enumeration.provenStandardWindowCount == 1)
    }

    /// A window that did not answer in time may be a standard window. Discovery still learns the
    /// windows that did answer, but the count proves nothing, so the snapshot cannot read
    /// "no windows" because of a timeout.
    @Test(arguments: [AXError.cannotComplete, .failure, .attributeUnsupported])
    func windowThatDidNotAnswerMakesTheCountUnknown(_ result: AXError) {
        let listed: [String: Classification] = [
            "main": (.standard, .success),
            "busy": (.unknown, result)
        ]

        let enumeration = WindowInspector.enumeration(of: ["busy", "main"]) { listed[$0]! }

        #expect(enumeration.standardWindows == ["main"])
        #expect(!enumeration.isComplete)
        #expect(enumeration.provenStandardWindowCount == nil)
    }

    @Test func emptyWindowListProvesZeroWindows() {
        let enumeration = WindowInspector.enumeration(of: [String]()) { _ in (.standard, .success) }

        #expect(enumeration.provenStandardWindowCount == 0)
    }
}

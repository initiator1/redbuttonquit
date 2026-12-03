// Runs the XCTestCase subclasses in RedButtonQuitTests through Swift Testing, one test case per
// `test…` method, using the XCTest shim in Sources/XCTest. Only part of the CLT harness.

import Foundation
import Testing
import XCTest

/// Xcode sets one of these for its test host, and AccessibilityMonitor.isHostedByXcode keys off
/// them to stay out of Accessibility and TCC (KI-007). HostedTestEnvironment sets one when the
/// bundle loads; refuse to run the XCTest methods if that ever stops working.
private var processIsMarkedAsXcodeTestHost: Bool {
    let environment = ProcessInfo.processInfo.environment
    return (environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil)
        && environment["RBQ_LIVE_AX_TESTS"] == nil
}

/// Every XCTestCase class in RedButtonQuitTests. Update this list when adding or removing one:
/// it catches a class that silently stops being discovered, which would otherwise look like a
/// pass with fewer tests.
private let expectedXCTestClasses: Set<String> = [
    "AccessibilityMonitorTests",
    "AppTerminationServiceTests",
    "PreferencesManagerTests",
    "QuitHistoryStoreTests"
]

/// The XCTest methods to run. test-cli.sh sets RBQ_XCTEST_FILTER from `make test-cli
/// XCTEST_FILTER=…`: an extended regular expression matched against "Class.method". Swift
/// Testing's own --filter cannot select them, because they are argument cases of one test.
private func selectedTestMethods() -> [XCTestShimMethod] {
    let methods = XCTestShim.discoverTestMethods()
    guard let pattern = ProcessInfo.processInfo.environment["RBQ_XCTEST_FILTER"], !pattern.isEmpty else {
        return methods
    }
    return methods.filter { $0.description.range(of: pattern, options: .regularExpression) != nil }
}

@Test("Process is marked as an Xcode test host")
func processIsMarkedAsTestHost() {
    #expect(processIsMarkedAsXcodeTestHost, "XCTestBundlePath must be set and RBQ_LIVE_AX_TESTS unset")
}

@Test("XCTest shim discovers every XCTestCase class")
func xctestShimDiscoversTestMethods() {
    let discovered = Set(XCTestShim.discoverTestMethods().map(\.shortClassName))
    #expect(discovered == expectedXCTestClasses, "Update expectedXCTestClasses when a class is added or removed")
}

@Test("XCTestCase method", .serialized, arguments: selectedTestMethods())
@MainActor
func xctestMethod(_ method: XCTestShimMethod) throws {
    guard processIsMarkedAsXcodeTestHost else {
        Issue.record("Not run: the process is not marked as an Xcode test host")
        return
    }
    if case .skipped(let reason) = XCTestShim.run(method) {
        // Swift Testing 6.3's console does not print cancelled test cases, so also leave a
        // warning (it does not fail the run) to keep the skip visible in plain `swift test`.
        Issue.record("XCTSkip: \(reason)", severity: .warning)
        // Inside a parameterized test this cancels only this case; the event stream reports
        // it as testCaseCancelled.
        try Test.cancel("XCTSkip: \(reason)")
    }
}

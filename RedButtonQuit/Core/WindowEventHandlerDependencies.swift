import AppKit
import ApplicationServices

// Seams that let `WindowEventHandler` decide without touching the Accessibility API, the real
// clock, or real processes. Production conformances live here too; tests supply fakes.

// MARK: - Application

/// The parts of a running application the quit decision needs.
protocol QuitTargetApp: AnyObject {
    var processIdentifier: pid_t { get }
    var bundleIdentifier: String? { get }
    var localizedName: String? { get }
    var isTerminated: Bool { get }
}

extension NSRunningApplication: QuitTargetApp {}

// MARK: - Termination

/// Requests that an application quit.
protocol AppTerminating {
    func requestTermination(
        of app: QuitTargetApp,
        completion: @escaping (Result<Void, AppTerminationService.TerminationError>) -> Void
    )
}

extension AppTerminationService: AppTerminating {
    func requestTermination(
        of app: QuitTargetApp,
        completion: @escaping (Result<Void, AppTerminationService.TerminationError>) -> Void
    ) {
        // Production events always carry an NSRunningApplication.
        guard let runningApp = app as? NSRunningApplication else {
            completion(.failure(.terminationFailed))
            return
        }
        terminateApp(runningApp, completion: completion)
    }
}

// MARK: - Window Identity

/// A Core Foundation object as a dictionary/set key, compared with `CFEqual` and hashed with
/// `CFHash` rather than by reference.
struct CFObjectKey<Object: AnyObject>: Hashable {
    let object: Object

    init(_ object: Object) {
        self.object = object
    }

    static func == (lhs: CFObjectKey, rhs: CFObjectKey) -> Bool {
        CFEqual(lhs.object, rhs.object)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(object))
    }
}

/// Identity of an Accessibility window. Accessibility returns a new `AXUIElement` reference for
/// the same window in every callback and query; `CFEqual` matches them without an AX round trip.
typealias AXWindowID = CFObjectKey<AXUIElement>

// MARK: - Window State

/// Live window state for an application.
protocol WindowStateProviding {
    /// Window counts for the app, as Accessibility and CoreGraphics report them right now.
    /// Both only see the current Space.
    func snapshot(for app: QuitTargetApp) -> WindowInspector.AppWindowSnapshot

    /// False only when the window is known to be gone. Works on any Space.
    func isWindowAlive(_ windowID: AnyHashable) -> Bool
}

/// Production window state, backed by Accessibility and CoreGraphics.
struct SystemWindowStateProvider: WindowStateProviding {
    func snapshot(for app: QuitTargetApp) -> WindowInspector.AppWindowSnapshot {
        WindowInspector.snapshot(for: app)
    }

    func isWindowAlive(_ windowID: AnyHashable) -> Bool {
        Self.isWindowAlive(windowID, roleQueryResult: WindowInspector.roleQueryResult(of:))
    }

    /// Liveness of a window identified by `CFObjectKey<Element>`, from its role query's result
    /// (`WindowInspector.isAlive(roleQueryResult:)`). Production passes `AXUIElement` and the
    /// timeout-bounded AX query; tests pass a stand-in element and a stubbed result.
    static func isWindowAlive<Element: AnyObject>(
        _ windowID: AnyHashable,
        roleQueryResult: (Element) -> AXError
    ) -> Bool {
        // Anything that is not such a window cannot be checked; keep it rather than risk a quit.
        guard let window = windowID.base as? CFObjectKey<Element> else { return true }
        return WindowInspector.isAlive(roleQueryResult: roleQueryResult(window.object))
    }
}

// MARK: - Scheduling

/// Runs work after a delay on the queue that owns the handler's state.
protocol QuitScheduling {
    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void)
}

/// Production scheduler: the main queue, where Accessibility callbacks are handled.
struct MainQueueScheduler: QuitScheduling {
    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

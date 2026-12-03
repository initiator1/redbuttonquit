import AppKit

/// Decides whether to quit an application after one of its windows closed.
///
/// The handler keeps, per observed app, the set of standard windows it knows about. Only the
/// destruction of such a tracked window can start a quit decision; every other destroyed
/// element (tooltips, hover cards, fullscreen overlays, web content) is ignored. Enumeration
/// only sees the current Space, so discovered windows are merged in and never removed; stale
/// entries are dropped by asking the window-state provider whether they still exist.
///
/// After asking an app to quit, the handler ignores that app's closes until the request settles
/// (terminated, still running after the last poll, or failed) or the app is forgotten.
final class WindowEventHandler {
    /// Opaque identity of a window. Production uses `AXWindowID`; tests use plain values.
    typealias WindowID = AnyHashable

    enum Timing {
        /// Wait after a tracked standard window closes before the first quit decision, so
        /// fullscreen and playback transitions can create their replacement window.
        static let windowReplacementGracePeriod: TimeInterval = 1.0
        /// `lastWindow` only: pause between further decisions while a fullscreen-exit animation
        /// settles (windows still on screen, transient replacements still alive).
        static let lastWindowRecheckInterval: TimeInterval = 1.0
        /// `lastWindow` only: decisions after the first one. With the values above the checks
        /// run 1 s, 2 s and 3 s after the close; the 3 s check is final.
        static let lastWindowRecheckCount = 2
        /// When to poll whether a requested quit actually ended the app.
        static let terminationPollDelays: [TimeInterval] = [0.5, 2, 5, 10]
    }

    // MARK: - Properties

    private let terminationService: AppTerminating
    private let history: QuitHistoryStore
    private let preferences: PreferencesManager
    private let windowState: WindowStateProviding
    private let scheduler: QuitScheduling

    private struct PendingQuit {
        /// Identifies this decision. A later close of a tracked window replaces it.
        let token: UUID
        /// The quit mode when the window closed.
        let mode: PreferencesManager.QuitMode
        /// Real windows, standard or not, created for the app since the close.
        var replacementWindows: Set<WindowID> = []
        /// `lastWindow` only: decisions left after the current one.
        var remainingRechecks = Timing.lastWindowRecheckCount
    }

    /// Standard windows known per observed app, on any Space.
    private var trackedWindows: [pid_t: Set<WindowID>] = [:]
    private var pendingQuits: [pid_t: PendingQuit] = [:]
    /// Apps asked to quit, by PID, with the request. While an app has one, its window events
    /// cannot start another decision: an app that is shutting down closes its windows (bug 4).
    private var quitRequests: [pid_t: UUID] = [:]
    /// Quit requests whose outcome is not known yet. Their termination polls still run, even
    /// after `forgetApp` released the app's guard, so the history entry gets resolved.
    private var unsettledQuitRequests: Set<UUID> = []

    // MARK: - Initialization

    init(
        terminationService: AppTerminating,
        history: QuitHistoryStore = .shared,
        preferences: PreferencesManager = .shared,
        windowState: WindowStateProviding = SystemWindowStateProvider(),
        scheduler: QuitScheduling = MainQueueScheduler()
    ) {
        self.terminationService = terminationService
        self.history = history
        self.preferences = preferences
        self.windowState = windowState
        self.scheduler = scheduler
    }

    // MARK: - Window Tracking

    /// Standard windows found by enumerating the app's windows. Enumeration only sees the
    /// current Space, so this adds windows and never removes any.
    func handleWindowsDiscovered(for app: QuitTargetApp, windowIDs: [WindowID]) {
        trackedWindows[app.processIdentifier, default: []].formUnion(windowIDs)
    }

    /// A window was created. Standard windows become tracked. Any real window also counts as a
    /// possible replacement (fullscreen, playback) for a pending quit of the same app.
    func handleWindowCreated(
        for app: QuitTargetApp,
        windowID: WindowID,
        kind: WindowInspector.WindowElementKind
    ) {
        guard kind.isWindow else { return }
        let pid = app.processIdentifier

        pendingQuits[pid]?.replacementWindows.insert(windowID)
        if kind == .standard {
            trackedWindows[pid, default: []].insert(windowID)
        }
    }

    /// Drops everything known about an app: it terminated, or its observer was removed.
    func forgetApp(processIdentifier pid: pid_t) {
        trackedWindows[pid] = nil
        pendingQuits[pid] = nil
        // A relaunched app can get the same PID; it must not inherit the guard.
        quitRequests[pid] = nil
    }

    // MARK: - Quit Decision

    /// An element was destroyed. Only a tracked standard window can start a quit decision.
    func handleWindowDestroyed(for app: QuitTargetApp, windowID: WindowID) {
        let pid = app.processIdentifier
        guard trackedWindows[pid]?.remove(windowID) != nil else { return }
        // Already asked to quit: closing windows is what a quitting app does.
        guard quitRequests[pid] == nil else { return }

        guard preferences.isEnabled,
              let bundleID = app.bundleIdentifier,
              // Protected apps create frequent window events and must stay silent.
              !PreferencesManager.systemProtectedApps.contains(bundleID) else { return }

        let mode = preferences.quitMode
        pruneDeadWindows(for: pid)

        if mode == .lastWindow, trackedWindows[pid]?.isEmpty == false {
            #if DEBUG
            print("Window closed, other windows remain for: \(app.localizedName ?? bundleID)")
            #endif
            return
        }

        #if DEBUG
        print(
            "Tracked window closed for \(app.localizedName ?? bundleID), " +
                "deciding in \(Timing.windowReplacementGracePeriod)s"
        )
        #endif

        startPendingQuit(for: app, mode: mode)
    }

    // MARK: - Private Methods

    private func pruneDeadWindows(for pid: pid_t) {
        trackedWindows[pid] = trackedWindows[pid]?.filter(windowState.isWindowAlive)
    }

    /// Starts a decision, or restarts the pending one. A restart keeps the replacement windows
    /// seen since the earlier close: they are still windows of the app (code review, KI-008).
    private func startPendingQuit(for app: QuitTargetApp, mode: PreferencesManager.QuitMode) {
        let token = UUID()
        let earlierReplacements = pendingQuits[app.processIdentifier]?.replacementWindows ?? []
        pendingQuits[app.processIdentifier] = PendingQuit(
            token: token,
            mode: mode,
            replacementWindows: earlierReplacements
        )

        scheduler.schedule(after: Timing.windowReplacementGracePeriod) { [weak self] in
            self?.decidePendingQuit(for: app, token: token)
        }
    }

    private func decidePendingQuit(for app: QuitTargetApp, token: UUID) {
        let pid = app.processIdentifier
        guard var pendingQuit = pendingQuits[pid], pendingQuit.token == token else { return }
        pendingQuits[pid] = nil

        // The app already ended (quit by the user, crashed, or by an earlier request). There is
        // nothing to quit or cancel, and asking would only fail with "not running" (bug 4).
        guard !app.isTerminated else { return }

        // A replacement that already disappeared again was part of a transition (bug 3); only
        // one that still exists shows the close did not end the app's last window.
        let replacementIsAlive = pendingQuit.replacementWindows.contains(where: windowState.isWindowAlive)

        switch pendingQuit.mode {
        case .anyWindow:
            if replacementIsAlive {
                #if DEBUG
                print("Quit cancelled for \(app.localizedName ?? "unknown"): a replacement window exists")
                #endif
                recordCancellation(for: app)
            } else {
                quitApp(app)
            }

        case .lastWindow:
            pruneDeadWindows(for: pid)
            let windowRemains = replacementIsAlive || trackedWindows[pid]?.isEmpty == false

            if !windowRemains, snapshotProvesNoWindows(for: app) {
                quitApp(app)
                return
            }

            guard pendingQuit.remainingRechecks > 0 else {
                // Final decision. This check only exists because the last tracked window
                // closed, so a surviving window is a cancelled quit worth recording (KI-006).
                // When only the snapshot objected (an untracked window on this Space, or an
                // API that could not answer), give up silently.
                #if DEBUG
                print(
                    "Not quitting \(app.localizedName ?? "unknown"): " +
                        (windowRemains ? "a window remains" : "windows still visible on this Space")
                )
                #endif
                if windowRemains {
                    recordCancellation(for: app)
                }
                return
            }

            pendingQuit.remainingRechecks -= 1
            pendingQuits[pid] = pendingQuit
            scheduler.schedule(after: Timing.lastWindowRecheckInterval) { [weak self] in
                self?.decidePendingQuit(for: app, token: token)
            }
        }
    }

    private func recordCancellation(for app: QuitTargetApp) {
        guard let bundleID = app.bundleIdentifier else { return }
        guard !preferences.isExcluded(bundleIdentifier: bundleID) else { return }

        history.record(
            appName: app.localizedName ?? bundleID,
            bundleIdentifier: bundleID,
            outcome: .cancelled
        )
    }

    /// Accessibility and CoreGraphics only see the current Space, so this is a final safety
    /// net for the current Space, not proof on its own.
    private func snapshotProvesNoWindows(for app: QuitTargetApp) -> Bool {
        let snapshot = windowState.snapshot(for: app)

        #if DEBUG
        print(
            "Window counts for \(app.localizedName ?? "unknown"): " +
                "AX=\(snapshot.accessibilityStandardWindowCount.map(String.init) ?? "unavailable"), " +
                "CG=\(snapshot.onScreenWindowCount.map(String.init) ?? "unavailable")"
        )
        #endif

        // Only quit when both APIs prove no user-facing windows remain.
        return snapshot.canProveNoUserFacingWindows
    }

    /// The only place that asks an app to quit.
    private func quitApp(_ app: QuitTargetApp) {
        guard let bundleID = app.bundleIdentifier else { return }
        let appName = app.localizedName ?? bundleID

        // Check the current exclusion list at the final decision boundary.
        guard !preferences.isExcluded(bundleIdentifier: bundleID) else {
            history.record(
                appName: appName,
                bundleIdentifier: bundleID,
                outcome: .skippedExcluded
            )
            return
        }

        let historyID = history.record(
            appName: appName,
            bundleIdentifier: bundleID,
            outcome: .pending
        )

        #if DEBUG
        print("Quitting app: \(appName)")
        #endif

        let request = UUID()
        quitRequests[app.processIdentifier] = request
        startTerminationConfirmation(for: app, request: request, historyID: historyID)

        terminationService.requestTermination(of: app) { [weak self] result in
            switch result {
            case .success:
                #if DEBUG
                print("Successfully quit: \(appName)")
                #endif

                // Play sound if enabled
                if self?.preferences.playSound == true {
                    NSSound(named: .init("Funk"))?.play()
                }

            case .failure(.appNotRunning):
                // The app ended between the decision and the request. It is gone as decided;
                // the termination poll confirms it rather than recording a failure (bug 4).
                break

            case .failure(let error):
                #if DEBUG
                print("Failed to quit \(appName): \(error)")
                #endif

                self?.settleQuitRequest(
                    request,
                    for: app,
                    historyID: historyID,
                    outcome: .failed,
                    detail: error.localizedDescription
                )
            }
        }
    }

    /// Polls until the app terminated or the last delay passed. Runs with or without history:
    /// settling the request is also what releases the termination guard.
    private func startTerminationConfirmation(
        for app: QuitTargetApp,
        request: UUID,
        historyID: UUID?
    ) {
        unsettledQuitRequests.insert(request)

        for delay in Timing.terminationPollDelays {
            scheduler.schedule(after: delay) { [weak self] in
                guard let self, self.unsettledQuitRequests.contains(request) else { return }

                if app.isTerminated {
                    self.settleQuitRequest(request, for: app, historyID: historyID, outcome: .quit)
                } else if delay == Timing.terminationPollDelays.last {
                    self.settleQuitRequest(request, for: app, historyID: historyID, outcome: .stillRunning)
                }
            }
        }
    }

    /// Ends a quit request: stops its polls, records the outcome and releases the termination
    /// guard, so a later close can quit an app that is still running. `forgetApp` may already
    /// have released the guard, and a relaunch with the same PID may hold a new one, so only
    /// this request's guard is released.
    private func settleQuitRequest(
        _ request: UUID,
        for app: QuitTargetApp,
        historyID: UUID?,
        outcome: QuitEvent.Outcome,
        detail: String? = nil
    ) {
        guard unsettledQuitRequests.remove(request) != nil else { return }

        let pid = app.processIdentifier
        if quitRequests[pid] == request {
            quitRequests[pid] = nil
        }
        if let historyID {
            history.resolve(id: historyID, outcome: outcome, detail: detail)
        }
    }
}

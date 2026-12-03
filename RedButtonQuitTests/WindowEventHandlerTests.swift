import Foundation
import Testing
@testable import RedButtonQuit

// Decision tests for WindowEventHandler. Everything the handler touches is faked or isolated:
// no Accessibility calls (KI-007), no real clock, no real termination, no real history file
// or app defaults.

// MARK: - Fakes

final class FakeApp: QuitTargetApp {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let localizedName: String?
    var isTerminated = false

    init(
        processIdentifier: pid_t = 4242,
        bundleIdentifier: String? = "com.example.browser",
        localizedName: String? = "Example Browser"
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
    }
}

/// Records termination requests. Like `NSRunningApplication.terminate()`, a request returns
/// before the app exits: by default the fake app exits `exitDelay` later on the manual clock, and
/// can raise window events until then (bug 4).
final class FakeTerminator: AppTerminating {
    /// How long after the request a terminating app takes to exit.
    static let exitDelay: TimeInterval = 0.1

    enum Behavior {
        /// The app accepts the request and exits `exitDelay` later, as most apps do.
        case terminate
        /// The app accepts the request but keeps running for now: a slow shutdown, or a
        /// "save changes?" prompt. The test decides when (or whether) it terminates.
        case keepRunning
        /// The request fails and the app keeps running.
        case fail(AppTerminationService.TerminationError)
        /// The app ends on its own between the quit decision and the request.
        case appEndsFirst
    }

    var behavior = Behavior.terminate
    private(set) var requests: [pid_t] = []
    private let scheduler: ManualScheduler

    init(scheduler: ManualScheduler) {
        self.scheduler = scheduler
    }

    func requestTermination(
        of app: QuitTargetApp,
        completion: @escaping (Result<Void, AppTerminationService.TerminationError>) -> Void
    ) {
        requests.append(app.processIdentifier)
        if case .appEndsFirst = behavior {
            (app as? FakeApp)?.isTerminated = true
        }

        // Like AppTerminationService.terminateApp: an app that already ended cannot be asked.
        guard !app.isTerminated else {
            completion(.failure(.appNotRunning))
            return
        }

        switch behavior {
        case .terminate:
            let app = app as? FakeApp
            scheduler.schedule(after: Self.exitDelay) { app?.isTerminated = true }
            completion(.success(()))
        case .keepRunning:
            completion(.success(()))
        case .fail(let error):
            completion(.failure(error))
        case .appEndsFirst:
            break
        }
    }
}

final class FakeWindowState: WindowStateProviding {
    var currentSnapshot = WindowInspector.AppWindowSnapshot.noWindows
    /// Windows that no longer exist. Every other window is alive.
    var deadWindows: Set<AnyHashable> = []

    func snapshot(for app: QuitTargetApp) -> WindowInspector.AppWindowSnapshot {
        currentSnapshot
    }

    func isWindowAlive(_ windowID: AnyHashable) -> Bool {
        !deadWindows.contains(windowID)
    }

    /// A destroyed element answers `.invalidUIElement` from the moment its notification arrives.
    func markClosed(_ windowID: AnyHashable) {
        deadWindows.insert(windowID)
    }

    func markCreated(_ windowID: AnyHashable) {
        deadWindows.remove(windowID)
    }
}

/// A manual clock. Work runs only when a test advances time, in due order.
final class ManualScheduler: QuitScheduling {
    private struct Item {
        let due: TimeInterval
        let sequence: Int
        let work: () -> Void
    }

    private var items: [Item] = []
    private var nextSequence = 0
    private(set) var now: TimeInterval = 0

    var pendingWorkCount: Int { items.count }

    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        items.append(Item(due: now + delay, sequence: nextSequence, work: work))
        nextSequence += 1
    }

    func advance(by interval: TimeInterval) {
        guard interval >= 0 else {
            Issue.record("advance(by: \(interval)): the clock cannot go backwards")
            return
        }
        let target = now + interval
        while let next = items
            .filter({ $0.due <= target + 1e-9 })
            .min(by: { ($0.due, $0.sequence) < ($1.due, $1.sequence) }) {
            items.removeAll { $0.sequence == next.sequence }
            now = max(now, next.due)
            next.work()
        }
        now = target
    }

    /// Runs everything scheduled, including work scheduled while running. Records an issue if
    /// work keeps scheduling more work, instead of stopping silently.
    func runUntilIdle() {
        let maximumRounds = 1_000
        for _ in 0..<maximumRounds {
            guard let latest = items.map(\.due).max() else { return }
            advance(by: max(0, latest - now))
        }
        if !items.isEmpty {
            Issue.record("runUntilIdle: work still scheduled after \(maximumRounds) rounds; something reschedules itself forever")
        }
    }
}

extension WindowInspector.AppWindowSnapshot {
    static let noWindows = Self(accessibilityStandardWindowCount: 0, onScreenWindowCount: 0)
}

// MARK: - Tests

/// Serialized so every test can reuse one defaults suite: macOS keeps an empty plist in
/// ~/Library/Preferences for each suite ever written, so a fresh name per test would leave one
/// file behind per test case and run.
@Suite("WindowEventHandler decisions", .serialized)
final class WindowEventHandlerTests {
    let app = FakeApp()
    let scheduler = ManualScheduler()
    let terminator: FakeTerminator
    let windowState = FakeWindowState()
    let preferences: PreferencesManager
    let history: QuitHistoryStore
    let handler: WindowEventHandler

    private let defaults: UserDefaults
    private let suiteName: String
    private let directoryURL: URL

    private let gracePeriod = WindowEventHandler.Timing.windowReplacementGracePeriod
    private let recheckInterval = WindowEventHandler.Timing.lastWindowRecheckInterval
    private let recheckCount = WindowEventHandler.Timing.lastWindowRecheckCount

    init() {
        terminator = FakeTerminator(scheduler: scheduler)
        suiteName = "com.redbuttonquit.window-event-handler-tests"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        preferences = PreferencesManager(userDefaults: defaults, managesLoginItem: false)
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowEventHandlerTests-\(UUID().uuidString)", isDirectory: true)
        history = QuitHistoryStore(directoryURL: directoryURL, preferences: preferences)
        handler = WindowEventHandler(
            terminationService: terminator,
            history: history,
            preferences: preferences,
            windowState: windowState,
            scheduler: scheduler
        )
    }

    deinit {
        history.flush()
        try? FileManager.default.removeItem(at: directoryURL)
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private var outcomes: [QuitEvent.Outcome] { history.events.map(\.outcome) }

    private func open(_ window: String, kind: WindowInspector.WindowElementKind = .standard) {
        windowState.markCreated(window)
        handler.handleWindowCreated(for: app, windowID: window, kind: kind)
    }

    /// Like production: the closed window is gone (`.invalidUIElement`) when the handler hears.
    private func close(_ window: String) {
        windowState.markClosed(window)
        handler.handleWindowDestroyed(for: app, windowID: window)
    }

    // MARK: Tracking

    /// Bugs 1 and 2: tooltips, hover cards, fullscreen overlays and web content nodes all raise
    /// destroyed events. Only a window the handler knows as a standard window may start a quit.
    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func destroyedEventForUntrackedElementIsIgnored(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        open("A")

        close("tooltip")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    /// Enumeration only sees the current Space, so a window missing from it may still exist.
    @Test func windowDiscoveryMergesIntoTrackedSetAndNeverRemovesWindows() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        handler.handleWindowsDiscovered(for: app, windowIDs: ["A", "B"])
        open("C")
        // B and C moved to other Spaces; this enumeration sees only A.
        handler.handleWindowsDiscovered(for: app, windowIDs: ["A"])

        close("A")
        close("C")
        scheduler.runUntilIdle()
        #expect(terminator.requests.isEmpty, "B is still open on another Space")

        close("B")
        scheduler.runUntilIdle()
        #expect(terminator.requests == [app.processIdentifier])
    }

    /// A window can vanish without a destroyed event that matches it. Such a stale entry must
    /// not keep the app alive forever.
    @Test func livenessPruningDropsDeadTrackedWindowsSoTheyDoNotBlockQuit() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")
        open("B")
        windowState.deadWindows.insert("B")

        close("A")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
    }

    // MARK: Preferences and protected apps

    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func disabledHandlerDoesNothing(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        preferences.isEnabled = false
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    /// Protected apps raise window events constantly and must stay silent, not even "skipped".
    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func protectedAppIsSilent(mode: PreferencesManager.QuitMode) {
        let finder = FakeApp(processIdentifier: 101, bundleIdentifier: "com.apple.finder", localizedName: "Finder")
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        handler.handleWindowCreated(for: finder, windowID: "Finder window", kind: .standard)

        handler.handleWindowDestroyed(for: finder, windowID: "Finder window")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func excludedAppRecordsSkippedAtDecisionBoundary(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        // The exclusion list is read when the decision is made, not when the window closed.
        preferences.addExclusion(app.bundleIdentifier!)
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes == [.skippedExcluded])
    }

    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func excludedAppDoesNotRecordCancellation(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        preferences.addExclusion(app.bundleIdentifier!)
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        open("replacement", kind: .otherWindow)
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    // MARK: Replacement windows (fullscreen / playback transitions)

    @Test func lastWindowLiveReplacementAtFinalCheckPreventsQuitAndRecordsCancelled() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod / 2)
        open("replacement", kind: .otherWindow)
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes == [.cancelled])
    }

    /// Bug 3: closing a fullscreen window plays a transition that creates short-lived windows.
    /// Only a replacement that still exists at the check proves the close was not final.
    @Test func lastWindowReplacementThatDiesBeforeCheckDoesNotPreventQuit() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod / 4)
        open("transition", kind: .otherWindow)
        scheduler.advance(by: gracePeriod / 4)
        windowState.deadWindows.insert("transition")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    // MARK: Re-checks while a transition settles

    /// A fullscreen-exit animation can keep a window on screen for a moment after the close.
    @Test func lastWindowQuitsAtLaterRecheckWhenSnapshotClearsAfterTransition() {
        #expect(recheckCount >= 1, "lastWindow must re-check at least once")
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .init(accessibilityStandardWindowCount: 0, onScreenWindowCount: 1)
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod)
        #expect(terminator.requests.isEmpty, "Still animating at the first check")
        #expect(scheduler.pendingWorkCount == 1, "A re-check must follow the first decision")

        scheduler.advance(by: recheckInterval * Double(max(0, recheckCount - 1)))
        #expect(terminator.requests.isEmpty, "Still animating at every check but the last")
        #expect(scheduler.pendingWorkCount == 1, "The final check is still to come")

        windowState.currentSnapshot = .noWindows
        scheduler.advance(by: recheckInterval)
        #expect(terminator.requests == [app.processIdentifier])
    }

    /// Literal times on purpose: with the constants changed this still demands a decision at 1 s
    /// and another at 2 s.
    @Test func lastWindowDecidesAtLeastTwiceBeforeGivingUp() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .init(accessibilityStandardWindowCount: 0, onScreenWindowCount: 1)
        open("A")

        close("A")
        scheduler.advance(by: 1.0)
        #expect(terminator.requests.isEmpty, "CoreGraphics still shows the window at 1 s")

        windowState.currentSnapshot = .noWindows
        scheduler.advance(by: 1.0)
        #expect(terminator.requests == [app.processIdentifier], "Clear at 2 s")
    }

    /// Focus moves right after a close, and the monitor re-enumerates. Accessibility can still
    /// list the closing window then; it is dead by the decision and must not keep the app alive.
    @Test func closedWindowRelistedDuringGracePeriodDoesNotBlockQuit() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: 0.2)
        handler.handleWindowsDiscovered(for: app, windowIDs: ["A"])
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    /// A tracked window can appear after the last one closed and close again within the grace
    /// period. Its close restarts the decision, but a replacement window created after the first
    /// close is still a window of the app: the restart must keep it.
    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func secondCloseKeepsTheLiveReplacementOfTheFirst(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: 0.2)
        open("R", kind: .otherWindow)
        open("B")
        scheduler.advance(by: 0.2)
        close("B")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty, "R is still open")
        #expect(outcomes == [.cancelled])
    }

    enum WindowSource: CaseIterable {
        case created
        case discoveredByEnumeration
    }

    @Test(arguments: WindowSource.allCases)
    func lastWindowNewTrackedStandardWindowDuringPendingPeriodAbortsQuit(source: WindowSource) {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod / 2)
        switch source {
        case .created:
            open("B")
        case .discoveredByEnumeration:
            handler.handleWindowsDiscovered(for: app, windowIDs: ["B"])
        }
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes == [.cancelled])
    }

    @Test func lastWindowReplacementAliveAtFirstCheckButGoneLaterDoesNotPreventQuit() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        open("transition", kind: .otherWindow)
        scheduler.advance(by: gracePeriod)
        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty, "Not final yet")

        windowState.deadWindows.insert("transition")
        scheduler.runUntilIdle()
        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    /// An untracked window on the current Space (or a window the APIs cannot classify) keeps the
    /// snapshot non-zero. That is not proof of a cancelled close, so nothing is recorded.
    @Test func lastWindowGivesUpSilentlyWhenSnapshotStaysNonZeroThroughFinalRecheck() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .init(accessibilityStandardWindowCount: 1, onScreenWindowCount: 1)
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod + recheckInterval * Double(recheckCount))
        #expect(terminator.requests.isEmpty)
        #expect(scheduler.pendingWorkCount == 0, "The final check must not schedule another")

        // Too late: the decision is over.
        windowState.currentSnapshot = .noWindows
        scheduler.runUntilIdle()
        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    // MARK: App lifecycle

    @Test func forgettingAppDropsItsPendingCheck() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")
        close("A")

        handler.forgetApp(processIdentifier: app.processIdentifier)
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    @Test func forgettingAppDropsItsTrackedWindows() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")
        open("B")

        handler.forgetApp(processIdentifier: app.processIdentifier)
        close("A")
        close("B")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty, "Forgotten windows are untracked")
    }

    // MARK: Termination guard (bug 4)

    /// Bug 4: an app that is shutting down keeps closing (and sometimes creating and listing)
    /// windows. None of that may start a second quit or write a second history entry.
    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func windowEventsWhileQuittingDoNotStartAnotherQuit(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .keepRunning
        open("A")
        close("A")
        scheduler.advance(by: gracePeriod)
        #expect(terminator.requests == [app.processIdentifier])

        open("C")
        handler.handleWindowsDiscovered(for: app, windowIDs: ["D"])
        close("C")
        close("D")
        // Long enough for every decision those closes could have started.
        scheduler.advance(by: gracePeriod + recheckInterval * Double(recheckCount))
        #expect(terminator.requests == [app.processIdentifier], "Only the first quit is requested")

        app.isTerminated = true
        scheduler.runUntilIdle()
        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    /// The guard ends at the first poll that sees the app gone, not at the last poll 10 s later.
    @Test func quitIsConfirmedAtFirstPollAfterTermination() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: 1.0)
        #expect(outcomes == [.pending])

        scheduler.advance(by: 0.5)
        #expect(outcomes == [.quit])
    }

    /// The app ended during the grace period (the user quit it, it crashed, or an earlier request
    /// of ours ended it). Nothing is left to quit, and "failed: Application is not running" would
    /// be a false entry, so nothing is requested or recorded.
    @Test(arguments: PreferencesManager.QuitMode.allCases)
    func appThatEndedBeforeTheDecisionIsNeitherQuitNorRecorded(mode: PreferencesManager.QuitMode) {
        preferences.quitMode = mode
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        app.isTerminated = true
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    /// If the app still ends between the decision and the request, the terminator reports
    /// `.appNotRunning`. The app is gone as decided, so the poll confirms the quit.
    @Test func appEndingAsTheQuitIsRequestedIsConfirmedNotFailed() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .appEndsFirst
        open("A")

        close("A")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    /// The guard must not hide real failures, such as a failed AppleScript fallback.
    @Test func genuineTerminationFailureIsRecordedAsFailed() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .fail(.appleScriptFailed("User canceled."))
        open("A")

        close("A")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.failed])
        #expect(history.events.first?.detail == "AppleScript failed: User canceled.")
    }

    /// The monitor forgets an app when it terminates. A relaunched app that gets the same PID
    /// must be handled like any other app, not ignored forever.
    @Test func forgettingAppReleasesTheGuardForARelaunchWithTheSamePID() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .keepRunning
        open("A")
        close("A")
        scheduler.advance(by: gracePeriod)
        #expect(terminator.requests == [app.processIdentifier])

        handler.forgetApp(processIdentifier: app.processIdentifier)
        let relaunched = FakeApp(processIdentifier: app.processIdentifier)
        handler.handleWindowsDiscovered(for: relaunched, windowIDs: ["X"])
        handler.handleWindowDestroyed(for: relaunched, windowID: "X")
        scheduler.advance(by: gracePeriod)

        #expect(terminator.requests == [app.processIdentifier, app.processIdentifier])
    }

    /// The forgotten app's request still settles later (its history entry needs an outcome).
    /// That must not release the guard the relaunched app's own request holds.
    @Test func oldRequestSettlingDoesNotReleaseTheGuardOfARelaunchWithTheSamePID() {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .keepRunning
        open("A")
        close("A")
        scheduler.advance(by: gracePeriod)

        handler.forgetApp(processIdentifier: app.processIdentifier)
        let relaunched = FakeApp(processIdentifier: app.processIdentifier)
        handler.handleWindowsDiscovered(for: relaunched, windowIDs: ["X", "Y"])
        handler.handleWindowDestroyed(for: relaunched, windowID: "X")
        scheduler.advance(by: gracePeriod)
        #expect(terminator.requests == [app.processIdentifier, app.processIdentifier])

        // The first request gives up (.stillRunning) while the relaunch is still quitting.
        let lastPoll = WindowEventHandler.Timing.terminationPollDelays.last!
        scheduler.advance(by: lastPoll - gracePeriod + 0.5)
        handler.handleWindowDestroyed(for: relaunched, windowID: "Y")
        scheduler.advance(by: gracePeriod)

        #expect(terminator.requests == [app.processIdentifier, app.processIdentifier])
    }

    /// The app refused to quit (for example, the user cancelled its "save changes?" prompt).
    /// Once the poll gives up, closing a window can quit it again, with or without history.
    @Test(arguments: [true, false])
    func appStillRunningAfterThePollWindowCanBeQuitAgain(recordHistory: Bool) {
        preferences.quitMode = .lastWindow
        preferences.recordHistory = recordHistory
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .keepRunning
        open("A")
        close("A")
        scheduler.advance(by: gracePeriod + WindowEventHandler.Timing.terminationPollDelays.last!)
        #expect(terminator.requests == [app.processIdentifier])

        terminator.behavior = .terminate
        open("B")
        close("B")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier, app.processIdentifier])
        #expect(outcomes == (recordHistory ? [.quit, .stillRunning] : []))
    }

    @Test func appWhoseQuitFailedCanBeQuitAgain() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        terminator.behavior = .fail(.appleScriptFailed("User canceled."))
        open("A")
        close("A")
        scheduler.advance(by: gracePeriod)
        #expect(outcomes == [.failed])

        terminator.behavior = .terminate
        open("B")
        close("B")
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier, app.processIdentifier])
        #expect(outcomes == [.quit, .failed])
    }

    // MARK: anyWindow

    /// Bug 2: Chromium creates and destroys elements right after launch. None of them is a
    /// standard window, so "Quit on Any Window Close" must not react.
    @Test(arguments: [
        WindowInspector.WindowElementKind.nonWindow,
        .otherWindow,
        .unknown
    ])
    func anyWindowLaunchNoiseNeverQuits(noiseKind: WindowInspector.WindowElementKind) {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        open("noise", kind: noiseKind)
        close("noise")
        close("hover card")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    /// Each close of a tracked window restarts the decision; the earlier close's decision is void.
    @Test func secondCloseRestartsTheGracePeriod() {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .noWindows
        handler.handleWindowsDiscovered(for: app, windowIDs: ["A", "B"])

        close("A")
        scheduler.advance(by: 0.6)
        close("B")
        scheduler.advance(by: 0.6)
        #expect(terminator.requests.isEmpty, "Decided 1 s after the second close, not the first")

        scheduler.advance(by: 0.4)
        #expect(terminator.requests == [app.processIdentifier])
    }

    /// Only real windows can be replacements. Elements that are not windows, or that are gone
    /// before they can be classified, must not cancel the quit.
    @Test(arguments: [WindowInspector.WindowElementKind.nonWindow, .unknown])
    func nonWindowCreatedDuringGracePeriodDoesNotCancel(kind: WindowInspector.WindowElementKind) {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        open("tooltip", kind: kind)
        scheduler.runUntilIdle()

        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.quit])
    }

    @Test func anyWindowClosingTrackedStandardWindowQuitsAfterGracePeriod() {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .init(accessibilityStandardWindowCount: 1, onScreenWindowCount: 1)
        open("A")
        open("B")

        close("A")
        scheduler.advance(by: gracePeriod - 0.01)
        #expect(terminator.requests.isEmpty)

        scheduler.advance(by: 0.01)
        #expect(terminator.requests == [app.processIdentifier], "Other windows do not matter")
        scheduler.runUntilIdle()
        #expect(outcomes == [.quit])
    }

    /// Fullscreen video replaces its window: a replacement that is still alive cancels the quit.
    /// One that already disappeared again does not.
    @Test(arguments: [true, false])
    func anyWindowReplacementCancelsOnlyWhileAlive(replacementAliveAtCheck: Bool) {
        preferences.quitMode = .anyWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        open("fullscreen video", kind: .otherWindow)
        if !replacementAliveAtCheck {
            windowState.deadWindows.insert("fullscreen video")
        }
        scheduler.runUntilIdle()

        if replacementAliveAtCheck {
            #expect(terminator.requests.isEmpty)
            #expect(outcomes == [.cancelled])
        } else {
            #expect(terminator.requests == [app.processIdentifier])
            #expect(outcomes == [.quit])
        }
    }

    // MARK: lastWindow

    @Test func lastWindowQuitsAfterGracePeriodWhenLastTrackedWindowCloses() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .noWindows
        open("A")

        close("A")
        scheduler.advance(by: gracePeriod - 0.01)
        #expect(terminator.requests.isEmpty)

        scheduler.advance(by: 0.01)
        #expect(terminator.requests == [app.processIdentifier])
        #expect(outcomes == [.pending])

        scheduler.runUntilIdle()
        #expect(outcomes == [.quit])
    }

    @Test func lastWindowClosingOneOfTwoTrackedWindowsDoesNothing() {
        preferences.quitMode = .lastWindow
        windowState.currentSnapshot = .init(accessibilityStandardWindowCount: 1, onScreenWindowCount: 1)
        open("A")
        open("B")

        close("A")

        #expect(scheduler.pendingWorkCount == 0, "No quit check may be pending")
        scheduler.runUntilIdle()
        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }

    /// Bug 1: AX and CoreGraphics only see the current Space, so a fullscreen window on its own
    /// Space is missing from the snapshot. The handler still knows it and must not quit.
    @Test func lastWindowTrackedWindowOnAnotherSpacePreventsQuit() {
        preferences.quitMode = .lastWindow
        // Enumerated while the app was active on its fullscreen Space.
        handler.handleWindowsDiscovered(for: app, windowIDs: ["fullscreen"])
        open("A")
        // Back on the desktop Space: neither API sees the fullscreen window.
        windowState.currentSnapshot = .noWindows

        close("A")
        scheduler.runUntilIdle()

        #expect(terminator.requests.isEmpty)
        #expect(outcomes.isEmpty)
    }
}

// MARK: - Fake fidelity

/// The fakes must behave like what they replace, or the decision tests prove less than they claim.
@Suite("Fake fidelity")
struct FakeFidelityTests {
    /// `NSRunningApplication.terminate()` returns before the app exits. Bug 4 lives in that gap:
    /// a quitting app keeps closing windows. The default fake must reproduce the gap.
    @Test func requestedAppIsStillRunningWhenTheRequestReturns() {
        let scheduler = ManualScheduler()
        let terminator = FakeTerminator(scheduler: scheduler)
        let app = FakeApp()
        var result: Result<Void, AppTerminationService.TerminationError>?

        terminator.requestTermination(of: app) { result = $0 }

        #expect(result.map { if case .success = $0 { true } else { false } } == true)
        #expect(!app.isTerminated)
        scheduler.runUntilIdle()
        #expect(app.isTerminated)
    }

    /// In production a destroyed element answers `.invalidUIElement` from then on.
    @Test func windowClosedThroughTheHelperIsGone() {
        let windowState = FakeWindowState()
        windowState.markClosed("A")
        #expect(!windowState.isWindowAlive("A"))

        windowState.markCreated("A")
        #expect(windowState.isWindowAlive("A"), "Created again: alive")
    }

    /// A test that runs scheduled work "until idle" must not pass silently when the work never
    /// settles.
    @Test func runUntilIdleReportsWorkThatNeverSettles() {
        let scheduler = ManualScheduler()
        func reschedule() {
            scheduler.schedule(after: 1) { reschedule() }
        }
        reschedule()

        withKnownIssue {
            scheduler.runUntilIdle()
        }
    }

    @Test func advancingTheClockBackwardsIsReported() {
        let scheduler = ManualScheduler()
        withKnownIssue {
            scheduler.advance(by: -1)
        }
        #expect(scheduler.now == 0)
    }
}

// MARK: - Window identity

/// The production window ID wraps an AXUIElement. AX hands out a new reference for the same
/// window in every callback and query, so identity must come from CFEqual/CFHash, not from the
/// reference. Tested with NSMutableString, another CF-bridged type whose equal values are
/// distinct objects, so no Accessibility function is called here (KI-007).
@Suite("Window identity")
struct CFObjectKeyTests {
    @Test func distinctButCFEqualObjectsAreTheSameKey() {
        let first = NSMutableString(string: "window-1")
        let second = NSMutableString(string: "window-1")
        #expect(first !== second)

        #expect(CFObjectKey(first) == CFObjectKey(second))
        #expect(CFObjectKey(first).hashValue == CFObjectKey(second).hashValue)
        #expect(Set([CFObjectKey(first), CFObjectKey(second)]).count == 1)
        #expect(AnyHashable(CFObjectKey(first)) == AnyHashable(CFObjectKey(second)))
    }

    @Test func differentObjectsAreDifferentKeys() {
        let first = NSMutableString(string: "window-1")
        let second = NSMutableString(string: "window-2")

        #expect(CFObjectKey(first) != CFObjectKey(second))
        #expect(Set([CFObjectKey(first), CFObjectKey(second)]).count == 2)
    }
}

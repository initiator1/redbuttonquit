# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

RedButtonQuit is a macOS menu bar utility that quits applications when their last window is closed (mimicking Windows behavior). It uses the macOS Accessibility API to monitor window events system-wide.

- **Bundle ID:** `com.redbuttonquit.app`
- **Requirements:** Xcode 16+ (the tests use Swift Testing), macOS 14+
- **Key constraint:** Cannot be distributed via Mac App Store because Accessibility API requires disabling App Sandbox.

## Build & Development Commands

```bash
# Build release version
make build          # or: make release

# Build debug version
make debug

# Build and run debug version
make run

# Run tests
make test
# Or full command:
xcodebuild test -project RedButtonQuit.xcodeproj -scheme RedButtonQuit -destination 'platform=macOS'

# Debug and test-host builds intentionally use com.redbuttonquit.app.debug so
# local tests cannot invalidate the installed app's Accessibility authorization.

# Clean build artifacts
make clean

# Distribution pipeline
make archive        # Create xcarchive
make export         # Export app from archive
make notarize       # Notarize (requires credentials)
make staple         # Staple notarization ticket
make dmg            # Create DMG
make release-full   # Full distribution pipeline

# Version bumping (edits Info.plist via PlistBuddy)
make bump-patch     # 1.0.0 → 1.0.1
make bump-minor     # 1.0.x → 1.1.0
make bump-major     # 1.x.x → 2.0.0
make bump-build     # Increment build number
```

Open in Xcode: `open RedButtonQuit.xcodeproj`

## Architecture

### Service Initialization Chain

`RedButtonQuitApp` (SwiftUI `@main`) → `AppDelegate` (via `@NSApplicationDelegateAdaptor`) → constructs the service graph:

```
AppDelegate.setupServices()
  ├─ AppTerminationService (no deps)
  ├─ QuitHistoryStore.shared (file-backed history)
  └─ WindowEventHandler (owns terminationService and history; preferences, window state
       and scheduler default to the production implementations)
       └─ AccessibilityMonitor (weak ref to the handler, through `WindowEventHandling`)
```

All three services are retained by `AppDelegate`. The monitor is the only component that interacts with the OS accessibility layer. `AppDelegate` subscribes to `PreferencesManager.shared.$isEnabled` via Combine to start/stop monitoring dynamically.

### AX Callback Bridge (Critical Pattern)

`AccessibilityMonitor` uses a C function callback (`accessibilityCallback`) required by `AXObserverCreate`. Each observed app has an `ObserverContext` (the observed app, its PID and a weak reference to the monitor), owned by the app's `AppObserver` record and passed to `AXObserverAddNotification` as `Unmanaged.passUnretained(context).toOpaque()` by `AXObservationStarter`. The pointer stays valid because `stopObserving` stops the observation (run-loop source and notifications removed) on the main thread before the record, and with it the context, is released. The callback is thin glue: it reads the element's PID synchronously (`AXUIElementGetPid`, nil when that fails) and dispatches to the main queue with `[weak monitor]` to avoid retain cycles. On the main queue, `handleNotification` asks the pure `AccessibilityMonitor.route(notification:elementPID:deliveredBy:registered:)` what to do. It drops the notification unless the delivering context is the one currently registered for the PID (not a removed or replaced observer) and the element's PID equals the observed PID (`shouldForwardNotification`, KI-009). Otherwise it names the handler call and the context's stored app, never an app resolved from an element's PID. Only then are the element's window ID and kind computed. These are `accessibilityCallback` and `AXObservationStarter` at the end of `AccessibilityMonitor.swift`. By the time the main-queue block runs, a destroyed element can no longer be queried, so nothing may classify it there (KI-008).

### Data Flow

1. `AccessibilityMonitor` sends startup apps and launched apps through the same eligibility check. It accepts only `.regular` apps with an `APPL` bundle outside extension, plug-in, XPC-service, and system-framework paths.
2. Each accepted app gets an `AXObserver` for `kAXUIElementDestroyedNotification`, `kAXWindowCreatedNotification` and `kAXFocusedWindowChangedNotification`; one list (`observedNotifications`) is used to add and to remove them. `NSWorkspace` launch/terminate notifications add or remove observers dynamically. Removing an observer (app terminated, or monitoring stopped) also makes the handler forget that PID. A notification counts only when its element belongs to the observed process; remote-hosted helper UI is dropped (KI-009).
3. `WindowEventHandler` keeps, per observed app, a set of **tracked standard windows** (opaque `Hashable` IDs; in production `AXWindowID`, which compares `AXUIElement`s with `CFEqual`/`CFHash`). The monitor feeds it: an enumeration of `kAXWindowsAttribute` when the observer is created, when the app activates (`NSWorkspace.didActivateApplicationNotification`) and when its focused window changes, plus every created window with its kind. Enumeration only sees the current Space, so it is merged in and never replaces the set. Enumeration and liveness probes run synchronously on the main thread, so each of their Accessibility queries waits at most `WindowInspector.messagingTimeout` (0.3 s, KI-008)
4. On a destroyed event → `WindowEventHandler.handleWindowDestroyed()` ignores everything that is not a tracked standard window (tooltips, hover cards, overlays, web content). Then it checks: enabled? protected (silent)? It prunes tracked windows that no longer exist (`WindowInspector.isAlive(roleQueryResult:)`: only `.invalidUIElement` from `kAXRoleAttribute` means gone; `.cannotComplete`, which includes a timeout, keeps the window), then applies the quit mode
5. `lastWindow`: if another live tracked window remains, nothing happens. Otherwise the handler decides 1 s, 2 s and 3 s after the close (`WindowEventHandler.Timing`). It quits when no live tracked window and no live replacement window (any real AX window created since the close) exists and the `WindowInspector` snapshot proves zero windows on the current Space. At the final check a remaining window records `.cancelled`; a snapshot that only showed untracked windows gives up silently. A tracked window that closes while a decision is pending restarts the decision, which keeps the replacement windows seen since the earlier close
6. `anyWindow`: one decision 1 s after the close: quit unless a live replacement window exists (then `.cancelled`). In both modes a replacement that already disappeared again (fullscreen-exit transition) does not block the quit
7. A decision for an app that already terminated (quit by the user, crashed, or ended by an earlier request) does nothing and records nothing. At the quit decision, the handler checks the current user exclusion list and records excluded decisions
8. If conditions are met → `AppTerminationService.terminateApp()` sends `NSRunningApplication.terminate()` with AppleScript fallback
9. `QuitHistoryStore` records the request as pending, then the handler polls `isTerminated` for up to ten seconds
10. The history reports a quit only after a poll confirms that the app terminated
11. Termination guard: from the request until it settles (terminated, `.stillRunning` after the last poll, or `.failed`), that app's closes start no decision. A quitting app closes its windows, and in 1.1.2 each close started another quit, which failed with "Application is not running" next to the real quit. A terminator result of `.appNotRunning` is left to the poll instead of being recorded as `.failed`; real failures, such as a failed AppleScript fallback, are still recorded. Forgetting the app also releases the guard, so a relaunch that reuses the PID is handled normally, while the forgotten request's polls still resolve its history entry. Settling a request releases only its own guard

The decision logic makes no Accessibility calls. It reaches the system only through the seams in `WindowEventHandlerDependencies.swift` (`QuitTargetApp`, `AppTerminating`, `WindowStateProviding`, `QuitScheduling`), which `WindowEventHandlerTests` replaces with fakes and a manual clock.

The monitor's wiring has its own seams in `AccessibilityMonitorDependencies.swift`: `WindowEventHandling` (what it reports; `WindowEventHandler` conforms), `WindowEnumerating` (window enumeration) and `AppObservationStarting`/`AppObservation` (AXObserver creation and removal), plus the workspace `NotificationCenter` passed to `init`. `AccessibilityMonitor(eventHandler:)` keeps the production defaults. `startObserving(_:)`, `stopObserving(processIdentifier:)`, `beginMonitoring(runningApplications:)` (everything `startMonitoring` does after the permission check) and `handleNotification` are internal so `AccessibilityMonitorWiringTests` can drive them. Untested Accessibility glue remains: the C callback (refcon, `AXUIElementGetPid`, main-queue hop), `AXObservationStarter`/`AXAppObservation`, and the AX queries in `WindowInspector` (`enumerateWindows`, `classify`, `roleQueryResult`). Their decisions are pure functions with unit tests: `route`, `isAlive(roleQueryResult:)`, `enumeration(of:classify:)` and `SystemWindowStateProvider.isWindowAlive(_:roleQueryResult:)`.

### Window Counting

`WindowInspector` owns window classification and snapshots. Accessibility counts standard windows, while CoreGraphics provides a layer-zero on-screen fallback for fullscreen/playback windows that temporarily use a nonstandard AX subrole. Sheets, dialogs, panels, and overlay layers remain excluded.

Both APIs only see the current Space: a fullscreen window on its own Space is missing from both (KI-008). The snapshot is therefore only the last safety net in `lastWindow` mode. Whether a window remains is decided by the tracked-window set, and the liveness probe checks a tracked window on any Space. The AX count is proven only when every listed window answered (`WindowEnumeration.provenStandardWindowCount`); a window that did not answer in time makes it nil, so a timeout never reads as "no windows".

### Singletons

- `PreferencesManager.shared` — all preferences via `UserDefaults`, `@Published` properties with Combine observation
- `QuitHistoryStore.shared` — up to 200 local quit decisions in `~/Library/Application Support/RedButtonQuit/history.json`
- `OnboardingWindowController.shared` — manages the onboarding NSWindow (wraps SwiftUI `OnboardingView` in `NSHostingView`)

### UI Structure

- **App scene**: `MenuBarExtra` with `.menu` style → `AppMenu` (SwiftUI view rendered as native menu)
- **Settings**: SwiftUI `Settings` scene → `PreferencesView` (4 tabs: General, Exclusions, History, About)
- **Recent history**: `AppMenu` shows up to ten confirmed quits, still-running results, or failures
- **Onboarding**: 6-step wizard shown via `OnboardingWindowController.showIfNeeded()` on first launch (0.5s delay)
- **Permission polling**: `PermissionChecker` (ObservableObject) polls `isAccessibilityEnabled()` every 0.5s during onboarding permission step

## Code Conventions

- **Debug logging**: `#if DEBUG print(...)` guards throughout — no logging framework
- **Preference keys**: Fully qualified reverse-domain format (`com.redbuttonquit.isEnabled`)
- **Protected apps**: Hardcoded in `PreferencesManager.systemProtectedApps` (static `Set<String>`)
- **App icon**: `Resources/AppIcon.icon` (Icon Composer layers) is the primary icon on macOS 26+; `Assets.xcassets/AppIcon.appiconset` is the classic fallback for macOS 14-15 and must keep transparent margins (824 px body on a 1024 canvas). Never bake a rounded tile into the artwork. `site/icon-*.png` export from the classic set
- **Error handling**: `AppTerminationService.TerminationError` enum with `LocalizedError` conformance

## Known Issues

**KI-001: Login Item Path Registration**
When "Launch at Login" is enabled while running from a non-production location (e.g., Xcode DerivedData), the login item silently fails after macOS restart. The app must be installed to `/Applications` before enabling this feature. See README FAQ for user-facing fix instructions.

**KI-002: TCC Grant Broke On Every Rebuild — RESOLVED by Developer ID signing**
While the app was ad-hoc signed, TCC had no stable identity to key on and pinned the grant to
the exact code hash. Each rebuild produced a new hash, so the System Settings toggle kept
reading **on** while the app was denied at runtime — windows closed, nothing quit, no error
anywhere.

Release is now signed with `Developer ID Application: INITIATOR LLC (MDWFZC6396)`, and the
stored TCC requirement is identity-based:

```
anchor apple generic and identifier "com.redbuttonquit.app" and (... certificate leaf[subject.OU] = MDWFZC6396)
```

Verified end to end: rebuilt with a different cdhash, reinstalled without any reset, permission
stayed granted and the app still quit TextEdit on last-window close.

**Do not reintroduce a `tccutil reset` into `make install`.** It was scaffolding for the ad-hoc
era and now just forces pointless re-granting. `make reset-permission` exists for the rare cases
(switching signing identity, or a TCC record macOS has corrupted).

`isAccessibilityEnabled()` still probes Finder rather than trusting `AXIsProcessTrusted()`.
Keep it — it is what makes the Debug build and any future identity change fail honestly.

**KI-003: Deleted Accessibility Entry Leaves No Recovery Path (fixed in-app)**
Removing RedButtonQuit's row from System Settings → Privacy & Security → Accessibility while
the app is running leaves it unable to recover on its own. macOS pins a process's accessibility
verdict for the process lifetime, and opening the pane shows no row to toggle.

The trigger is two rows that look identical. See KI-004.

**Fix:** the UI exposes exactly one action, "Grant Accessibility Permission…", wired to
`AccessibilityMonitor.beginPermissionRecovery()`. It always relaunches, passing
`--request-accessibility`; the fresh process calls `AXIsProcessTrustedWithOptions` (recreating
the row) and opens the pane. Relaunching unconditionally is what lets one button work from
every state, so **do not add a separate "restart" affordance** — the user can't be asked to
diagnose which state they're in.

Ordinary launches without the flag prompt but never open System Settings, so a user who
declines isn't ambushed at every login. Onboarding keeps `presentAccessibilityRequest()`
without a relaunch: that process just started, so its row already exists, and relaunching
would throw the user back to step 1 of the wizard.

The shell relaunch waits for the current PID to exit before calling `open -n`. Without the
wait, `open` reactivates the dying instance and the user is left with no app at all.

**KI-004: Test Host Appeared as a Second "RedButtonQuit.app"**
The Debug product used to be named `RedButtonQuit.app` too, so the test host
(`com.redbuttonquit.app.debug`) showed up in the Accessibility list under a label identical to
the real app's. Users delete the wrong one — that is how KI-003 gets triggered in practice.

**Fix:** the Debug configuration sets `PRODUCT_NAME = RedButtonQuitDebug` (with
`PRODUCT_MODULE_NAME = RedButtonQuit` so `@testable import RedButtonQuit` still resolves), and
the Debug `TEST_HOST` points at `RedButtonQuitDebug.app`. Any row labeled `RedButtonQuit.app` is
now unambiguously the real app.

**KI-007: Test runs re-prompted for the Debug app — fixed 2026-09-28.** The Debug app was
ad-hoc signed, so TCC pinned its grant to one cdhash and every rebuild asked again, while the
toggle still read on. Two fixes, both needed: Debug (app and test targets) is signed with
`Apple Development: Douglas Baker (PHQ74HFWFP)`, team `MDWFZC6396`, so the grant is
identity-based; and Xcode-hosted processes never touch TCC. That means the XCTest host **and the
SwiftUI preview host** (`XCODE_RUNNING_FOR_PREVIEWS=1`), which Xcode relaunches as a full app
after every edit while the project is open; the preview host was the source of the prompts that
survived the first fix. `AppDelegate` returns immediately when `isHostedByXcode` (no services, no
onboarding window), and `AccessibilityMonitor.isAccessibilityEnabled()` returns false there
without calling any AX API. Verified: a test run starting with no
Debug row leaves no row. Live AX tests opt in with `TEST_RUNNER_RBQ_LIVE_AX_TESTS=1`. `make test`
no longer runs `tccutil reset`; it would only wipe a Debug grant given on purpose. The Apple
Development certificate expires 2027-02-03.

**KI-005: Helper Processes Entered Quit History — fixed for 1.1.1**
Startup observer setup filtered by activation policy, but the workspace launch path called
`createObserver` without that filter. macOS 27 reports the inspected settings extensions and
Open/Save panel XPC service as accessory processes, and WebKit content processes as prohibited.
The shared eligibility check now rejects non-regular processes and helper bundle structure,
package types, and system framework paths before observer creation. Do not replace this with
a bundle-identifier list. Helper names still reached the history in 1.1.2 through
remote-hosted elements, which this filter cannot see; see KI-009.

**KI-006: Routine Window Replacements Filled History — fixed for 1.1.1**
In `lastWindow` mode, a replacement window cancels a pending check even when other windows
remain open. The app still cancels the check as before, but it records the cancellation only
when the destroyed window was the last user-facing window. `anyWindow` mode still records each
cancelled pending quit. Since KI-008 a `lastWindow` check starts only after the last tracked
window closed, so the rule holds by construction.

**KI-008: Quits Around Spaces and Fullscreen Were Wrong — fixed 2026-12-01**
Seen with Brave (Chromium) on macOS 26.6 with 1.1.2:
1. Switching away from Brave's native-fullscreen Space quit Brave although its window still existed.
2. "Quit on Any Window Close" quit Brave about one second after every launch.
3. Closing Brave's fullscreen window with the red button often did not quit it.

The AX callback hops to the main queue, and by then a destroyed element can no longer be
queried. It classified as `.unknown`, which counted as a possible standard-window close, so
every destroyed element (tooltip, hover card, fullscreen toolbar overlay, web content node)
started a quit check. `anyWindow` then quit unless some window was created within the second
(2). `lastWindow` asked AX `kAXWindowsAttribute` and CG on-screen windows, which both see only
the current Space, so a fullscreen window on its own Space counted as zero (1). Any window created
during the grace period cancelled the check, including the short-lived windows of a fullscreen
transition (3; this mechanism is plausible but was not observed directly).

**Fix:** `WindowEventHandler` tracks each app's standard windows (enumeration on observer
creation, app activation and focused-window change; created windows of kind `.standard`). Only
the destruction of a tracked window starts a decision. A replacement window blocks the quit only
while it is still alive, and `lastWindow` re-checks at 1 s, 2 s and 3 s so fullscreen-exit
animations can finish. Do not go back to classifying destroyed elements: they cannot be queried
after the callback. Do not let an enumeration replace the tracked set: enumeration sees only the
current Space. A tracked window that closes while a decision is pending restarts it; the
restart keeps the replacement windows seen since the earlier close, or an app whose replacement
window is still open could quit (code review).

**Messaging timeout:** enumeration runs synchronously on the main thread for every app at
startup and again on every activation and focused-window change, and liveness probes run at every
decision. A hung app would block RedButtonQuit for the system default of about 6 s per query.
`WindowInspector.messagingTimeout` (0.3 s, set with `AXUIElementSetMessagingTimeout` on the app
element, every listed window and every probed window) bounds each query. A responsive app answers
in milliseconds; 0.3 s leaves room for one busy with a fullscreen transition. A timed-out query
returns `.cannotComplete`: the probe keeps the window alive, and an enumeration in which a listed
window did not answer still adds the windows that did, but leaves the AX count unknown. A timeout
can delay or prevent a quit, never cause one. The value must stay above 0, which means "use the
global default". Classifying a created window (`windowElementKind`) keeps the default timeout on
purpose: a timed-out replacement window would read `.unknown`, and "Quit on Any Window Close"
could then quit an app that just went fullscreen.

**Residual risk:** a window on another Space that existed before monitoring started
(RedButtonQuit launched, or the app was first observed, while that window was on another Space)
stays unknown until the user visits that Space and an activation or focus change re-enumerates.
Until then, closing another window of the same app on the current Space can still quit the app
in `lastWindow` mode: no other tracked window remains, and the snapshot sees only the current
Space.

Not verified without a live AX run: that `CFEqual` matches a destroyed element with the one
enumerated or created earlier for every app, and which AX subroles Chromium's
fullscreen-transition windows use. The opt-in
`AccessibilityMonitorTests.testLiveOwnWindowKeepsItsIdentityAndIsGoneAfterClose` checks the first
for an AppKit window of the test process; it has not been run yet. See also "Manual verification
for KI-008/KI-009".

**KI-009: Helper Processes Still Entered Quit History — fixed 2026-12-01**
Seen with 1.1.2 despite KI-005: the history listed quits of "Open and Save Panel Service (Brave
Browser)", "Displays (System Settings)" and "General (System Settings)". None of these helpers
had an observer. Their UI is remote-hosted inside an observed app, so its elements reached that
app's observer, and the callback took the PID from `AXUIElementGetPid(element)`, which names the
helper. `NSRunningApplication(processIdentifier:)` then returned the helper, which is neither
eligible (KI-005) nor protected, and it was quit.

**Fix:** each observer's refcon is an `ObserverContext` that holds the observed app and its PID.
The callback reads the element's PID; on the main queue `AccessibilityMonitor.route` (a pure
function with unit tests) forwards the notification only when that PID equals the observed PID
(`shouldForwardNotification`) and the context is still the one registered for the PID. A different
PID, `0` or `-1`, or a failed `AXUIElementGetPid` drops the notification. The handler gets the
context's stored app. Do not resolve the app from an element's PID again. Not verified without
a live AX run: that an app's own windows always report the app's PID. That holds for windows
created in-process; an app whose real windows were hosted by another process would now never be
quit, which is the safe failure.

## Testing Notes

- The Debug app/test host builds as `RedButtonQuitDebug.app` with bundle ID `com.redbuttonquit.app.debug`, keeping both its TCC record and its Accessibility-list label distinct from the installed Release app
- The test host never calls the Accessibility API, so test runs create no TCC row and never prompt (KI-007)
- Tests use isolated `UserDefaults` suites and never alter the live app's preferences or login item. Each test class uses one fixed suite name (`com.redbuttonquit.tests.preferences-manager`, `com.redbuttonquit.tests.quit-history-store`, `com.redbuttonquit.window-event-handler-tests`), emptied before and after every test. macOS keeps a plist in `~/Library/Preferences` for every suite name ever written, so per-test UUID names left one file per test and run; old `com.redbuttonquit.tests.<UUID>.plist` and `com.redbuttonquit.history-tests.<UUID>.plist` files are leftovers and can be deleted
- The live Accessibility tests run only with `TEST_RUNNER_RBQ_LIVE_AX_TESTS=1 xcodebuild test ...` and a granted Debug app; the remaining window-classification tests always run. There are two: the Finder window count, and `testLiveOwnWindowKeepsItsIdentityAndIsGoneAfterClose`, which opens an `NSWindow` in the test process, enumerates it twice through `WindowInspector.enumerateWindows`, observes the process's own destroyed notifications, closes the window, and checks `CFEqual` identity and `isElementAlive` going from true to false. It touches no other app. Its AX calls into the own process run on a background queue while the main thread turns its run loop, because the main thread is the one that answers them. It has never been run; watch its first run
- `AppTerminationServiceTests` validates protected apps cannot be terminated (uses real `NSRunningApplication` instances — Finder, Dock)
- `PreferencesManagerTests` and `AccessibilityMonitorTests` also exist
- `QuitHistoryStoreTests` use temporary directories and isolated `UserDefaults` suites
- `AccessibilityMonitorTests` (XCTest) cover helper-process eligibility, snapshot proof rules, which element kinds are windows, CoreGraphics filtering, and the two live tests
- `WindowEventHandlerTests` (Swift Testing) cover the quit decision (KI-008): tracking, both quit modes, replacement windows, re-checks, exclusions, forgetting terminated apps, and the termination guard (Data Flow 11). `FakeTerminator.behavior` simulates an app that quits, keeps running, fails, or ends before the request. Like `terminate()`, the default request returns before the app exits: the fake app exits `FakeTerminator.exitDelay` (0.1 s) later on the manual clock, so the bug-4 window is exercised by default. A window closed through the suite's `close` helper is also dead to `FakeWindowState`, as a destroyed element answers `.invalidUIElement`. `ManualScheduler.runUntilIdle` records an issue when scheduled work never settles, and `advance(by:)` rejects negative intervals; `FakeFidelityTests` pin these fake behaviors. They inject a fake app, terminator and window-state provider, a manual clock (`ManualScheduler`), an isolated `UserDefaults` suite and a temporary history directory. No Accessibility call, real sleep, or real termination. The production `AXWindowID` is `CFObjectKey<AXUIElement>`; its `CFEqual`/`CFHash` contract is tested with `NSMutableString` so no AX function runs
- `AccessibilityNotificationRoutingTests` (Swift Testing) cover `shouldForwardNotification` and `AccessibilityMonitor.route` (KI-009) as pure functions: remote-hosted and unreadable element PIDs and stale contexts are dropped, the identical observed app instance is delivered, and each observed notification maps to its handler call. No Accessibility call
- `AccessibilityMonitorWiringTests` (Swift Testing, `@MainActor`) drive the real `AccessibilityMonitor` with a fake handler, enumerator and observation starter and a private notification center. They cover `observedNotifications` (destroyed, window created, focused window changed) and their registration; discovery when an observer is created, on activation and on a focused-window change, for observed apps only; `forgetApp` when observation stops directly, through a terminate notification, or with `stopMonitoring`; `handleNotification` routing (helper PIDs and removed observers dropped, the observed app delivered, a created window's kind passed on); and that `ObserverContext` does not keep the monitor alive. Workspace notifications are posted from a main-queue block: the monitor observes on `queue: .main`, and posting from a Swift concurrency job would make the center wait for a main-queue operation that the job itself blocks. No Accessibility call, no AXObserver, no real app
- `WindowInspectorTests` (Swift Testing) cover the liveness rule (`isAlive(roleQueryResult:)`), `SystemWindowStateProvider`'s probe path with an `NSMutableString` stand-in element and a stubbed role query, the messaging timeout (above 0, at most 0.5 s), and enumeration completeness (a listed window that did not answer makes the count unknown). No Accessibility call
- Real window monitoring tests are difficult to automate; manual testing recommended for accessibility features
- `make test-cli` runs the tests with only the Command Line Tools (no Xcode, no XCTest). The SwiftPM package in `Tools/CLTTests` compiles `RedButtonQuit/Core` (symlinked) as module `RedButtonQuit` and runs `RedButtonQuitTests/` (symlinked) unchanged. It prints a per-class summary and exits non-zero on failure, and also when no test ran (a filter that matches nothing). Select Swift Testing tests with `swift test` arguments: `make test-cli TEST_ARGS="--filter WindowEventHandlerTests"`. XCTest methods are argument cases of one parameterized Swift Testing test, so `--filter` cannot select them; use `make test-cli XCTEST_FILTER=QuitHistoryStoreTests` (an extended regex on `Class.method`), which runs only the XCTest runner. The runner's discovery guard expects exactly the XCTest classes in `expectedXCTestClasses` (`Tools/CLTTests/Tests/XCTestShimRunner/XCTestShimRunner.swift`): update that list when adding or removing an XCTest class
- Limits of `make test-cli`: Core only (App/ and UI/ are not compiled). Swift Testing tests run natively, but the XCTest files run through a small shim (`Tools/CLTTests/Sources/XCTest`), not real XCTest. The shim supports only the APIs the current tests use: sync or throwing `test…` methods, `setUp`/`tearDown` (plus `WithError`), common `XCTAssert*`, `XCTUnwrap`, and `XCTSkip*`. It reports `async` test methods as failures, and expectations, `measure`, and `addTeardownBlock` do not compile. `make test` under Xcode remains the reference. New test files in `RedButtonQuitTests/` are picked up there automatically, but must be added to the Xcode test target by hand
- `make test-cli` behaves like the Xcode test host: it sets `XCTestBundlePath` (a load-time constructor also enforces it for a bare `swift test`) and clears `RBQ_LIVE_AX_TESTS`, so it never calls the Accessibility API or touches TCC, and the live AX tests are skipped. It pins `DEVELOPER_DIR` to the Command Line Tools and unsets `SDKROOT`: an `SDKROOT` inherited from an Xcode environment names Xcode's SDK, which the Command Line Tools compiler cannot read

## Manual verification for KI-008/KI-009

The unit tests cannot see Spaces, fullscreen transitions or remote-hosted UI. Before a release that
touches window tracking or notification routing, install the Release build (`make install`),
check that it is authorized (Post-Build Protocol), watch Settings → History, and note the macOS
and app versions with the results. Use "Quit on Last Window Close" unless a step says otherwise.

- [ ] Brave in native fullscreen, switch to another app or Space: Brave stays open, nothing recorded
- [ ] Brave in native fullscreen, close its window with the red button: Brave quits (history: quit)
- [ ] "Quit on Any Window Close", launch Brave and wait 10 s: Brave stays open
- [ ] Brave, open an Open or Save panel and cancel it: no "Open and Save Panel Service" entry
- [ ] System Settings, open several panes (Displays, General, …): no helper entries ("Displays", "General")
- [ ] An app that shows a save prompt when asked to quit: close its last window, cancel the prompt, close a window again after about 10 s: the first request reads "still running", and there is no "failed – Application is not running" entry
- [ ] A hide-on-close app (Electron, for example Slack, Discord or Spotify), close its window: does it quit? Unknown: tracking needs a destroyed event, and a hidden window may never send one. Record the result
- [ ] TextEdit with one document, close it: TextEdit quits within about a second (history: quit)

## Code Signing

Release builds are signed manually with `Developer ID Application: INITIATOR LLC (MDWFZC6396)`
(`CODE_SIGN_STYLE = Manual`, `DEVELOPMENT_TEAM = MDWFZC6396`, hardened runtime on). Two
Developer ID certificates share team `MDWFZC6396` — one for Douglas Baker, one for INITIATOR
LLC — so both the project's `CODE_SIGN_IDENTITY[sdk=macosx*]` and `exportOptions.plist`
`signingCertificate` name the LLC identity in full. Naming only the team would pick either one.

Debug is signed with `Apple Development: Douglas Baker (PHQ74HFWFP)` (team `MDWFZC6396`), named in
full, so its Accessibility grant survives rebuilds (KI-007). Xcode adds `get-task-allow` to Debug,
so the debugger still attaches.

`make export` produces the distributable: hardened runtime, secure timestamp, and a signature
that satisfies its own designated requirement. Verify with `codesign --verify --strict -vv`
and confirm `Timestamp=` is present — notarization rejects builds without one.

**Notarization works.** `make notarize` submits through the keychain profile `RedButtonQuit`,
created by BOSS on 2026-08-11. First accepted submission: `765ffb63-7a0e-4d88-b68b-0e295974bab2`.
`make staple` attaches the ticket. Confirm the result with `syspolicy_check distribution
<app>` — `spctl` is blocked by the `redline_guard.py` hook because it can disable Gatekeeper.

If the profile ever needs recreating, that requires an app-specific password only the account
holder can generate and type — **never handle that value**.

This repo is **public**. Keep the Apple ID out of it; it is recorded in agent memory instead.

## Child DOX Index

| Subtree | Owner doc | Covers |
| --- | --- | --- |
| `site/` | [site/CLAUDE.md](site/CLAUDE.md) | The public marketing site at redbuttonquit.com: no-build contract, design direction, the claims that must be verified before they go on the page, and Cloudflare Pages deployment. |

## Post-Build Protocol

**Install with `make install`, never by copying the bundle into `/Applications` yourself.** It
kills the running app, replaces it, verifies the signature before launching, and relaunches.
Accessibility permission carries over — no reset, no re-grant.

Report an install as done only after checking it, not from a successful build:
`sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "select auth_value from access
where client='com.redbuttonquit.app'"` must return `2`. The stronger check is functional: open
TextEdit, close its last window, confirm TextEdit quits. A build that compiles and installs
proves nothing about whether the app is actually authorized.

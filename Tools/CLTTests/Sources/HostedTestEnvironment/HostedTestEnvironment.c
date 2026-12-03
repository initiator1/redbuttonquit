// Makes the test process look like Xcode's test host to RedButtonQuit, so it never touches
// Accessibility or TCC.
//
// `AccessibilityMonitor.isHostedByXcode` is true when XCTestConfigurationFilePath or
// XCTestBundlePath is set. Then `isAccessibilityEnabled()` returns false without calling any AX
// API, and the process never registers with TCC (CLAUDE.md, KI-007). Xcode sets these variables
// for its test host; `swift test` does not. test-cli.sh exports XCTestBundlePath itself;
// this constructor is the backstop for a plain `swift test` in this folder. It runs when the test
// bundle is loaded, before any test.

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

__attribute__((constructor))
static void rbq_mark_process_as_xcode_test_host(void) {
    // Live Accessibility tests need the signed Debug test host and a deliberate grant. From
    // this harness they would make TCC prompt for the terminal instead, so never allow them.
    unsetenv("RBQ_LIVE_AX_TESTS");

    if (getenv("XCTestConfigurationFilePath") != NULL || getenv("XCTestBundlePath") != NULL) {
        return;
    }

    // Point XCTestBundlePath at this .xctest bundle, which is what Xcode would put there.
    char bundlePath[4096] = "RedButtonQuitCLTTestsPackageTests.xctest";
    Dl_info info;
    if (dladdr((const void *)&rbq_mark_process_as_xcode_test_host, &info) && info.dli_fname != NULL) {
        strlcpy(bundlePath, info.dli_fname, sizeof bundlePath);
        char *contents = strstr(bundlePath, "/Contents/MacOS/");
        if (contents != NULL) {
            *contents = '\0';
        }
    }
    setenv("XCTestBundlePath", bundlePath, 0);
    fprintf(stderr, "HostedTestEnvironment: XCTestBundlePath was unset; set it to %s\n", bundlePath);
}

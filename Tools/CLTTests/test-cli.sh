#!/bin/bash
# Runs RedButtonQuit's Core tests with only the Command Line Tools: no Xcode, no XCTest.
# `make test-cli` calls this. Extra arguments go to `swift test`.
#
# Selecting tests:
#   --filter <regex>      Swift Testing tests by ID, e.g. --filter WindowEventHandlerTests
#                         (make test-cli TEST_ARGS="--filter WindowEventHandlerTests").
#   XCTEST_FILTER=<regex> XCTest methods by "Class.method", e.g. XCTEST_FILTER=QuitHistoryStoreTests
#                         (make test-cli XCTEST_FILTER=QuitHistoryStoreTests). The XCTest methods are
#                         argument cases of one Swift Testing test, so --filter cannot select them.
# A run in which no test ran fails, so a filter that matches nothing cannot pass.
#
# Covers RedButtonQuit/Core and RedButtonQuitTests only. Swift Testing tests run natively; the
# XCTest files run through a small shim (Sources/XCTest). `make test` under Xcode remains the
# reference. See CLAUDE.md "Testing Notes".

set -uo pipefail

cd "$(dirname "$0")" || exit 2
package_dir="$(pwd)"

# Always use the Command Line Tools toolchain. The shim is a module named XCTest, which works only
# where the real XCTest is absent: with Xcode, SwiftPM would bring in the real one. Pinning also
# keeps this working while an installed Xcode is selected but its license is not yet accepted.
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
# An SDKROOT inherited from an Xcode environment names Xcode's SDK, which the Command Line Tools
# compiler cannot read ("this SDK is not supported by the compiler").
unset SDKROOT
frameworks="$DEVELOPER_DIR/Library/Developer/Frameworks"
if [ ! -d "$frameworks/Testing.framework" ]; then
    echo "test-cli: Swift Testing not found in $frameworks." >&2
    echo "test-cli: install the Command Line Tools (xcode-select --install), or run 'make test' with Xcode." >&2
    exit 2
fi

# Behave like Xcode's test host: AccessibilityMonitor.isHostedByXcode is then true, so nothing
# calls the Accessibility API or registers with TCC (KI-007), and live AX tests never run here.
# Sources/HostedTestEnvironment enforces the same when `swift test` is run directly.
unset RBQ_LIVE_AX_TESTS TEST_RUNNER_RBQ_LIVE_AX_TESTS XCTestConfigurationFilePath
export XCTestBundlePath="$package_dir/.build/debug/RedButtonQuitCLTTestsPackageTests.xctest"

# XCTEST_FILTER selects XCTest methods; run only the XCTest runner then.
xctest_filter="${XCTEST_FILTER:-}"
unset RBQ_XCTEST_FILTER
if [ -n "$xctest_filter" ]; then
    export RBQ_XCTEST_FILTER="$xctest_filter"
    set -- --filter 'XCTestShimRunner\.xctestMethod' "$@"
fi

log="$(mktemp -t rbq-test-cli)" || exit 2
trap 'rm -f "$log"' EXIT

swift test --disable-xctest \
    -Xswiftc -F"$frameworks" \
    -Xlinker -F"$frameworks" \
    -Xlinker -rpath -Xlinker "$frameworks" \
    -Xlinker -rpath -Xlinker "$DEVELOPER_DIR/Library/Developer/usr/lib" \
    "$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}

echo
echo "======================== make test-cli summary ========================"

# One "XCTestShim: <passed|failed|skipped> Class.method (time)[ - detail]" line per XCTest method.
# No XCTest result at all fails, unless only a Swift Testing --filter was given.
awk -v filtered="$#" -v xctest_filter="$xctest_filter" '
    $1 == "XCTestShim:" {
        result = $2
        split($3, name, ".")
        if (!(name[1] in seen)) { seen[name[1]] = 1; order[++classes] = name[1] }
        count[name[1], result]++
        total[result]++
        if (result != "passed") {
            at = index($0, ") - ")
            notes[++noteCount] = sprintf("  %-7s %s%s", result, $3, at ? " - " substr($0, at + 4) : "")
        }
    }
    END {
        if (classes == 0) {
            if (xctest_filter != "") {
                print "XCTest classes: XCTEST_FILTER matched no XCTest method"
                exit 1
            }
            print "XCTest classes: no results (build failure, crash, or filtered out)"
            exit (filtered > 0 ? 0 : 1)
        }
        printf "%-34s %7s %7s %8s\n", "XCTest class (via shim)", "passed", "failed", "skipped"
        for (i = 1; i <= classes; i++) {
            c = order[i]
            printf "  %-32s %7d %7d %8d\n", c, count[c, "passed"], count[c, "failed"], count[c, "skipped"]
        }
        printf "  %-32s %7d %7d %8d\n", "total", total["passed"], total["failed"], total["skipped"]
        for (i = 1; i <= noteCount; i++) print notes[i]
        exit (total["failed"] > 0 ? 1 : 0)
    }
' "$log"
xctest_status=$?

run_line="$(grep -E 'Test run with [0-9]+ tests?' "$log" | tail -n 1)"
echo "Swift Testing: ${run_line:-no test run summary (see output above)}"
if [ "$#" -eq 0 ]; then
    echo "  (includes 3 harness tests: the host-environment check, the discovery check, and"
    echo "  \"XCTestCase method\", whose test cases are the XCTest methods counted above)"
fi

# A filter that matches nothing makes `swift test` report "Test run with 0 tests ... passed".
tests_run="$(printf '%s\n' "$run_line" | sed -nE 's/.*Test run with ([0-9]+) tests?.*/\1/p')"
if [ "$status" -eq 0 ] && [ "${tests_run:-0}" -eq 0 ]; then
    echo "No test ran: the filter matched nothing, or the run never started."
    status=1
fi

if [ "$status" -eq 0 ] && [ "$xctest_status" -ne 0 ]; then
    status=1
fi
if [ "$status" -eq 0 ]; then
    echo "Result: PASSED"
else
    echo "Result: FAILED (exit $status)"
fi
exit "$status"

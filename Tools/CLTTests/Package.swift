// swift-tools-version:6.0
//
// Command Line Tools test harness for RedButtonQuit. Run it with `make test-cli`
// (Tools/CLTTests/test-cli.sh); see CLAUDE.md "Testing Notes" for what it covers.
//
// It exists because only the Command Line Tools are installed on some machines:
// `xcodebuild` is unavailable and so is XCTest. The Xcode project, `make test` and
// the app build do not use this package.
//
//   Sources/RedButtonQuit       -> ../../../RedButtonQuit/Core (symlink, compiled as module `RedButtonQuit`)
//   Tests/RedButtonQuitTests    -> ../../../RedButtonQuitTests (symlink, the real test files, unchanged)
//   Sources/XCTest              minimal XCTest shim, only for this harness
//   Sources/HostedTestEnvironment  marks the test process as an Xcode test host (no AX, no TCC)
//   Tests/XCTestShimRunner      runs the XCTestCase subclasses through Swift Testing

import PackageDescription

let package = Package(
    name: "RedButtonQuitCLTTests",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "RedButtonQuit",
            path: "Sources/RedButtonQuit"
        ),
        .target(
            name: "XCTest",
            path: "Sources/XCTest"
        ),
        .target(
            name: "HostedTestEnvironment",
            path: "Sources/HostedTestEnvironment"
        ),
        .testTarget(
            name: "RedButtonQuitTests",
            dependencies: ["RedButtonQuit", "XCTest", "HostedTestEnvironment"],
            path: "Tests/RedButtonQuitTests"
        ),
        .testTarget(
            name: "XCTestShimRunner",
            dependencies: ["XCTest", "HostedTestEnvironment"],
            path: "Tests/XCTestShimRunner"
        ),
    ],
    // The app target builds with SWIFT_VERSION = 5.0.
    swiftLanguageModes: [.v5]
)

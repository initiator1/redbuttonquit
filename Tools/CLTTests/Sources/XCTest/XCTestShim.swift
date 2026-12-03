// Minimal stand-in for XCTest, used only by the Command Line Tools harness in Tools/CLTTests.
//
// The Command Line Tools ship Swift Testing but not XCTest, so `import XCTest` has nothing to
// resolve. This module provides just the XCTest API that RedButtonQuitTests uses, and runs each
// XCTestCase method through Swift Testing (Tests/XCTestShimRunner), so failures are Swift
// Testing issues with the original file and line and `swift test` exits non-zero.
//
// It is deliberately small. Anything not declared here (expectations and waiting, measure,
// addTeardownBlock, class-level setUp, XCTContext, attachments, async test methods) fails to
// compile or is reported as unsupported, rather than being faked. Real XCTest via `make test`
// remains the reference.

@_exported import Foundation
// Real XCTest on macOS makes AppKit (and CoreGraphics) visible to test files, which use
// NSRunningApplication and kCGWindow* keys without importing AppKit themselves.
@_exported import AppKit
import ObjectiveC
import Testing

// MARK: - XCTestCase

/// `@objcMembers` is inherited, so every `func test…()` in a subclass is visible to the
/// Objective-C runtime, which is how the runner discovers tests, as XCTest itself does.
@objcMembers
open class XCTestCase: NSObject {
    public required override init() {
        super.init()
    }

    open func setUpWithError() throws {}
    open func setUp() {}
    open func tearDown() {}
    open func tearDownWithError() throws {}
}

// MARK: - Skipping

public struct XCTSkip: Error, CustomNSError, CustomStringConvertible {
    public let message: String?

    /// `file` and `line` exist for source compatibility with XCTest; the shim reports skips by
    /// test method, not by location.
    public init(_ message: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        self.message = message
    }

    public var description: String { message ?? "Test skipped" }

    // Throwing test methods are invoked through the Objective-C runtime, so a skip arrives as
    // an NSError. The domain identifies it even if it cannot be unboxed back to XCTSkip.
    public static var errorDomain: String { "XCTest.XCTSkip" }
    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: description] }
}

public func XCTSkipIf(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    if try expression() {
        throw XCTSkip(message(), file: file, line: line)
    }
}

public func XCTSkipUnless(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    if try !expression() {
        throw XCTSkip(message(), file: file, line: line)
    }
}

// MARK: - Assertions

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTestShim.recordFailure("failed", message, file: file, line: line)
}

public func XCTAssert(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssert", message, file: file, line: line) {
        try expression() ? nil : ""
    }
}

public func XCTAssertTrue(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertTrue", message, file: file, line: line) {
        try expression() ? nil : ""
    }
}

public func XCTAssertFalse(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertFalse", message, file: file, line: line) {
        try expression() ? "" : nil
    }
}

public func XCTAssertNil(
    _ expression: @autoclosure () throws -> Any?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertNil", message, file: file, line: line) {
        try expression().map { ": \"\($0)\"" }
    }
}

public func XCTAssertNotNil(
    _ expression: @autoclosure () throws -> Any?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertNotNil", message, file: file, line: line) {
        try expression() == nil ? "" : nil
    }
}

public func XCTAssertEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertEqual", message, file: file, line: line) {
        let (a, b) = (try expression1(), try expression2())
        return a == b ? nil : ": (\"\(a)\") is not equal to (\"\(b)\")"
    }
}

public func XCTAssertEqual<T: FloatingPoint>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    accuracy: T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertEqual", message, file: file, line: line) {
        let (a, b) = (try expression1(), try expression2())
        return abs(a - b) <= accuracy
            ? nil
            : ": (\"\(a)\") is not equal to (\"\(b)\") +/- (\"\(accuracy)\")"
    }
}

public func XCTAssertGreaterThanOrEqual<T: Comparable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTestShim.check("XCTAssertGreaterThanOrEqual", message, file: file, line: line) {
        let (a, b) = (try expression1(), try expression2())
        return a >= b ? nil : ": (\"\(a)\") is less than (\"\(b)\")"
    }
}

public func XCTUnwrap<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> T {
    let value: T?
    do {
        value = try expression()
    } catch {
        XCTestShim.recordFailure("XCTUnwrap failed: threw error \"\(error)\"", message(), file: file, line: line)
        throw XCTestShim.AlreadyRecordedFailure()
    }
    guard let value else {
        XCTestShim.recordFailure("XCTUnwrap failed: expected non-nil value of type \"\(T.self)\"", message(), file: file, line: line)
        throw XCTestShim.AlreadyRecordedFailure()
    }
    return value
}

// MARK: - Runner

/// One discovered `test…` method. It is the argument of the parameterized Swift Testing test
/// in Tests/XCTestShimRunner, so each XCTest method is reported as its own test case.
public struct XCTestShimMethod: Sendable, Hashable, CustomStringConvertible, CustomTestStringConvertible {
    public enum Kind: Sendable, Hashable {
        case plain       // func testX()          -> -(void)testX
        case throwing    // func testX() throws   -> -(BOOL)testXAndReturnError:(NSError **)
        case unsupported // func testX() async   -> -(void)testXWithCompletionHandler:
    }

    /// Objective-C runtime class name, e.g. "RedButtonQuitTests.QuitHistoryStoreTests".
    public let className: String
    public let selector: String
    public let kind: Kind

    public var shortClassName: String {
        className.split(separator: ".").last.map(String.init) ?? className
    }

    public var name: String {
        kind == .throwing ? String(selector.dropLast("AndReturnError:".count)) : selector
    }

    public var description: String { "\(shortClassName).\(name)" }
    public var testDescription: String { description }
}

public enum XCTestShim {
    public enum Outcome: Equatable {
        case passed
        case failed(issues: Int)
        case skipped(reason: String)
    }

    /// Every `test…` method of every XCTestCase subclass in the test bundle, sorted by class and
    /// name. Like XCTest: instance methods whose name starts with "test", take no arguments and
    /// return nothing; inherited test methods count too.
    ///
    /// SwiftPM links the shim and all test targets into one bundle image, so only that image's
    /// classes are inspected. Walking `objc_copyClassList` from Swift instead retains every
    /// class in the process and crashes on runtime-internal root classes.
    public static func discoverTestMethods() -> [XCTestShimMethod] {
        let base: AnyClass = XCTestCase.self
        guard let image = class_getImageName(base) else { return [] }
        var classCount: UInt32 = 0
        guard let classNames = objc_copyClassNamesForImage(image, &classCount) else { return [] }
        defer { free(classNames) }

        var methods: [XCTestShimMethod] = []
        for index in 0..<Int(classCount) {
            guard let testClass = objc_lookUpClass(classNames[index]),
                  isStrictSubclass(testClass, of: base) else { continue }

            var seen = Set<String>()
            var current: AnyClass? = testClass
            while let cls = current, ObjectIdentifier(cls) != ObjectIdentifier(base) {
                var methodCount: UInt32 = 0
                if let list = class_copyMethodList(cls, &methodCount) {
                    for methodIndex in 0..<Int(methodCount) {
                        let method = list[methodIndex]
                        let selector = NSStringFromSelector(method_getName(method))
                        guard selector.hasPrefix("test"), seen.insert(selector).inserted,
                              let kind = kind(of: method, selector: selector) else { continue }
                        methods.append(XCTestShimMethod(
                            className: NSStringFromClass(testClass),
                            selector: selector,
                            kind: kind
                        ))
                    }
                    free(list)
                }
                current = class_getSuperclass(cls)
            }
        }
        return methods.sorted { ($0.className, $0.name) < ($1.className, $1.name) }
    }

    /// Runs one test method on a fresh instance: setUpWithError, setUp, the test, tearDown,
    /// tearDownWithError, as XCTest does. Failures are recorded as Swift Testing issues while it
    /// runs. Prints one "XCTestShim: <result> Class.method" line for test-cli.sh's summary.
    @MainActor
    public static func run(_ method: XCTestShimMethod) -> Outcome {
        let start = Date()
        let run = CurrentRun()
        currentRun = run
        defer { currentRun = nil }

        autoreleasepool {
            execute(method, run: run)
        }

        let outcome: Outcome
        if run.issueCount > 0 {
            outcome = .failed(issues: run.issueCount)
        } else if let skip = run.skip {
            outcome = .skipped(reason: skip)
        } else {
            outcome = .passed
        }

        let seconds = String(format: "%.3f", Date().timeIntervalSince(start))
        switch outcome {
        case .passed:
            log("passed  \(method) (\(seconds)s)")
        case .failed(let issues):
            log("failed  \(method) (\(seconds)s) - \(issues) issue(s)")
        case .skipped(let reason):
            log("skipped \(method) (\(seconds)s) - \(reason)")
        }
        return outcome
    }

    // MARK: Internals

    /// Thrown by XCTUnwrap after it has recorded its own failure, so it is not counted twice.
    struct AlreadyRecordedFailure: Error, CustomNSError {
        static var errorDomain: String { "XCTest.AlreadyRecordedFailure" }
    }

    private final class CurrentRun {
        var issueCount = 0
        var skip: String?
    }

    // Tests run one at a time on the main actor, as under XCTest.
    nonisolated(unsafe) private static var currentRun: CurrentRun?

    static func check(
        _ assertion: String,
        _ message: () -> String,
        file: StaticString,
        line: UInt,
        _ failureDetail: () throws -> String?
    ) {
        do {
            if let detail = try failureDetail() {
                recordFailure("\(assertion) failed\(detail)", message(), file: file, line: line)
            }
        } catch {
            recordFailure("\(assertion) failed: threw error \"\(error)\"", message(), file: file, line: line)
        }
    }

    static func recordFailure(_ description: String, _ message: String, file: StaticString, line: UInt) {
        let filePath = "\(file)"
        let fileName = (filePath as NSString).lastPathComponent
        let directory = ((filePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let location = SourceLocation(
            fileID: "\(directory)/\(fileName)",
            filePath: filePath,
            line: max(Int(line), 1),
            column: 1
        )
        recordIssue(message.isEmpty ? description : "\(description) - \(message)", at: location)
    }

    private static func recordIssue(_ text: String, at location: SourceLocation? = nil) {
        currentRun?.issueCount += 1
        if let location {
            Issue.record(Comment(rawValue: text), sourceLocation: location)
        } else {
            Issue.record(Comment(rawValue: text))
        }
    }

    @MainActor
    private static func execute(_ method: XCTestShimMethod, run: CurrentRun) {
        guard method.kind != .unsupported else {
            recordIssue("\(method.className).\(method.selector) has a signature the XCTest shim "
                + "cannot run (async); run it under Xcode with `make test`")
            return
        }
        guard let testClass = NSClassFromString(method.className) as? XCTestCase.Type else {
            recordIssue("XCTest shim could not load class \(method.className)")
            return
        }

        let testCase = testClass.init()

        func handle(_ error: Error, from phase: String) {
            if let skip = skipReason(error) {
                run.skip = run.skip ?? skip
            } else if (error as NSError).domain != AlreadyRecordedFailure.errorDomain {
                recordIssue("\(method)\(phase) threw error \"\(error)\"")
            }
        }

        var setUpSucceeded = true
        do {
            try testCase.setUpWithError()
        } catch {
            handle(error, from: ": setUpWithError()")
            setUpSucceeded = false
        }

        if setUpSucceeded {
            testCase.setUp()
            if let error = invoke(method, on: testCase, of: testClass) {
                handle(error, from: "")
            }
        }

        testCase.tearDown()
        do {
            try testCase.tearDownWithError()
        } catch {
            handle(error, from: ": tearDownWithError()")
        }
    }

    /// Calls the test method through its Objective-C implementation. Returns the error a
    /// throwing method reported, if any.
    private static func invoke(_ method: XCTestShimMethod, on testCase: XCTestCase, of testClass: AnyClass) -> Error? {
        let selector = NSSelectorFromString(method.selector)
        guard let runtimeMethod = class_getInstanceMethod(testClass, selector) else {
            return NSError(domain: "XCTestShim", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "no method \(method.selector) on \(method.className)"
            ])
        }
        let implementation = method_getImplementation(runtimeMethod)

        switch method.kind {
        case .plain:
            typealias Plain = @convention(c) (AnyObject, Selector) -> Void
            unsafeBitCast(implementation, to: Plain.self)(testCase, selector)
            return nil
        case .throwing:
            // -(BOOL)testXAndReturnError:(NSError **)error; the error is autoreleased, and this
            // runs inside run()'s autoreleasepool.
            typealias Throwing = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<Unmanaged<NSError>?>?) -> ObjCBool
            var error: Unmanaged<NSError>?
            let succeeded = unsafeBitCast(implementation, to: Throwing.self)(testCase, selector, &error)
            guard !succeeded.boolValue else { return nil }
            return error?.takeUnretainedValue() ?? NSError(domain: "XCTestShim", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "\(method.selector) returned NO without an error"
            ])
        case .unsupported:
            return nil
        }
    }

    private static func skipReason(_ error: Error) -> String? {
        if let skip = error as? XCTSkip {
            return skip.description
        }
        let nsError = error as NSError
        return nsError.domain == XCTSkip.errorDomain ? nsError.localizedDescription : nil
    }

    private static func kind(of method: Method, selector: String) -> XCTestShimMethod.Kind? {
        let rawReturnType = method_copyReturnType(method)
        defer { free(rawReturnType) }
        let returnType = String(cString: rawReturnType)
        let arguments = method_getNumberOfArguments(method) // includes self and _cmd
        let colons = selector.filter { $0 == ":" }.count

        if colons == 0, arguments == 2, returnType == "v" {
            return .plain
        }
        if colons == 1, arguments == 3, selector.hasSuffix("AndReturnError:"),
           returnType == "B" || returnType == "c" {
            return .throwing
        }
        if colons == 1, selector.hasSuffix("WithCompletionHandler:"), returnType == "v" {
            return .unsupported // an async test method: report it rather than silently drop it
        }
        // Not a test method to XCTest either: a helper with parameters, or the getter of a
        // property named like "testDefaults".
        return nil
    }

    private static func isStrictSubclass(_ cls: AnyClass, of base: AnyClass) -> Bool {
        var current: AnyClass? = class_getSuperclass(cls)
        while let superclass = current {
            if ObjectIdentifier(superclass) == ObjectIdentifier(base) {
                return true
            }
            current = class_getSuperclass(superclass)
        }
        return false
    }

    private static func log(_ line: String) {
        print("XCTestShim: \(line)")
        fflush(stdout)
    }
}

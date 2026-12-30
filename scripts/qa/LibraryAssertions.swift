import Foundation

// A small XCTest-compatible assertion surface for local CLT builds. No
// production types are replaced. Unsupported assertions fail at compile time.
let qaScratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QA_SCRATCH"]!, isDirectory: true)

@MainActor
class XCTestCase {
    private var cleanups: [() throws -> Void] = []
    func addTeardownBlock(_ action: @escaping () throws -> Void) { cleanups.append(action) }
    func setUpWithError() throws {}
    func tearDownWithError() throws {}
    fileprivate func finish() {
        for action in cleanups.reversed() {
            do { try action() } catch { XCTFail("Cleanup threw \(error)") }
        }
        do { try tearDownWithError() } catch { XCTFail("Teardown threw \(error)") }
    }
}

@MainActor private var checks = 0
@MainActor private var failures = 0
@MainActor private var runs = 0
private enum AssertionError: Error { case missingValue }

@MainActor
func XCTFail(_ message: String = "Failure", file: StaticString = #fileID, line: UInt = #line) {
    failures += 1
    print("FAIL \(file):\(line) \(message)")
}

@MainActor
func XCTAssertTrue(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "Expected true",
                   file: StaticString = #fileID, line: UInt = #line) {
    checks += 1
    do {
        if !(try expression()) { XCTFail(message(), file: file, line: line) }
    } catch { XCTFail("Unexpected error \(error)", file: file, line: line) }
}

@MainActor
func XCTAssertFalse(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "Expected false",
                    file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try !expression(), message(), file: file, line: line)
}

@MainActor
func XCTAssertEqual<T: Equatable>(_ lhs: @autoclosure () throws -> T, _ rhs: @autoclosure () throws -> T,
                                  _ message: @autoclosure () -> String = "", file: StaticString = #fileID, line: UInt = #line) {
    checks += 1
    do {
        let actual = try lhs(), expected = try rhs()
        if actual != expected { XCTFail("Expected \(expected), got \(actual). \(message())", file: file, line: line) }
    } catch { XCTFail("Unexpected error \(error)", file: file, line: line) }
}

@MainActor
func XCTAssertNil<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "Expected nil",
                     file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try value() == nil, message(), file: file, line: line)
}

@MainActor
func XCTAssertNotNil<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "Unexpected nil",
                        file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try value() != nil, message(), file: file, line: line)
}

@MainActor
func XCTUnwrap<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "Unexpected nil",
                  file: StaticString = #fileID, line: UInt = #line) throws -> T {
    checks += 1
    guard let result = try value() else {
        XCTFail(message(), file: file, line: line)
        throw AssertionError.missingValue
    }
    return result
}

@MainActor
func XCTAssertThrowsError<T>(_ expression: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "Expected error",
                             file: StaticString = #fileID, line: UInt = #line) {
    checks += 1
    do { _ = try expression(); XCTFail(message(), file: file, line: line) } catch {}
}

@MainActor
func XCTAssertLessThan<T: Comparable>(_ a: T, _ b: T, file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(a < b, "Expected \(a) < \(b)", file: file, line: line)
}

@MainActor
func XCTAssertLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(a <= b, "Expected \(a) <= \(b)", file: file, line: line)
}

@MainActor
func runCase<T: XCTestCase>(_ test: T, _ name: String, _ action: (T) async throws -> Void) async {
    let before = failures, count = checks
    do {
        try test.setUpWithError()
        try await action(test)
    } catch { XCTFail("\(name) threw \(error)") }
    test.finish()
    if checks == count && failures == before { XCTFail("\(name) did not run an assertion") }
    runs += 1
    print("\(before == failures ? "PASS" : "FAIL") \(name) (\(checks - count) assertions)")
}

@MainActor
func finishRun(suites: Int, expected: Int) {
    print("Standalone Swift result: \(suites) suites, \(runs)/\(expected) tests, \(checks) assertions, \(failures) failures")
    guard expected > 0, runs == expected, failures == 0 else { exit(1) }
}

@MainActor
func XCTAssertNoThrow<T>(_ expression:@autoclosure () throws -> T,file:StaticString = #fileID,line:UInt = #line) {
    checks += 1
    do { _ = try expression() } catch { XCTFail("Unexpected error \(error)",file:file,line:line) }
}

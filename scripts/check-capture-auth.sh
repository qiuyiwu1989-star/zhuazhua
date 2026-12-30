#!/bin/bash
# Run the auth regression cases on Command Line Tools hosts without XCTest.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
WORK=$(mktemp -d "$PWD/.build/zz-auth.XXXXXXXX")
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/Support.swift" <<'SWIFT'
import Foundation
class XCTestCase {}
struct CaptureFailure: LocalizedError { let message: String; var errorDescription: String? { message } }
func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b, "Values differ") }
func XCTAssertNil<T>(_ a: T?) { precondition(a == nil, "Expected nil") }
func XCTAssertThrowsError<T>(_ f: @autoclosure () throws -> T) {
    do { _ = try f(); fatalError("Expected rejection") } catch {}
}
func XCTAssertNoThrow<T>(_ f: @autoclosure () throws -> T) {
    do { _ = try f() } catch { fatalError("Unexpected rejection: \(error)") }
}
SWIFT
sed '/^import XCTest$/d; /^@testable import Tendedero$/d' Tests/CaptureTests/CaptureAuthorizationTests.swift > "$WORK/Cases.swift"
sed -i '' '1i\
import Foundation\
' "$WORK/Cases.swift"
cat > "$WORK/main.swift" <<'SWIFT'
let tests = CaptureAuthorizationTests()
try tests.testWebsiteSessionWorksWithoutDeviceFile()
try tests.testLegacyDeviceCredentialRemainsSupported()
tests.testCredentialsCannotLeaveCaptureAPI()
tests.testUnrelatedExpiredAndWrongPathCookiesAreRejected()
try tests.testCookiePathBoundaryAndEmptyToken()
print("PASS: 5 capture authorization regression cases (standalone runner)")
SWIFT
swiftc -sdk "${SDKROOT:-$(xcrun --show-sdk-path)}" Sources/Tendedero/CaptureAuthorization.swift "$WORK/Support.swift" "$WORK/Cases.swift" "$WORK/main.swift" -o "$WORK/check"
"$WORK/check"

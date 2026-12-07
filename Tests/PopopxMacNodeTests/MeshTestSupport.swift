import XCTest

/// Async values must be evaluated before they reach an assertion or
/// `XCTUnwrap`: XCTest's autoclosures do not support concurrency.
extension XCTestCase {
    func unwrapAwait<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }
}

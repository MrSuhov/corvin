import XCTest
@testable import Corvin

final class SingleInstanceTests: XCTestCase {
    private let id = "com.corvinvoice.ios"

    func testVerdicts() {
        XCTAssertEqual(SingleInstance.verdict(others: [], own: id, isTest: false), .run)
        XCTAssertEqual(SingleInstance.verdict(others: [id], own: id, isTest: false), .replaceOthers)
        XCTAssertEqual(SingleInstance.verdict(others: [id], own: "com.corvin.other", isTest: false), .quit)
        XCTAssertEqual(SingleInstance.verdict(others: [id], own: nil, isTest: false), .quit)
        XCTAssertEqual(SingleInstance.verdict(others: [nil], own: nil, isTest: false), .quit)
        XCTAssertEqual(SingleInstance.verdict(others: [id], own: nil, isTest: true), .run)
    }
}

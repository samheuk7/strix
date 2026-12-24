import XCTest
@testable import StrixCore

final class PaneSizeTests: XCTestCase {
    private let pane = PaneSize(key: "test.pane", standard: 210, minimum: 140, reserved: 320)

    func testKeepsLengthInsideRange() {
        XCTAssertEqual(pane.fitted(300, in: 1000), 300)
    }

    func testStopsAtMinimumAndLeavesRoomForList() {
        XCTAssertEqual(pane.fitted(-50, in: 1000), 140)
        XCTAssertEqual(pane.fitted(5000, in: 1000), 680)
    }

    func testMinimumWinsWhenWindowIsTooSmall() {
        XCTAssertEqual(pane.fitted(300, in: 400), 140)
    }

    func testSidebarLeavesRoomForListHeaderInSmallestWindow() {
        XCTAssertEqual(820 - PaneSize.sidebar.fitted(5000, in: 820), 440)
    }

    func testUnknownWindowSizeKeepsSavedLength() {
        XCTAssertEqual(pane.fitted(600, in: 0), 600)
    }

    func testSaveAndLoad() throws {
        let suite = "PaneSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(pane.load(from: defaults), 210)
        pane.save(333, to: defaults)
        XCTAssertEqual(pane.load(from: defaults), 333)
        pane.save(10, to: defaults)
        XCTAssertEqual(pane.load(from: defaults), 140)
    }
}

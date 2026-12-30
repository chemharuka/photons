import XCTest
import PhotonsCore
@testable import PhotonsUI

/// 819 — keyboard entry commits whole Kelvin exactly; drag release / presets stay on the mired grid.
@MainActor
final class TypedKelvinCommit819Tests: XCTestCase {

    // MARK: - U1

    func testTyped4500IsStoredExactlyAs4500() {
        let session = CatalogSession()
        let view = InspectorView(session: session)
        let before = session.history.count

        view.commitTypedWhiteBalance(4500, isTemperature: true)

        let stored = session.edit.light.temperature
        XCTAssertEqual(stored, 4500, "typed 4500 K must not snap to 4505 K")
        XCTAssertEqual(session.history.count, before + 1)
        XCTAssertEqual(session.history.currentSnapshot?.label, "色温")
        print("819: typed 4500 → stored \(stored ?? -1) (was 4505)")
    }

    // MARK: - U2

    func testDragReleaseAndPresetsStillUseTheMiredGrid() {
        let session = CatalogSession()
        let view = InspectorView(session: session)

        view.commitWhiteBalanceValue(4500, isTemperature: true)

        XCTAssertEqual(session.edit.light.temperature, 4505,
                       "the default path (drag release / preset) still snaps to the mired grid")
        XCTAssertEqual(WhiteBalancePresets.daylight.whiteBalance!.quantized().temperature, 5495)
    }

    // MARK: - U3

    func testTypedTintStillRoundsToOneUnit() {
        let session = CatalogSession()
        let view = InspectorView(session: session)

        view.commitTypedWhiteBalance(12.4, isTemperature: false)

        XCTAssertEqual(session.edit.light.tint, 12)
    }

    // MARK: - U4

    func testTypedKelvinClampsAtBothEnds() {
        let session = CatalogSession()
        let view = InspectorView(session: session)

        view.commitTypedWhiteBalance(1000, isTemperature: true)
        XCTAssertEqual(session.edit.light.temperature, 2000)

        view.commitTypedWhiteBalance(60000, isTemperature: true)
        XCTAssertEqual(session.edit.light.temperature, 50000)
    }

    // MARK: - U5

    func testInspectorWiringUsesTheTypedCommit() throws {
        let source = try String(contentsOf: Self.inspectorSource, encoding: .utf8)
        XCTAssertTrue(source.contains("commitTypedWhiteBalance(typed, isTemperature: isTemperature)"))
        XCTAssertFalse(source.contains("commitWhiteBalanceValue(typed"))
        XCTAssertTrue(source.contains("snapToMired: Bool = true"))
    }

    private static var inspectorSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PhotonsUITests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
            .appendingPathComponent("Sources/PhotonsUI/InspectorView.swift")
    }
}

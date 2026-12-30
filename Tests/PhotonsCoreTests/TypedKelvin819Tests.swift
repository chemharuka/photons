import XCTest
@testable import PhotonsCore

/// 819 — keyboard-typed Kelvin keeps its whole-Kelvin value instead of snapping to the mired grid.
final class TypedKelvin819Tests: XCTestCase {

    // MARK: - T1

    func testTypedKelvinKeepsTheTypedValueWithoutTouchingTheMiredGrid() {
        XCTAssertEqual(TemperatureScale.typedKelvin(4500), 4500)
        XCTAssertEqual(TemperatureScale.quantizedKelvin(4500), 4505,
                       "the slider's mired grid must stay untouched")
        XCTAssertEqual(TemperatureScale.typedKelvin(4999.4), 4999)
        XCTAssertEqual(TemperatureScale.typedKelvin(2849.6), 2850)
        XCTAssertEqual(TemperatureScale.typedKelvin(5000), 5000)
    }

    // MARK: - T2

    func testTypedKelvinClampsAndGuardsNonFinite() {
        XCTAssertEqual(TemperatureScale.typedKelvin(1000), 2000)
        XCTAssertEqual(TemperatureScale.typedKelvin(60000), 50000)
        XCTAssertEqual(TemperatureScale.typedKelvin(2000), 2000)
        XCTAssertEqual(TemperatureScale.typedKelvin(50000), 50000)
        XCTAssertEqual(TemperatureScale.typedKelvin(.nan), 2000)
    }

    // MARK: - T3

    func testWhiteBalanceTypedKeepsTemperatureAndRoundsTint() {
        let typed = WhiteBalance(temperature: 4500, tint: 30.4).typed()
        XCTAssertEqual(typed.temperature, 4500)
        XCTAssertEqual(typed.tint, 30)
        XCTAssertEqual(WhiteBalance(temperature: 4500).quantized().temperature, 4505)
        XCTAssertTrue(WhiteBalance().typed().isAsShot)
    }

    // MARK: - T4

    func testTypedIsIdempotent() {
        for temperature in [4500.0, 4505.0] {
            let once = WhiteBalance(temperature: temperature, tint: 30.4).typed()
            let twice = once.typed()
            XCTAssertEqual(twice, once, "typed().typed() must equal typed() for \(temperature) K")
        }
    }

    // MARK: - T5

    func testTypedKeyStringSpellsTheExactTypedValue() {
        let wb = WhiteBalance(temperature: 4500, tint: 0).typed()
        XCTAssertEqual(wb.keyString, "4500K/+0")
        XCTAssertEqual(wb.decodeComponent, "wb=4500K/+0")
    }
}

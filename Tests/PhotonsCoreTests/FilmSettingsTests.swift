import XCTest
import PhotonsCore

final class FilmSettingsTests: XCTestCase {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testFilmIdentifiersAndSettingsRoundTripWithoutChangingDecode() throws {
        XCTAssertEqual(FilmStock.allCases.map(\.rawValue), [
            "Portra160", "Portra400", "Ektar100", "5203", "5207", "5213", "5219",
            "E100", "RVP50", "RDPIII", "ProImage100", "UltraMax400",
        ])
        for stock in FilmStock.allCases {
            let edit = EditModel(film: FilmSettings(stock: stock, exposure: -1.25))
            let decoded = try roundTrip(edit)
            XCTAssertEqual(decoded, edit)
            XCTAssertNil(decoded.forwardExtras)
            XCTAssertEqual(decoded.light, .identity)
            XCTAssertFalse(decoded.decodesDifferently(from: .neutral))
            XCTAssertTrue(decoded.renderStages.contains(.film))
            XCTAssertEqual(decoded.disregardingParameters.film, .identity)
        }
    }

    func testNoStockKeepsLegacyDocumentAndPipeline() throws {
        let old = try JSONDecoder().decode(EditModel.self, from: Data(#"{"light":{"exposure":1}}"#.utf8))
        XCTAssertFalse(old.hasFilm)
        var edit = old
        edit.film.exposure = 1
        XCTAssertNil(EditHistory(baseline: edit).current?.film.stock)
        XCTAssertTrue(EditHistory.isSemanticallyIdentical(old, edit))
        edit.film = FilmSettings(stock: .e100, exposure: -2)
        edit.film.stock = nil
        XCTAssertEqual(edit, old)
        XCTAssertFalse(edit.renderStages.contains(.film))
        let data = try JSONEncoder().encode(edit)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(root["film"])
    }

    func testFilmExposureClampsOnWriteAndDecode() throws {
        var film = FilmSettings(stock: .e100, exposure: 100)
        XCTAssertEqual(film.exposure, 3)
        film.exposure = -.infinity
        XCTAssertEqual(film.exposure, 0)
        film.exposure = .nan
        XCTAssertEqual(film.exposure, 0)
        let input = Data(#"{"film":{"stock":"5207","exposure":-7,"future":17}}"#.utf8)
        let edit = try JSONDecoder().decode(EditModel.self, from: input)
        XCTAssertEqual(edit.film, FilmSettings(stock: .vision5207, exposure: -3))
        XCTAssertEqual(try roundTrip(edit), edit)
        let unknown = Data(#"{"film":{"stock":"unsupported","exposure":2}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(EditModel.self, from: unknown).film, .identity)
    }

    func testFilmHistoryCoalescesExposureAndRevertsIndependentlyOfLight() throws {
        var edit = EditModel(film: .init(stock: .portra400))
        var history = EditHistory(baseline: .neutral)
        let selected = try XCTUnwrap(history.commit(edit))
        XCTAssertEqual(selected.changes.map(\.field.key), ["film.stock"])
        XCTAssertTrue(selected.changes[0].summary.contains(FilmStock.portra400.displayName))
        let key = edit.keyMaterial(.film)
        let before = edit
        edit.film.exposure = 0.5
        history.commit(edit)
        edit.film.exposure = 1.5
        history.commit(edit)
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history.changedFields(at: 2).map(\.field.key), ["film.exposure"])
        XCTAssertEqual(edit.changedStages(from: before), [.film])
        XCTAssertNotEqual(edit.keyMaterial(.film), key)
        XCTAssertEqual(edit.keyMaterial(.sceneLinear), before.keyMaterial(.sceneLinear))
        edit.light.exposure = 2
        history.commit(edit)
        history = try roundTrip(history)
        XCTAssertEqual(history.undo()?.film.exposure, 1.5)
        XCTAssertEqual(history.redo()?.light.exposure, 2)
        XCTAssertEqual(history.revert(at: 2)?.edit.film, before.film)
        XCTAssertEqual(history.current?.light.exposure, 2)
        XCTAssertEqual(history.revert(at: 1)?.edit.film, .identity)
    }

    func testClipboardAndPresetsKeepFilmSeparateFromToneAndColor() throws {
        var source = EditModel(film: .init(stock: .rvp50, exposure: 0.75))
        source.light.exposure = -2
        source.color.saturation = 10
        var target = EditModel(film: .init(stock: .portra160, exposure: -1))
        target.light.exposure = 2
        let payload = try roundTrip(EditSnapshot.capture(source).filtered(to: [.film]))
        XCTAssertFalse(payload.isEmpty)
        XCTAssertFalse(payload.requiresDecode)
        XCTAssertEqual(payload.sections, [.film])
        XCTAssertEqual(payload.groups, [.color])
        var expected = target
        expected.film = source.film
        XCTAssertEqual(payload.applied(to: target), expected)
        let preset = try roundTrip(Preset(name: "Velvia", fromSections: [.film], of: source))
        XCTAssertEqual(preset.groups, [.film])
        XCTAssertEqual(preset.apply(to: target), expected)
        let old = Preset(name: "Tone + Color", from: source, groups: [.light, .color])
        XCTAssertEqual(try roundTrip(old).apply(to: target).film, target.film)
        let clear = Preset(name: "Clear Film", from: .neutral, groups: [.film])
        XCTAssertEqual(try roundTrip(clear).apply(to: target).film, .identity)
    }
}

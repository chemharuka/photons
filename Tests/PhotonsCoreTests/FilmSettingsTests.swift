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

    func testMTFRequiresAStockWithResponseCurves() throws {
        let old = Data(#"{"stock":"Portra400","exposure":1}"#.utf8)
        let legacy = try JSONDecoder().decode(FilmSettings.self, from: old)
        XCTAssertFalse(legacy.mtf)
        let encoded = try JSONEncoder().encode(legacy)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(values["mtf"])
        XCTAssertEqual(FilmStock.allCases.filter { !$0.supportsMTF }, [.proImage100, .ultraMax400])
        for stock in FilmStock.allCases {
            let film = FilmSettings(stock: stock, mtf: true)
            XCTAssertEqual(film.mtf, stock.supportsMTF)
            XCTAssertEqual(try roundTrip(film), film)
        }
        let invalid = Data(#"{"stock":"UltraMax400","mtf":true}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(FilmSettings.self, from: invalid).mtf)
        var film = FilmSettings(stock: .portra400, exposure: 1, mtf: true)
        film.stock = .e100
        XCTAssertTrue(film.mtf)
        film.stock = .proImage100
        XCTAssertFalse(film.mtf)
        XCTAssertEqual(film.exposure, 1)
        film.mtf = true
        XCTAssertFalse(film.mtf)
        film.stock = .rvp50
        XCTAssertFalse(film.mtf)
        film.mtf = true
        film.stock = nil
        film.mtf = true
        XCTAssertEqual(film, .identity)
    }

    func testMTFHistoryRevertsToggleAndUnsupportedStockSwitch() throws {
        let old = EditModel(film: .init(stock: .portra400, exposure: 0.5))
        var edit = old
        var history = EditHistory(baseline: old)
        edit.film.mtf = true
        XCTAssertEqual(edit.changedStages(from: old), [.film])
        XCTAssertNotEqual(edit.keyMaterial(.film), old.keyMaterial(.film))
        XCTAssertFalse(edit.decodesDifferently(from: old))
        let enabled = try XCTUnwrap(history.commit(edit))
        XCTAssertEqual(enabled.changes.map(\.field.key), ["film.mtf"])
        XCTAssertEqual(enabled.changes.first?.to, .flag(true))
        history = try roundTrip(history)
        XCTAssertEqual(history.current, edit)
        XCTAssertEqual(history.revert(at: 1)?.edit, old)
        history = EditHistory(baseline: edit)
        var switched = edit
        switched.film.stock = .ultraMax400
        let change = try XCTUnwrap(history.commit(switched))
        XCTAssertEqual(change.changes.map(\.field.key), ["film.stock", "film.mtf"])
        XCTAssertEqual(history.revert(at: 1)?.edit, edit)
    }

    func testFilmGrainAvailableOnAllStocksAndOffByDefault() throws {
        let old = Data(#"{"stock":"E100","exposure":-1,"mtf":true}"#.utf8)
        let legacy = try JSONDecoder().decode(FilmSettings.self, from: old)
        XCTAssertTrue(legacy.mtf)
        XCTAssertFalse(legacy.grain)
        let encoded = try JSONEncoder().encode(legacy)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(values["grain"])
        XCTAssertEqual(FilmSettings(grain: true), .identity)
        var film = FilmSettings(stock: .portra400, mtf: true, grain: true)
        for stock in FilmStock.allCases {
            film.stock = stock
            XCTAssertTrue(film.grain)
            XCTAssertEqual(try roundTrip(film), film)
        }
        film.stock = nil
        film.grain = true
        XCTAssertEqual(film, .identity)
        let noStock = Data(#"{"grain":true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(FilmSettings.self, from: noStock), .identity)
    }

    func testFilmGrainRevertsIndependentlyOfEffectsGrain() throws {
        var edit = EditModel(film: .init(stock: .e100, exposure: 1, mtf: true))
        let before = edit
        var history = EditHistory(baseline: before)
        edit.film.grain = true
        XCTAssertFalse(edit.hasGrain)
        XCTAssertEqual(edit.changedStages(from: before), [.film])
        XCTAssertNotEqual(edit.keyMaterial(.film), before.keyMaterial(.film))
        XCTAssertEqual(edit.keyMaterial(.grain), before.keyMaterial(.grain))
        let enabled = try XCTUnwrap(history.commit(edit))
        XCTAssertEqual(enabled.changes.map(\.field.key), ["film.grain"])
        XCTAssertEqual(enabled.changes.first?.to, .flag(true))
        edit.effects.grain = 34
        history.commit(edit)
        history = try roundTrip(history)
        XCTAssertEqual(history.current, edit)
        let reverted = try XCTUnwrap(history.revert(at: 1))
        XCTAssertEqual(reverted.edit.film, before.film)
        XCTAssertEqual(reverted.edit.effects, edit.effects)
    }

    func testFormatIdentifiersPhysicalSizesAndLegacyDefault() throws {
        XCTAssertEqual(FilmFormat.allCases.map(\.rawValue), ["APS", "135", "6x9", "4x5", "8x10"])
        XCTAssertEqual(FilmFormat.allCases.map(\.displayName), ["APS", "135", "6×9", "4×5", "8×10"])
        XCTAssertEqual(FilmFormat.allCases.map(\.longEdgeMM), [23.6, 36, 84, 127, 254])
        for input in [#"{"stock":"E100"}"#, #"{"stock":"E100","format":"unknown"}"#] {
            let film = try JSONDecoder().decode(FilmSettings.self, from: Data(input.utf8))
            XCTAssertEqual(film.stock, .e100)
            XCTAssertEqual(film.format, .film135)
            let data = try JSONEncoder().encode(film)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(fields["format"])
        }
        XCTAssertEqual(FilmSettings(format: .aps), .identity)
        var film = FilmSettings(stock: .e100, format: .eightByTen)
        film.stock = .ultraMax400
        XCTAssertEqual(film.format, .eightByTen)
        film.stock = nil
        XCTAssertEqual(film, .identity)
        film.format = .sixByNine
        XCTAssertEqual(film, .identity)
    }

    func testFormatSurvivesPersistenceCopyAndPresetsBeforeEnablingSpatialEffects() throws {
        let base = EditModel(film: .init(stock: .portra400))
        let key = base.keyMaterial(.film)
        XCTAssertFalse(key.contains("format="))
        for format in FilmFormat.allCases {
            var edit = base
            edit.film.format = format
            let decoded = try roundTrip(edit)
            XCTAssertEqual(decoded, edit)
            XCTAssertNil(decoded.forwardExtras)
            XCTAssertFalse(decoded.decodesDifferently(from: base))
            if format != .film135 {
                XCTAssertEqual(decoded.changedStages(from: base), [.film])
                let marker = ";format=" + format.rawValue
                XCTAssertNotEqual(decoded.keyMaterial(.film), key)
                XCTAssertEqual(decoded.keyMaterial(.film).replacingOccurrences(of: marker, with: ""), key)
            }
            let copy = try roundTrip(EditSnapshot.capture(decoded).filtered(to: [.film]))
            XCTAssertEqual(copy.applied(to: .neutral), edit)
            let preset = try roundTrip(Preset(name: "Format", fromSections: [.film], of: decoded))
            XCTAssertEqual(preset.apply(to: .neutral), edit)
            var cleared = decoded
            cleared.film.stock = nil
            XCTAssertEqual(try roundTrip(cleared), .neutral)
        }
    }

    func testFormatHistoryRevertsWithoutAffectingGrainAndRestoresAfterStockClear() throws {
        let base = EditModel(film: .init(stock: .portra400))
        var edit = base
        edit.film.format = .sixByNine
        var history = EditHistory(baseline: base)
        let row = try XCTUnwrap(history.commit(edit))
        XCTAssertEqual(row.changes.map(\.field.key), ["film.format"])
        XCTAssertEqual(row.changes.first?.to, .text("6x9"))
        XCTAssertTrue(row.changes[0].summary.contains("135 → 6×9"))
        history = try roundTrip(history)
        XCTAssertEqual(history.undo(), base)
        XCTAssertEqual(history.redo(), edit)
        edit.film.grain = true
        history.commit(edit)
        var expected = base
        expected.film.grain = true
        XCTAssertEqual(history.revert(at: 1)?.edit, expected)

        history = EditHistory(baseline: edit)
        var cleared = edit
        cleared.film.stock = nil
        history.commit(cleared)
        XCTAssertEqual(history.revert(at: 1)?.edit, edit)
    }

    func testClipboardAndPresetsKeepFilmSeparateFromToneAndColor() throws {
        var source = EditModel(film: .init(stock: .rvp50, exposure: 0.75, mtf: true,
                                           grain: true, format: .fourByFive))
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

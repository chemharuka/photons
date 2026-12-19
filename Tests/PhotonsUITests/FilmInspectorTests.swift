import AppKit
import SwiftUI
import XCTest
import PhotonsCore
@testable import PhotonsUI

@MainActor
final class FilmInspectorTests: XCTestCase {
    func testCardBindsOnlyToFilmAndResetsInOneStep() {
        let session = CatalogSession()
        session.applyEdit { $0.light.exposure = 0.75 }
        session.commitEdit()
        let view = InspectorView(session: session)
        let history = session.history.count
        view.selectFilm(.portra400)
        XCTAssertEqual(session.history.count, history + 1)
        view.filmExposure.wrappedValue = 0.4351
        view.filmExposure.wrappedValue = 1.2351
        XCTAssertEqual(session.edit.film.exposure, 1.24)
        XCTAssertEqual(session.history.count, history + 1)
        view.commitFilmExposure()
        view.filmSwitch(\.mtf, label: "空间频率模拟").wrappedValue = true
        view.filmSwitch(\.grain, label: "颗粒模拟").wrappedValue = true
        XCTAssertEqual(session.history.count, history + 4)
        let before = session.edit
        XCTAssertEqual(before.film, FilmSettings(stock: .portra400, exposure: 1.24, mtf: true, grain: true))
        XCTAssertEqual(before.light.exposure, 0.75)
        view.selectFilm(nil)
        XCTAssertEqual(session.history.count, history + 5)
        XCTAssertEqual(session.edit.film, .identity)
        XCTAssertEqual(session.edit.light.exposure, 0.75)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.edit, before)
        view.selectFilm(.proImage100)
        XCTAssertFalse(session.edit.film.mtf)
        XCTAssertTrue(session.edit.film.grain)
    }

    func testFormatSelectionCommitsIndependentlyAndSurvivesStockChanges() {
        let session = CatalogSession()
        let panel = InspectorView(session: session)
        panel.selectFilm(.portra400)
        panel.filmExposure.wrappedValue = -1.25
        panel.commitFilmExposure()
        let initial = session.history.count
        XCTAssertEqual(panel.filmFormat.wrappedValue, .film135)
        panel.filmFormat.wrappedValue = .aps
        panel.filmFormat.wrappedValue = .fourByFive
        XCTAssertEqual(session.history.count, initial + 2)
        XCTAssertEqual(session.edit.film, FilmSettings(stock: .portra400, exposure: -1.25, format: .fourByFive))
        XCTAssertTrue(session.undo())
        XCTAssertEqual(panel.filmFormat.wrappedValue, .aps)
        XCTAssertTrue(session.redo())
        panel.filmSwitch(\.grain, label: "颗粒模拟").wrappedValue = true
        panel.selectFilm(.ultraMax400)
        XCTAssertEqual(panel.filmFormat.wrappedValue, .fourByFive)
        panel.filmFormat.wrappedValue = .sixByNine
        XCTAssertTrue(session.edit.film.grain)
        XCTAssertFalse(session.edit.film.mtf)
        panel.selectFilm(nil)
        XCTAssertEqual(panel.filmFormat.wrappedValue, .film135)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(panel.filmFormat.wrappedValue, .sixByNine)
    }

    func testReturningToZeroIsASeparateSavedStep() {
        let session = CatalogSession()
        let panel = InspectorView(session: session)
        panel.selectFilm(.portra400)
        let initial = session.history.count
        for value in [1.0, 0.0, 0.0] {
            panel.filmExposure.wrappedValue = value
            panel.commitFilmExposure()
        }
        XCTAssertEqual(session.history.count, initial + 2)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.edit.film.exposure, 1)
        XCTAssertTrue(session.redo())
        XCTAssertEqual(session.edit.film.exposure, 0)
    }

    func testHostedFilmCardAtNarrowWidth() throws {
        let session = CatalogSession()
        let panel = InspectorView(session: session)
        let sections = InspectorView.sections(in: .adjust)
        let i = try XCTUnwrap(sections.firstIndex(of: .film))
        XCTAssertEqual(sections[i-1], .blackLevel)
        XCTAssertEqual(sections[i+1], .light)
        for stock: FilmStock? in [nil, .vision5207, .ultraMax400] {
            panel.selectFilm(stock)
            if stock == .vision5207 { panel.filmFormat.wrappedValue = .fourByFive }
            let root = panel.filmCard.frame(width: 276).fixedSize(horizontal: false, vertical: true)
            let view = NSHostingView(rootView: root)
            let size = view.fittingSize
            XCTAssertEqual(size.width, 276, accuracy: 1)
            XCTAssertGreaterThan(size.height, 78)
            XCTAssertLessThan(size.height, 200)
            view.frame.size = size
            view.appearance = NSAppearance(named: .darkAqua)
            view.layoutSubtreeIfNeeded()
            if let directory = ProcessInfo.processInfo.environment["PHOTONS_FILM_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let url = URL(fileURLWithPath: directory).appendingPathComponent((stock?.rawValue ?? "off") + ".png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: url)
            }
        }
    }
}

import XCTest
import ImageIO
import PhotonsCore
@testable import PhotonsExport
@testable import PhotonsUI

/// 161 §1–§4 — the panel's default is 原尺寸, the popup reads `displayOrder`, switching to 原尺寸
/// clears the stale long edge (the "选原尺寸却出 2048" bug), and a finished report returns to the
/// parameter line as soon as anything changes.
@MainActor
final class ExportSheetSizingTests: XCTestCase {

    final class MemoryDraftStore: ExportDraftPersistence.Store {
        var values: [String: Data] = [:]
        func exportDraftData(forKey key: String) -> Data? { values[key] }
        func setExportDraftData(_ data: Data?, forKey key: String) {
            if let data { values[key] = data } else { values.removeValue(forKey: key) }
        }
    }

    private var scratch: URL!
    private var draftStore: MemoryDraftStore!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-sizing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        draftStore = MemoryDraftStore()
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func model() -> ExportSheetModel {
        ExportSheetModel(presetStore: ExportPresetStore(directory: scratch),
                         draftStore: draftStore)
    }

    // MARK: §1 / §9

    func testTheFirstSheetIsOriginalSizeAtQuality085() {
        let sheet = model()
        XCTAssertEqual(sheet.preset.sizingMode, .none)
        XCTAssertNil(sheet.preset.longEdge)
        XCTAssertEqual(sheet.preset.quality, 0.85)
        XCTAssertEqual(sheet.preset.format, .heic)
        XCTAssertEqual(sheet.preset.name, "默认")
    }

    // MARK: §2

    func testThePopupOrderIsOriginalLongEdgePercentAndStorageOrderIsUntouched() {
        XCTAssertEqual(ExportSizingMode.displayOrder.map(\.displayName),
                       ["原尺寸", "长边", "百分比"])
        XCTAssertEqual(ExportSizingMode.allCases, [.longEdge, .percent, .none],
                       "declaration order is the stored order and must not be reordered for the UI")
    }

    // MARK: §3 — the bug

    /// The old 网络 2048 draft carries `longEdge = 2048`; clicking 原尺寸 must clear it, otherwise
    /// `ExportPreset.renderScale` (which still honours `longEdge` in `.none`) renders at 2048 and the
    /// panel shows 原尺寸 while the file comes out 2048.
    func testSelectingOriginalClearsTheLongEdgeAndPredictsTheNativeSize() {
        let sheet = model()
        sheet.preset = ExportSheetModel.network2048Preset
        XCTAssertEqual(sheet.preset.sizingMode, .longEdge)
        XCTAssertEqual(sheet.preset.longEdge, 2048)

        sheet.selectSizingMode(.none)

        XCTAssertEqual(sheet.preset.sizingMode, .none)
        XCTAssertNil(sheet.preset.longEdge, "原尺寸必须清掉旧的长边，否则渲染仍是 2048")
        XCTAssertEqual(sheet.effectivePreset.sizingMode, .none)
        XCTAssertEqual(sheet.effectivePreset.longEdge, nil)

        let native = ImageSize(width: 6000, height: 4000)
        XCTAssertEqual(sheet.predictedSizeText(native: native), "6000×4000")
        XCTAssertEqual(sheet.preset.summary.contains("原尺寸"), true, sheet.preset.summary)
    }

    /// Defence in depth: even if a legacy preset reaches the run with `.none` **and** a long edge,
    /// the snapshot handed to `BatchExporter` drops the edge.
    func testTheRunSnapshotNormalisesANonePresetWithAStaleLongEdge() {
        let sheet = model()
        sheet.preset.sizingMode = .none
        sheet.preset.longEdge = 2048

        XCTAssertNil(sheet.effectivePreset.longEdge,
                     "导出路径用的那份 preset 不能带着 2048")
        XCTAssertEqual(sheet.predictedSizeText(native: ImageSize(width: 4000, height: 3000)),
                       "4000×3000")
    }

    // MARK: 168 §2 — 长边 default and 不扩大

    /// Switching to 长边 starts from the picture's own long edge, not the old hard-coded 2048.
    func testSelectingLongEdgeDefaultsToTheCurrentPicturesLongEdge() {
        let sheet = model()
        sheet.selectionNatives = [ImageSize(width: 6000, height: 4000)]

        sheet.selectSizingMode(.longEdge)

        XCTAssertEqual(sheet.preset.longEdge, 6000)
        XCTAssertNotEqual(sheet.preset.longEdge, 2048)
    }

    /// A batch uses the first selected picture's size; a portrait frame's long edge is its height.
    func testTheLongEdgeDefaultUsesTheFirstPictureAndItsLongerSide() {
        let sheet = model()
        sheet.selectionNatives = [ImageSize(width: 4000, height: 6000),
                                  ImageSize(width: 8000, height: 5000)]

        sheet.selectSizingMode(.longEdge)

        XCTAssertEqual(sheet.preset.longEdge, 6000)
    }

    /// A caller that only filled the cropped content sizes still gets a real-pixel default.
    func testTheLongEdgeDefaultFallsBackToTheSelectionContents() {
        let sheet = model()
        sheet.selectionContents = [ImageSize(width: 6000, height: 4000)]

        sheet.selectSizingMode(.longEdge)

        XCTAssertEqual(sheet.preset.longEdge, 6000)
    }

    /// Re-entering 长边 does not throw away a value the user already changed.
    func testAnAlreadyEditedLongEdgeSurvivesAnotherSelection() {
        let sheet = model()
        sheet.selectionNatives = [ImageSize(width: 6000, height: 4000)]
        sheet.selectSizingMode(.longEdge)
        sheet.preset.longEdge = 3200

        sheet.selectionNatives = [ImageSize(width: 8000, height: 5000)]
        sheet.selectSizingMode(.longEdge)

        XCTAssertEqual(sheet.preset.longEdge, 3200)
    }

    /// 不扩大 is on by default; the checkbox writes the same `noUpscale` the batch reads.
    func testNoUpscaleIsOnByDefaultAndWritable() {
        let sheet = model()
        XCTAssertTrue(sheet.preset.noUpscale)
        sheet.preset.noUpscale = false
        XCTAssertFalse(sheet.preset.noUpscale)
    }

    /// The photo renderer already renders at the preset scale. Exercise the sheet's production
    /// batch callback and read the written file back, including final half-map trimming.
    func testPhotoBatchAppliesPercentOnceBeforeHalfSizeGainMapTrim() throws {
        let native = ImageSize(width: 402, height: 242)
        for (percent, cap, hdr, width, height) in [(50, true, true, 200, 120),
                                                   (50, true, false, 201, 121),
                                                   (150, false, false, 603, 363),
                                                   (150, true, false, 402, 242)] {
            let sheet = model()
            sheet.preset = ExportPreset(format: hdr ? .heic : .png, bitDepth: hdr ? 10 : 8,
                hdr: HDRExport(enabled: hdr, gainMap: .iso, halfSize: true),
                sizingMode: .percent, noUpscale: cap, percent: percent, metadataLevel: .none)
            let name = "test-\(percent)-\(cap)-\(hdr)"
            let item = ExportItem(id: name, name: name)
            let expected = ImageSize(width: width, height: height)
            XCTAssertEqual(sheet.predictedOutputSize(native: native), expected, name)
            let report = sheet.batchRun([item], sheet.effectivePreset, scratch, CancellationToken()) { _, preset in
                let size = ExportSizing.outputSize(content: native, scale: preset.renderScale(content: native))
                let pixels = [Float16](repeating: 1, count: size.width * size.height * 4)
                return DisplayImage(width: size.width, height: size.height, rgba: pixels,
                                    primaries: preset.colorSpace, bitDepth: preset.effectiveBitDepth)
            }
            let row = try XCTUnwrap(report.outcomes.first)
            let url = try XCTUnwrap(row.fileURL, row.error ?? name)
            let io = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(io, 0, nil))
            XCTAssertEqual(decoded.width, width, name)
            XCTAssertEqual(decoded.height, height, name)
            XCTAssertEqual(row.pixelSize, expected, name)
            XCTAssertFalse(row.warnings.contains { $0.contains("resampled to") }, name)
        }
    }

    // MARK: §4 — the summary goes back to the parameters
    private func report(written: Int) -> BatchExportReport {
        let outcomes = (0..<written).map { index in
            BatchExportOutcome(index: index, id: "i\(index)", sourceName: "i\(index)",
                               fileURL: scratch.appendingPathComponent("i\(index).png"),
                               fileBytes: 1024,
                               pixelSize: ImageSize(width: 10, height: 10), seconds: 0.1,
                               xmpURL: nil, warnings: [], error: nil)
        }
        return BatchExportReport(outcomes: outcomes, seconds: 0.1,
                                 requestedConcurrency: 1, peakConcurrency: 1)
    }

    func testAFinishedReportReturnsToTheParameterLineWhenAnythingChanges() {
        let sheet = model()
        sheet.selectionCount = 3
        sheet.finish(with: report(written: 3))

        XCTAssertEqual(sheet.phase, .finished)
        XCTAssertTrue(sheet.summaryLine.hasPrefix("完成："), sheet.summaryLine)
        XCTAssertEqual(sheet.writtenCount, 3)

        sheet.preset.quality = 0.5

        XCTAssertEqual(sheet.phase, .idle, "改配置后必须回到参数行")
        XCTAssertTrue(sheet.summaryLine.hasPrefix("将导出 3 张"), sheet.summaryLine)
        XCTAssertEqual(sheet.writtenCount, 0)
        XCTAssertEqual(sheet.skippedCount, 0)
        XCTAssertEqual(sheet.cancelledCount, 0)
        XCTAssertEqual(sheet.failedCount, 0)
        XCTAssertEqual(sheet.startedAt, 0)
        XCTAssertEqual(sheet.finishedAt, 0)
    }

    /// The negative case: during `.running` nothing resets, because the report is live.
    func testAConfigurationChangeWhileRunningDoesNotResetTheReport() {
        let sheet = model()
        sheet.selectionCount = 3
        sheet.phase = .running

        sheet.preset.quality = 0.5

        XCTAssertEqual(sheet.phase, .running, "导出中不许被复位")
    }

    /// 选择集 is also configuration: changing it after a finished run returns to the parameter line.
    func testChangingTheSelectionAfterAFinishedRunResetsIt() {
        let sheet = model()
        sheet.selectionCount = 3
        sheet.finish(with: report(written: 3))
        XCTAssertEqual(sheet.phase, .finished)

        sheet.selectionCount = 5
        XCTAssertEqual(sheet.phase, .idle)
        XCTAssertTrue(sheet.summaryLine.hasPrefix("将导出 5 张"))
    }

    // MARK: - 206 MP readout

    /// Single selection: the MP line is `w·h / 1e6` at one decimal, from the predicted output.
    func testMegapixelsForASinglePicture() {
        let sheet = model()
        sheet.selectionContents = [ImageSize(width: 6000, height: 4000)]
        XCTAssertEqual(sheet.predictedSizeText(native: ImageSize(width: 6000, height: 4000)),
                       "6000×4000")
        XCTAssertEqual(sheet.predictedMegapixelText, "24.0 MP")
    }

    /// The MP number reads the same `outputSize` as `predictedSizeText`, including 163's half-size
    /// gain-map trim — an odd 6001×4001 forecasts 6000×4000, so it reads 24.0 MP, not 24.0 from
    /// 6001×4001 by accident.
    func testMegapixelsFollowTheHalfSizeGainMapTrim() {
        let sheet = model()
        XCTAssertEqual(sheet.hdrKind, .gainMap)
        sheet.selectionContents = [ImageSize(width: 6001, height: 4001)]
        XCTAssertEqual(sheet.predictedSizeText(native: ImageSize(width: 6001, height: 4001)),
                       "6000×4000")
        XCTAssertEqual(sheet.predictedMegapixelText, "24.0 MP")

        sheet.hdrHalfSize = false
        XCTAssertEqual(sheet.predictedMegapixelText,
                       String(format: "%.1f MP",
                              (Double(6001 * 4001) / 1_000_000 * 10).rounded() / 10),
                       "full size keeps 6001×4001")
    }

    /// Several pictures with the same output size print one MP number; different sizes print a
    /// count instead of pretending the first one describes the batch.
    func testMegapixelsCollapseForOneSizeAndCountForMany() {
        let sheet = model()
        sheet.selectionContents = [ImageSize(width: 6000, height: 4000),
                                   ImageSize(width: 6000, height: 4000)]
        XCTAssertEqual(sheet.predictedMegapixelText, "24.0 MP")

        sheet.selectionContents = [ImageSize(width: 6000, height: 4000),
                                   ImageSize(width: 6000, height: 4000),
                                   ImageSize(width: 3000, height: 2000)]
        XCTAssertEqual(sheet.predictedMegapixelText, "2 种尺寸")

        sheet.selectionContents = []
        XCTAssertNil(sheet.predictedMegapixelText, "no measured pixels → no row, not a guess")
    }

    /// 206 — a fresh sheet's preset asks for 240 PPI (Lightroom's default); an old built-in stays
    /// `nil` so reloading it keeps writing no resolution.
    func testNewSheetDefaultsTo240PPI() {
        let sheet = model()
        XCTAssertEqual(sheet.preset.ppi, 240)
        XCTAssertEqual(sheet.preset.effectivePPI, 240)
        XCTAssertNil(ExportSheetModel.network2048Preset.ppi)
        sheet.setPPI(700)
        XCTAssertEqual(sheet.preset.ppi, 600)
        sheet.setPPI(nil)
        XCTAssertNil(sheet.preset.ppi)
    }
}

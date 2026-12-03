import XCTest
@testable import PhotonsCore

/// §559 / §585 — a source file whose **name** carries the denoise marker never chooses v9 **on its
/// own**; a v9 the user picked explicitly is never pulled back.
///
/// The marker is the shipped product naming (`<原名>-denoised.dng`, `-denoised-2.dng`), so no writer
/// changes are needed and today's products take effect immediately. 559 applies the rule to the
/// automatic choice after the 555 policy table. 585 corrects that: the file name is only the
/// **default**, so `.v9` documents and legacy `stored == "9"` documents keep v9 — 「手动永远压过文件名
/// 规则」.
///
/// These cases are pure except the live-path one: no filter for the table, and one real RAW for the
/// resolver's read-back half. The decode path passes the same `denoised:` flag from the URL's last
/// path component (see `RAWDecoder.decodeDetailed`), and `photonsctl info` prints it.
final class DenoisedProductSkipV9_559Tests: XCTestCase {

    private let all = ["9", "9.dng", "8", "8.dng"]

    // MARK: - 1. the file-name marker

    func testTheShippedProductNamesAreRecognised() {
        XCTAssertTrue(DecoderVersionPreference.isDenoisedProduct(name: "L1030946-denoised.dng"))
        XCTAssertTrue(DecoderVersionPreference.isDenoisedProduct(name: "X-DENOISED-2.dng"))
        XCTAssertTrue(DecoderVersionPreference.isDenoisedProduct(name: "-denoise-3.dng"))
        XCTAssertTrue(DecoderVersionPreference.isDenoisedProduct(name: "/tmp/a/L1030946-denoised.dng"),
                      "the marker is read from the last path component")
    }

    func testUnmarkedNamesAreNotDenoised() {
        XCTAssertFalse(DecoderVersionPreference.isDenoisedProduct(name: "L1030946.dng"))
        XCTAssertFalse(DecoderVersionPreference.isDenoisedProduct(name: ""))
        XCTAssertFalse(DecoderVersionPreference.isDenoisedProduct(name: "noise.dng"),
                       "`noise` is not the marker")
    }

    // MARK: - 2. the automatic resolver still skips v9

    func testAutoHighISOWithDenoisedMarkerStartsWithEight() {
        let got = DecoderVersionPreference.candidates(
            policy: .auto, preference: .auto, iso: 3200, stored: nil,
            denoised: true, in: all)
        XCTAssertEqual(got.first, "8")
        XCTAssertFalse(got.contains("9"), "no v9 spelling may survive: \(got)")
    }

    // MARK: - 3. 585 — an explicit v9 wins over the file-name default

    func testV9DocumentWithDenoisedMarkerKeepsNine() {
        let got = DecoderVersionPreference.candidates(
            policy: .v9, preference: .auto, iso: 3200, stored: nil,
            denoised: true, in: all)
        XCTAssertEqual(got.first, "9", "a .v9 document is the user's pick: \(got)")
        XCTAssertTrue(got.contains("9.dng"))
    }

    func testLegacyStoredNineWithDenoisedMarkerKeepsNine() {
        let got = DecoderVersionPreference.candidates(
            policy: .auto, preference: .auto, iso: 3200, stored: "9",
            denoised: true, in: all)
        XCTAssertEqual(got.first, "9", "an old hand pick is the user's pick too: \(got)")
        XCTAssertTrue(got.contains("9.dng"))
    }

    /// §585's rule table: every row asserts the first candidate `candidates(policy:…)` returns.
    func testManualV9BeatsTheDenoisedFileNameRule() {
        func first(_ policy: DecoderVersionPolicy, stored: String?,
                   denoised: Bool, iso: Int? = 3200) -> String? {
            DecoderVersionPreference.candidates(
                policy: policy, preference: .auto, iso: iso, stored: stored,
                denoised: denoised, in: all).first
        }

        XCTAssertEqual(first(.v9, stored: nil, denoised: true), "9")
        XCTAssertEqual(first(.v9, stored: "9.dng", denoised: true), "9.dng")
        XCTAssertEqual(first(.auto, stored: "9", denoised: true), "9")
        XCTAssertEqual(first(.auto, stored: "9.dng", denoised: true), "9.dng")
        XCTAssertEqual(first(.auto, stored: nil, denoised: true), "8",
                       "the automatic decision keeps 559's default")
        XCTAssertEqual(first(.auto, stored: nil, denoised: false), "9",
                       "the reverse gate: no marker ⇒ the high-ISO rule still chooses v9")
        XCTAssertEqual(first(.v8, stored: "9", denoised: true), "8",
                       "the .v8 policy still overrides the spelling")
    }

    /// B — the live read-back half: a real denoised-named DNG and `.v9` answer v9, not Apple's default.
    func testLiveResolveKeepsManualV9ForADenoisedFile() throws {
        let candidates = [
            ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
            NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath,
        ].compactMap { $0 }
        guard let source = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0)
        }) else {
            throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-585-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let denoised = dir.appendingPathComponent(
            URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent + "-denoised.dng")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: denoised)

        let resolution = DecoderVersionPreference.resolve(
            policy: .v9, preference: .auto, iso: 3200, stored: nil,
            denoised: true, for: denoised)
        print("585 live: available=\(resolution.available) selected=\(String(describing: resolution.selected)) "
              + "readBacks=\(resolution.readBacks)")
        XCTAssertTrue(["9", "9.dng"].contains(resolution.selected ?? ""),
                      "手动 v9 必须生效：\(String(describing: resolution.selected))")
        XCTAssertFalse(resolution.notes.contains("全部候选都被改写"),
                       "手选 v9 不应退回默认：\(resolution.notes)")
    }

    /// The reverse gate: without the marker these three cases keep today's v9 answer.
    func testTheSameInputsWithoutTheMarkerStillChooseNine() {
        XCTAssertEqual(DecoderVersionPreference.candidates(
            policy: .auto, preference: .auto, iso: 3200, stored: nil,
            denoised: false, in: all).first, "9")
        XCTAssertEqual(DecoderVersionPreference.candidates(
            policy: .v9, preference: .auto, iso: 3200, stored: nil,
            denoised: false, in: all).first, "9")
        XCTAssertEqual(DecoderVersionPreference.candidates(
            policy: .auto, preference: .auto, iso: 3200, stored: "9",
            denoised: false, in: all).first, "9")
    }

    /// 585 — the automatic path keeps 559's "only v9 ⇒ ask for nothing"; the manual path above keeps
    /// the v9 spelling even when it is the only one.
    func testAFileWithOnlyV9AsksForNothingWhenChosenAutomatically() {
        let got = DecoderVersionPreference.candidates(
            policy: .auto, preference: .auto, iso: 3200, stored: nil,
            denoised: true, in: ["9", "9.dng"])
        XCTAssertTrue(got.isEmpty, "only v9 offered ⇒ follow Apple's default, not a hidden v9: \(got)")

        XCTAssertEqual(DecoderVersionPreference.candidates(
            policy: .v9, preference: .auto, iso: 3200, stored: nil,
            denoised: true, in: ["9", "9.dng"]).first, "9",
                       "a hand-picked v9 is not hidden")
    }

    func testResolutionLeavesOneAttributionNote() {
        let resolution = DecoderVersionPreference.resolve(
            policy: .auto, preference: .auto, iso: 3200, stored: nil,
            denoised: true, in: all) { $0 }
        XCTAssertEqual(resolution.selected, "8")
        XCTAssertTrue(resolution.notes.contains("文件名带 denoise：自动时跳过 v9（手动选择优先）"),
                      "实际 \(resolution.notes)")
    }
}

import XCTest
import PhotonsLocalization
@testable import PhotonsCore

/// 805 — F17：自动明暗的 `clippedScreen` 必须使用**当前** `HighlightCeiling`，不是写死的默认值。
///
/// 现状（修前）：`AutoLight.Sample.metrics` 的 `screenFloor` 写死 `HighlightCeiling.defaultLinear × peakMargin`
/// （+2.3 EV ≈ 4.899），而 `measureLinearSample` 的 S2 会把像素钳到 `HighlightCeiling.current`：
///   · 偏好 0 EV（线性 1）：S2 把高光钳到 1.0，旧阈值 4.899 永远数不到 ⇒ `clippedScreen` 恒 0，步骤 3 失效；
///   · 偏好 +4 EV（线性 16）：4.92 以下的合法 HDR 被旧阈值误计 ⇒ 步骤 3 多降 EV、画面被压平。
///
/// 本文件先红后绿：注入 `AppPreferences.store` 的偏好，测 `metrics` 与 `solve` 的步骤 3。
final class AutoLightCeilingAudit805Tests: XCTestCase {

    private var savedPref: Any?

    override func setUp() {
        super.setUp()
        savedPref = AppPreferences.store.object(forKey: HighlightCeiling.defaultsKey)
    }

    override func tearDown() {
        if let savedPref {
            AppPreferences.store.set(savedPref, forKey: HighlightCeiling.defaultsKey)
        } else {
            AppPreferences.store.removeObject(forKey: HighlightCeiling.defaultsKey)
        }
        super.tearDown()
    }

    private func setCeilingEV(_ ev: Double) {
        AppPreferences.store.set(HighlightCeiling.clampEV(ev), forKey: HighlightCeiling.defaultsKey)
    }

    /// 2 % 高光像素：一半 3.0（2…4），一半 4.91（4.8999 < 4.91 < 4.92），其余 98 % 是 0.05。
    ///
    /// 4.91 专门卡在旧硬编码阈值 `4.9246 × 0.995 = 4.8999` 与 +4 EV 下的 4.92 之间：
    /// 旧代码会把它误计成削顶，新代码在 16 的 ceil 下不该计。
    private func baseLuma() -> [Float] {
        let n = 100 * 100
        var luma = [Float](repeating: 0.05, count: n)
        for i in 0 ..< 100 { luma[i] = 3.0 }
        for i in 100 ..< 200 { luma[i] = 4.91 }
        return luma
    }

    /// 模拟 S2：把每个像素钳到当前 ceiling。
    private func clampedSample(ceiling: Double) -> AutoLight.Sample {
        let luma = baseLuma().map { Float(min(Double($0), ceiling)) }
        return AutoLight.Sample(width: 100, height: 100, luma: luma)
    }

    // MARK: - metrics

    /// 0 EV（线性 1）：被 S2 钳到 1.0 的 2 % 高光必须计入 `clippedScreen`（旧代码为 0 → 红）。
    func testClippedScreenCountsS2ClampedPixelsAtZeroEV() {
        setCeilingEV(0)
        XCTAssertEqual(HighlightCeiling.current, 1.0, accuracy: 1e-12,
                       "偏好 0 EV 时必须读回线性 1")
        let m = clampedSample(ceiling: HighlightCeiling.current).metrics()
        XCTAssertEqual(m.peak, 1.0, accuracy: 1e-6, "S2 把 2 % 高光钳在 1.0")
        XCTAssertEqual(m.clippedScreen, 0.02, accuracy: 1e-9,
                       "0 EV：撞到当前 ceiling 的像素必须计入 clippedScreen，不能恒 0")
    }

    /// +4 EV（线性 16）：4.92 以下（0.05 / 3.0 / 4.91）都远低于当前 ceiling，不得计入
    /// `clippedScreen`（旧代码把 4.91 误计为 1 % → 红）。
    func testClippedScreenIgnoresSubDefaultCeilingPixelsAtFourEV() {
        setCeilingEV(4)
        XCTAssertEqual(HighlightCeiling.current, 16.0, accuracy: 1e-12,
                       "偏好 +4 EV 时必须读回线性 16")
        let m = clampedSample(ceiling: HighlightCeiling.current).metrics()
        XCTAssertEqual(m.clippedScreen, 0, accuracy: 1e-12,
                       "+4 EV：4.92 以下的合法 HDR 不得被算成撞上限")
    }

    // MARK: - solve 的步骤 3

    /// 步骤 1 的基准曝光（标准类 p95 锚点）。
    private func step1Exposure(for sample: AutoLight.Sample) -> Double {
        let base = sample.metrics()
        return AutoLight.snapExposure(log2(AutoLight.broadHighlightTarget / max(base.p95, 1e-5)))
    }

    /// 0 EV：步骤 3 必须因为 `clippedScreen > 0` 触发降 EV（旧代码数不到钳在 1.0 的像素 ⇒ 不降 → 红）。
    func testSolveStep3RelaxesExposureAtZeroEV() throws {
        setCeilingEV(0)
        let sample = clampedSample(ceiling: HighlightCeiling.current)
        let plan = try AutoLight.plan(for: EditModel.neutral, lossAtDepth: { _ in 0 }) { _ in sample }
        let step1 = step1Exposure(for: sample)
        XCTAssertEqual(plan.report.frameClass, .standard, "夹具应是 C 类，isolate 步骤 3 的 clippedScreen 路径")
        XCTAssertLessThan(plan.exposure, step1 - 0.1,
                          "0 EV：S2 钳在 1.0 的像素进入 clippedScreen，步骤 3 必须降 EV（step1 \(step1) → \(plan.exposure)）")
    }

    /// +4 EV：4.92 以下的像素不该进入 `clippedScreen`，步骤 3 不应因它多降 EV
    /// （旧代码把 4.91 的 1 % 误计 ⇒ 降 0.3 EV → 红）。
    func testSolveStep3DoesNotRelaxExposureAtFourEV() throws {
        setCeilingEV(4)
        let sample = clampedSample(ceiling: HighlightCeiling.current)
        let plan = try AutoLight.plan(for: EditModel.neutral, lossAtDepth: { _ in 0 }) { _ in sample }
        let step1 = step1Exposure(for: sample)
        XCTAssertEqual(plan.report.frameClass, .standard, "夹具应是 C 类，isolate 步骤 3 的 clippedScreen 路径")
        XCTAssertEqual(plan.exposure, step1, accuracy: 1e-9,
                       "+4 EV：低于当前 ceiling 的合法 HDR 不应触发步骤 3 降 EV（step1 \(step1) → \(plan.exposure)）")
    }
}

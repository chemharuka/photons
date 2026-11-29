import XCTest
import Metal
import simd
@testable import PhotonsCore

/// 派单 071 — 黑电平校正：S1 线性域里一个**加性**的细粒度黑电平微调。
///
/// 用户的现象是「加了曝光后黑部变得更黑」。根因不在 S2 的 clamp 本身，而在它前面的乘法：解码器
/// 交给我们的 scene-linear 有负样本（`_1274394.dng` 实测 min −0.039、33 M 个负样本），曝光是
/// **乘性**增益，负值被同比例放大，S2 末尾的 `max(v, 0)` 再把它们删掉 —— 细节不是被压暗，是被删掉。
///
/// 修法是 ① 电平归一化之后、② 曝光增益之前加一条 `v = v + blackOffset`（±0.01，1/1000 粒度）。
/// 放在增益之前是这次的核心口径：修正量跟着同一个增益一起放大（+0.01 在 +2 EV 处抬 +0.04），
/// 正好按比例抵消负值的放大；放在增益之后是恒定抬升，高曝光抬不够、低曝光抬过头。
/// 566-A §24 把这趟加法搬到**解码之后、S1.5 之前**（`s1_4_black_offset.metal`）：顺序仍是
/// `(v + c)·gain`，但降噪、修复和 S0 现在也看到抬起来的数值。S1 里不再有 `_trim` 入口。
///
/// 这个文件钉四件事，每件都在真实代码上跑，不是复述规格：
///
///   1. **映射**：滑杆整数 −10…+10 → `n/1000` 精确，0 → 0，越界钳制，非整数位置四舍五入到一个 tick。
///   2. **恒等**：`blackOffset = 0` 的文档，`.sceneLinear` 键 material 与 main@73eca0b 逐字节相同
///      （直接对 `WindowTests`/`MaskTests` 钉的那条向量），旧文档重编码不出现 `blackOffset` 键；
///      §24 之后非 0 也不再进 S1 的 material，改由源缓冲那趟的 token 命名。
///   3. **内核算术**：把 **真的** `s1_scene_linear.metal` 与 `s1_4_black_offset.metal` 编译起来跑
///      合成像素，验证方向、幅度、「在增益之前」，以及 letterbox / alpha 两个守卫。
///   4. **用户现象**：真 RAW（`~/Desktop/test/L1030433.dng`）在 +2 EV 下三档 offset，报「被
///      `max(v,0)` 夹掉的像素数」与暗部（0–5 % 分位）均值，并断言单调向「细节回来」的方向走。
final class BlackLevelTests: XCTestCase {

    // MARK: - ① 映射（§2.1）

    /// 滑杆整数 → 文档值：`n/1000` **精确**，0 在中间，两端是 ±0.01。
    ///
    /// 「精确」在这里是可断言的：`n/1000` 在实数里就是 n 个千分之一，`Double(n) / 1000.0` 是正确
    /// 舍入的除法，所以它必然等于 `0.01` / `0.007` 这样的字面量本身 —— 不是「差一点点」。
    func testSliderPositionMapsToExactlyOneThousandth() {
        XCTAssertEqual(LightGroup.blackOffsetSliderRange, -10 ... 10, "滑杆行程 −10…+10（0.1 步）")
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 10), 0.01, "+10 → +0.01")
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: -10), -0.01, "−10 → −0.01")
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 0), 0, "0 → 0（默认居中）")

        for n in -10 ... 10 {
            let offset = LightGroup.blackOffset(fromSlider: Double(n))
            XCTAssertEqual(offset, Double(n) / 1000, "n = \(n) 必须是 n/1000")
            // 存的是 Double，但落在 1/1000 的格子上：读回滑杆位置必须一字不差。
            var light = LightGroup.identity
            light.blackOffset = offset
            XCTAssertEqual(light.blackOffsetSliderPosition, Double(n), "\(n) → \(offset) → 回来还是 \(n)")
        }

        // 越界钳到行程两端（手改文档 / 键盘敲大数）。
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 11), 0.01)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 400), 0.01)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: -11), -0.01)
        // 非有限值不是 ±0.01，也不是崩：它没有任何意义，落到默认的 0。
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: .nan), 0)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: .infinity), 0)

        // 面板没有 `step:`（046 不许刻度线），所以量化在模型层：位置吸到 **0.1** 的格子上
        // （「取值范围是 −10 到 10，但不是只能取整数」），也就是线性域的 1/10 000。
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 2.4), 0.0024)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 2.6), 0.0026)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: -6.6), -0.0066)
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 2.44), 0.0024, "2.44 → 最近 0.1 格 = 2.4")
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: 2.46), 0.0025, "2.46 → 最近 0.1 格 = 2.5")
        XCTAssertEqual(LightGroup.blackOffset(fromSlider: -0.04), 0, "-0.04 → 最近的 0.1 格是 0")
        // 0.002 这类值必须能表达 —— 这正是模型里存 Double 而不是整数格值的原因。
        var light = LightGroup.identity
        light.blackOffset = 0.002
        XCTAssertEqual(light.blackOffset, 0.002)
        XCTAssertEqual(light.blackOffsetSliderPosition, 2, "0.002 → 2.0（0.1 格上）")

        // 信封：±0.01，内核拿到的永远是钳过的值。
        XCTAssertEqual(LightGroup.blackOffsetRange, -0.01 ... 0.01)
        light.blackOffset = 0.4
        XCTAssertEqual(light.clampedBlackOffset, 0.01, "手改文档不能把线性缓冲推出去 ±0.01")
        light.blackOffset = -9
        XCTAssertEqual(light.clampedBlackOffset, -0.01)
        light.blackOffset = 0
        XCTAssertEqual(light.clampedBlackOffset, 0, "0 的钳制结果必须还是 0（键与内核都靠这个）")
    }

    // MARK: - ② 恒等：键 material 与旧文档（§2.3 / 验收 1、5、6）

    /// 没用过这个控件的文档，`.sceneLinear` 的键 material **逐字节**是 019/030 的那一条。
    ///
    /// 直接复制 `WindowTests` / `MaskTests` 钉住的那串文字（exposure 0.75 / 5200 K / tint 12 /
    /// hlr 0.4 / whites 10 / blacks −5）：那两个套件是旧文档的证人，这里是 071 自己在同一串文字上
    /// 的对照 —— 只要多一个字节，三处断言一起红。
    ///
    /// 566-A §24 — 黑电平搬到解码之后，S1 不再读它，所以 `;boff=` **不再进 S1 的 material**；
    /// 它变成源缓冲那趟 pass 的键（`RenderGraph.blackOffsetKeyToken`），而 S1 的键在 0 与非 0 上
    /// 都必须是同一串。这条测试因此问两个问题，而不是一个：S1 的 material 不认偏移，源缓冲的
    /// token 认，并且相邻刻度绝不撞键。
    func testTheSceneLinearKeyIsUnchangedForADocumentThatNeverUsedTheTrim() {
        var edit = EditModel.neutral
        edit.light.exposure = 0.75
        edit.light.temperature = 5200
        edit.light.tint = 12
        edit.light.highlightRecovery = 0.4
        edit.light.whites = 10
        edit.light.blacks = -5
        // P1f: `;alg=10` is S1's algorithm-version token (179 added 原色校准 to the stage) (`StageAlgorithmVersion` — 129 moved the blacks
        // level's dispatch boundary to |blacks| = 20), appended to every stage's material. The
        // *parameters* are still byte-identical to main@73eca0b, which is what `algorithmVersion: false`
        // asserts.
        let preBlackOffset = "ev=0.75000;temp=5200.00000;tint=12.00000;hlr=0.40000;wh=10.00000;bl=-8.33333"
        XCTAssertEqual(edit.keyMaterial(.sceneLinear, algorithmVersion: false), preBlackOffset,
                       "blackOffset = 0 时参数部分必须与 main@73eca0b 逐字节相同")
        XCTAssertEqual(edit.keyMaterial(.sceneLinear), preBlackOffset + ";alg=10",
                       "唯一的差别是算法版本号")
        XCTAssertEqual(RenderGraph.blackOffsetKeyToken(edit), "",
                       "0 时源缓冲那趟不存在，键 token 也必须缺席")
        // 566-A §26 — the source pass itself always exists now (it carries the primaries matrix), so
        // its token is non-empty even at offset 0; only the additive half is conditional.
        XCTAssertEqual(RenderGraph.sourcePassKeyToken(offset: 0),
                       "|src=p\(RenderGraph.primariesVersion)")
        XCTAssertEqual(RenderGraph.sourcePassKeyToken(offset: 0.007),
                       "|src=p\(RenderGraph.primariesVersion)|boff=0.00700")
        XCTAssertTrue(RenderGraph.denoiseBaseKey(identity: "raw-1", blackOffset: 0)
                        .contains("|src=p\(RenderGraph.primariesVersion)"),
                      "S1.5's memo must move when the source pass's matrix generation does")

        // 非 0：S1 的 material **不动**（它不读这个数了），源缓冲的 token 追加，而且追加的是
        // **内核真正加的那个数**（clamped）。
        edit.light.blackOffset = 0.007
        XCTAssertEqual(edit.keyMaterial(.sceneLinear), preBlackOffset + ";alg=10",
                       "566-A §24：偏移不再属于 S1 的 material")
        XCTAssertEqual(RenderGraph.blackOffsetKeyToken(edit), "|boff=0.00700")
        edit.light.blackOffset = -0.01
        XCTAssertEqual(RenderGraph.blackOffsetKeyToken(edit), "|boff=-0.01000")
        edit.light.blackOffset = 0.4                      // 越界：键与内核都说 +0.01
        XCTAssertEqual(RenderGraph.blackOffsetKeyToken(edit), "|boff=0.01000")
        edit.light.blackOffset = 0
        XCTAssertEqual(RenderGraph.blackOffsetKeyToken(edit), "",
                       "清零之后 token 必须回到空串")

        // 只差这一个参数的两份文档，**源缓冲的键**必须不同 —— 否则缓存会串。
        var one = EditModel.neutral
        var two = EditModel.neutral
        one.light.blackOffset = 0.001
        two.light.blackOffset = 0.002
        XCTAssertNotEqual(RenderGraph.blackOffsetKeyToken(one),
                          RenderGraph.blackOffsetKeyToken(two))
        XCTAssertEqual(one.keyMaterial(.sceneLinear), two.keyMaterial(.sceneLinear),
                       "S1 自己不读偏移，material 不许假装读")
    }

    /// 脏标记：它改的是 S1 的线性缓冲本身，所以只脏 `.sceneLinear`，不许顺手把 S2 也拖下水。
    func testTheTrimDirtiesOnlyTheSceneLinearStage() {
        var a = EditModel.neutral
        var b = a
        b.light.blackOffset = 0.003
        XCTAssertEqual(b.changedStages(from: a), [.sceneLinear])
        a.light.blackOffset = 0.003
        XCTAssertEqual(b.changedStages(from: a), [], "同一份文档没有阶段要重画")
        b.light.blackOffset = 0
        XCTAssertEqual(b.changedStages(from: a), [.sceneLinear], "清零也是一次线性域改动")
    }

    /// 旧文档：一段**不含** `blackOffset` 的 JSON 读成 0，重编码逐字节等于原文；`schemaVersion`
    /// 读到文件自己写的 4（不是 5 —— 版本号是文档的，不是代码的），新文档才是 5。
    ///
    /// 「旧 blob」按它真实的形状造：`EditModel.write(to:)` 就是 `prettyPrinted + sortedKeys`，所以
    /// 一份 pre-071 的文档**正好**是同一个编码器对同一份模型的输出，只是没有那个键、版本号是 4。
    /// 手工敲一段只有两个键的 JSON 不行 —— 编码器会补齐每一个组，那样的「原文」从来不存在。
    func testAPreBlackOffsetDocumentReadsAsZeroAndReEncodesByteForByte() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        var legacyModel = EditModel.neutral
        legacyModel.schemaVersion = 4
        legacyModel.light.exposure = 0.5
        legacyModel.light.blacks = -12
        let legacy = String(decoding: try encoder.encode(legacyModel), as: UTF8.self)
        XCTAssertFalse(legacy.contains("blackOffset"), "旧 blob 里本来就没有这个键")

        let model = try JSONDecoder().decode(EditModel.self, from: Data(legacy.utf8))
        XCTAssertEqual(model.light.blackOffset, 0, "缺键 = 0，不是别的默认值")
        XCTAssertEqual(model.schemaVersion, 4, "旧文档读入不报错，版本号是它自己写的那个")
        XCTAssertEqual(model.light.exposure, 0.5)
        XCTAssertEqual(model.light.blacks, -12)
        XCTAssertEqual(model, legacyModel, "读进来的就是写出去的那份文档")

        let reencoded = try encoder.encode(model)
        XCTAssertEqual(String(decoding: reencoded, as: UTF8.self), legacy,
                       "重编码必须逐字节等于原文（0 不写键）")

        // 仓库里的老 fixture（M1 的手写最小文档）也不许长出这个键。
        let fixture = Self.repoRoot.appendingPathComponent("Tests/Fixtures/edit-neutral.json")
        let old = try EditModel.load(from: fixture)
        XCTAssertEqual(old.light.blackOffset, 0)
        XCTAssertFalse(String(decoding: try encoder.encode(old), as: UTF8.self).contains("blackOffset"))

        // 新文档：schemaVersion 9（2026-10-28 加了 colorGrading 的九个数；8 是黑白 的 switch 与八段
        // mix），而且**仍然**不写 blackOffset 这个键。
        // 新文档：schemaVersion 9（2026-10-28 加了 纹理/清晰度/去雾），而且**仍然**不写
        // blackOffset 这个键。
        // 新文档：schemaVersion 10（2026-10-28 加了 `healSpots`，078 P0-1 的 修复画笔），
        // 而且**仍然**不写 blackOffset 这个键。
        // 2026-10-29: 11 (030's absolute `blackLevel`/`whiteLevel` deleted — one black point left).
        // 2026-10-31: 13 (175 deleted 120b's `effects.dehazeDepth`).
        XCTAssertEqual(EditModel.currentSchemaVersion, 13)
        XCTAssertEqual(EditModel.neutral.schemaVersion, 13)
        let fresh = String(decoding: try encoder.encode(EditModel.neutral), as: UTF8.self)
        XCTAssertTrue(fresh.contains("\"schemaVersion\" : \(EditModel.currentSchemaVersion)"),
                      "新文档的版本号取自 currentSchemaVersion，不写死")
        XCTAssertFalse(fresh.contains("blackOffset"), "0 不写键 —— 旧 blob 的逐字节稳定靠这条")
        // 2026-10-28: 黑白 的两个新键同样在默认值上缺席，所以 schema-7 的 blob 也能逐字节重编码。
        XCTAssertFalse(fresh.contains("blackAndWhite"))
        XCTAssertFalse(fresh.contains("\"mix\""))
        // 2026-10-28 (P0-6): and the three S3.8 numbers are absent at 0 too, so a schema-8 blob also
        // re-encodes byte for byte.
        XCTAssertFalse(fresh.contains("\"texture\""))
        XCTAssertFalse(fresh.contains("\"clarity\""))
        XCTAssertFalse(fresh.contains("\"dehaze\""))
        // schema 9 的 quarterTurns 一样：默认 0 就是缺席，所以 schema-8 的 blob 逐字节重编码。
        XCTAssertFalse(fresh.contains("quarterTurns"))
        // schema 10 的 healSpots 同样：空列表就是缺席，所以 schema-9 的 blob 逐字节重编码。
        XCTAssertFalse(fresh.contains("healSpots"))

        // 用过控件的文档才写键，而且读回来还是同一个数。
        var used = EditModel.neutral
        used.light.blackOffset = -0.007
        let usedJSON = try encoder.encode(used)
        XCTAssertTrue(String(decoding: usedJSON, as: UTF8.self).contains("\"blackOffset\" : -0.007"))
        XCTAssertEqual(try JSONDecoder().decode(EditModel.self, from: usedJSON).light.blackOffset, -0.007)
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PhotonsCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
    }

    // MARK: - ③ 内核算术：方向、幅度、在增益之前（§2.2 / 验收 3）

    /// 合成像素 `−0.02 / 0 / 0.5`，`blackOffset = +0.01`、曝光 0：
    ///
    ///     −0.02 → −0.01     0 → +0.01      0.5 → 0.51
    ///
    /// 曝光 +1 EV（gain = 2）时前两项**再 ×2**：`−0.02 → −0.04+0.02 = −0.02`、`0 → +0.02` —— 这就是
    /// 「在增益之前」的取证。如果 offset 落在增益之后，`−0.02` 会是 `−0.02 − 0.02 + 0.01 = −0.03`，
    /// 不是 0 EV 的两倍。
    func testTheOffsetIsAddedBeforeTheGain() throws {
        let harness = try KernelHarness()
        let values: [Float] = [-0.02, 0, 0.5]

        let base = try harness.run(rgb: values.map { [$0, $0, $0] }, gain: 1, offset: 0.01)
        XCTAssertEqual(Double(base[0]), -0.01, accuracy: 1e-6, "−0.02 + 0.01 = −0.01")
        XCTAssertEqual(Double(base[1]), 0.01, accuracy: 1e-6, "0 + 0.01 = +0.01")
        XCTAssertEqual(Double(base[2]), 0.51, accuracy: 1e-6, "0.5 + 0.01 = 0.51")

        let pushed = try harness.run(rgb: values.map { [$0, $0, $0] }, gain: 2, offset: 0.01)
        XCTAssertEqual(Double(pushed[0]), -0.02, accuracy: 1e-6, "(−0.02 + 0.01)·2")
        XCTAssertEqual(Double(pushed[1]), 0.02, accuracy: 1e-6, "(0 + 0.01)·2")
        XCTAssertEqual(Double(pushed[2]), 1.02, accuracy: 1e-6, "(0.5 + 0.01)·2")
        // 「再 ×2」逐项成立，而不只是碰巧落在同一侧。
        for i in 0 ..< values.count {
            XCTAssertEqual(Double(pushed[i]), Double(base[i]) * 2, accuracy: 1e-6,
                           "第 \(i) 项在 +1 EV 下必须是 0 EV 的两倍")
        }

        // 负的方向：−0.01 压黑，0 → −0.01，−0.02 → −0.03。
        let down = try harness.run(rgb: values.map { [$0, $0, $0] }, gain: 1, offset: -0.01)
        XCTAssertEqual(Double(down[0]), -0.03, accuracy: 1e-6)
        XCTAssertEqual(Double(down[1]), -0.01, accuracy: 1e-6)
        XCTAssertEqual(Double(down[2]), 0.49, accuracy: 1e-6)
    }

    /// `blackOffset = 0` 时内核**逐位**是今天的样子：不是「加了 0.0」，是同一串运算。
    ///
    /// 这里比的是 bit pattern：`v = (v − 0)/max(1 − 0, 1e−3)` 与 `v *= 1` 都是精确运算，所以任何一个
    /// 被误改成「无条件 `+ offset`」的写法都会立刻在 `−0.02`、`0` 这些值上露出来。
    func testAZeroOffsetLeavesEveryPixelBitIdentical() throws {
        let harness = try KernelHarness()
        let values: [Float] = [-0.02, -0.0001, 0, 0.001, 0.5, 1.7]
        let rgb = values.map { [$0, $0, $0] }

        let zero = try harness.run(rgb: rgb, gain: 1, offset: 0)
        for (i, v) in values.enumerated() {
            XCTAssertEqual(zero[i].bitPattern, v.bitPattern, "第 \(i) 个像素被改了：\(zero[i]) vs \(v)")
        }
        // 增益路径也一样：0 offset 下 gain 就是纯乘法（4 是 2 的幂，所以 float32 里仍然精确）。
        let twoStops = try harness.run(rgb: rgb, gain: 4, offset: 0)
        for (i, v) in values.enumerated() {
            XCTAssertEqual(twoStops[i].bitPattern, (v * 4).bitPattern, "gain 4 下第 \(i) 个像素不是 4v")
        }
    }

    /// 两个守卫：alpha = 0 的像素在偏移那趟里必须**精确写通**，S1 的 content rect 也不许把画布外的
    /// 0 抬成灰。
    ///
    /// 566-A §24 之后这两个守卫分居两趟：偏移跑在解码缓冲上（S0 还没画出 letterbox），所以画布外的
    /// 背景是 S0 在偏移**之后**写的 0 —— 它天然不会再被抬起来。这条测试因此钉两件事：
    ///   1. 偏移内核只碰 alpha ≠ 0 的照片像素，alpha = 0 原样交回；
    ///   2. S1 的 content rect 守卫仍然精确写通（偏移 = 0 时，content 外与 alpha 0 都不动）。
    func testTheLetterboxAndTheAlphaGuardStayExactWithANonZeroOffset() throws {
        let harness = try KernelHarness()
        // ① 偏移那趟：5×1，x = 2 的 alpha 是 0（「这里没有照片」），其余是照片。
        let source: [[Float]] = [
            [0, 0, 0, 1],
            [0.2, 0.2, 0.2, 1],
            [0.3, 0.3, 0.3, 0],
            [0.25, 0.25, 0.25, 1],
            [0, 0, 0, 1],
        ]
        let lifted = try harness.runOffset(source: source, offset: 0.01)
        XCTAssertEqual(Double(lifted[1][0]), 0.21, accuracy: 1e-6, "照片像素才吃到偏移")
        XCTAssertEqual(Double(lifted[3][0]), 0.26, accuracy: 1e-6)
        XCTAssertEqual(lifted[2], [0.3, 0.3, 0.3, 0], "alpha = 0 是「这里没有照片」，一个字段都不许动")

        // ② S1 的守卫：与生产中 S0 之后的样子一致 —— content rect 外与 alpha 0 都是 0。
        let afterS0: [[Float]] = [
            [0, 0, 0, 1],
            [0.21, 0.21, 0.21, 1],
            [0.3, 0.3, 0.3, 0],
            [0.26, 0.26, 0.26, 1],
            [0, 0, 0, 1],
        ]
        let out = try harness.run(source: afterS0, gain: 1, offset: 0, content: (x: 1, width: 3))
        XCTAssertEqual(out[0], [0, 0, 0, 1], "content rect 外的 0 必须原样写回，不能变成灰")
        XCTAssertEqual(out[4], [0, 0, 0, 1], "右边那条也一样")
        XCTAssertEqual(out[2], [0.3, 0.3, 0.3, 0], "alpha = 0 的像素原样交回")
        XCTAssertEqual(Double(out[1][0]), 0.21, accuracy: 1e-6)
        XCTAssertEqual(Double(out[3][0]), 0.26, accuracy: 1e-6)
    }

    /// 566-A §24 的结构性用例：同一个合成帧，`blackOffset = 0` 与 `0.01` 时「进入 S1.5 之前的缓冲
    /// 最小值」必须 ≥ 0，且两者相差 0.01（±1e-4）。
    ///
    /// 这钉的是「偏移真的搬到了 S1.5 之前」这件事本身：如果它还在 S1 里面，喂给降噪的缓冲不会动。
    /// 付的半段是 071 原本的用途 —— 解码器给的负样本必须能被抬回 0 以上。
    func testTheBlackOffsetLiftsTheBufferThatEntersS15() throws {
        let harness = try KernelHarness()
        let frame: [[Float]] = [
            [0, 0, 0, 1],
            [0.25, 0.25, 0.25, 1],
            [1.0, 1.0, 1.0, 1],
        ]
        func minLuma(_ rows: [[Float]]) -> Double {
            rows.map { 0.2126 * Double($0[0]) + 0.7152 * Double($0[1]) + 0.0722 * Double($0[2]) }
                .min() ?? .nan
        }
        let zero = minLuma(try harness.runOffset(source: frame, offset: 0))
        let lifted = minLuma(try harness.runOffset(source: frame, offset: 0.01))
        XCTAssertGreaterThanOrEqual(zero, 0, "blackOffset = 0 的缓冲不许是负的：\(zero)")
        XCTAssertGreaterThanOrEqual(lifted, 0, "blackOffset = 0.01 的缓冲不许是负的：\(lifted)")
        XCTAssertEqual(lifted - zero, 0.01, accuracy: 1e-4,
                       "进入 S1.5 的缓冲必须整整抬高 0.01：\(zero) → \(lifted)")

        // 071 的原始用途：解码器的负样本（−0.006）被抬回黑点之上。
        let subBlack: [[Float]] = [[-0.006, -0.006, -0.006, 1], [0.25, 0.25, 0.25, 1]]
        let resolved = minLuma(try harness.runOffset(source: subBlack, offset: 0.01))
        XCTAssertGreaterThanOrEqual(resolved, 0, "负样本必须被抬到 0 以上：\(resolved)")
        XCTAssertEqual(resolved, 0.004, accuracy: 1e-4)
    }

    /// 566-A §26 — the source pass now carries 075's exit matrix. The matrix is white-point
    /// preserving (row sums 1), so a neutral `(v, v, v)` must come out with three equal channels;
    /// the assertion is on the **shipped kernel**, not on the Swift matrix, because the pass is the
    /// only place the conversion runs now.
    func testWorkingPrimariesPassKeepsNeutralGreyNeutral() throws {
        let harness = try KernelHarness()
        let matrix = RenderGraph.primariesMatrix(from: ColorPrimaries.decoded,
                                                 to: ColorPrimaries.working)
        let greys: [[Float]] = [0.002, 0.05, 0.18, 0.5, 0.9].map { [$0, $0, $0, 1] }
        let out = try harness.runSourcePass(source: greys, offset: 0, matrix: matrix)
        let spread = out.map { max($0[0], $0[1], $0[2]) - min($0[0], $0[1], $0[2]) }.max() ?? 0
        print(String(format: "SOURCE PASS WHITE POINT: max |Δchannel| on neutral grey = %.3e", spread))
        for (i, row) in out.enumerated() {
            XCTAssertEqual(row[0], row[1], accuracy: 1e-6,
                           "neutral \(greys[i][0]) moved R≠G: \(row)")
            XCTAssertEqual(row[1], row[2], accuracy: 1e-6,
                           "neutral \(greys[i][0]) moved G≠B: \(row)")
            XCTAssertEqual(row[3], 1, accuracy: 0, "alpha must ride through untouched")
        }
    }

    /// 566-A §26 — the source pass is 「解码 → Rec2020 → 黑电平」, and the offset is additive in the
    /// **working** primaries. Rendering a synthetic neutral frame and stopping before S1 gives the
    /// S0 output, i.e. exactly the buffer the offset lands in: the two offsets must differ by 0.006
    /// on every channel (Rec.2020 domain), and the neutral source must stay neutral.
    func testTheSourcePassMovesTheBlackOffsetIntoTheWorkingPrimaries() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let w = 16, h = 8
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for i in 0 ..< w * h {
            rgba[i * 4] = 0.05; rgba[i * 4 + 1] = 0.05
            rgba[i * 4 + 2] = 0.05; rgba[i * 4 + 3] = 1
        }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
        func sample(offset: Double) throws -> [Float] {
            var edit = EditModel.neutral
            edit.light.blackOffset = offset
            let graph = try RenderGraph(input: RenderInput(image: image,
                                                          identity: "source-pass-\(offset)"))
            let r = try graph.render(edit, options: RenderOptions(
                scale: 1,
                display: DisplayOptions(primaries: .sRGB, bitDepth: 16, headroom: 16),
                useCache: false, wantsPixels: true, stopBefore: .sceneLinear))
            let img = try XCTUnwrap(r.display)
            let o = ((h / 2) * w + w / 2) * 4
            return (0 ..< 3).map { Float(img.rgba[o + $0]) }
        }
        let zero = try sample(offset: 0)
        let lifted = try sample(offset: 0.006)
        print(String(format: "SOURCE PASS ADD: zero %.6f/%.6f/%.6f lifted %.6f/%.6f/%.6f Δ %.6f/%.6f/%.6f",
                     zero[0], zero[1], zero[2], lifted[0], lifted[1], lifted[2],
                     lifted[0] - zero[0], lifted[1] - zero[1], lifted[2] - zero[2]))
        for c in 0 ..< 3 {
            XCTAssertEqual(lifted[c] - zero[c], 0.006, accuracy: 1e-4,
                           "channel \(c): \(zero) → \(lifted)；偏移必须整 0.006")
        }
        for c in 1 ..< 3 {
            XCTAssertEqual(zero[c], zero[0], accuracy: 1e-6,
                           "中性灰过 Rec2020 矩阵后三通道必须相等：\(zero)")
        }
    }

    /// 566-A §26 — a bright, out-of-sRGB-gamut pixel keeps its negative channel through the source
    /// pass; the matrix must not be paired with a clamp. The sample is the 546 fixture documented in
    /// §25 (`R 0.741 G 0.524 B −0.083`).
    func testTheSourcePassKeepsAnOutOfGamutNegativeChannel() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let w = 8, h = 8
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for i in 0 ..< w * h {
            rgba[i * 4] = 0.741; rgba[i * 4 + 1] = 0.524
            rgba[i * 4 + 2] = -0.083; rgba[i * 4 + 3] = 1
        }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
        var edit = EditModel.neutral
        edit.light.blackOffset = 0
        let graph = try RenderGraph(input: RenderInput(image: image, identity: "source-pass-gamut"))
        let r = try graph.render(edit, options: RenderOptions(
            scale: 1, display: DisplayOptions(primaries: .sRGB, bitDepth: 16, headroom: 16),
            useCache: false, wantsPixels: true, stopBefore: .sceneLinear))
        let img = try XCTUnwrap(r.display)
        let o = ((h / 2) * w + w / 2) * 4
        print(String(format: "SOURCE PASS GAMUT: in (0.741, 0.524, -0.083) → out (%.5f, %.5f, %.5f)",
                     Float(img.rgba[o]), Float(img.rgba[o + 1]), Float(img.rgba[o + 2])))
        XCTAssertLessThan(img.rgba[o + 2], 0,
                          "超色域负值必须在源缓冲里活下来，而不是被夹成 0：\(img.rgba[o])")
    }

    // MARK: - ③b 缓存键：黑电平必须重算，不能命中旧结果（§24.3）

    /// 566-A §24 — 同一帧在 `blackOffset = 0`（无 pass、`_head` 的字节）与 `0.006`（整趟抬起来）之间
    /// 必须是两张不同的图，而且 S1.5 的 memo 键必须**字符串不等**。
    ///
    /// 键里同时含 `nr`/`cnr`：那是 §24 点名的五元组；但图只把 `base` 挂在
    /// `denoiseBaseKey`（identity × offset × tuning）上，两个 amount 仍是 §13 的一趟 pointwise
    /// mix —— 拖滑杆不该重跑算子。
    func testTheDenoiseMemoKeyNamesTheBlackOffsetAndTheRenderMoves() throws {
        let zeroKey = RenderGraph.denoiseSourceKey(identity: "raw-1", blackOffset: 0,
                                                   luma: 50, chroma: 50)
        let liftedKey = RenderGraph.denoiseSourceKey(identity: "raw-1", blackOffset: 0.006,
                                                     luma: 50, chroma: 50)
        XCTAssertNotEqual(zeroKey, liftedKey, "拉了黑电平却命中 S1.5 的旧 memo")
        XCTAssertTrue(liftedKey.contains("boff=0.00600"), "键里必须写内核真正加的那个数：\(liftedKey)")
        let otherAmount = RenderGraph.denoiseSourceKey(identity: "raw-1", blackOffset: 0.006,
                                                       luma: 25, chroma: 50)
        XCTAssertNotEqual(liftedKey, otherAmount, "两个 amount 也在 §24 的五元组里")
        XCTAssertNotEqual(RenderGraph.denoiseBaseKey(identity: "raw-1", blackOffset: 0),
                          RenderGraph.denoiseBaseKey(identity: "raw-1", blackOffset: 0.006),
                          "算子本身（base）必须按 offset 重算")

        // Pixels: one graph, two documents. 96×64 is enough for the GMW statistics and keeps the
        // test a test rather than an export.
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let width = 96, height = 64
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 0x9E3779B9
        func noise() -> Float {
            seed = seed &* 1664525 &+ 1013904223
            return Float(seed & 0xFFFF) / 65535 - 0.5
        }
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let n = noise() * 0.01
            rgba[i] = Float16(0.18 + n)
            rgba[i + 1] = Float16(0.18 + n * 0.8)
            rgba[i + 2] = Float16(0.18 - n * 0.6)
            rgba[i + 3] = 1
        }
        let image = LinearImage(width: width, height: height, rgba: rgba,
                                colorSpace: "sRGB", decoderVersion: "test")
        let graph = try RenderGraph(input: RenderInput(image: image, identity: "black-offset-memo"))
        func render(_ edit: EditModel) throws -> String {
            var options = RenderOptions(scale: 1, useCache: true, wantsPixels: true)
            let result = try graph.render(edit, options: options)
            if let t = result.output { graph.recycle(output: t) }
            return try XCTUnwrap(result.display).sha256()
        }
        var doc = EditModel.neutral
        doc.effects.nonBayerLuminanceNR = 50
        doc.effects.nonBayerColorNR = 50
        let zero = try render(doc)
        doc.light.blackOffset = 0.006
        let lifted = try render(doc)
        XCTAssertNotEqual(zero, lifted, "同一张图在偏移前后必须是两张不同的渲染")
        // …and the memo is not permanently stuck on the lifted one: going back is the first picture.
        doc.light.blackOffset = 0
        XCTAssertEqual(try render(doc), zero, "回到 0 必须回到第一张图")
    }

    // MARK: - ④ 用户现象：真 RAW 在 +2 EV 下（验收 4）

    /// 「加曝光后暗部更黑」的定量版本。
    ///
    /// 同一张 `L1030433.dng`（1/8 解码），+2 EV（gain = 4），`blackOffset` 三档 0 / +0.005 / +0.01：
    /// 数**被 `max(v, 0)` 夹掉的像素**（三通道全 ≤ 0 的像素，也就是 S2 的 clamp 会把它们变成纯黑）
    /// 与**暗部 0–5 % 分位的均值**（S1 输出的线性亮度）。细节回来的方向 = 夹断像素变少、暗部均值
    /// 上升，两条都必须单调。
    func testOnARealRawTheTrimPullsShadowDetailBackOutOfTheClamp() throws {
        guard let url = Self.rawFixture else { throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW") }
        let harness = try KernelHarness()
        let decoded = try RAWDecoder().decode(url, options: DecodeOptions(decoderVersion: nil, scale: 0.125))
        let pixels = Self.float32Pixels(decoded)

        var rows: [(offset: Double, clipped: Int, negative: Int, shadow: Double, lowest: Double)] = []
        for offset in [0.0, 0.005, 0.01] {
            let out = try harness.run(frame: pixels, width: decoded.width, height: decoded.height,
                                      gain: 4, offset: Float(offset))          // +2 EV
            var clipped = 0, negative = 0
            var luma: [Double] = []
            luma.reserveCapacity(decoded.width * decoded.height)
            var lowest = Double.infinity
            for i in stride(from: 0, to: out.count, by: 4) {
                let r = Double(out[i]), g = Double(out[i + 1]), b = Double(out[i + 2])
                if r <= 0 && g <= 0 && b <= 0 { clipped += 1 }
                if r < 0 { negative += 1 }
                if g < 0 { negative += 1 }
                if b < 0 { negative += 1 }
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                luma.append(l)
                lowest = min(lowest, l)
            }
            luma.sort()
            let fivePercent = max(1, luma.count * 5 / 100)
            let shadow = luma.prefix(fivePercent).reduce(0, +) / Double(fivePercent)
            rows.append((offset, clipped, negative, shadow, lowest))
            print(String(format: "071 raw %d×%d @ +2 EV · offset %+.3f · 夹断像素 %d/%d (%.2f %%) "
                         + "· 负样本 %d · 暗部 0–5%% 均值 %.6f · min %.6f",
                         decoded.width, decoded.height, offset, clipped, luma.count,
                         Double(clipped) / Double(luma.count) * 100, negative, shadow, lowest))
        }

        XCTAssertGreaterThan(rows[0].clipped, 0,
                             "这条测试只有在 +2 EV 真的把像素夹掉时才有意义，否则它是空的")
        // 097 之后这条曲线在第一个刻度就饱和了：解码不再走 Apple 的镜头 warp（逐平面文件改由 S0 按文件
        // 三平面 warp），于是 1/8 解码缓冲里既没有那份重采样 ringing 造出来的负样本，也没有「越抬越少」
        // 的梯度——实测夹断像素 [1494, 0, 0]、负样本 [13307, 0, 0]。所以判据从「每一档都必须严格变少」
        // 改成「单调不减 + 端点必须真的变少」：机制（抬黑电平只会减少夹断）仍然被钉住，但不再要求一张
        // 本来就没有梯度的图像伪造出梯度。
        XCTAssertLessThanOrEqual(rows[1].clipped, rows[0].clipped,
                                 "+0.005 不许比 0 夹得更多：\(rows.map(\.clipped))")
        XCTAssertLessThanOrEqual(rows[2].clipped, rows[1].clipped,
                                 "+0.01 不许比 +0.005 夹得更多：\(rows.map(\.clipped))")
        XCTAssertLessThanOrEqual(rows[1].negative, rows[0].negative, "负样本不许变多：\(rows.map(\.negative))")
        XCTAssertLessThanOrEqual(rows[2].negative, rows[1].negative, "负样本不许变多：\(rows.map(\.negative))")
        XCTAssertLessThan(rows[2].clipped, rows[0].clipped, "整段必须真的少夹一些：\(rows.map(\.clipped))")
        XCTAssertGreaterThan(rows[1].shadow, rows[0].shadow, "暗部均值必须往上走：\(rows.map(\.shadow))")
        XCTAssertGreaterThan(rows[2].shadow, rows[1].shadow, "暗部均值必须往上走：\(rows.map(\.shadow))")
    }

    // MARK: - ⑤ 自动黑电平的输入（089）

    /// 解码缓冲的最小通道：R/G/B 都看，alpha 不看；空缓冲是 0；NaN 与 +∞ 不参与。
    func testMinChannelFindsTheDarkestSampleAndIgnoresAlphaNaNAndPositiveInfinity() {
        // 2×2，最小在 B 通道 −0.0027；alpha 故意放一个更负的数，证明跳过了 alpha。
        let image = Self.linear(width: 2, height: 2, pixels: [
            [0.1, 0.2, -0.0027, -9],
            [0.3, 0.4, 0.5, 1],
            [.nan, .infinity, 0.25, 1],
            [0.05, 0.06, 0.07, 1],
        ])
        XCTAssertEqual(Double(image.minChannel(sampleStride: 1)), -0.0027, accuracy: 1e-6,
                       "最小通道 = −0.0027（Float16 精度内）")

        // 已经非负：返回的正是最暗的正样本，而不是 0。
        let positive = Self.linear(width: 2, height: 1, pixels: [
            [0.4, 0.2, 0.3, 1],
            [0.5, 0.6, 0.7, 1],
        ])
        XCTAssertEqual(Double(positive.minChannel(sampleStride: 1)), 0.2, accuracy: 1e-4)

        // 采样点：最小落在 (0, 0)，stride 5 也看得见。
        var grid = [[Float16]](repeating: [0.5, 0.5, 0.5, 1], count: 10 * 10)
        grid[0] = [-0.0014, 0.5, 0.5, 1]
        let sampled = Self.linear(width: 10, height: 10, pixels: grid)
        XCTAssertEqual(Double(sampled.minChannel(sampleStride: 5)), -0.0014, accuracy: 1e-6)

        // 空缓冲：0，不是 −∞。
        let empty = LinearImage(width: 0, height: 0, rgba: [], colorSpace: "linear",
                                decoderVersion: "test")
        XCTAssertEqual(empty.minChannel(), 0)
    }

    // MARK: - ⑥ 自动黑电平的输入改在工作空间（094）

    /// 自动黑电平量的是 **Rec2020 工作空间**，不是解码缓冲的 sRGB 标签。
    ///
    /// 暗点 `sRGB ≈ (−0.009, −0.002, −0.001)` 换到 Rec2020 后三通道仍然全负，最负的是
    /// R ≈ −0.0063：既落在 0.003…0.008，又与解码缓冲的 `minChannel()`（−0.009）不相等 ——
    /// 矩阵真的乘过。把转换换成恒等时这里会返回 −0.009，绝对值掉出容差，用例立刻红。
    func testDarkestBelowBlackMeasuresInWorkingSpaceNotInTheDecodedLabel() {
        let image = Self.linear(width: 1, height: 1, pixels: [
            [-0.009, -0.002, -0.001, 1],
        ])
        let working = image.darkestBelowBlack(sampleStride: 1)
        XCTAssertEqual(Double(working), -0.00635, accuracy: 2e-3,
                       "Rec2020 里的最负值 ≈ −0.0063，不是 sRGB 的 −0.009")
        XCTAssertGreaterThanOrEqual(abs(Double(working)), 0.003, "必须落在工作空间的口径上")
        XCTAssertLessThanOrEqual(abs(Double(working)), 0.008, "且明显小于 sRGB 的 −0.018 级离群点")
        XCTAssertNotEqual(Double(working), Double(image.minChannel(sampleStride: 1)), accuracy: 1e-6,
                          "转换必须真的发生：工作空间与解码标签不是同一个数")

        // 已经非负 / 空缓冲 → 0（没有「黑点以下」的像素）。
        let positive = Self.linear(width: 1, height: 1, pixels: [[0.1, 0.2, 0.3, 1]])
        XCTAssertEqual(positive.darkestBelowBlack(sampleStride: 1), 0)
        let empty = LinearImage(width: 0, height: 0, rgba: [], colorSpace: "linear",
                                decoderVersion: "test")
        XCTAssertEqual(empty.darkestBelowBlack(), 0)
    }

    /// 候选集是**三通道全负**：单通道为负、其余通道亮的出色域点不计入。
    ///
    /// 两个出色域点都只有一个负通道（第二个换到 Rec2020 后也只剩 R ≈ −0.00985），它们只能当
    /// 解码缓冲的 `minChannel()`（−0.018），不能决定整幅黑场；返回值必须来自唯一的全负暗点。
    /// 把条件放宽成「任一通道为负」时，第二个点会以 −0.00985 赢过暗点，这条用例就红。
    func testDarkestBelowBlackExcludesOutOfGamutPointsWithOnlyOneNegativeChannel() {
        let image = Self.linear(width: 3, height: 1, pixels: [
            [-0.018, 0.30, 0.32, 1],
            [-0.018, 0.004, 0.003, 1],
            [-0.009, -0.002, -0.001, 1],
        ])
        let working = image.darkestBelowBlack(sampleStride: 1)
        XCTAssertEqual(Double(working), -0.00635, accuracy: 2e-3,
                       "返回值只能来自三通道全负的暗点")
        XCTAssertGreaterThan(Double(working), -0.008,
                             "不能是出色域点的工作空间 R ≈ −0.00985")
        XCTAssertEqual(Double(image.minChannel(sampleStride: 1)), -0.018, accuracy: 1e-4,
                       "解码缓冲里最负的仍是出色域点的 R = −0.018")
    }

    private static func linear(width: Int, height: Int, pixels: [[Float16]]) -> LinearImage {
        LinearImage(width: width, height: height,
                    rgba: pixels.flatMap { $0 }, colorSpace: "linear", decoderVersion: "test")
    }

    // MARK: - ⑦ 105: 测量专用解码

    /// 派单 105 验收 1 + 2 —— 测量解码的配方真的是「全零 + lens off」，而且 L1030415 的
    /// 单像素过冲被拿掉了。
    ///
    /// 配方读的是 **filter 赋值后回读的值**（`lastMeasurementRecipe`），不是调用点的意图；所以
    /// Apple 若把某个赋值吞掉，这条会红，而不是继续相信 `DetailSettings`。
    func testMeasurementDecodePinsEveryDetailAxisToZeroAndDropsTheOutliers() throws {
        guard let url = Self.raw(named: "L1030415.dng", env: "PHOTONS_TEST_RAW_105") else {
            throw XCTSkip("no L1030415 fixture; set PHOTONS_TEST_RAW_105")
        }
        let decoder = try RAWDecoder()
        let image = try decoder.decodeForMeasurement(url, scale: 0.5)
        let recipe = try XCTUnwrap(decoder.lastMeasurementRecipe, "测量解码必须留下配方")
        print("105 recipe · \(recipe)")

        XCTAssertTrue(recipe.contains("sharpness=0.000"), "锐化必须是 0：\(recipe)")
        XCTAssertTrue(recipe.contains("cnr=0.000"), "色彩降噪必须是 0：\(recipe)")
        XCTAssertTrue(recipe.contains("lnr=0.000"), "降噪必须是 0：\(recipe)")
        XCTAssertTrue(recipe.contains("detail=0.000"), "细节必须是 0：\(recipe)")
        XCTAssertTrue(recipe.contains("lens=off"), "Apple 镜头校正必须关掉：\(recipe)")
        XCTAssertTrue(recipe.contains("scale=0.500"), "默认 scale = 0.5：\(recipe)")
        XCTAssertTrue(recipe.contains("ev=0.000"), "曝光必须是 0：\(recipe)")

        let candidates = image.blackCandidates(sampleStride: 5)
        print(String(format: "105 L1030415 %.0f×%.0f · 候选 %d · min %.6f · p0.1 %.6f · 超额 %d",
                     Double(image.width), Double(image.height), candidates.count,
                     candidates.min, candidates.p001, candidates.extremeCount))
        XCTAssertLessThanOrEqual(candidates.extremeCount, 5,
                                 "|v| ≥ 0.008 的候选必须 ≤ 5，实际 \(candidates.extremeCount)")
        XCTAssertGreaterThanOrEqual(Double(candidates.min), -0.005,
                                    "最小 |v| 必须 ≤ 0.005，实际 min \(candidates.min)")
    }

    /// 派单 105 验收 4 —— 三张参考帧上，测量解码的（带守卫的）自动值与显示解码的旧值相差 ≤ 0.002。
    ///
    /// 旧值 = 显示解码缓冲的 `darkestBelowBlack` → `−min`；新值 = 测量缓冲 + 「< 50 个 −0.008
    /// 超额点就用 p0.1」守卫。两者都在 scale 0.5 上量，比较的是同一次自动黑电平的答案。
    func testMeasurementDecodeDoesNotRegressTheThreeReferenceFrames() throws {
        let names = ["L1030402.dng", "L1030405.dng", "L1030433.dng"]
        var compared = 0
        for name in names {
            guard let url = Self.raw(named: name, env: "PHOTONS_TEST_RAW_105") else { continue }
            let decoder = try RAWDecoder()
            let display = try decoder.decode(url, options: DecodeOptions(scale: 0.5))
            let oldMin = display.darkestBelowBlack(sampleStride: 5)
            let old = Self.legacyAutoOffset(for: oldMin)
            let measured = try decoder.decodeForMeasurement(url, scale: 0.5)
            let c = measured.blackCandidates(sampleStride: 5)
            let raw = c.extremeCount < 50 ? c.p001 : c.min
            let new = Self.legacyAutoOffset(for: raw)
            print(String(format: "105 %@ · 旧 %.4f (min %.6f) · 新 %.4f (min %.6f · p0.1 %.6f · 超额 %d)",
                         name, old, oldMin, new, c.min, c.p001, c.extremeCount))
            XCTAssertEqual(new, old, accuracy: 0.002, "\(name) 的自动值不许移动超过 0.002")
            compared += 1
        }
        if compared == 0 { throw XCTSkip("no reference RAW fixtures; set PHOTONS_TEST_RAW_105") }
    }

    /// The pre-105 estimator, kept here as the baseline the reference frames are compared against.
    private static func legacyAutoOffset(for minChannel: Float) -> Double {
        let raw = minChannel >= 0 ? 0 : -Double(minChannel)
        let stepped = (raw * 1000).rounded(.up) / 1000
        return Swift.min(Swift.max(stepped, LightGroup.blackOffsetRange.lowerBound),
                         LightGroup.blackOffsetRange.upperBound)
    }

    private static func raw(named name: String, env: String) -> URL? {
        let candidates = [
            ProcessInfo.processInfo.environment[env],
            NSString(string: "~/Desktop/test/\(name)").expandingTildeInPath,
        ].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    // MARK: - fixtures

    private static var rawFixture: URL? {
        let candidates = [
            ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
            NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath,
        ].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private static func float32Pixels(_ image: LinearImage) -> [Float] {
        var out = [Float](repeating: 0, count: image.width * image.height * 4)
        for i in 0 ..< out.count { out[i] = Float(image.rgba[i]) }
        return out
    }

    // MARK: - the harness: the shipped kernel, compiled here

    /// 把**真的** `s1_scene_linear.metal`（仓库里那一份，不是复制品）在测试进程里编译，喂像素，读回
    /// scene-linear 输出。
    ///
    /// 为什么不是「渲染一整帧再看 display」：display 是 0…1 且负值已经被 S4 夹成 0，`−0.02 → −0.01`
    /// 这种断言在那里根本不存在。这一层是 S1 自己的算术，唯一能看见它的地方就是它的输出。
    ///
    /// 纹理用 **float32**（产品管线是 float16）：这里量的是算术，不是半浮点的量化。参数结构体是本
    /// 文件的镜像 —— Metal 与 Swift 的结构体没有共享声明，镜像逐字段对齐（80 B），一段不齐就会在
    /// 数值上立刻露出来。
    private struct KernelHarness {
        static let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PhotonsCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root

        /// 191 — mirror of `Kernels/s1_scene_linear.metal`'s `S1Params`, field for field.
        ///
        /// 195 added the three calibrated white-balance rows (`w0…w2`) after `e`, so the struct is
        /// **seven** float4 = 112 B. They must be mirrored even though this harness never drags a
        /// slider: the kernel reads its struct by offset, and `e.z = 0` (the identity flag) is what
        /// makes it skip them. A narrower mirror would pass 64 B to a kernel that reads 112 B — the
        /// four fields this test does care about would still land correctly, which is exactly why a
        /// missing row must fail here by width instead of showing up as a mystery pixel later.
        struct Params {
            var a: SIMD4<Float>   // gain, wbR, wbG, wbB
            var b: SIMD4<Float>   // recovery, identity, blacks, whites
            var c: SIMD4<Float>   // contentOrigin.xy, contentSize.xy
            var e: SIMD4<Float>   // 566-A §24: x reserved/0; 147: gain; 195: matrix flag in z
            var w0: SIMD4<Float>  // 195: the calibrated WB matrix, identity rows here
            var w1: SIMD4<Float>
            var w2: SIMD4<Float>
        }

        let device: MTLDevice
        let defaultPipeline: MTLComputePipelineState
        let kneePipeline: MTLComputePipelineState
        let hybridPipeline: MTLComputePipelineState
        /// 566-A §24 — the offset pass that now runs on the decoded source before S1.
        let offsetPipeline: MTLComputePipelineState
        let queue: MTLCommandQueue

        init() throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
            self.device = device
            let url = Self.repoRoot
                .appendingPathComponent("Sources/PhotonsCore/Kernels/s1_scene_linear.metal")
            // 079 §2.1.2: the end points live in `tone_shape.metal` now; inline it like the app does.
            let s1 = try KernelLibrary.expandingLocalIncludes(of: url)
            // 566-A §24: the offset is its own file, on the decoded source. Compiling both into one
            // library keeps the harness a single `device.makeLibrary` and lets a case run the real
            // two-pass sequence (offset → S1) instead of a CPU imitation of it.
            let offsetURL = Self.repoRoot
                .appendingPathComponent("Sources/PhotonsCore/Kernels/s1_4_black_offset.metal")
            let source = s1 + "\n" + (try String(contentsOf: offsetURL, encoding: .utf8))
            let library = try device.makeLibrary(source: source, options: nil)
            self.defaultPipeline = try Self.pipeline(library, device: device, "s1_scene_linear")
            self.kneePipeline = try Self.pipeline(library, device: device, "s1_scene_linear_knee")
            self.hybridPipeline = try Self.pipeline(library, device: device, "s1_scene_linear_hybrid")
            self.offsetPipeline = try Self.pipeline(library, device: device, "s1_4_black_offset")
            guard let queue = device.makeCommandQueue() else { throw XCTSkip("no command queue") }
            self.queue = queue
            // schema 11 删掉了电平那一组 float4，宽度从 80 变成 64 —— 所以这里**不写死数字**，
            // 而是数 `.metal` 里 `S1Params` 的 float4 成员（每行 16 字节），再与 Swift 镜像比对。
            // 写死宽度的版本在删字段时只会变成一条「64 不等于 80」的红，说不清是哪边错了。
            let metal = try String(contentsOf: url, encoding: .utf8)
            let structBody = metal.components(separatedBy: "struct S1Params {").last?
                .components(separatedBy: "};").first ?? ""
            let float4s = structBody.components(separatedBy: "float4").count - 1
            XCTAssertGreaterThan(float4s, 0, "S1Params 的成员必须能在 .metal 里数出来")
            XCTAssertEqual(MemoryLayout<Params>.stride, float4s * 16,
                           "S1Params 的镜像必须与 Metal 侧同宽（\(float4s) 个 float4）")
        }

        private static func pipeline(_ library: MTLLibrary, device: MTLDevice,
                                     _ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else {
                throw XCTSkip("\(name) is not in the shipped source")
            }
            return try device.makeComputePipelineState(function: function)
        }

        /// 一条直线的合成图（每项 `[r, g, b]`，alpha 1）。返回每个像素的**红通道**（三通道同值）。
        func run(rgb: [[Float]], gain: Float, offset: Float) throws -> [Float] {
            var source = [Float]()
            for p in rgb { source += [p[0], p[1], p[2], 1] }
            let pixels = try execute(source: source, width: rgb.count, height: 1,
                                     gain: gain, offset: offset, content: nil)
            return stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }
        }

        /// 一条直线的完整 RGBA（letterbox / alpha 守卫要看四个字段）。
        func run(source: [[Float]], gain: Float, offset: Float,
                 content: (x: Int, width: Int)?) throws -> [[Float]] {
            var flat = [Float]()
            for p in source { flat += p }
            let pixels = try execute(source: flat, width: source.count, height: 1,
                                     gain: gain, offset: offset, content: content)
            var out: [[Float]] = []
            for i in 0 ..< source.count {
                out.append(Array(pixels[(i * 4) ..< (i * 4 + 4)]))
            }
            return out
        }

        func run(frame: [Float], width: Int, height: Int, gain: Float, offset: Float) throws -> [Float] {
            try execute(source: frame, width: width, height: height,
                        gain: gain, offset: offset, content: nil)
        }

        private func execute(source: [Float], width: Int, height: Int,
                             gain: Float, offset: Float,
                             content: (x: Int, width: Int)?) throws -> [Float] {
            let src = try texture(width: width, height: height)
            source.withUnsafeBytes { buf in
                src.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: buf.baseAddress!, bytesPerRow: width * 16)
            }
            let dst = try texture(width: width, height: height)
            // 566-A §24 — the production sequence is two passes: the additive offset on the decoded
            // source, then S1's gain/end points. The offset pass is skipped at 0 exactly as the graph
            // skips it, so the "0 leaves every bit alone" assertion is about no pass at all.
            let input: MTLTexture
            if offset != 0 {
                let lifted = try texture(width: width, height: height)
                var value = offset
                try dispatch(offsetPipeline, from: src, to: lifted, width: width, height: height, params: &value)
                input = lifted
            } else {
                input = src
            }

            // ① 电平不动（blk = 0, wht = 1），② 增益。identity 标志是 0，否则内核会直接拷贝 ——
            // 那会把「算术生效了吗」这个问题问成空的。
            var params = Params(
                a: SIMD4(gain, 1, 1, 1),
                b: SIMD4(0, 0, 0, 0),
                c: SIMD4(Float(content?.x ?? 0), 0,
                         Float(content?.width ?? width), Float(height)),
                e: SIMD4(0, 1, 0, 0),
                // 195: identity rows and `e.z = 0` — the kernel's matrix block is skipped, which is
                // the same bytes every non-dragging frame writes.
                w0: SIMD4(1, 0, 0, 0),
                w1: SIMD4(0, 1, 0, 0),
                w2: SIMD4(0, 0, 1, 0))

            let pipeline = defaultPipeline
            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else { throw XCTSkip("no command buffer") }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(input, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            let threads = MTLSize(width: width, height: height, depth: 1)
            let group = MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 32), height: 1, depth: 1)
            enc.dispatchThreads(threads, threadsPerThreadgroup: group)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed, "the S1 dispatch did not complete")

            return try readback(dst, width: width, height: height)
        }

        /// 566-A §24 — the offset pass alone, for the "what enters S1.5" assertion. A zero offset is
        /// the identity: the graph encodes no pass at all, so this returns the source verbatim.
        func runOffset(source: [[Float]], offset: Float) throws -> [[Float]] {
            var flat = [Float]()
            for p in source { flat += p }
            let out: [Float]
            if offset == 0 {
                out = flat
            } else {
                let src = try texture(width: source.count, height: 1)
                flat.withUnsafeBytes { buf in
                    src.replace(region: MTLRegionMake2D(0, 0, source.count, 1), mipmapLevel: 0,
                                withBytes: buf.baseAddress!, bytesPerRow: source.count * 16)
                }
                let dst = try texture(width: source.count, height: 1)
                var value = offset
                try dispatch(offsetPipeline, from: src, to: dst,
                             width: source.count, height: 1, params: &value)
                out = try readback(dst, width: source.count, height: 1)
            }
            var rows: [[Float]] = []
            for i in 0 ..< source.count {
                rows.append(Array(out[(i * 4) ..< (i * 4 + 4)]))
            }
            return rows
        }

        /// 566-A §26 — the source pass with a real primaries matrix, for the white-point assertion.
        func runSourcePass(source: [[Float]], offset: Float,
                           matrix: simd_float4x4) throws -> [[Float]] {
            var flat = [Float]()
            for p in source { flat += p }
            let src = try texture(width: source.count, height: 1)
            flat.withUnsafeBytes { buf in
                src.replace(region: MTLRegionMake2D(0, 0, source.count, 1), mipmapLevel: 0,
                            withBytes: buf.baseAddress!, bytesPerRow: source.count * 16)
            }
            let dst = try texture(width: source.count, height: 1)
            var value = offset
            try dispatch(offsetPipeline, from: src, to: dst,
                         width: source.count, height: 1, params: &value, matrix: matrix)
            let out = try readback(dst, width: source.count, height: 1)
            var rows: [[Float]] = []
            for i in 0 ..< source.count {
                rows.append(Array(out[(i * 4) ..< (i * 4 + 4)]))
            }
            return rows
        }

        private func dispatch<T>(_ pipeline: MTLComputePipelineState, from src: MTLTexture,
                                 to dst: MTLTexture, width: Int, height: Int,
                                 params: inout T,
                                 matrix: simd_float4x4 = simd_float4x4(diagonal: SIMD4<Float>(repeating: 1))) throws {
            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else { throw XCTSkip("no command buffer") }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(src, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&params, length: MemoryLayout<T>.stride, index: 0)
            // 566-A §26 — the source pass also carries the primaries matrix. This harness feeds
            // either the identity (the additive-tail cases) or the real matrix (the white-point case).
            var m = matrix
            enc.setBytes(&m, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            let threads = MTLSize(width: width, height: height, depth: 1)
            let group = MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 32), height: 1, depth: 1)
            enc.dispatchThreads(threads, threadsPerThreadgroup: group)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed, "dispatch did not complete")
        }

        private func readback(_ dst: MTLTexture, width: Int, height: Int) throws -> [Float] {
            var out = [Float](repeating: 0, count: width * height * 4)
            out.withUnsafeMutableBytes { buf in
                dst.getBytes(buf.baseAddress!, bytesPerRow: width * 16,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return out
        }

        private func texture(width: Int, height: Int) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                             width: width, height: height,
                                                             mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .shared
            guard let t = device.makeTexture(descriptor: d) else { throw XCTSkip("no texture") }
            return t
        }
    }
}

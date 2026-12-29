# Mac 胶片模拟移植记录

上游起点 3c5ae665。各项保留独立提交，按标题中的编号可用 `git log --oneline --grep='^PR-01'` 查阅。来源提交位于贡献者的独立开发分支。回退时按依赖逆序处理。除另有说明外，下列验证都在本次移植中运行，未使用指定实拍素材执行完整的 make verify。

## 色表来源

本分支提供 Photons 的生成脚本，运行旧版胶片模拟需在本机提供与 FilmLab-Python 1.0.0 配套的 FL01 色表及 MTF1 数据。请勿将这些开发输入提交到 Git。原始目录、源码、CSV 和照片均未包含在提交中。生成器读取另外提供的模型及数据，运行时不依赖 Python。原模型的 spectral.py SHA-256 为 `eacbde164b3daee126933e03933b3b97a878cde2c4045e7260be152ce61d243d`。有该版本的读者可按 scripts/generate-film-tables.py 的文件头准备环境并运行 `python3.11 scripts/generate-film-tables.py /path/to/FilmLab-Python --check`。这些表用于模拟，未用实拍胶片对照标定。

## 核心回归

本次在 macOS 上用仓库的 Tests/Fixtures/small-rggb.dng 设置 PHOTONS_TEST_RAW 和 PHOTONS_LANGUAGE=zh-Hans。首轮执行 `swift test --disable-automatic-resolution --filter 'FilmRenderTests|FilmSettingsTests|StageChainShapeTests|ThumbFingerprintScope405Tests|CopySettingsSectionsTests|CopyDefaults442Tests|PresetSnapshotTests|PresetTests|CopyPasteSettingsTests|CopySheetCardTests|CopySheetLightroomTests|SharpenScaleTests.testTheSharpenGenerationMovedAndNoOtherStageDid|LocalizationTableTests|FieldCoverageTests|VignetteCacheKey630Tests'`。

## PR-01a 为显影和预设增加十二种可选胶片响应

来源为个人分支 375709db、be666dc0（参数名称），依赖 上游 3c5ae665。此前无法持久化胶片选择或在预览和导出中显色。PhotonsCore、PhotonsCatalog、双语资源、SwiftPM、生成脚本和测试接入独立显色阶段，未启用时跳过。适配上游的显式清空、旧剪贴板、稀疏预设、锐化高光和 3D 纹理统计及释放。

本次 swift test 核心回归 130 项通过，无跳过，含 FilmRenderTests、CopyDefaults442Tests、PresetTests、LocalizationTableTests 和缓存断言。git diff --cached --check 通过。

未跑全量测试。这里为基础显色，后续参数和控制面板依赖本项。

## PR-01b 按片种和曝光模拟胶片空间频率响应

来源为个人分支 18efe441，依赖 PR-01a 221d2e38。为有数据的十种片种增加可选 MTF 滤波，接入 FilmMTF、显影图、Metal、历史记录、本地化、测试及生成脚本。没有数据时保持关闭。

本次 swift test --filter 'FilmSettingsTests|FilmRenderTests|FilmMTFTests|LocalizationTableTests' 26 项通过，零跳过。另运行 python3.11 scripts/generate-film-tables.py /path/to/FilmLab-Python --check，前序 12 份色表逐字节通过。

未测完整实拍对照。MTF 仅为模型近似，后续颗粒和画幅依赖本步。

## PR-01c 让胶片颗粒随片种、曝光和原片坐标变化

来源为个人分支 291a27e7，依赖 PR-01b 2eddeb82。在 FilmSettings、RenderGraph、Metal、历史、中文和英文资源中接入独立颗粒开关，缩放或移动窗口时使用全幅坐标，避免颗粒随窗口移动。

本次 swift build --target PhotonsCoreTests 成功。对新测试包运行 xcrun xctest，FilmMTFTests、FilmSettingsTests、FilmRenderTests 和锐化版本断言共 22 项通过。

未使用实拍胶片标定颗粒。撤销需先回退基于此项的曝光及画幅改动。

## PR-01d 胶片显色后按相反档数补偿线性曝光

来源为个人分支 93edbe9b，依赖 PR-01c 1df147cc。初始逐像素亮度匹配会抹去非线性影调。调整 FilmSettings、EditModel、RenderGraph、Metal 及胶片专属缓存版本，保留上游其他显影参数和锐化版本。同步维护算法版本断言。

本次 swift build --target PhotonsCoreTests 成功。xcrun xctest 选择三组胶片测试与锐化版本断言，24 项通过。前一步的十份频响表使用 python3.11 scripts/generate-film-mtf.py /path/to/FilmLab-Python --check 重算通过。

未跑全量测试，补偿不保证显色后的每个像素亮度不变。画幅计算依赖此项。

## PR-01e 用虚拟画幅和成片尺寸计算空间频率与颗粒

来源为个人分支 2801e31d，依赖 PR-01d e9199bfe。固定 36 mm 无法匹配不同画幅的频率和颗粒。FilmFormat、FilmSettings、FilmMTF、RenderGraph、历史与缓存键按所选长边换算，扩充十个片种的频率采样表，保留无胶片时的旧键。

本次 swift build --target PhotonsCoreTests 成功。xcrun xctest 运行 FilmRenderTests、FilmMTFTests、FilmSettingsTests 和锐化版本断言共 30 项通过。

没有数据的片种无法开启频率模拟。面板的画幅菜单依赖此项，尚未跑全套。

## PR-01f 在 Mac 调整面板加入胶片选择、曝光基准与空间效果开关

来源为个人分支 48bea0f4、be666dc0（中文参数名），依赖 PR-01e a64c2fa4。原面板没有编辑胶片的入口。FilmInspector、InspectorWorkspaceTabs 和 InspectorView 接入调整与撤销，并采用上游中英文字符串表和固定的辅助功能标识。更新面板测试。

本次 swift test --filter 覆盖 FilmInspectorTests、InspectorWorkspaceTests、BlackLevelCardTests、CopySheetCardTests、CurvePanelTests 和 LocalizationTableTests，62 项通过，缺 L1030415 的黑电平用例跳过。另以 generate-film-mtf.py --check 复核十份扩展数据通过。

限 macOS，未做其他语言人工检查或全套测试。回退前先撤销后续画幅入口，已有参数仍由核心解释。

## 提交索引

| 追踪编号 | 提交 | 行为 |
| --- | --- | --- |
| PR-01a | 221d2e38 | 片种和显色 |
| PR-01b | 2eddeb82 | 空间频率响应 |
| PR-01c | 1df147cc | 颗粒 |
| PR-01d | e9199bfe | 反向曝光补偿 |
| PR-01e | a64c2fa4 | 画幅与尺寸计算 |
| PR-01f | fb97c84b | Mac 面板 |
| PR-01g | 本节所在提交 | 画幅菜单 |


## PR-01g 在胶片面板显示画幅菜单和成片长边毫米数

来源为个人分支 ccf4020b，依赖 PR-01e a64c2fa4、PR-01f fb97c84b。此前画幅只能通过底层设置修改。FilmInspector 加入五档画幅、长边毫米数与帮助文字，更新两套本地化及 FilmInspectorTests，覆盖撤销和重置。

本次 swift test --filter 定向回归含胶片、历史、预设、缓存、复制、界面、本地化等共 243 项通过，缺 L1030415 的黑电平用例跳过。检查中英文截图，英文 4 项 FilmInspectorTests 通过。python3 scripts/check-metal-abi.py 检查 29 个结构体通过。

另以 PHOTONS_LANGUAGE=en 跑面板与本地化合计 12 项通过，原有 testPlaceholdersAndFormatSpecifiers 硬编码中文“档”，英文返回“stops”，1 项失败。该断言与原有译文未改，默认语言下通过。未运行完整 make verify。回退本项只撤去画幅入口。

# PR #10 胶片资源包

公开分支起点为 `a0cc8101`。仓库和 SwiftPM 开发构建保留 12 份公开色表、10 份 MTF 表。打包仅处理签名前的应用副本。每步单独验收和提交，回退按相反顺序进行。可用 `git log --oneline --grep='^ENC-0[123] '` 查找对应提交。

| 编号 | 验收目标 | 前置 |
| --- | --- | --- |
| ENC-01 `8764f422` | 构建可逐表验证的资源包 | PR-01g `a0cc8101` |
| ENC-02 | 按需读取资源包，支持离线使用和开发环境 | ENC-01 |
| ENC-03 | Mac 应用打包时处理资源副本 | ENC-02 |

## ENC-01 按表打包与校验

移植自 `cdb32588`。原先只有独立文件。新增 `FilmResourcePack.swift`、`scripts/film-pack/main.swift` 和 `scripts/package-film-data.sh`。每份表独立用 CryptoKit AES-GCM 封装，文件名、内容版本和密钥标识参与认证。内容版本按原始表计算。脚本仅对现有公开数据生成随包启用文件。生成物已加入 `.gitignore`。

本次在 macOS 运行 `swift build --target PhotonsCoreTests --disable-automatic-resolution` 和 `xcrun xctest -XCTest PhotonsCoreTests.FilmResourcePackTests .build/debug/PhotonsCoreTests.xctest`。构建成功，2 项测试全部通过，无跳过，覆盖内容版本、往返读取、错误密钥、篡改和表交换。`bash -n scripts/package-film-data.sh` 通过，原始公开资源无差异。

本步未接入运行时或应用打包，未跑全套。启用文件随包提供可供离线读取的密钥，不能用于保密分发。后续两步依赖本项。

## ENC-02 首次启用与离线读取

移植自 `7ff77ad7`，依赖 ENC-01 `8764f422`。原有 `FilmTables` 和 `FilmMTF` 只读取单独的资源文件。新增 `FilmResources`，在首次使用时校验资源清单，优先查找本机钥匙串。公开表可通过随包文件自动启用。密钥写入失败时当前进程仍可使用。存在资源包或启用文件时，包损坏会报错。两者均不存在的 SwiftPM 开发环境继续读取原始文件。保留公开分支的 `FilmTables.cachedTexture` 和渲染图对 3D 纹理的统计及释放。

本次运行 `swift build --target PhotonsCoreTests --disable-automatic-resolution` 成功，再运行以下命令。

```sh
xcrun xctest -XCTest PhotonsCoreTests.FilmResourcePackTests,PhotonsCoreTests.FilmMTFTests,PhotonsCoreTests.FilmRenderTests,PhotonsCoreTests.FilmSettingsTests .build/debug/PhotonsCoreTests.xctest
```

资源包 4 项、MTF 4 项、Metal 渲染 13 项、设置 12 项，共 33 项通过，无跳过。两轮不同密钥下均逐表比较 22 份公开资源，覆盖离线重开、损坏包和错误校准拒绝。渲染测试覆盖全部片种与 3D 纹理释放。使用内存替身模拟凭据存储，未读写真实系统钥匙串，未验证签名应用和全量测试。回退前应先撤销 ENC-03，避免应用只带有运行时无法读取的包。

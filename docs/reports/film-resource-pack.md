# PR #10 胶片资源包

公开分支起点为 `a0cc8101`。仓库和 SwiftPM 开发构建保留 12 份公开色表、10 份 MTF 表。打包仅处理签名前的应用副本。每步单独验收和提交，回退按相反顺序进行。可用 `git log --oneline --grep='^ENC-0[123] '` 查找对应提交。

| 编号 | 验收目标 | 前置 |
| --- | --- | --- |
| ENC-01 | 构建可逐表验证的资源包 | PR-01g `a0cc8101` |
| ENC-02 | 按需读取资源包，支持离线使用和开发环境 | ENC-01 |
| ENC-03 | Mac 应用打包时处理资源副本 | ENC-02 |

## ENC-01 按表打包与校验

移植自 `cdb32588`。原先只有独立文件。新增 `FilmResourcePack.swift`、`scripts/film-pack/main.swift` 和 `scripts/package-film-data.sh`。每份表独立用 CryptoKit AES-GCM 封装，文件名、内容版本和密钥标识参与认证。内容版本按原始表计算。脚本仅对现有公开数据生成随包启用文件。生成物已加入 `.gitignore`。

本次在 macOS 运行 `swift build --target PhotonsCoreTests --disable-automatic-resolution` 和 `xcrun xctest -XCTest PhotonsCoreTests.FilmResourcePackTests .build/debug/PhotonsCoreTests.xctest`。构建成功，2 项测试全部通过，无跳过，覆盖内容版本、往返读取、错误密钥、篡改和表交换。`bash -n scripts/package-film-data.sh` 通过，原始公开资源无差异。

本步未接入运行时或应用打包，未跑全套。启用文件随包提供可供离线读取的密钥，不能用于保密分发。后续两步依赖本项。

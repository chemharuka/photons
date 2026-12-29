# PR #10 胶片资源包

公开分支起点为 `996914a4`。SwiftPM 开发构建需要在本机准备 12 份 FL01 色表、10 份 MTF 表，仓库只保留资源目录及输入说明。打包仅处理签名前的应用副本。每步单独验收和提交，回退按相反顺序进行。可用 `git log --oneline --grep='^ENC-0[123] '` 查找对应提交。

| 编号 | 验收目标 | 前置 |
| --- | --- | --- |
| ENC-01 `f047b8ed` | 构建可逐表验证的资源包 | PR-01g `996914a4` |
| ENC-02 `56b5d7be` | 按需读取资源包，支持离线使用和开发环境 | ENC-01 |
| ENC-03 | Mac 应用打包时处理资源副本 | ENC-02 |

## ENC-01 按表打包与校验

移植自 `65990840`。原先只有独立文件。新增 `FilmResourcePack.swift`、`scripts/film-pack/main.swift` 和 `scripts/package-film-data.sh`。每份表独立用 CryptoKit AES-GCM 封装，文件名、内容版本和密钥标识参与认证。内容版本按原始表计算。脚本仅对现有公开数据生成随包启用文件。生成物已加入 `.gitignore`。

本次在 macOS 运行 `swift build --target PhotonsCoreTests --disable-automatic-resolution` 和 `xcrun xctest -XCTest PhotonsCoreTests.FilmResourcePackTests .build/debug/PhotonsCoreTests.xctest`。构建成功，2 项测试全部通过，无跳过，覆盖内容版本、往返读取、错误密钥、篡改和表交换。`bash -n scripts/package-film-data.sh` 通过，原始公开资源无差异。

本步未接入运行时或应用打包，未跑全套。启用文件随包提供可供离线读取的密钥，不能用于保密分发。后续两步依赖本项。

## ENC-02 首次启用与离线读取

移植自 `5bf14781`，依赖 ENC-01 `f047b8ed`。原有 `FilmTables` 和 `FilmMTF` 只读取单独的资源文件。新增 `FilmResources`，在首次使用时校验资源清单，优先查找本机钥匙串。公开表可通过随包文件自动启用。密钥写入失败时当前进程仍可使用。存在资源包或启用文件时，包损坏会报错。两者均不存在的 SwiftPM 开发环境继续读取原始文件。保留公开分支的 `FilmTables.cachedTexture` 和渲染图对 3D 纹理的统计及释放。

本次运行 `swift build --target PhotonsCoreTests --disable-automatic-resolution` 成功，再运行以下命令。

```sh
xcrun xctest -XCTest PhotonsCoreTests.FilmResourcePackTests,PhotonsCoreTests.FilmMTFTests,PhotonsCoreTests.FilmRenderTests,PhotonsCoreTests.FilmSettingsTests .build/debug/PhotonsCoreTests.xctest
```

资源包 4 项、MTF 4 项、Metal 渲染 13 项、设置 12 项，共 33 项通过，无跳过。两轮不同密钥下均逐表比较 22 份公开资源，覆盖离线重开、损坏包和错误校准拒绝。渲染测试覆盖全部片种与 3D 纹理释放。使用内存替身模拟凭据存储，未读写真实系统钥匙串，未验证签名应用和全量测试。回退前应先撤销 ENC-03，避免应用只带有运行时无法读取的包。

## ENC-03 Mac 应用打包

仅移植 `53d728f0` 中的 `scripts/bundle-app.sh` 改动，依赖 ENC-02 `56b5d7be`。公开分支把 SwiftPM 资源复制到 `.build/Photons.app/Contents/Resources`，原先会直接签署包含独立色表的副本。现在复制结束后先执行 `scripts/package-film-data.sh beta "$APP"`，通过校验后继续原来的签名流程。保留原有路径和构建方式。本条提交可通过 `git log -1 --oneline --grep='^ENC-03 '` 定位。

本次对 `scripts/bundle-app.sh` 和 `scripts/package-film-data.sh` 分别运行 `bash -n`，均通过。重跑 ENC-02 的核心测试目标构建和四组 XCTest，33 项通过，无跳过。另在 `.build/enc03/fixture.app` 内放入应用 Info.plist 和开发构建的胶片表副本，按以下方式验证。

```sh
scripts/package-film-data.sh beta .build/enc03/fixture.app
scripts/package-film-data.sh verify .build/enc03/fixture.app
```

两次均逐字节核对 12 份色表和 10 份 MTF 表，版本前缀为 `39df50fae355`。副本中资源包和启用文件均非空，未遗留独立的 `.film` 或 `.mtf`。用 `diff -qr` 对比 SwiftPM 复制的表和源文件，两者一致。相对 `996914a4`，公开资源目录无改动。

仅验证模拟副本，未运行完整应用启动、代码签名、真实钥匙串或全套测试。回退此项后重新打包可恢复原有散装表，ENC-02 同时支持两种资源布局。


## HC-03　保持胶片输入为开发机本地文件

依赖 HC-02 后的 ENC-03（`7cc4699b`），对应草稿 PR #10 的资源目录。旧分支把打包忽略项追加在上游已移除的目录规则后，导致试合并冲突。将这些忽略项移至本地文件区，同时在仓库任意位置忽略 .film、.mtf 和 FilmVault.key。保留原有应用包忽略规则。本次仅调整 .gitignore 及两份胶片记录，未改变渲染代码。

本次在隔离仓库对上游 main 运行 `git merge-tree --write-tree`，合并成功，合并树无原表。用 `git check-ignore` 验证原表、密钥、打包资源与原有构建目录，用 `swift package --disable-automatic-resolution dump-package` 核对 FilmData 资源声明，均通过。未执行打包或设备测试。旧版本仍需兼容的本地输入。回退时需保留忽略规则以免下次误提交。

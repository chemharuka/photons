## 白平衡拖动应复用屏幕上的解码结果

修改解码版本或降噪后，在新帧完成前拖动白平衡，旧图像仍在屏幕上。此前预览用新文档的参数访问旧缓存，会抛出 `notResident`。现在将解码版本、细节参数与白平衡全部取自同一驻留帧。独立预览仍发布相机能力和原片白平衡，只有加载了图库文档才记录自动解析的解码版本。

## 验证

在 `3c5ae665` 上用 `Tests/Fixtures/small-rggb.dng` 加入新用例，修改前复现了错误版本写入及 `notResident(scale: 0.125)`。修改后验证拖动不再额外解码，用户选择的版本保持不变。

- `PHOTONS_TEST_RAW="$PWD/Tests/Fixtures/small-rggb.dng" swift test --filter 'WhiteBalancePreviewTests|WhiteBalanceImmediate540Tests'` 共 11 项通过、1 项计时超标。
- `testTenSwitchesShowAsShotBeforeAnyFrameWithinFiveMilliseconds` 要求最慢切换不超过 5 ms。未改动的基线为 38.06 ms，修改后两次为 46.15 和 44.71 ms。该测试运行在首帧到达之前，未调用此次修改的能力回报方法。未调整阈值，排除该项后 11 项复跑通过。缺少完整验收使用的指定实拍样片，未执行完整 make verify。

追踪 PR-02，独立移植自个人分支 89747429。涉及 CatalogSession、LoupeController+Canvas、WhiteBalancePreviewTests。撤回会恢复按待处理参数查旧缓存的行为。用 git log --grep='^PR-02 ' 可查提交。

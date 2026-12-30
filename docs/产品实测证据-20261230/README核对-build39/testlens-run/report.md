# VouchLens 测试报告：RealtimeCap 0.2.10 README与最小验证验收

- 时间：2026-12-30 15:42:45
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：1103.9 秒
- **总判定：通过**

## 操作步骤/说明

2026-12-30 在仓库根重跑 swift test、Python unittest、check-imports、verify-model-lock、rtcap --help，核对 DMG 校验和与 README 本地链接，并检查 README 引用的设置模型页、验证页、字幕浮层截图；真实端到端沿用 0.2.10 阶段四证据。

## 期望结果

README 所述界面截图真实可读，最小验证证据显示构建/测试/产物/文档核对完成且无夸大。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 证据摘要图显示 Swift 单测 272 tests / 0 failures、Python 49 tests OK、模块依赖检查 PASS 128 个 Swift 文件、模型锁 PASS 5 个模型包 / 13 条记录 | 通过 | 0.98 | 图1显示测试通过，图2、3、4、5截图清晰展示设置、验证、字幕浮层等界面，符合README描述 | 图1；图2；图3；图4；图5 |
| 2 | 证据摘要图显示 build.sh 退出码 0、版本 0.2.10 (build 39)、DMG 的 SHA-256 与 .sha256 文件一致、rtcap --help 输出 5 个参数 | 通过 | 0.98 | 图1显示build.sh退出码0、版本0.2.10，rtcap --help输出5个参数，符合期望 | 图1 |
| 3 | 设置›模型截图是真实的 macOS 设置界面，能看到运行模式、识别与翻译模型、兜底机翻等设置项 | 通过 | 0.98 | 图2清晰显示设置界面，含运行模式、模型选择等项 | 图2 |
| 4 | 设置›验证截图显示 Transformer 复核开关/模型选择与资源卡片（复核模型内存、端口、系统资源等） | 通过 | 0.98 | 图2显示模型页含Transformer开关，图3显示验证页含复核开关及内存端口信息，符合期望 | 图2；图3 |
| 5 | overlay.png 是双语字幕浮层截图，包含大号中文译文主行与下方英文原文 | 通过 | 0.98 | 图4显示字幕浮层含中文主行与英文原文 | 图4 |
| 6 | 主窗口历史截图显示实时中英对照字幕历史条目与底部延迟/状态栏 | 通过 | 0.95 | 图5显示历史记录区有中英对照条目，底部状态栏显示延迟数据 | 图5 |

## 证据

- 图1（readme_verify_summary.png）：![图1（readme_verify_summary.png）](/tmp/rtcap-readme-verify/readme_verify_summary.png)  
  文件：`/tmp/rtcap-readme-verify/readme_verify_summary.png`
- 图2（settings-model.png）：![图2（settings-model.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/images/settings-model.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/images/settings-model.png`
- 图3（verify.png）：![图3（verify.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/images/verify.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/images/verify.png`
- 图4（overlay.png）：![图4（overlay.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/images/overlay.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/images/overlay.png`
- 图5（compact_03_main_history.png）：![图5（compact_03_main_history.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_03_main_history.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_03_main_history.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
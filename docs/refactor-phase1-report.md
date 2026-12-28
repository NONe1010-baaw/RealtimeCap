# 解耦与模块化改造 · 阶段 1 报告（文件级纯搬运，零行为变化）

分支 `refactor/modularize`，基线 `e400535`（见 `docs/refactor-phase0-baseline.md`）。

## 1. 提交记录（每步独立可回退）

| 提交 | 内容 |
|---|---|
| `2a1504c` | stage1.1：搬出 `TranslationEngine.swift`（578 行）与 `Cue.swift`（34 行） |
| `5486f48` | stage1.2：探针出宫到 `Probes/` + `ProbeRegistry` 表驱动；`SettingsUIState.swift`、`VerifySnapshot.swift` 搬出；AppModel ≤ 2800 行 |
| `0200599` | stage1.3：`Views.swift` 按 pane 拆到 `Views/` 目录（7 个文件） |
| `63ec63d` | stage1.4：`VerifyPane.swift` 拆成 `VerifyCenter.swift`（516）+ `VerifyPaneView.swift`（195） |
| （本报告提交） | stage1.5：验收记录 |

## 2. 结果行数

| 文件 | 改造前 | 阶段 1 后 |
|---|---:|---:|
| `Sources/RTCapApp/AppModel.swift` | 5,140 | **2,774**（验收线 ≤ 2,800 ✅） |
| `TranslationEngine.swift` | （在 AppModel 内） | 578 |
| `Cue.swift` | （在 AppModel 内） | 34 |
| `SettingsUIState.swift` | （在 AppModel 内，89 行） | 85 |
| `VerifySnapshot.swift` | （在 AppModel 内） | 34 |
| `VerifyCenter.swift` / `VerifyPaneView.swift` | VerifyPane.swift 739 | 516 / 195 |
| `Probes/`（11 个文件） | 0 | 2,042 |
| `Views/`（7 个文件） | Views.swift 1,303 | 1,328 |

`Probes/` 清单：`ProbeRegistry.swift`、`ModelModeProbes.swift`、`OverlayProbes.swift`、`QueueProbes.swift`、`SettingsModelProbes.swift`、`SpeechProbes.swift`、`DemoProbe.swift`、`FeedWavProbe.swift`、`ReviewProbe.swift`、`ProcProbe.swift`、`VerifyProbe.swift`。

`Views/` 清单：`ViewsSupport.swift`（语言表/取名助手）、`MainWindow.swift`（菜单项 + AppWindowView + SpeechToggle + LiveTranslationView）、`SettingsView.swift`（stored props + body + 页签）、`SettingsGeneralPane.swift`、`SettingsSubtitlesPane.swift`（含预览/外观/显示/位置/停留/预设辅助）、`SettingsModelsPane.swift`（含 settingsDisclosure/sliderRow 等通用小工具）、`SettingsVerifyPane.swift`。

## 3. 关键改动点（全部纯搬运）

1. **Cue / TranslationEngine 搬出**：`AppModel.swift` 41–612 原样搬到 `TranslationEngine.swift`，8–39 搬到 `Cue.swift`；方法体逐字未改。
2. **探针出宫**：
   - `AppModel.swift` 原 367–1675 的 30 个探针/辅助块按主题拆成 6 个 `Probes/*.swift`（`@MainActor extension AppModel`），入口方法仅去掉 `private` 供 `ProbeRegistry` 调用；
   - `ProcessVerifier.swift` / `ProcessReviewer.swift` / `VerifyPane.swift` 尾部的 `extension AppModel` 探针（`runProcProbe` / `runReviewProbe` / `runVerifyProbe`）搬到 `Probes/ProcProbe.swift` / `ReviewProbe.swift` / `VerifyProbe.swift`；业务文件不再认识 `AppModel`；
   - `AppModel` 类内的 `reviewProbeResetIndex/SetCurrent/Clear/AppendCue/CueTarget/DropCue` 辅助搬到 `Probes/ReviewProbe.swift`；
   - `RTCAP_FEEDWAV` 的 `beginFileFeed/feedTick` 搬到 `Probes/FeedWavProbe.swift`；
   - `AppModel.init()` 里「过程验证挂起判定 + 35 条 if 探针链」替换为 `ProbeRegistry.install(into: self)`；`Probes/ProbeRegistry.swift` 的 `probeKeys`（34 个键）、特例键（PROCPROBE/REVIEWPROBE/REVIEWLIVE）、35 条 `(key, delay, 调用)` 逐项照抄原 if 链（含 CUESDUMP 31s 闭包、AUTOSTART 2.0、MODEPROBE 2.0、ANIMPROBE 2.5 等）。
3. **Views 拆分**：按 pane 切成 `extension SettingsView` 计算属性（不新增/不删除任何 View、不改任何布局代码）；`SettingsView` 的 `@ObservedObject private var` 改为 `var`；`asrLocales/mtLanguages/asrLocaleName/mtLocaleName` 放 `ViewsSupport.swift` 并去 `private`。
4. **可见性调整（同模块跨文件所必需，无行为变化）**：`AppModel.swift` 中 90 个 `private` 声明（var/func/let/struct/enum/static）改为 internal；`SettingsView` 被拆走的计算属性/小工具与 `ViewsSupport` 的顶层 helper 由 `private` 改为 internal。
5. **落下的 2 个演示状态**：`demoTick` / `demoTimer` 是存储属性，Swift 扩展不能声明，暂留 `AppModel.swift`（阶段 3 随探针收进状态对象）；`Meter` 电平计类原在 AppModel 文件尾，现移到 `Probes/SpeechProbes.swift` 文件级 `private final class`。

## 4. 验收

- `./build.sh`：**rc=0，Build complete**（Release，0.1.1 版本号未动，未安装到 /Applications）。
- `AppModel.swift`：**2,774 行 ≤ 2,800** ✅；全仓最大文件 `SubtitleOverlay.swift` 1,352 行（阶段 2 拆浮层）。
- 18 个 `verify-*.sh` 与阶段 0 基线逐一对比（日志 `/tmp/refactor-stage1/logs/`，汇总 `/tmp/refactor-baseline/s1-summary.tsv`）：

| 脚本 | 基线 | 阶段1 | 结论 |
|---|---|---|---|
| display / dup / hold / latency / lines / position / process / repeat / review | 13 / 5 / 13 / 4 / 9 / 8 / 25 / 5 / 14 PASS，rc=0 | 同左逐项一致，rc=0 | ✅ 一致 |
| model-modes | 31 PASS rc=0 | 31 PASS rc=0 | ✅ 一致 |
| settings | 32 PASS rc=0 | 32 PASS rc=0 | ✅ 一致 |
| transition | 91 PASS rc=0 | **91 PASS rc=0**（日志逐帧 + 截图像素逐帧，结论全部通过） | ✅ 一致 |
| review | 14 PASS rc=0 | 14 PASS rc=0 | ✅ 一致 |
| logfile | 8 PASS rc=0 结论通过 | 6 PASS rc=0 结论通过；B 段 `[SKIP] 正常退出验证(屏幕锁定,合成 Cmd+Q 不生效)` | ✅ 通过（锁屏环境 SKIP） |
| models | rc=1 3 PASS（AX 找开关超时） | rc=0 **4 PASS**（D1 也过） | 环境 AX 波动，更好 |
| loop / near / queue | 基线红（2/1、4/2、5/1） | 完全相同的红（2/1、4/2、5/1） | 与基线一致（旧语义遗留，不在门禁） |
| switches | 23s，17 PASS 2 FAIL（基线红） | 当前机器每次 `ax` 调用约 19s，686s 仍未跑完，已终止（rc=137，0 PASS） | ⚠️ 环境过慢未能复测；脚本未改，不在门禁 |

- 基线 `verify-settings/models/switches` 里的 `killall RealtimeCap` 再次把 `/Applications/实时翻译.app` 关了，已重新拉起（0.1.1，pid 54498），未改动已装 App 二进制。

## 5. 给阶段 2 的交接

- `AppModel.swift` 里仍有 14 处 `@Published`/`didSet { overlay.contentDidChange() }`（5 个）等待阶段 2 改显式 `pushOverlayContent()`；`OverlayProbes` 依赖的 `animProbeActive`/`fullShownAt` 等现为 internal。
- `VerifySnapshot.swift` 已经是「只读快照」的雏形，阶段 2 可直接扩成 `VerifySnapshotProviding` 协议。
- `ProcessVerifier.swift` / `ProcessReviewer.swift` 的业务部分已无 `extension AppModel`，阶段 2 只需把两者剩下的 `AppModel` 字样扫掉并新建 `Log.swift`。
- `Probes/` 目前全部是 `extension AppModel`（同 target），阶段 4 拆 target 时整体搬去 `RTProbes` 并改为调各模块 public 接口。
- `verify-switches.sh` 在负载高的机器上 AX 每步 ~19s，后续可考虑只跑门禁脚本或以隔离副本跑。
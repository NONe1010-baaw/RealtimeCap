# 解耦与模块化改造 · 阶段 4 报告（拆 SwiftPM target 固化边界）

分支 `refactor/stage4`，从阶段 3 收尾提交 `a39ae55` 分出。本阶段按方案 §3.5 / §3.6 把单 target 的 11 个业务目录/文件组拆成 9 个内部 target + 原 `rtcap` + 装配根 `RTCapApp`，共 11 个 SwiftPM target；依赖方向由 `Package.swift` 与 `scripts/check-imports.sh` 双重固化。全部改动未引入第三方依赖，未改任何 UserDefaults 键、日志格式、视觉/交互与算法阈值。

## 1. 模块清单（`Sources/`，72 个 Swift 文件 / 16,325 行）

| Target | 文件 | 行数 | 职责 | Package.swift 依赖 |
|---|---:|---:|---|---|
| `RTCore` | 8 | 1458 | 系统采集 / 识别 / 翻译底层适配、`SpeechOutput`、`Log`、`RuntimePaths` | 无（仅系统框架） |
| `RTModel` | 7 | 586 | 共享值类型与端口：`Cue` / `PendingSentence` / `RoutingConfig` / `Ports` / `SettingsEnums` / `AudioClockStart` / `VerifySnapshot` | 无（仅 Foundation） |
| `RTASR` | 3 | 551 | `LocalASR` / 句子融合 / 识别流策略 | `RTModel`, `RTCore` |
| `RTTranslation` | 2 | 1344 | `TranslationEngine` + `LocalLLMTranslator` | `RTModel`, `RTCore` |
| `RTStyle` | 2 | 759 | `SubtitleStyle` + 样式持久化 + `OverlayRendering` 端口 | `RTModel` |
| `RTVerify` | 3 | 1335 | `ProcessVerifier` / `ProcessReviewer` / `VerifyCenter` | `RTModel`, `RTASR`, `RTTranslation`, `RTCore` |
| `RTPipeline` | 17 | 3748 | 阶段 3 的 13 个流水线对象 + 日志/模型文件辅助 | `RTModel`, `RTASR`, `RTTranslation`, `RTVerify`, `RTStyle`, `RTCore` |
| `RTUI` | 11 | 3089 | 主窗 / 设置页 / 浮层 / 验证页 / `SettingsUIState` / `AppFacade` | `RTModel`, `RTStyle`, `RTVerify`, `RTPipeline`, `RTTranslation`, `RTCore` |
| `RTProbes` | 12 | 2400 | 11 个探针文件 + `ProbeHost` / `ProbeRegistry` 表驱动 | 全部 8 个业务 target |
| `RTCapApp` | 6 | 698 | `@main` + `AppDelegate` + `AppModel` 门面/转发/验证快照/协议遵循 | 全部 9 个 target |
| `rtcap` | 1 | 357 | 独立命令行采集探针（未改动） | `RTCore` |

## 2. 搬迁与边界改造

### 2.1 文件搬迁（`git mv`，保留历史）
- `RTCore` ← 原 `RTCore/*` + `SpeechOutput.swift` + `Log.swift`；新增 `RuntimePaths.swift`（从 `LocalASR.swift` 抽出，RTASR / RTTranslation / RTPipeline 共用）。
- `RTModel` ← `Cue.swift`、`RoutingConfig.swift`（原 `ModelRouting.swift`）、`VerifySnapshot.swift`（只留值类型与 `VerifySnapshotProviding` 协议）；新增 `PendingSentence.swift`（`QueueMachineFallback` / `PendingSentence` / `PendingRecord` / `PreviewSample`）、`Ports.swift`（`OverlayContent`）、`SettingsEnums.swift`（`TranslationMode` / `SettingsPane`）、`AudioClockStart.swift`。
- `RTASR` ← `LocalASR.swift` / `ASRSentenceFusion.swift` / `ASRStreamingPolicy.swift`。
- `RTTranslation` ← `TranslationEngine.swift` / `LocalLLMTranslator.swift`。
- `RTStyle` ← `SubtitleStyle.swift` + 新增 `OverlayRendering.swift`（`OverlayRendering` 协议从浮层挪出；签名引用 `SubtitleStyle`，放 RTStyle）。
- `RTVerify` ← `ProcessVerifier.swift` / `ProcessReviewer.swift` / `VerifyCenter.swift`。
- `RTPipeline` ← 原 `Pipeline/*.swift` 13 个 + `SubtitleLog.swift` / `OfflineModels.swift` / `LocalModelFiles.swift` / `ModelManager.swift`。
- `RTUI` ← `SubtitleOverlay.swift` / `SettingsUIState.swift` / `VerifyPaneView.swift` / `Views/*.swift` + 新增 `AppFacade.swift`。
- `RTProbes` ← 原 `Probes/*.swift` 11 个 + 新增 `ProbeHost.swift` / `ProbeRegistry.swift`。
- `RTCapApp` ← `RealtimeCapApp.swift` / `AppDelegate.swift` / `AppModel.swift` / `AppModel+PipelineForwarding.swift` + 新增 `AppModel+VerifySnapshot.swift` / `AppModel+Conformances.swift`。

### 2.2 拆 target 后的接口改造
- **视图层去 AppModel**：`AppFacade`（RTUI，`@MainActor protocol AppFacade: ObservableObject`，约 50 个成员，均为 AppModel 已有成员的一对一转发）。`SettingsView` / `AppWindowView` / `LiveTranslationView` 改为 `<Model: AppFacade>` 泛型；`VerifyPaneView` 去掉 `@ObservedObject model`，改为直接接收 `proc: ProcessVerificationLog`；`SpeechToggle` / `SettingsMenuButton` 补 public init；`previewOverlay()` 默认 8 秒以协议扩展提供（`previewOverlay(seconds:)` 为协议要求）。
- **探针去 AppModel**：新增 `ProbeHost` 协议（从 AppModel 现有成员自动抽取 200 余条 read/write 需求 + 手工补 `settings/engine/styleStore/overlay/speechOutput/settingsUI/verify/demoTick` 等），11 个探针文件全部由 `extension AppModel` 改为 `extension ProbeHost`；`ProbeRegistry.install(into:)` 接受 `ProbeHost`；`ProbeHost.swift` 末尾补了默认参数便捷重载（`commitCurrent` / `enqueueSettled` / `completePending` / `processVerifiedFinal`，语义与原默认值一致）；探针里不能放协议的静态存储挪到文件级 `LongProbeCorpus` / `EchoTestCase`。
- **端口下沉**：`OverlayContent` → `RTModel/Ports.swift`，`OverlayRendering` → `RTStyle/OverlayRendering.swift`；`VerifySnapshot` 类型与 `VerifySnapshotProviding` → `RTModel/VerifySnapshot.swift`，`extension AppModel: VerifySnapshotProviding` 留在 `RTCapApp/AppModel+VerifySnapshot.swift`；`AppModel` 的 `AppFacade` / `ProbeHost` 遵循声明集中在 `AppModel+Conformances.swift`（无新增实现）。
- **依赖注入/日志**：`LocalASR` / `ModelManager` 内 `TranslationEngine.writeLog` 改 `Log.write`（RTTranslation 的 `writeLog` 仍保留转发）；RTModel / RTStyle 无用依赖已清掉（RTModel 仅 Foundation）。
- **public 化**：按 target 边界批量补 `public` 及 public init；`RGBA` / `ReviewProbeCounter` / `TranslationEngine` / `SettingsUIState` 等补齐外部可构造入口。未改原有逻辑。
- **门禁**：新增 `scripts/check-imports.sh`，按 §3.1 允许表检查每个文件 `import` 的内部模块，并强制两条硬规则（只有 `RTCapApp` 能 import `RTCapApp`；只有 `RTProbes` / `RTUI` / `RTCapApp` 能 import `RTProbes`）；已接入 `preflight.sh` 开头，违规直接非零退出。

### 2.3 与方案的偏差（说明）
1. `RTVerify` 依赖额外加 `RTTranslation`：`ProcessVerifier` / `VerifyCenter` 调 `LocalLLMTranslator.numberMismatch`（阶段 3 已存在）。
2. `RTStyle` 依赖 `RTModel`：`OverlayRendering` 的 `apply(_ content: OverlayContent)` 及样式桥接需要 `OverlayContent`（方案 §3.1 写 RTStyle 无业务依赖，实际需要一个纯值类型）。
3. `RTUI` 依赖额外加 `RTPipeline` / `RTTranslation`：所有设置页视图直接观察 `SettingsStore` / `LocalModelManager` / `TranslationEngine` / `ProcessVerificationLog`（泛型 `Model: AppFacade` 里用 `@ObservedObject` 绑定）。
4. `OverlayRendering` 放 `RTStyle` 而非原计划的 `RTModel/Ports.swift`：签名引用 `SubtitleStyle`，放 RTStyle 才能保持依赖向下（RTModel 不依赖 RTStyle）。
5. `RTModel` / `RTStyle` 的 Package.swift 依赖已缩到最小：`RTModel` 无 internal 依赖，`RTStyle` 只依赖 `RTModel`。
6. 视图层为协议化做了机械改动（泛型参数、public init、`VerifyPaneView` 参数），没有改任何界面布局/交互/文案/算法；`AppModel` 门面仍是 142 行（`AppModel.swift`），另拆 `AppModel+PipelineForwarding.swift` 294 行、`AppModel+VerifySnapshot.swift` 60 行、`AppModel+Conformances.swift` 20 行。
7. 为修编译：`SettingsModelProbes` 的 `asyncAfter` 去掉了 `[weak self]`（原闭包为 2 秒一次性任务）；`RGBA`/`ReviewProbeCounter` 等补 public init；`QueueProbes` 语料声明接入文件级 `LongProbeCorpus`。

## 3. 验收

### 3.1 编译 / 打包 / 门禁
- `scripts/check-imports.sh`：**PASS**，72 个 Swift 文件依赖全部符合允许表（已接入 `preflight.sh`）。
- 逐 target 单独编译：`RTModel` / `RTASR` / `RTTranslation` / `RTStyle` / `RTVerify` / `RTPipeline` / `RTUI` / `RTProbes` 全部 `rc=0`，零 error。
- `./package.sh`：**rc=0**（内部先 `./build.sh`）：
  - `swift build -c release --disable-sandbox -debug-info-format none`：`Build complete! (19.10 秒)`；
  - 版本 `0.1.1 arm64`，最低系统 `macOS 27.0`；`build/RealtimeCap.app` 组装并 ad-hoc 签名成功；
  - `[PASS] 无模型文件、无大体积载荷`；`[PASS] 只依赖系统框架,可直接拷到别的 Mac`；`[PASS] 图标已打包 (1.5M)`；`[PASS] 签名自校验通过`；
  - 产物：`dist/实时翻译-0.1.1-arm64.zip` 3.1M、`dist/实时翻译-0.1.1-arm64.dmg` 3.5M、`build/RealtimeCap.app` 6.3M。
- 业务模块代码里 `AppModel` 引用：`RTCore/RTModel/RTASR/RTTranslation/RTStyle/RTVerify/RTPipeline/RTUI` 共 46 处，逐行检查**全部是注释**，无代码引用。

### 3.2 回归（18 个 verify 脚本；汇总 `/tmp/stage4-summary.tsv`，日志 `/tmp/stage4-verify-*.log`；阶段 3 基线 `/tmp/stage3-summary.tsv`）

| 脚本 | 阶段 3 基线 | 阶段 4 | 结论 |
|---|---|---|---|
| verify-settings | 32/0 | **32/0 rc=0** | ✅ |
| verify-process | 25/0 | **25/0 rc=0** | ✅ |
| verify-hold | 13/0 | **13/0 rc=0** | ✅ |
| verify-logfile | 8/0 | **8/0 rc=0** | ✅ |
| verify-dup | 5/0 | **5/0 rc=0** | ✅ |
| verify-display | 13/0 | **13/0 rc=0** | ✅ |
| verify-lines | 9/0 | **9/0 rc=0** | ✅ |
| verify-position | 8/0 | **8/0 rc=0** | ✅ |
| verify-repeat | 5/0 | **5/0 rc=0** | ✅ |
| verify-review | 14/0 | **14/0 rc=0** | ✅ |
| verify-model-modes | 31/0 | **31/0 rc=0**（复跑，`/tmp/stage4-verify-verify-model-modes-rerun.log`） | ✅ |
| verify-transition | 91/0 | **91/0 rc=0** | ✅ |
| verify-latency | 4/0 | **4/0 rc=0** | ✅ |
| verify-models | 3 PASS rc=1（脚本找「自动安装模型」标签，界面为「自动安装系统语音资产」，历史遗留） | **3 PASS rc=1，同基线** | ✅ 一致 |
| verify-queue | 5/1（旧语义遗留红，不进门禁） | **5/1** | ✅ 一致 |
| verify-near | 4/2（旧语义遗留红，不进门禁） | **4/2** | ✅ 一致 |
| verify-loop | 2/1（旧语义遗留红，不进门禁） | **2/1** | ✅ 一致 |
| verify-switches | 17/2（A5/B6 窗口高度阈值 700 vs 实机 833，历史遗留） | **17/2，同 A5/B6** | ✅ 一致 |

说明：verify-model-modes 首轮跑出 29 PASS / 2 FAIL（auto_fallback 阶段 2 的两条日志断言），从该次 `/tmp/rtcap-modes.kWqy2B/auto_fallback.log` 可见等待试切间隔的 15.4s 内配置被外部连续改写（出现脚本本身不会写入的 `兜底识别模型 -> zipformer`、`运行模式 -> fallback_only`→`system`→`sense-voice`→`transformer` 等路由日志，`engine.configure` 重新下发了配置，导致本轮状态机被重置）；单独复跑 `./verify-model-modes.sh` 为 **31 PASS / 0 FAIL rc=0**，与阶段 3/2 基线一致。非代码回归。

副作用清理：跑完脚本后 `defaults delete com.realtimecap.desktop RTCAP_OPENSETTINGS` / `RTCAP_SIM_TRANSFORMER_MS` 已清；安装版 `/Applications/实时翻译.app` 未改动，测试中被 killall 的进程已用 `open -g` 后台恢复。

## 4. 留给后续
- 阶段 5（单测）未开始：当前 `Tests/` 不存在；可按方案 §5 为 `SentenceQueue` / `EndpointSplitter` / `AutoFallbackSwitch` / `SubtitleStage` / `SettingsStore` 补 XCTest。
- `RTPipeline` 17 文件 3748 行、`RTUI` 11 文件 3089 行仍是最大的两个 target；target 边界已固化，可在不破坏允许表的前提下继续内部分文件。

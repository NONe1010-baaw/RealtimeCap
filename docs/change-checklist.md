# 改动前影响面检查表

每次动代码前先回答三个问题,再决定"继续 / 回退":

1. **这次改动碰了哪些模块?**(查下面的矩阵)
2. **对应哪些验收脚本?**(必须跑,不许只看"我这能跑")
3. **失败时是"预期语义变化"还是"回归"?**(判定规则在最后)

> **第 0 步（2026-12-28 解耦改造后新增，任何改动先过这一关）：**
> 先读 **`docs/architecture-rules.md`（低耦合模块化开发规范）** 并逐条对照红线：
> - **不许新增反向依赖**：`import` 只能按规范 §1/§2 的 target 允许表（`./scripts/check-imports.sh` 在 `preflight.sh` 开头自动拦）；只有 `RTCapApp` 能 import `RTCapApp`，只有 `RTProbes`/`RTUI`/`RTCapApp` 能 import `RTProbes`。
> - **业务模块不许认识 `AppModel`**（RTCore/RTModel/RTASR/RTTranslation/RTStyle/RTVerify/RTPipeline/RTUI 的代码行不出现 `AppModel`）；视图只认 `AppFacade`；探针只认 `ProbeHost`；`AppModel.swift` ≤ 300 行、`Sources/RTCapApp` ≤ 900 行。
> - **跨模块只过端口协议 / 只读快照**，状态只有一个 owner；**设置只在 `SettingsStore` 读写**（新文件不许直接 `UserDefaults`）；**日志只走 `Log.write`**；**探针只在 `RTProbes`**；单文件 ≤ 2000 行；零第三方依赖。
> - 改完先跑 `swift test`（43 个纯逻辑单测）+ `./preflight.sh`；规范 §7 有红色自查命令，有任何一条不符不许提交。

---

## 一、影响面矩阵（2026-12-28 解耦后：按 target / 对象定位）

| 模块 | 涉及文件（当前路径） | 对应验收 | 真机验证 |
|---|---|---|---|
| 音频采集 | `RTCore/SystemAudioTap.swift` `RTCore/AudioProcesses.swift` `RTPipeline/SessionController.swift`（采集会话） | —(无自动脚本) | **必须**:分析器启动 + 有识别结果 |
| 识别/定稿 | `RTCore/StreamTranscriber.swift` `RTASR/LocalASR.swift` `RTPipeline/SessionController.swift` `RTPipeline/PipelineCoordinator.swift`（`handle`） | `queue` `loop` `dup` `repeat` `near` | 建议:播放 40s 看提交数与重复 |
| 断句/端点 | `RTPipeline/EndpointSplitter.swift` | `hold` `process` | 建议:看断句时机（句末标点 / 停顿阈值） |
| 句子队列 | `RTPipeline/SentenceQueue.swift` `RTPipeline/CueText.swift` `RTPipeline/PipelineCoordinator.swift`（`advanceQueue`） | `queue` `latency` | 建议:快语速 5 句连发 |
| 翻译调度 | `RTPipeline/TranslationDispatcher.swift` | `latency` `queue` | — |
| 翻译通道 | `RTTranslation/TranslationEngine.swift` `RTCore/RemoteTranslator.swift` `RTCore/LanguageTranslator.swift` | `latency` | 建议:本地/在线各测一次译文 |
| 本地 Transformer | `RTTranslation/LocalLLMTranslator.swift`（`review` 复核接口） `Resources/asr_bridge.py` | `verify-model-modes.sh` `verify-review.sh` | 建议:再跑一次 `RTCAP_FEEDWAV` 回放看 `fallback:` 日志 |
| 运行模式/模型路由 | `RTModel/RoutingConfig.swift`（`AutoFallbackSwitch` / `ModelRoutingConfig`） `RTPipeline/SettingsStore.swift` `RTPipeline/SessionController.swift` | `verify-model-modes.sh` | 建议:再跑一次 `RTCAP_FEEDWAV` 回放看 `fallback:` 日志 |
| 行选择 | `RTStyle/SubtitleStyle.swift`（`lines`） | `lines` `display` | — |
| 字幕样式 / 预设 / 背景三分支 | `RTStyle/SubtitleStyle.swift` `RTUI/SubtitleOverlay.swift`（`SubtitleBlockView` / `SubtitleMetrics`） | `settings`（`bgKind` 期望 `liquidGlass`） `display` `lines` `position` `transition` | 截图看 毛玻璃/液态玻璃/无背景(黑描边) 三分支、圆角 |
| 上屏状态 / 停留 | `RTPipeline/SubtitleStage.swift` | `hold` `display` `position` `transition` | **必须**:截图看版面与底边 |
| 浮层 / 过渡 / 布局 | `RTUI/SubtitleOverlay.swift`（固定透明画布 + 块组件；`SubtitleOverlayController`） | `transition`（日志逐帧 + 截图逐帧 ≥10 帧/秒） `position` `hold` `display` | **必须**:真机看换句/清屏/预览无跳动、无裁切 |
| 记录落盘 | `RTPipeline/CueRecorder.swift` `RTPipeline/SubtitleLog.swift` `RTModel/Cue.swift`（`logRow` 行号回填 / `replaceRow` 整行替换） | `logfile` + `RTCAP_CUEPROBE` 探针（判重 / 合并 / 同步落盘） | — |
| 朗读 | `RTCore/SpeechOutput.swift` `RTPipeline/SpeechController.swift` | `RTCAP_TTSPROBE` `RTCAP_GAPPROBE` | 真机听：新句打断旧句（barge-in） |
| 设置存储 | `RTPipeline/SettingsStore.swift`（所有配置键唯一读写口） | `settings` `switches` | — |
| 窗口 / 设置页 | `RTUI/Views/*.swift` `RTUI/AppFacade.swift` `RTCapApp/RealtimeCapApp.swift` | `switches` `settings` | 读窗口 frame 比例 |
| 设置页「验证」= 过程验证（2026-12-27 第五版） | `RTVerify/ProcessVerifier.swift`（`ProcessVerdict` / `ProcessVerifier` / `ProcessVerificationLog`） `RTPipeline/ProcessGateAdapter.swift` `RTUI/Views/SettingsVerifyPane.swift` | `verify-process.sh`（`RTCAP_PROCPROBE`，25 项）；旧探针带任何旧键启动时自动 `suspendedForProbe` | 设置页「验证」看 开关 + 已校验/自动修正 + 最近修正；总开关 UserDefaults `processVerificationEnabled` 默认 true |
| Transformer 复核（过程验证第二层） | `RTVerify/ProcessReviewer.swift` `RTVerify/ProcessVerifier.swift`（复核开关） `RTTranslation/LocalLLMTranslator.swift`（`review`） | `verify-review.sh`（`RTCAP_REVIEWPROBE`，14 项） | — |
| 验证中心（旧体验验证，探针保留） | `RTVerify/VerifyCenter.swift` `RTModel/VerifySnapshot.swift` | `RTCAP_VERIFYPROBE` | — |
| 设置窗口 4 页签（通用/字幕/模型/验证） | `RTUI/Views/SettingsView.swift` `SettingsGeneralPane.swift` `SettingsSubtitlesPane.swift` `SettingsModelsPane.swift` `SettingsVerifyPane.swift` `RTModel/SettingsEnums.swift` | `settings` `switches` | 截图 4 页签纯文字（无玻璃胶囊）、字幕页无字号/颜色类控件 |
| 模型管理 | `RTPipeline/ModelManager.swift` `RTPipeline/OfflineModels.swift` `RTPipeline/LocalModelFiles.swift` `RTPipeline/ModelAssetService.swift` | `models` | — |
| 字幕浮层开关 | `RTPipeline/SettingsStore.swift`（`overlayOn`） `RTUI/SubtitleOverlay.swift` | `switches` | — |
| 装配根 / 门面 | `RTCapApp/AppModel.swift` `AppModel+PipelineForwarding.swift` `AppModel+VerifySnapshot.swift` `AppModel+Conformances.swift` `AppDelegate.swift` | 全量 `preflight.sh --full` | 启动冒烟 |
| 探针 / 验收脚本 | `RTProbes/*` `verify-*.sh` `preflight.sh` `scripts/check-imports.sh` | `check-imports.sh` + 相关脚本 | — |

---

## 二、跑哪些脚本

```bash
./scripts/check-imports.sh  # 模块依赖方向门禁（preflight.sh 开头自动跑）
swift test                  # 43 个纯逻辑单测（约 6 秒）
./preflight.sh          # 快检:6 个核心脚本,约 1.5 分钟
./preflight.sh --full   # 全量:16 个脚本,约 5 分钟
```

**快检覆盖不了的**(采集、真机版面、翻译质量)必须人工补:

| 场景 | 判据 |
|---|---|
| 采集链路 | 日志出现「分析器已启动」;40 秒内至少 3 条识别结果 |
| 版面 | 换句/同句变长时:字幕块锚点边(默认底边)不动、块框与文字包围盒始终在画布内;`verify-transition.sh` 逐帧核对 |
| 译文 | 双语下不出现"两行相同文字";译文非空时不是英文原文 |
| 重复 | 连续播放 40 秒,`连续相同原文 = 0` |

---

## 二·补充:已停用/语义变更的脚本

| 脚本 | 原因 | 现状 |
|---|---|---|
| `verify-loop` | 依赖"跨句 8 秒近似合并",该合并会误杀相邻真句子,已停用 | 由 `verify-repeat`(同段音频)覆盖 |
| `verify-near` | 同上;近似合并只在 `rangeEnd` 未前进时生效 | 同上 |
| `verify-transition` | 2026-12-28 按恢复后的「老句上移」实现重写(日志逐帧 + screencapture 逐帧 ≥10 帧/秒;49 项),重新计入 `preflight --full` 门禁 | 已恢复门禁 |

`verify-loop` / `verify-near` 保留在仓库里,但不计入 `preflight` 门禁。

## 三、判定规则

| 情况 | 处理 |
|---|---|
| `queue` / `dup` / `lines` / `logfile` 任一失败 | **回退本次改动**,不讨论 |
| `position` / `hold` / `display` 失败 | 先判断是否语义变化(如基准从中心改到底边)。是 → 更新断言并在 PR 说明;否 → 回退 |
| `latency` 指标劣化超过 50% | 回退,或给出量化理由 |
| 真机版面出现宽/高/底边变化 | 回退 |
| 记录变少 / 出现英文原文 / 两行相同 | 回退 |

**只有一条铁律**:先跑验收,再改 bug。历史上三次返工(`finishSentence` 入队、跨句近似合并、partial 丢弃预览)都是"改完直接装、没跑验收"造成的。

---

## 四、回退方式

- 工作区:`git -C realtime-translation-macos checkout -- <file>`(需先同步过)
- 已装到 `/Applications`:`/tmp/rtcap-backup-*` 下有每次安装前的备份
- 配置:`~/Library/Application Support/RealtimeCap/style.json` 可整份回滚


## 五、2026-12-28（0.1.1）过程验证第二层 · Transformer 复核

- **新增** `verify-review.sh`（独立副本 `com.realtimecap.desktop.reviewtest`，`RTCAP_REVIEWPROBE=YES`，预置 en-US→zh-Hans、过程验证开、复核开、`runMode=transformer`）：**14 PASS / 0 FAIL**（探针 8 步 + 真模型冒烟 + 开关恢复）。
- **测试基建小修**（不改产品行为）：
  - `verify-hold.sh` 日志解析正则 `[\d\d:…]` → `[\d+:\d\d:\d\d]`（跨零点单数字小时 `[0:12:34]` 匹配不到，之前是脚本 bug）；
  - `verify-transition.sh` 动效探针 clear 阶段改为等当前块淡入到 ≥0.15 再清屏（`overlay.probeCurrentAlpha`，替代固定 sleep 100ms 的竞态）；像素「老块淡出持续 ≥0.15s」在只有 1 个中间采样帧时用「前帧→后帧」括号时长（≥0.15s）佐证，仍需至少 1 个中间帧。
- **回归门禁不变**：process 25 / settings 32 / display 13 / lines 9 / position 8 / hold 13 / model-modes 31 / transition 91 全过。
- **版本**：`Resources/Info.plist` → `CFBundleShortVersionString 0.1.1` / `CFBundleVersion 2`。

## 六、2026-12-28 解耦后：低耦合模块化红线（长期生效，改代码前必看）

完整规范见 **`docs/architecture-rules.md`**（交接包副本：`文档/07-解耦与模块化/低耦合模块化开发规范.md`）。每次改代码前对照：

1. **依赖只能向下**：`import` 按 target 允许表（规范 §1/§2）；只有 `RTCapApp` 能 import `RTCapApp`；只有 `RTProbes`/`RTUI`/`RTCapApp` 能 import `RTProbes`（`scripts/check-imports.sh` 自动拦）。
2. **`AppModel` 只在 `RTCapApp`/`RTProbes` 出现**：业务模块（RTCore/RTModel/RTASR/RTTranslation/RTStyle/RTVerify/RTPipeline/RTUI）的代码行出现 `AppModel` 即违规；`AppModel.swift` ≤ 300 行、`Sources/RTCapApp` ≤ 900 行；视图只认 `AppFacade`；探针只认 `ProbeHost`。
3. **状态唯一归属**：跨模块只给只读快照（`OverlayContent` / `VerifySnapshot` 等）或端口协议（`ASRBackend` / `OverlayRendering` / `VerifySnapshotProviding` / `Clock`），禁止反向持有上游对象、禁止 `didSet` 跨对象推送。
4. **设置只在 `SettingsStore`**；新文件不许直接 `UserDefaults`；日志只走 `Log.write`；探针只在 `RTProbes`；单文件 ≤ 2000 行；零第三方依赖。
5. **改完自查**：`swift test` + `./preflight.sh`，并按 `docs/architecture-rules.md` §7 的红色自查命令逐条核对；任一不符不许提交。
6. **规则要放宽/更新**：先在方案与规范文档里改规则（写明理由），同步 `docs/architecture-rules.md`、`README.md`、`docs/program.md`、本文件与 `scripts/check-imports.sh`（如涉及），再改代码。


## 七、2026-12-28 字幕换句恢复「老句上移」

- **行为**：换句时新句在主位置 0.30s 淡入；老句冻结快照一帧上移到新句正上方 8pt，保持清晰到读完所需时间满足后按 `oldFadeDuration`（默认 0.8s，0.3–2.0）淡出并移除；老句补翻改写原地换字并重新计时；当前块变高老句上让；清屏两块同淡；`cut`/预览/同句更新不变；`hold.keepPrevious=false` 时不留老句。
- **设置**：`TransitionStyle.Mode.fade.label` 改「老句上移」，字幕页脚注同步；沿用四页精简布局，不新增开关/滑块（字段仍可读写）。
- **验收**：`verify-transition.sh` 按老句上移重写为 49 项，实测 **49 PASS / 0 FAIL**（独立副本、隔离 style/log，不碰用户配置）；`swift test` 43/43；`check-imports.sh` PASS；`verify-lines` 9、`verify-hold` 13、`verify-dup` 5、`verify-position` 8、`verify-logfile` 8 全过；`verify-queue` 5/1 为阶段 3/4 已记录旧夹具语义红（本次未改）。
- **安装**：`/Applications/实时翻译.app` 更新为 0.1.1 build 2（13:25:22 构建，`codesign --verify --deep --strict` 通过）。
- 详细记录见 `docs/program.md` §20。

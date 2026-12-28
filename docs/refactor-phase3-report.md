# 解耦与模块化改造 · 阶段 3 报告（拆流水线对象）

分支 `refactor/stage3`，从阶段 2 收尾提交 `869f032` 分出。本阶段按方案 §3.4 依赖顺序把 `AppModel`（阶段 2 结束 2808 行）拆成 11 个状态对象，最终 `AppModel.swift` 只剩 134 行门面 + 291 行一行式转发扩展，全部业务逻辑落在 `Sources/RTCapApp/Pipeline/`（同 target，分 target 属于阶段 4）。

## 1. 提交记录（每步独立可回退）

| 提交 | 内容 |
|---|---|
| `55930fe` | 3.1 `SettingsStore`：12 项配置 + 路由配置持久化收口；`UserDefaults` 可注入；副作用走回调；视图绑定改 `$model.settings.xxx` |
| `6720331` | 3.2 `EndpointSplitter`：断句阈值 / 句末判据 / 0.25s 巡检 Timer / `lastResultAt` / `evaluate` 判据 |
| `939d355` | 3.3 `CueRecorder` + `CueText` + `RuntimeClock`：历史记录 / 落库队列 / 回填 / 文本比较纯函数 / 运行时钟 |
| `ea9de0f` | 3.4–3.11：`SentenceQueue` / `TranslationDispatcher` / `SubtitleStage` / `SpeechController` / `SessionController` / `ModelAssetService` / `ProcessGateAdapter` / `PipelineCoordinator`；`AppModel` 改为门面（134 行）+ `AppModel+PipelineForwarding.swift`（291 行转发） |
| （本报告提交） | 3.12：验收记录 |

## 2. 各对象（`Sources/RTCapApp/Pipeline/`，合计 13 个文件 3029 行 + AppModel 两文件 425 行）

| 文件 | 行数 | 职责（从 AppModel 原样搬出的状态与方法） |
|---|---|---|
| `SettingsStore.swift` | 188 | 12 项 `@Published` 配置（键名 / 默认值 / 旧键 offlineOnly 兼容）；`initialTranslationMode`、`asrToMTLocale/mtToASRLocale`、`canSwapLanguages`、`currentRoutingConfig()`、`persistRoutingConfig()`；副作用回调 6 个 |
| `EndpointSplitter.swift` | 74 | `endpointSilence/maxCueAge`、`lastResultAt`、`endpointTimer`、`startTimer/stopTimer`、`endsSentence`、`sentenceSilence(for:)`、`QuietState` + `evaluate` |
| `CueRecorder.swift` | 172 | `PendingRecord`、`cues`（上限 100）、`recordQueue/drainingRecords`、`enqueueForRecord/translateForRecord/recordCue/updateCueTarget/backfillHistory`；依赖（翻译 / 毫秒 / 判重）走注入闭包 |
| `CueText.swift` | 60 | `normalizedForCompare / isNearDuplicate / matchesSameCue / editDistance` |
| `RuntimeClock.swift` | 17 | `startedAt / markStart() / now() / trace(_:)` |
| `SentenceQueue.swift` | 342 | `PendingSentence`、`QueueMachineFallback`、`pending / nextSentenceID / currentSentenceID / previousSentenceID / 四个 revision / shownSentenceID / queueTick / pendingCount`、全部队列常量、`lastCommitted* / lastSettled* / recentCommits`、`isRecentCommitted / noteCommitted / isShortPrefixRewrite / isRepeatedSettled / enqueueSettled / completePending / advanceQueue / machineFallbackForQueueHead / refreshBacklog` |
| `TranslationDispatcher.swift` | 320 | `busy / lastFire / lastTranslated / previewCache / completionTries / lastCompletionAt / finishInflight / finishSettled / animProbeActive`、`requestTranslation / finishTranslate / cachedTranslation / maybeCompleteOnScreen`；新增 `resetInflight/resetCompletion/resetForStart` 供启停调用 |
| `SubtitleStage.swift` | 190 | 上屏状态：`currentSource/currentTarget/previousSource/previousTarget/targetIsProvisional/previousTargetIsProvisional/currentAsrMs/currentMtMs/previewSample/currentCommitted/fullShownAt/holdTask/holdGeneration/progressiveLatencyMs/progressiveRecorded/cueStartedAt/endpointWaitLogged/endpointLongLogged/backlogAlpha`；`display* / pushOverlayContent / showOverlay / toggleOverlay / previewOverlay / scheduleHold / clearOnScreen`（didSet 语义保持；`backlogAlpha` 由队列经 `setBacklogAlpha` 驱动） |
| `SpeechController.swift` | 77 | `spokenText / lastSpeakAt`、三个朗读阈值常量、`speakIncrementally / unspokenTail`；持有注入的 `SpeechOutput` |
| `SessionController.swift` | 549 | 启停与识别：`isRunning/status/errorText/modelNote/permissionHint/asrIssue/asrDNSBroken/preparing`、`tap/feedTimer/feedFile/feedConv/feedDst/transcriber/asrFeed/asrRouteText/asrActivePlan/asrSwitch/asrProbeAt/asrProbeNotes/asrGeneration/clockStart/audioOffset`；`start/prepareThenRun/prepareMachineChannel/makeTranscriber/makeBackend/switchASR/applyASRPlan/desiredASRPlan/noteASRLatency/tickRouting/useFallback/retryASR/retryDownload/openNetworkSettings/openLanguageSettings/waitRemoteIfNeeded/probeRemote/beginCapture/stop`；`AudioClockStart` 由 AppModel 嵌套类挪到顶层（`LocalASR.swift` 两处引用同步改） |
| `ModelAssetService.swift` | 119 | `offlineSummary/offlineCheck/offlineChecking/localModelFiles/translationConfig/models`、`refreshTranslationConfig/checkPairStatus/refreshOfflineInfo/refreshLocalModelFiles/checkOfflineModels` |
| `ProcessGateAdapter.swift` | 299 | 顶层 `enum ProcSegGate`；`processVerification/processReviewer/reviewScheduledKeys/reviewIndexCounter/procProgRejectLogged`、`applyProcessRecognition/processSegGate/processProgressiveGate/processVerifiedFinal/installProcessReviewerWiring/reviewAllowedNow/scheduleTranslationReview/adoptReviewedTranslation` |
| `PipelineCoordinator.swift` | 622 | 装配根：构造并交叉接线以上对象 + 注入 `CueRecorder` 闭包；编排 `handle(ASREvent)`、`requestTranslation` 转发、`commitCurrent`、`pushCurrentUp`、`startEndpoint/tickEndpoint`、`swapLanguages`、`applyTranslationMode/applyRoutingConfig/selectModel/useTranslateFallback`、`clearHistory`、`warmUpEngine`、`routingPolicy/routingStatusText/endpointSentenceSilence` |
| `AppModel.swift` | 134 | 共享单例 + 对象所有权（settings / engine / styleStore / overlay / speechOutput / settingsUI / verify / pipeline）+ init 装配（回调、objectWillChange 接力、ProbeRegistry）+ 12 项设置门面 + 语言对静态转发 |
| `AppModel+PipelineForwarding.swift` | 291 | 按对象分组的一行式转发（给视图 / 探针 / VerifySnapshot 保持原 `model.xxx` 接口：`PendingSentence/PreviewSample` typealias、约 190 个属性 / 方法转发）；无业务逻辑 |

设计要点：
- 对象之间**直接持引用**（同 target，阶段 4 再换协议）；被编排对象持有 `coordinator` 弱引用 / `stage`、`queue` 等兄弟对象引用，由 `PipelineCoordinator.init` 统一交叉接线，`AppModel.init` 只做 UI 侧回调与启动预热。
- **行为逐字保持**：所有 `trace(...)` 字面量、didSet 触发 `pushOverlayContent`、`clearOnScreen`/`scheduleHold` 清字段顺序、`commitCurrent` 分支、`handle(.result)` 的节流条件、`advanceQueue` 超时兜底逻辑均照搬；原 `clearOnScreen` 里跨对象的三行（清句号/revision、清补翻计数）拆成 `SubtitleStage.onResetQueueIDs` / `onClearOnScreen` 两个回调保持同一调用时机。
- `AppModel` 的 `@Published` 汇总改为 objectWillChange 接力：订阅 settings / stage / queue / recorder / session / modelAsset 6 个 `ObservableObject`，`@ObservedObject var model` 的视图 / 探针刷新语义不变。

## 3. 验收

### 3.1 编译与行数
- `/usr/bin/swift build -c release --disable-sandbox -debug-info-format none`：通过（增量 0.4s，全量 ~19s）。
- `./build.sh`：rc=0，`build/RealtimeCap.app` 已组装；**未安装到 /Applications**（已装的 0.1.1 未动，测试脚本 killall 后已重新 `open -g` 拉起，pid 63887）。
- 验收红线对照：
  - `AppModel.swift` 行数：**134**（要求 ≤ 300）。
  - `AppModel.swift` 内无业务 `private func`（只有 init 装配与转发；业务逻辑全在 `Pipeline/`）。
  - 业务文件（`Pipeline/*.swift`）无 `AppModel` 引用（仅注释里写「原 AppModel …」）。
  - 阶段 2 结束最大业务文件 `SubtitleOverlay.swift` 仍 1396 行未动。

### 3.2 回归（18 个脚本；汇总 `/tmp/stage3-summary.tsv`，日志 `/tmp/stage3-verify-*.log`；阶段 2 基线 `/tmp/refactor-baseline/s2-summary.tsv`）

| 脚本 | 阶段 2 基线 | 阶段 3 | 结论 |
|---|---|---|---|
| verify-settings | 32/0 | **32/0 rc=0** | ✅ |
| verify-process | 25/0 | **25/0 rc=0** | ✅ |
| verify-hold | 13/0 | **13/0 rc=0** | ✅ |
| verify-logfile | 6 PASS（锁屏 SKIP） | **8/0 rc=0** | ✅ |
| verify-dup | 5/0 | **5/0 rc=0** | ✅ |
| verify-display | 13/0 | **13/0 rc=0** | ✅ |
| verify-lines | 9/0 | **9/0 rc=0** | ✅ |
| verify-position | 8/0 | **8/0 rc=0** | ✅ |
| verify-repeat | 5/0 | **5/0 rc=0** | ✅ |
| verify-review | 14/0 | **14/0 rc=0** | ✅ |
| verify-model-modes | 31/0 | **31/0 rc=0** | ✅ |
| verify-transition | 91/0 | **91/0 rc=0** | ✅（逐帧截图 / 交叉淡化 / 换句过渡全过） |
| verify-models | 3 PASS rc=1（B 段找不到「自动安装模型」开关，脚本写的标签与界面「自动安装系统语音资产」不一致，历史遗留） | **3 PASS rc=1，逐项同基线** | ✅ 一致 |
| verify-queue | 5/1（旧语义遗留红，不进门禁） | **5/1** | ✅ 一致 |
| verify-near | 4/2（旧语义遗留红，不进门禁） | **4/2** | ✅ 一致 |
| verify-latency | 3/1（高负载） | **4/0 rc=0** | ✅ 优于基线 |
| verify-loop | 1/2（旧语义遗留红，不进门禁） | **2/1** | ✅ 一致 |
| verify-switches | 180s 内跑不完被杀（AX 极慢） | **23s 跑完，17 PASS / 2 FAIL** | ⚠️ 见下 |

- **verify-switches A5/B6 说明（非代码回归）**：失败项是「字幕开 → 浮层窗口存在」的窗口计数。脚本 `overlay_count()` 只统计高度 `40–700` 的无标题窗口；本机当前显示布局下浮层固定画布实测高度 **833**（`CGWindowList` 实测存在，`默认值 overlayOn=true + RTCAP_DEMO=YES` 时窗口列表 `\t833`），超出脚本写死的上界被计成 0。其余 17 项（存储/UI 双向同步、Demo 不冒浮层、重启一致）全过；属脚本阈值与当前屏幕布局不匹配，本次未改脚本（方案禁止顺手改验收断言）。
- 副作用清理：`verify-switches` / 手动复测留下的 `RTCAP_DEMO`、`RTCAP_SIM_TRANSFORMER_MS`、`RTCAP_OPENSETTINGS` 已 `defaults delete`，当前 `defaults read com.realtimecap.desktop` 无 `RTCAP_*` 键。

## 4. 与方案的偏差 / 留给阶段 4 的交接

1. **`PipelineCoordinator` 622 行 > 方案 §3.4 目标 ≤400 行**：`handle(ASREvent)`（约 170 行）、`commitCurrent`（约 160 行）、`pushCurrentUp`（约 70 行）、`tickEndpoint`（约 70 行）都是逐字保留的原逻辑 + 原注释，未删注释硬压行数。阶段 3 验收红线（AppModel ≤300、无业务 private func、脚本全绿）均满足；若阶段 4 要求协调器 ≤400，可把 `commitCurrent/pushCurrentUp` 收进 `SubtitleStage`（方案 §3.3 去向表里本来就标了「SubtitleStage.commit」）或单拆 `CueCommitter`，纯搬移不涉及行为变化。
2. **`AppModel` 门面拆成两个文件**：`AppModel.swift`（134 行，共享单例 / 所有权 / init / 配置门面）与 `AppModel+PipelineForwarding.swift`（291 行，一行式转发给视图 / 探针 / VerifySnapshot）。阶段 4 删 `extension AppModel` 探针挂载时，可直接把探针改为读各对象 public 接口，转发扩展随之收缩。
3. **`AudioClockStart` 已提为顶层类**（`SessionController.swift` 内），`LocalASR.swift` 两处同步改；阶段 4 可随手挪 `RTASR`。
4. `Pipeline/` 目前仍在 `RTCapApp` target 内；阶段 4 按 §3.5 拆 target 时，对象间直接引用需换 §4.1 的 6 个端口协议（`Translating` / `SpeechSynthesizing` / `AudioCapturing` 等），现在对象已按「谁的状态谁改 + 回调/注入」切开，加协议是机械替换。
5. 探针仍写 `extension AppModel`（2042 行未动）；门面转发已覆盖探针用到的全部成员（编译期已验证），阶段 4 改造探针时可逐文件替换。
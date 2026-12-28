# 解耦与模块化改造 · 阶段 5 报告（补 XCTest 单测固化）

分支 `refactor/stage5`，从阶段 4 收尾提交 `050694a` 分出。按方案 §5 新建 `Tests/` 与 SwiftPM `.testTarget`，不引入任何第三方测试框架，使用 macOS 自带 XCTest，为 5 个纯逻辑/状态对象补齐 43 个单测。未改任何算法、阈值、UserDefaults 键、日志格式与 UI 交互；仅为可测性补了时钟端口与几处 public init。

## 1. 新增内容

### 1.1 测试 target

- `Package.swift` 新增 `.testTarget(name: "RealtimeCapTests", dependencies: ["RTModel", "RTASR", "RTTranslation", "RTStyle", "RTVerify", "RTPipeline", "RTCore"], swiftSettings: [.swiftLanguageMode(.v5)])`。
- `Tests/RealtimeCapTests/` 共 6 个文件：

| 文件 | 用例数 | 覆盖 |
|---|---:|---|
| `AutoFallbackSwitchTests.swift` | 9 | 默认策略值；阈值边界（`==threshold` 不算超阈值）与连续计数清零；连续超阈值切兜底；试切间隔 `trialIntervalSec`、`beginProbe` 门禁；probe 期间连续正常切回、试切失败回落并重置间隔；`forceFallback` / `forceTransformer`；`reset(phase:)`；`ModelRoutingConfig` 默认值/非法值忽略/存取往返/下界值 |
| `EndpointSplitterTests.swift` | 6 | `endsSentence` 标点集合；`sentenceSilence(for:)` 按 ASR 计划（0.6B / 1.7B / fallback / none）；`evaluate` 静音阈值（有句末标点走短阈值、无标点走 2.2s、严格大于才 silent）；`maxCueAge` 边界；计时器启停与重复启动替换 |
| `SentenceQueueTests.swift` | 14 | `CueText` 归一化/近似重复/同句判定/编辑距离；最近 3 条判重与 12s 窗口；短句改写判据；同段音频重复定稿判据；入队去重（屏上同句/队尾同句/最近已提交）、屏上同句复用句号与 revision；presetTarget 直接上屏；按 id 回填与 revision 新旧校验；后句先回填不抢先上屏、FIFO 顺序；积压阈值 3 与不透明度 0.75/恢复；transformer 超时原文占位；auto_fallback 超时先等兜底机翻（running）再降级（failed）；已提交队首跳过；迟到译文原地补当前句/上一句与旧版本丢弃；清屏 ID 复位 |
| `SettingsStoreTests.swift` | 5 | 独立 `UserDefaults(suiteName:)` 默认值；旧键 `offlineOnly` 与新键 `translationMode` 兼容优先级；全字段持久化与回调次数（targetLocale/translationMode/路由字段值不变不回调，overlayOn/clickThrough/alwaysOnTop 照常）；UI 保存路由时保留非界面字段（failStreak/recoverStreak/trialIntervalSec）；语言对映射与互换资格 |
| `SubtitleStageTests.swift` | 9 | 实时文本优先、空位回退预览样本；字段变化推浮层快照、积压透明度推送与相同值不重复推；`showOverlay` 顺序（内容→样式→show）；`toggleOverlay` 翻转设置；`clearOnScreen` 清状态与回调顺序；`targetIsProvisional` 用注入 `FakeClock` 记录/清零 `fullShownAt`；`previewOverlay` 自动显示并到期清样本；`scheduleHold` 到期清屏；重排 hold 作废旧计时（旧计时不清新句） |
| `TestSupport.swift` | — | 隔离夹具：独立 UserDefaults suite（结束清理）、临时 `RTCAP_STYLE_PATH` 样式文件、临时 `RTCAP_LOG_PATH` 日志、`FakeOverlay`、`FakeClock` |

### 1.2 为可测性做的最小非行为改动

- 新增 `Clock` 端口（`Sources/RTModel/Ports.swift`）：`@MainActor public protocol Clock: AnyObject { func now() -> Double }`。
- `RuntimeClock.swift` 新增 `RuntimeClockSource: Clock`：默认实现直接转发 `RuntimeClock.now()`，生产时间基准不变。
- `SubtitleStage` 新增 `public var clock: Clock = RuntimeClockSource()`，`targetIsProvisional` 由 true→false 时改用 `clock.now()` 记录 `fullShownAt`（默认行为与原实现一致）。
- 补 `public init()`：`EndpointSplitter`、`CueRecorder`、`ModelRoutingConfig`；`FallbackPolicy` 补 `public init(thresholdMs:failStreak:recoverStreak:trialIntervalSec:)`（与原隐式 memberwise init 同签名），供跨 target 测试构造。
- 测试只测纯逻辑与状态机，不启动 App、不拉模型、不读写用户真实设置/样式/日志。

## 2. 验收

- `swift test`：**rc=0，43 tests / 0 failures**（共 5.57s，日志 `/tmp/stage5-swift-test.log`）：
  - `AutoFallbackSwitchTests` 9/9
  - `EndpointSplitterTests` 6/6
  - `SentenceQueueTests` 14/14
  - `SettingsStoreTests` 5/5
  - `SubtitleStageTests` 9/9
- `./scripts/check-imports.sh`：**PASS**，72 个 Sources Swift 文件依赖仍符合允许表。
- `./build.sh`：**rc=0**，release `Build complete! (17.61 秒)`，`build/RealtimeCap.app` 组装与 ad-hoc 签名成功（未重装 `/Applications`，未改动用户正在用的版本）。
- 隔离核对：跑完测试后用户样式 `~/Library/Application Support/RealtimeCap/style.json` 的 SHA-256 与运行前一致（`8d90e9f4…`），`/tmp/rtcap.log` 行数未变（1285）；测试日志与临时样式落在进程临时目录。
- 未重跑 GUI verify：本阶段只加测试、时钟端口默认实现与 public init，不改运行时行为；既有 18 个 GUI 探针保留作端到端验收。

## 3. 说明 / 备注

- `EndpointSplitter.endsSentence` 现行实现的句末标点集合为 `。！？!?…`，**不含半角句点 `.`**；单测按现有实现固化这一行为，没有改算法（若后续要调整应单独提出）。
- `SubtitleStageTests` 中 hold 计时测试使用真实 `Task.sleep`（2 秒/1.5 秒固定停留），因此测试总耗时约 5.5 秒；其余单测为毫秒级。
- 阶段 5 完成后，方案 §0–§5 全部落地；后续解耦/重构可先跑 `swift test`（约 6 秒）再跑 `preflight.sh`。
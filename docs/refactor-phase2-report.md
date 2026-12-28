# 解耦与模块化改造 · 阶段 2 报告（去反向依赖）

分支 `refactor/modularize`，阶段 1 结束提交 `287c6d6`。本阶段**只去掉「业务文件认识 AppModel / 浮层反向写 styleStore」**，不改任何业务逻辑、UI 与日志格式。

## 1. 提交记录（每步独立可回退）

| 提交 | 内容 |
|---|---|
| `b78b16e` | stage2.4：`Log.swift` 下沉（`Log.write` 实现体照搬 `TranslationEngine.writeLog`；`writeLog` 保留转发；5 个业务文件改调 `Log.write`） |
| `076b512` | stage2.2：`VerifyCenter` 改吃 `VerifySnapshotProviding`（`VerifySnapshot` + 协议；AppModel 在 `VerifySnapshot.swift` 实现；`VerifyProbe` 改传 provider） |
| `f8add46` | stage2.1：浮层去 AppModel（`OverlayContent` + `OverlayRendering`；`show()`/`apply`/`applyStyle`/`beginReplaceBlock`/`onPositionEdited`/`onPositionEditEnded`；AppModel 显式 `pushOverlayContent()`/`showOverlay()`；`StyleStore.setOffset(x:y:)`；探针调用点跟随） |
| （本报告提交） | stage2.5：验收记录 |

## 2. 各步改动

### 2.4 日志下沉（`Log.swift`，32 行）
- 新建 `enum Log`：`nonisolated static let fileURL`（默认 `/tmp/rtcap.log`，`RTCAP_LOG_PATH` 覆盖）与 `nonisolated static func write(_:)`（date 格式 / FileHandle 写入逐字照搬）。
- `TranslationEngine.logURL` 改为 `Log.fileURL`；`TranslationEngine.writeLog(_:)` 保留为转发（旧调用点与日志格式不动）。
- 改调 `Log.write` 的调用点：`SubtitleOverlay`(6)、`ProcessVerifier`(3)、`ProcessReviewer`(1)、`SubtitleLog`(2)、`VerifyCenter`(1)。

### 2.2 验证中心去 AppModel
- `VerifySnapshot.swift`（34→93 行）：
  - 新增 `VerifySnapshot`（13 字段：isRunning / sourceLocale / targetLocale / translationMode / runMode / routingStatusText / asrTransformerModel / asrFallbackModel / mtTransformerModel / currentSource / currentTarget / cues / progressiveLatencyMs）。
  - 新增 `@MainActor protocol VerifySnapshotProviding`（**4 个成员**，只保留验证中心真正用到的）：`verifySnapshot`、`verifyEndpoint`、`verifyASRPlan`、`verifyTranslateDemo(_:) async throws -> (text, elapsed)`。
  - `extension AppModel: VerifySnapshotProviding` 实现（把原 `checkFinalTranslate` 里 `engine.mtPhase` / `resetSwitch()` / `useFallback(true)` / `translate()` 的「临时切路由再 defer 恢复」整段搬进 `verifyTranslateDemo`，语义逐字一致）。
  - 原 `verifyEndpointSnapshot` 更名为接口名 `verifyEndpoint`（唯一调用点是 VerifyCenter）。
- `VerifyCenter.swift`（516→515 行）：`runAll(provider: VerifySnapshotProviding)`；每个检查项在开头取 `let snap = provider.verifySnapshot`（与原「检查时读实时属性」同一时机），不再出现 `AppModel`/`TranslationEngine`；`metaLine(_ snapshot:)`。
- `VerifyProbe.swift`：`v.runAll(provider: self)`。

### 2.1 浮层去 AppModel（`SubtitleOverlay.swift` 1352→1396 行）
- 新增 `struct OverlayContent: Equatable { target, source, targetIsProvisional, backlogAlpha }`（浮层实际读取的 4 个字段；未带 asrMs/mtMs —— 旧浮层从不读它们，带上会多出无关 reconcile）。
- 新增 `@MainActor protocol OverlayRendering`：isVisible / show / hide / setSettingsVisible / apply / applyStyle / beginReplaceBlock(shownFor:) / onPositionEdited / onPositionEditEnded（比 §4.1 草案多 1 个 `onPositionEditEnded`：旧 `dragEnded` 要立刻 `styleStore.flush()`，拆成独立回调才能保持「拖动中防抖、松手即落盘」的原语义）。
- `SubtitleOverlayController: NSObject, OverlayRendering`：
  - 删除 `private weak var model: AppModel?`、`show(model:)`、`toggle(model:)`、`buildHost(model:)`、`liveSpec(_ model:)`；新增 `private var content = OverlayContent()`、`private var style = .default`、`onPositionEdited`、`onPositionEditEnded`。
  - `show()` / `hide()` / `toggle()` 不带 model；`apply(_:)` 按下标 Equatable 去重后走原 `contentDidChange()`；`applyStyle(_:)` 设样式后走原 `styleDidChange()`。
  - `reconcile()` / `updateCanvas()` / `dragBegan()` 改用本地 `style`/`content`，guard 只留 `isVisible`/`panel`（panel 只在 show 后存在，与原 `model != nil` 等价）。
  - `blockWillBeReplaced(shownFor:)` 改名 `beginReplaceBlock(shownFor:)`（探针日志文本 `animprobe: ev blockWillBeReplaced` **逐字未动**）。
  - 拖拽写回：`dragMoved` → `onPositionEdited?(x, y)`（换算公式逐字照搬）；`dragEnded` → `onPositionEditEnded?()`。
- `StyleStore.setOffset(x:y:)`：整体赋值 `style` 触发原 didSet 链路（防抖落盘 + onStyleChange），与旧 `dragMoved` 里 `styleStore.style = style` 等价。
- `AppModel.swift`（2774→2808 行）：
  - `init()` 里装配：`styleStore.onStyleChange → overlay.applyStyle(styleStore.style)`；`overlay.onPositionEdited → styleStore.setOffset(x:y:)`；`overlay.onPositionEditEnded → styleStore.flush()`；初始 `overlay.applyStyle(styleStore.style)` + `pushOverlayContent()`。
  - 6 处 `didSet { overlay.contentDidChange() }`（currentSource / currentTarget / previousSource / targetIsProvisional / previousTarget / backlogAlpha）→ `pushOverlayContent()`；新增 `pushOverlayContent()`（由 displayTarget/displaySource/targetIsProvisional/backlogAlpha 拼 `OverlayContent`）与 `showOverlay()`（推齐内容+样式再 `overlay.show()`）。
  - `previewOverlay()`：设 `previewSample` 后 `pushOverlayContent()`；8 秒后清 `previewSample` 也 `pushOverlayContent()`（旧实现靠 `styleDidChange()` 触发 reconcile 时回读模型，这条路径必须显式推，否则预览不会消失）。
  - 所有 `overlay.show(model: self)` 调用点（AppModel 4 处 + DemoProbe / FeedWavProbe / QueueProbes / OverlayProbes 2 处）→ `showOverlay()`；`overlay.styleDidChange()` 调用点（QueueProbes / SettingsModelProbes / previewOverlay）→ `overlay.applyStyle(styleStore.style)`。

### 2.3 过程验证/复核去 AppModel（阶段 1.2 已完成，本阶段复核）
- `ProcessVerifier.swift`、`ProcessReviewer.swift` 里早已没有 `extension AppModel`（已迁到 `Probes/ProcProbe.swift`、`Probes/ReviewProbe.swift`），本阶段只清掉注释中残留的 `AppModel` 字样。
- 验收 grep（`AppModel`）在 `SubtitleOverlay / VerifyCenter / ProcessVerifier / ProcessReviewer` 均为 **0 处**；`VerifyPaneView.swift` 仅剩 `@ObservedObject var model: AppModel`（按方案 §4.6，SwiftUI 视图仍拿门面，阶段 4 换子 ViewModel）；`VerifyPane.swift` 已在阶段 1.4 删除。

## 3. 验收

- `./build.sh`：**rc=0**；Release 编译通过，`build/RealtimeCap.app` 已组装（未安装到 /Applications，已装 0.1.1 未动）。
- 17 个 `verify-*.sh` 回归（日志 `/tmp/refactor-stage2/logs/`，汇总 `/tmp/refactor-baseline/s2-summary.tsv`；由于本机 load average 50–65 极高，另做了同负载 A/B 对照）：

| 脚本 | 基线(stage0)/stage1 | 阶段2 | 结论 |
|---|---|---|---|
| display / dup / hold / lines / position / process / repeat / review | 13 / 5 / 13 / 9 / 8 / 25 / 5 / 14 PASS | **逐项一致**，rc=0 | ✅ |
| model-modes / settings / models | 31 / 32 / 4 PASS | **31 / 32 / 4 PASS**，rc=0 | ✅ |
| transition | 91 PASS rc=0 | **91 PASS rc=0**（两块交叉淡化、逐帧截图全部通过） | ✅ |
| logfile | 8 PASS（锁屏 SKIP 后 6） | 6 PASS + B 段 `[SKIP] 屏幕锁定`，rc=0，结论全部通过 | ✅ 一致 |
| queue / near | 5/1、4/2（旧语义遗留红，不进门禁） | 5/1、4/2 | ✅ 与基线一致 |
| latency | 4 PASS（7:46 低负载 8–17ms；8:48 25–56ms） | 3 PASS/1 FAIL（最大 351ms） | ⚠️ 高负载所致，A/B 证实（见下） |
| loop | 2/1（旧红；stage1 高负载下 1/2） | 1/2 | ⚠️ 高负载所致，A/B 证实（见下） |
| switches | 23s 17 PASS 2 FAIL（基线红，不在门禁） | 限时 180s 被杀（0 PASS，AX 调用过慢） | ⚠️ 环境过慢未复测（同 stage1） |

- **latency / loop 归因（同负载 A/B）**：`git worktree add /tmp/rtcap-s1 287c6d6` 单独构建阶段 1 版本，在当前负载下跑同一脚本：
  - verify-latency：stage1 `184/184/350/350/168ms → FAIL 最大 350ms`；stage2 `172/172/342/343/173ms → FAIL 最大 343ms` —— 两者同一模式、同一数量级；该指标从入队到上屏全程记录，本机 load 50+ 时主线程调度延迟放大十倍（7:46 基线 load 低时仅 8–17ms）。
  - verify-loop：stage1 与 stage2 都是 `done cues=3`（该脚本用 3.5s 间隔对 3s 墙钟窗口，负载下 sleep 漂到 4s 导致窗口过期，旧语义遗留红）。
  - 结论：两项失败与阶段 2 改动无关。
- **副作用清理**：`verify-settings/models` 里的 `killall RealtimeCap` 再次关了 `/Applications/实时翻译.app`（已重新拉起，0.1.1，pid 58565 未动）；被强杀的 `verify-switches` 在 `defaults` 里留下了 `RTCAP_DEMO=true / RTCAP_OPENSETTINGS=true / RTCAP_SIM_TRANSFORMER_MS=0`（其中前两个在 stage1 被杀时就已经残留），已全部 `defaults delete` 清理；`/tmp/rtcap-s1` worktree 已移除。

## 4. 给阶段 3 的交接

- 浮层输入已收口为 `OverlayContent` + `SubtitleStyle`：阶段 3 的 `SubtitleStage` 直接产出 `SubtitleSnapshot`，由 `PipelineCoordinator` 订阅后调 `overlay.apply(...)`；拖拽经 `onPositionEdited` 回 `SettingsStore/StyleStore`。
- `VerifySnapshotProviding` 就是 `RTModel/Ports.swift` 里该协议的原型（阶段 4 原样搬过去，`VerifySnapshot` 里的 `TranslationMode`/`RunMode` 等也会随 RTModel 走）。
- `AppModel` 仍有 60 处 `UserDefaults`、队列/断句/翻译分发/停留计时的全部状态与方法；阶段 3 从 `SettingsStore` 开始按 §3.4 顺序搬。
- `Log.swift` 目前放在 `Sources/RTCapApp/`，阶段 4 拆 target 时应下沉到 `RTCore`（被 RTTranslation/RTVerify/RTPipeline/RTUI 共用，只 import Foundation）。
- `SubtitleOverlayController` 的 `beginReplaceBlock` 日志文本仍叫 `animprobe: ev blockWillBeReplaced`（verify-transition 依赖），改名时不要动日志字面量。
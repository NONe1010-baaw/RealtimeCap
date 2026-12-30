# 低耦合模块化开发规范（架构红线）

> 2026-12-28 解耦与模块化改造（阶段 0–5）完成后生效。**任何改代码的人（含 AI 助手）在动第一行代码前必须先读本文件。**
> 来源方案：`docs/项目日志.md` 第 15 条（原《项目解耦-模块化改造方案》）；实施报告：`docs/archive/工程历史记录.md` 第 05～10 条（原阶段 0–5 报告，已合并归档）。
> 权威版本文件是本文件（`docs/architecture-rules.md`）；`docs/项目日志.md` 第 19 条保留了合并前的同内容副本。

---

## 0. 一句话

**改代码不许重新造耦合：模块边界由 SwiftPM target 写死，依赖方向只能向下，跨模块只过协议/只读快照。`scripts/check-imports.sh` 在 `preflight.sh` 开头自动检查 import 方向（违规直接退出）；其余红线是本文件的强制规范，写代码前逐条对照、评审/交接时逐条核对。**

---

## 1. 模块总览（12 个 target，自上而下只允许向下依赖）

```
┌──────────────────────────────────────────────────────────────┐
│  RTCapApp（可执行 · 装配根）                                  │
│  RealtimeCapApp / AppDelegate / AppModel（门面 ≤ 300 行）      │
└──────────┬───────────────────────────────────┬───────────────┘
           ▼                                   ▼
┌──────────────────────┐              ┌────────────────────────┐
│ RTUI                 │              │ RTProbes               │
│ 视图 / 浮层 / 验证页  │              │ 39 项验收探针 + 注册表  │
└──┬────┬────┬─────────┘              └───────────┬────────────┘
   ▼    ▼    ▼                                    │（只读调用全部模块）
RTStyle RTVerify RTTranslation / RTPipeline ◀──────┘
                  │
        RTASR ────┼──── RTCore
                  ▼
               RTModel（纯值类型 + 端口协议，只 import Foundation）
```

| Target | 职责（一句话） | 主要文件 | 依赖（Package.swift） |
|---|---|---|---|
| `RTCore` | 系统能力底层适配：采集/识别/翻译/朗读、`Log`、`RuntimePaths` | `SystemAudioTap` `StreamTranscriber` `LanguageTranslator` `RemoteTranslator` `AudioProcesses` `SpeechOutput` `Log` `RuntimePaths` | 无（仅系统框架） |
| `RTModel` | 共享纯值类型 + 端口协议 | `Cue` `PendingSentence` `RoutingConfig` `Ports` `SettingsEnums` `AudioClockStart` `VerifySnapshot` | 无（仅 Foundation） |
| `RTASR` | 本地识别后端 | `LocalASR` `ASRSentenceFusion` `ASRStreamingPolicy` | `RTModel`, `RTCore` |
| `RTTranslation` | 翻译引擎与本地 Transformer 客户端 + 提示词资源加载 | `TranslationEngine` `LocalLLMTranslator` `PromptLibrary` `TranslationPerforming` | `RTModel`, `RTCore` |
| `RTStyle` | 字幕样式值类型 + 持久化 + 浮层端口 | `SubtitleStyle` `OverlayRendering` | `RTModel` |
| `RTVerify` | 过程验证 / Transformer 复核 / 验证中心 | `ProcessVerifier` `ProcessReviewer` `VerifyCenter` | `RTModel`, `RTASR`, `RTTranslation`, `RTCore` |
| `RTModels` | 模型清单/下载/校验/安装/导出/离线检查（模型资产边界） | `ModelPackCatalog` `ModelPackDownloader` `ModelPackExporter` `ModelPackInstaller` `ModelPackRegistry` `ModelPackStore` `LocalModelFiles` `OfflineModels` `ModelManager` | `RTModel`, `RTCore` |
| `RTPipeline` | 数据流每一段一个对象 + 编排 | `PipelineCoordinator` `SettingsStore` `EndpointSplitter` `SentenceQueue` `TranslationDispatcher` `SubtitleStage` `CueRecorder` `SpeechController` `SessionController` `ModelAssetService`（模型资产适配层） `ProcessGateAdapter` `SubtitleLog` | `RTModel`, `RTModels`, `RTASR`, `RTTranslation`, `RTVerify`, `RTStyle`, `RTCore` |
| `RTUI` | 主窗 / 设置页 / 浮层 / 验证页视图 + `AppFacade` 协议 | `Views/*` `SubtitleOverlay` `VerifyPaneView` `SettingsUIState` `AppFacade` | `RTModel`, `RTModels`, `RTStyle`, `RTVerify`, `RTPipeline`, `RTTranslation`, `RTCore` |
| `RTProbes` | 验收探针（只给验收用） | `ProbeRegistry` `ProbeHost` + 11 个 `*Probe` | `RTModel`, `RTModels`, `RTASR`, `RTTranslation`, `RTStyle`, `RTVerify`, `RTPipeline`, `RTUI`, `RTCore` |
| `RTCapApp` | `@main` + 装配根 + `AppModel` 门面 | `RealtimeCapApp` `AppDelegate` `AppModel` `AppModel+PipelineForwarding` `AppModel+VerifySnapshot` `AppModel+Conformances` | 全部业务 target + `RTModels`/`RTProbes` |
| `rtcap` | 命令行延迟基准 | `main.swift` | `RTCore` |

现有 118 个 Swift 源文件；`Tests/RealtimeCapTests` 190+ 单测 + `Tests/Python` 40 项断句/静音/幻觉单测；`Resources/prompts/` 7 个模板 + `params-v1.json` 为提示词唯一来源。

---

## 2. 硬规则（红线，违反即阻断）

### 规则 1 · 依赖只能向下，跨 target 只能看到 public 接口
- 允许表（与 `scripts/check-imports.sh` 的 `allow_for()`、`Package.swift` 的 `dependencies` 三处一致）：

| Target | 允许 import 的内部模块 |
|---|---|
| `RTCore` | （无） |
| `RTModel` | （无） |
| `RTASR` | `RTModel` `RTCore` |
| `RTTranslation` | `RTModel` `RTCore` |
| `RTStyle` | `RTModel` |
| `RTVerify` | `RTModel` `RTASR` `RTTranslation` `RTCore` |
| `RTModels` | `RTModel` `RTCore` |
| `RTPipeline` | `RTModel` `RTModels` `RTASR` `RTTranslation` `RTVerify` `RTStyle` `RTCore` |
| `RTUI` | `RTModel` `RTModels` `RTStyle` `RTVerify` `RTPipeline` `RTTranslation` `RTCore` |
| `RTProbes` | `RTModel` `RTModels` `RTASR` `RTTranslation` `RTStyle` `RTVerify` `RTPipeline` `RTUI` `RTCore` |
| `RTCapApp` | 全部业务 target + `RTModels`/`RTProbes`（唯一装配根） |
| `rtcap` | `RTCore` |

- 附加两条硬规则：
  - **只有 `RTCapApp` 能 import `RTCapApp`**（其他模块不许反向抓装配根）。
  - **只有 `RTProbes` / `RTUI` / `RTCapApp` 能 import `RTProbes`**（业务代码不许依赖探针）。
- 要新增或放宽一条依赖：改 `Package.swift` + `scripts/check-imports.sh` 的 `allow_for()` + 本文件 §1/§2 的允许表 + 写明理由（必须是向下依赖）。三处不同步 = 违规。

### 规则 2 · `AppModel` 只是门面 + 装配根，业务模块不许认识它
- `AppModel` 只允许出现在 `Sources/RTCapApp/` 与 `Sources/RTProbes/`；`RTCore / RTModel / RTASR / RTTranslation / RTStyle / RTVerify / RTPipeline / RTUI` 的**代码行**（注释除外）出现 `AppModel` 一律违规。
- 门面不许长胖：`Sources/RTCapApp/AppModel.swift` ≤ **300 行**，`Sources/RTCapApp/` 整个 target ≤ **900 行**（现状 142 / 720）。新功能属于流水线或模块，不属于门面。
- 视图不认识 `AppModel`：`RTUI` 只通过 `AppFacade` 协议（`Sources/RTUI/AppFacade.swift`）读状态、调命令；`AppModel` 在装配层声明 `extension AppModel: AppFacade {}`（`AppModel+Conformances.swift`）。
- 探针通过 `ProbeHost` 协议拿能力（`Sources/RTProbes/ProbeHost.swift`），不直接抓具体类。

### 规则 3 · 状态唯一归属（单一 Owner）+ 单向通知
- 一份可变状态只有一个 owner（见下表）。别人的状态只能**读快照**或**发事件**，禁止反向持有上游对象、禁止通过 `didSet` 去推另一个对象。
- 跨模块传递一律用**只读值类型快照**（`Equatable`/`Sendable`）或**窄协议**（≤ 6 个成员），具体实现只在装配根注入。
- 现有端口协议（新增端口照这个模式加，先找有没有已有的，不要重复造）：

| 端口 | 位置 | 实现方 |
|---|---|---|
| `ASRBackend` | `RTASR/LocalASR.swift` | `LocalASRBackend` / `StreamTranscriber` |
| `OverlayRendering` + `OverlayContent` | `RTStyle/OverlayRendering.swift` + `RTModel/Ports.swift` | `SubtitleOverlayController`（RTUI） |
| `VerifySnapshotProviding` + `VerifySnapshot` | `RTModel/VerifySnapshot.swift` | `AppModel+VerifySnapshot.swift`（装配层） |
| `Clock` | `RTModel/Ports.swift` | `RuntimeClockSource`（RTPipeline） |
| `AppFacade` | `RTUI/AppFacade.swift` | `AppModel+Conformances.swift`（装配层） |
| `ProbeHost` | `RTProbes/ProbeHost.swift` | `AppModel+Conformances.swift`（装配层） |

- 状态归属表（RTPipeline）：`SettingsStore` 设置唯一读写口 · `EndpointSplitter` 断句 · `SentenceQueue` 队列/版本号/判重 · `TranslationDispatcher` 节流/缓存/兜底（P0-2 按 `sentenceID#revision` 单飞） · `SubtitleStage` 上屏状态/停留计时 · `CueRecorder` 历史/落盘 · `SpeechController` 增量朗读 · `SessionController` 启停/采集/识别后端 · `ModelAssetService` 离线检查与模型文件（协调层，资产实现归 `RTModels`） · `ProcessGateAdapter` 验证/复核接线（P1-2 风险调度/预算） · `PipelineCoordinator` 只做编排（不持有业务状态）。
- 模型资产边界（2026-12-29）：清单/下载/校验/安装/导出/离线文件遍历归 `RTModels`；`RTPipeline` 的 `ModelAssetService` 只做与设置/翻译引擎的适配，不得把 `SettingsStore`/`TranslationEngine` 依赖带进 `RTModels`；`TranslateTransformerModel.relativeModelFile` 在 `RTModel/ModelFileMap.swift` 单一来源。

### 规则 4 · 设置只在 `SettingsStore`；`UserDefaults` 白名单只减不增
- 用户配置的读写唯一入口：`Sources/RTPipeline/SettingsStore.swift`（`defaults` 注入可测）。**新代码不许自己 `UserDefaults.standard` 读配置**。
- 直接 `UserDefaults` 的文件有一份历史遗留白名单（只减不增）：**允许白名单文件继续存在，任何新文件要读写配置一律走 `SettingsStore`（或去对应 owner 加属性），不得新增对 `UserDefaults` 的直接访问**。改代码时自查：`grep -rn 'UserDefaults' Sources | grep -v RTProbes` 结果只能落在下面这些文件里。
  - 白名单：`RTPipeline/SettingsStore.swift`、`RTPipeline/SessionController.swift`、`RTCore/SpeechOutput.swift`、`RTCore/RuntimePaths.swift`、`RTModel/RoutingConfig.swift`、`RTVerify/ProcessVerifier.swift`、`RTVerify/VerifyCenter.swift`、`RTUI/SettingsUIState.swift`、`RTUI/SubtitleOverlay.swift`、`RTUI/Views/MainWindow.swift`、`RTASR/LocalASR.swift`、`RTTranslation/LocalLLMTranslator.swift`、`RTCapApp/AppDelegate.swift`（`RTProbes/` 与 `Tests/` 不受限）。
- 键名、默认值不得改（旧用户设置与 verify 脚本 `defaults write` 依赖它们）。

### 规则 5 · 日志只走 `Log.write`
- 统一入口：`Sources/RTCore/Log.swift` 的 `Log.write(_:)`。新代码禁止再直接调 `TranslationEngine.writeLog`（它只保留给旧调用点转发）。
- 日志前缀与格式是验收脚本的断言依据（`animprobe:` / `procprobe:` / `llmprobe:` …），**只能沿用不能改**。

### 规则 6 · 探针只在 `RTProbes`
- 业务模块不写探针、不认 `RTCAP_*` 键（新增探针键 → 加到 `RTProbes/ProbeRegistry.swift` 的注册表，键名与延迟格式照抄现有约定）。
- 探针需要业务模块的能力 → 在 `ProbeHost` 协议补只读成员（由装配层转发），不许让业务模块 import `RTProbes`。
- `RTCAP_*` 探针键名、`asyncAfter` 延迟（1.0/1.2/1.5/2.0/2.5/3.0s）、日志格式一旦发布不得改动（22 个 `verify-*.sh`，其中 20 个进入 `preflight.sh --full` 按它们断言）。

### 规则 7 · 文件大小与拆分惯例（防上帝类回流）
- 单文件上限 **2000 行**（现状最大 `RTUI/SubtitleOverlay.swift` 1551 行）；单文件新增逻辑超过 ~200 行优先新建文件（一文件一主题）。
- 新文件必须落在 `Sources/<Target>/` 目录下（模型资产/提示词模板分别归 `RTModels`/`Resources/prompts`，不得散落在业务大文件里）（`Sources/` 顶层不许有散落 `.swift`）。
- 新增类型先问「它属于哪个 target」，答案只能是 §1 的表里那 11 个之一；找不到 → 说明该加目录/提方案，不许塞进现有大文件凑合。

### 规则 8 · 零第三方依赖
- 项目只依赖系统框架（Foundation / SwiftUI / AppKit / AVFoundation / CoreAudio / Speech / Translation / Network / Combine / QuartzCore / UniformTypeIdentifiers / CoreMedia / Darwin / XCTest）。不引入任何 SPM 外部包。

### 规则 9 · 行为不变原则（重构/解耦时）
- 纯搬迁：方法体逐字复制，不改语义、不改 UI、不改阈值、不改日志；改名/改接口只在「去反向依赖」步骤发生，且调用点一次改完。
- 每步以现有 48 个 `swift test` + 20 个 `preflight --full` 脚本（22 个 `verify-*.sh`）为回归基准：先跑基线 → 改 → 再跑对比。

---

## 3. 改代码的固定流程（每次照做）

1. **定位**：要改的东西属于哪个 target/对象？查 §1 表 + `docs/change-checklist.md` 影响面矩阵。不知道 → 先读 `docs/program.md` §2。
2. **查红线**：这次会不会加新的 import / 新的 UserDefaults 键 / 动 AppModel？会不会把两个模块连起来？→ 只能按规则 1–3 走端口或快照。
3. **改**：小步、单对象、一次一件事；新功能优先新文件。
4. **跑门禁 + 自查**（在仓库根目录下）：
   ```bash
   swift test                 # 48 个纯逻辑单测（约 6 秒）
   ./scripts/check-imports.sh # 依赖方向门禁（自动）
   ./preflight.sh             # 快检（开头含依赖门禁 + 6 个核心验收）
   ./preflight.sh --full      # 全量验收（20 个脚本）
   ```
   自动门禁 FAIL → 不许提交、不许安装，先修。同时按 §2 逐条自查（AppModel 引用/行数、UserDefaults 白名单、单文件大小、探针归属）。
5. **验收**：按 `docs/change-checklist.md` 的矩阵跑对应 `verify-*.sh`，并写清判定（语义变化 vs 回归）。

---

## 4. 新功能该放哪（决策表）

| 要加的东西 | 放哪 | 怎么接 |
|---|---|---|
| 新的用户配置项 | `RTPipeline/SettingsStore.swift` | 加 `@Published` 属性 + 键名（键名一旦发布不许改） |
| 新的采集/识别/翻译/朗读底层能力 | `RTCore` | 暴露纯类型接口；上层经协议注入 |
| 新的共享值类型/枚举 | `RTModel` | 纯值，无业务依赖 |
| 新的流水线阶段（如某类后处理） | `RTPipeline/` 新文件 | 只收事件/发快照；由 `PipelineCoordinator` 装配 |
| 新的字幕外观/布局规则 | `RTStyle` | 纯函数（如 `SubtitleStyle.lines`/`SubtitleMetrics`） |
| 新的验证环节 | `RTVerify` | 只读 `VerifySnapshot` / 返回结论值 |
| 新的界面/设置页/浮层行为 | `RTUI` | 只通过 `AppFacade` 读状态、发命令 |
| 新的验收探针 | `RTProbes` | 在 `ProbeRegistry` 注册；需要能力先补 `ProbeHost` |
| 新的装配/接线 | `RTCapApp/AppModel+PipelineForwarding.swift` | 一行转发；门面行数有上限 |

**跨模块协作的正确姿势**：
- 上游想通知下游 → 上游发布 `Equatable` 快照 / 回调 closure，由装配根注入订阅；下游不反向读上游对象。
- 下游需要上游数据 → 在 `RTModel` 定义只读 struct 或窄协议（≤6 成员），实现放在拥有数据的模块，装配根注入。
- 不要：`import 上层模块`、`AppModel.shared.xxx`、把另一个模块的具体类当参数传进自己的构造函数（除非是端口协议类型）。

---

## 5. 如何新增一个模块（target）

1. 建 `Sources/<Name>/` 目录，文件放进去。
2. `Package.swift` 加 `.target(name: "<Name>", dependencies: [...], swiftSettings: [.swiftLanguageMode(.v5)])`，把依赖它的现有 target 的 `dependencies` 补上。
3. `scripts/check-imports.sh` 的 `MODULES` 与 `allow_for()` 加一行（允许表与 Package.swift 一一对应）。
4. 更新本文件 §1 表、§2 规则 1 允许表、`README.md` 架构段、`docs/program.md` §2。
5. 跑 `./scripts/check-imports.sh` + `swift test`，并按 §2 逐条自查。

> 注意：能不加模块就不加。「往已有模块加一个文件」比「新开 target」成本低得多；只有在职责确实独立、要强制边界时才新开。

---

## 6. 反模式（❌ 违规 / ✅ 正确）

| ❌ 违规 | 为什么 | ✅ 正确 |
|---|---|---|
| `RTUI` 里 `import RTCapApp` 拿 `AppModel` | 反向依赖、装配根被视图抓住 | 只认 `AppFacade` 协议 |
| 在 `RTPipeline` 新文件里写 `AppModel.shared.xxx` | 业务模块认识门面，破坏单向 | 构造注入，或用端口协议 |
| 业务模块里 `UserDefaults.standard.bool(forKey: "newSetting")` | 设置散落、无法注入、无法测 | 加到 `SettingsStore` |
| 给 `SubtitleStage` 加 `var onCommit: (AppModel) -> Void` | 又把上层对象塞回来 | 回调只传值/只读快照 |
| 把新逻辑直接写进 `SubtitleOverlay.swift`（已 1551 行） | 大文件回流 | 新文件 + 明确所属模块 |
| 新探针写进 `RTPipeline/PipelineCoordinator.swift` | 业务依赖探针 | 放 `RTProbes/`，`ProbeRegistry` 注册 |
| 新代码 `TranslationEngine.writeLog(...)` | 日志入口陈旧 | `Log.write(...)` |
| `RTModel` 里 `import SwiftUI` / `import RTCore` | 底层模型被上层污染 | 纯 Foundation |
| 改动 `RTCAP_*` 键名/日志前缀/UserDefaults 键名 | verify 脚本与旧用户数据全废 | 原样保留，新键另起 |
| 顺手升 Swift 6 严格并发 / 改算法阈值 | 解耦 PR 夹带行为变化 | 另开任务单独做 |

---

## 7. 门禁与自查清单

| 检查 | 方式 | 查什么 | 当前基线 |
|---|---|---|---|
| 依赖方向（自动） | `scripts/check-imports.sh`（`preflight.sh` 开头自动跑） | 每个文件 `import` 的内部模块是否在允许表；只有 RTCapApp 能 import RTCapApp；只有 RTProbes/RTUI/RTCapApp 能 import RTProbes | PASS（82 文件） |
| 单测（自动） | `swift test` | 纯逻辑对象 48 用例 | 48/48 |
| 端到端验收（自动） | `verify-*.sh`（22 个，`--full` 全部运行） | 见 `docs/change-checklist.md` | 全绿 |
| 架构红线（人工/评审自查） | 按 §2 规则 2–9 逐条核对，见下表 | 见下 | — |

**红线自查命令（改完代码在仓库根目录下跑，结果必须符合预期）**：

```bash
# ① 业务模块的代码行不得出现 AppModel（只应有注释命中；RTCapApp / RTProbes 除外）
grep -rn '\bAppModel\b' Sources --include='*.swift' | grep -v '^Sources/RTCapApp/' | grep -v '^Sources/RTProbes/' | grep -v '//'
# ② 门面不许长胖：AppModel.swift ≤ 300 行，Sources/RTCapApp ≤ 900 行
wc -l Sources/RTCapApp/AppModel.swift; find Sources/RTCapApp -name '*.swift' | xargs wc -l | tail -1
# ③ 单文件 ≤ 2000 行
find Sources -name '*.swift' | xargs wc -l | sort -rn | head -5
# ④ Sources/ 顶层不许有散落 .swift
ls Sources/*.swift 2>/dev/null
# ⑤ UserDefaults 只应在白名单文件（RTProbes、Tests 除外）
grep -rln 'UserDefaults' Sources --include='*.swift' | grep -v '^Sources/RTProbes/'
# ⑥ 日志只走 Log.write（业务模块不应直接调 TranslationEngine.writeLog）
grep -rn 'TranslationEngine\.writeLog' Sources --include='*.swift' | grep -v '^Sources/RTTranslation/' | grep -v '^Sources/RTProbes/'
```

**红线**：自动门禁 FAIL → `preflight.sh` 直接退出，不进入验收，**不许绕过**；人工自查有任何一条不符 → 不许提交。若某条规则确实过时，先在方案/交接文档里改规则（含理由）、同步改本文件与 `README.md` / `docs/program.md` / `docs/change-checklist.md`，再改代码。

---

## 8. 修订记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-12-28 | 1.0 | 解耦与模块化改造（阶段 0–5）完成后制定；11 target 边界、9 条硬规则；自动门禁为现有的 `scripts/check-imports.sh` + `swift test` + `verify-*.sh`，其余红线靠本规范 + 自查命令约束 |
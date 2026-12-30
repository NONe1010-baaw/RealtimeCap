# 实时翻译 · 程序说明(完整版)

版本 0.1.2 · Bundle ID `com.realtimecap.desktop` · 最低系统 macOS 27.0

---

## 1. 这是什么

一个 macOS 桌面工具:抓取系统正在播放的声音(视频、会议、播客),在本机做语音识别,
把识别结果翻译成目标语言,以悬浮字幕覆盖在播放器上,并可朗读译文。

**两条硬约束,决定了它的全部形态:**

1. **只做 macOS。** 没有跨平台抽象层,没有第三方推理运行时。识别用 `Speech.framework`
   (`SpeechTranscriber`),翻译用 `Translation.framework`,朗读用 `AVSpeechSynthesizer`,
   采集用 Core Audio 的 Process Tap。换到 Windows 等于重写平台层。
2. **安装包不含模型。** 识别与翻译模型都是系统端侧资产(`/System/Library/AssetsV2`),
   由系统分发、系统管理。App 只负责查询状态与请求安装。成品约 1.9 MB、3 个文件。

---

## 2. 架构

**2026-12-28 解耦与模块化改造（阶段 0–5）后：11 个 SwiftPM target，依赖只能向下；硬规则全文见 `docs/architecture-rules.md`。**

```
┌────────────────────── RTCore（无 UI 依赖） ──────────────────────┐
│  SystemAudioTap ──► StreamTranscriber ──► 事件                    │
│  LanguageTranslator / RemoteTranslator / SpeechOutput             │
│  Log / RuntimePaths / AudioProcesses                              │
└───────────────────────────────┬───────────────────────────────────┘
          ┌─────────────────────┼──────────────────────┐
          ▼                     ▼                      ▼
       RTASR               RTTranslation           RTStyle
    LocalASR 等          TranslationEngine +      SubtitleStyle +
                         LocalLLMTranslator       OverlayRendering
          └──────────┬──────────┴───────────┬────────────┘
                     ▼                      ▼
               RTVerify（ProcessVerifier / ProcessReviewer / VerifyCenter）
                     │
                     ▼
        RTPipeline（流水线每一段一个对象 + PipelineCoordinator 编排）
        SettingsStore · CaptureSession · RecognitionLane · MeetingRecorder · MeetingRecordWriter
        EndpointSplitter · SentenceQueue · TranslationDispatcher · SubtitleStage
        CueRecorder · SpeechController · SessionController · ModelAssetService
        ProcessGateAdapter · SubtitleLog
                     │
           ┌─────────┴─────────┐
           ▼                   ▼
         RTUI               RTProbes（39 项验收探针，只给验收用）
   Views / SubtitleOverlay / VerifyPaneView / AppFacade
           │                   │
           └─────────┬─────────┘
                     ▼
          RTCapApp（@main + AppDelegate + AppModel 门面，≤ 300 行）
                     │
                     ▼
       RTModel（纯值类型 + 端口协议，仅 Foundation；谁都可以依赖它）
```

依赖只允许向下：`RTCapApp → RTUI / RTProbes / RTPipeline / RTVerify / RTASR / RTTranslation / RTStyle → RTCore / RTModel`。方向由 `Package.swift`（target dependencies）与 `scripts/check-imports.sh`（允许表，`preflight.sh` 自动跑）双重固化，反向 import 直接失败。每个业务 target 可单独 `swift build --target <名>` 编译。

### 2.1 模块与文件职责

| Target | 职责 | 主要文件 |
|---|---|---|
| `RTCore` | 系统采集 / 识别 / 翻译 / 朗读底层适配 + `Log` + `RuntimePaths` | `SystemAudioTap` `MicrophoneCapture` `CaptureMixer` `EchoGuard` `PCM16k` `StreamTranscriber` `LanguageTranslator` `RemoteTranslator` `AudioProcesses` `SpeechOutput` `Log` `RuntimePaths` |
| `RTModel` | 共享纯值类型 + 端口协议（`Clock` / `OverlayContent` / `VerifySnapshot`） | `Cue` `PendingSentence` `CaptureTypes` `RoutingConfig` `Ports` `SettingsEnums` `AudioClockStart` `VerifySnapshot` |
| `RTASR` | 本地识别后端与识别事件 | `LocalASR` `ASRSentenceFusion` `ASRStreamingPolicy` |
| `RTTranslation` | 翻译引擎 + 本地 Transformer 客户端 | `TranslationEngine` `LocalLLMTranslator` |
| `RTStyle` | 字幕样式值类型 + 持久化 + 浮层渲染端口 | `SubtitleStyle` `OverlayRendering` |
| `RTVerify` | 过程验证 / Transformer 复核 / 验证中心 | `ProcessVerifier` `ProcessReviewer` `VerifyCenter` |
| `RTPipeline` | 流水线每一段一个对象 + 编排（`SettingsStore` 是配置唯一读写口） | `PipelineCoordinator` `SettingsStore` `CaptureSession` `RecognitionLane` `MeetingRecorder` `MeetingRecordWriter` `EndpointSplitter` `SentenceQueue` `TranslationDispatcher` `SubtitleStage` `CueRecorder` `SpeechController` `SessionController` `ModelAssetService` `ProcessGateAdapter` `SubtitleLog` `OfflineModels` `LocalModelFiles` `ModelManager` |
| `RTUI` | 主窗 / 设置页 / 浮层 / 验证页视图 + `AppFacade` 协议 | `Views/*` `SubtitleOverlay` `VerifyPaneView` `SettingsUIState` `AppFacade` |
| `RTProbes` | 验收探针 + 表驱动注册表 | `ProbeRegistry` `ProbeHost` + 11 个 `*Probe` 文件 |
| `RTCapApp` | `@main` + `AppDelegate` + `AppModel` 门面（装配根） | `RealtimeCapApp` `AppDelegate` `AppModel` `AppModel+PipelineForwarding` `AppModel+VerifySnapshot` `AppModel+Conformances` |
| `rtcap` | 命令行延迟基准 | `main.swift` |

### 2.2 低耦合模块化设计原则（硬规则，逐条执行；全文与反例见 `docs/architecture-rules.md`）

1. **单一职责**：一个对象只持有一份可变状态、只做一类事。RTPipeline 每个阶段一个对象（`SettingsStore` 设置 / `EndpointSplitter` 断句 / `SentenceQueue` 队列与判重 / `TranslationDispatcher` 请求调度 / `SubtitleStage` 上屏状态 / `CueRecorder` 历史落盘 / `SpeechController` 朗读 / `SessionController` 启停与采集 / `ModelAssetService` 离线模型 / `ProcessGateAdapter` 验证接线），`PipelineCoordinator` 只做接线编排。
2. **状态唯一归属 + 单向通知**：谁拥有谁改；跨模块只给只读快照（`Equatable` 值类型，如 `OverlayContent` / `VerifySnapshot`）或回调，禁止反向持有上游对象、禁止用 `didSet` 跨对象推送。
3. **依赖单向 + 端口收窄**：下层不 import 上层；跨模块只过协议（`ASRBackend` / `OverlayRendering` / `VerifySnapshotProviding` / `Clock` / `AppFacade` / `ProbeHost`，每个 ≤ 6 成员），具体实现只在装配根注入。
4. **编译器守门**：一个模块 = 一个 SwiftPM target（跨 target 只见 `public`）；`Package.swift` 写依赖、`scripts/check-imports.sh` 守门。附加两条：只有 `RTCapApp` 能 import `RTCapApp`；只有 `RTProbes` / `RTUI` / `RTCapApp` 能 import `RTProbes`。
5. **门面不许长胖**：`AppModel` 只在 `RTCapApp` / `RTProbes` 出现，业务模块（RTCore/RTModel/RTASR/RTTranslation/RTStyle/RTVerify/RTPipeline/RTUI）的代码行出现 `AppModel` 即违规；`AppModel.swift` ≤ 300 行、`Sources/RTCapApp` 整个 target ≤ 900 行；视图只认 `AppFacade` 协议，探针只认 `ProbeHost` 协议。
6. **设置只在 `SettingsStore`**：新文件不许直接 `UserDefaults`（历史遗留文件白名单只减不增）；日志只走 `Log.write`；探针只在 `RTProbes`（`ProbeRegistry` 注册）。
7. **文件大小与零依赖**：单文件 ≤ 2000 行，新逻辑优先新文件（一文件一主题）；不引入任何第三方依赖。
8. **行为不变**：解耦/重构只搬迁不改语义、不改 UI、不改阈值、不改日志；以 `swift test`（48 个纯逻辑用例）与 20 个 `preflight --full` 门禁脚本（22 个 `verify-*.sh`）为回归基准。

每次改代码的固定流程、红色自查命令见 `docs/architecture-rules.md` §3/§7；改动影响面对应关系见 `docs/change-checklist.md`。

---

## 3. 数据流(一次说话的全过程)

```
系统音频 ──► Process Tap ──► LocalASR（StreamTranscriber / asr_bridge）──► ASREvent
                                                                           │
                                                        PipelineCoordinator.handle(_:)
                                                                           │
                                       ┌───────────────────────────────────┤
                                       ▼                                   ▼
                              EndpointSplitter(断句)              SentenceQueue(入队/保序)
                                       │                                   │
                                       ▼                                   │
                          TranslationDispatcher(节流/缓存/兜底)           │
                                       │                                   │
                                       ▼                                   │
                    TranslationEngine(本地 / 在线二选一 / Transformer)     │
                                       │  译文按 id 回填                    │
                                       └────────────► SentenceQueue ◄──────┘
                                                         │
                                       advanceQueue():队首就绪才上屏
                                                         │
                                          SubtitleStage.commitCurrent
                                        (当前块/上一块、停留计时、显示行)
                                                         │
                    ┌────────────────────────────────────┼────────────────────────────┐
                    ▼                                    ▼                            ▼
            SubtitleOverlay.apply                 CueRecorder.record            SpeechController
            (RTUI 浮层，只吃快照)                  (历史 + SubtitleLog 落盘)      (可选，barge-in)
```

---

## 4. 关键设计决策(以及为什么)

### 4.1 采集排除自身,否则 TTS 自激

`AudioProcesses.selfAndSpeechSynthesisIDs()` 把本进程与语音合成进程从采集目标里剔除。
不剔除的话:朗读 → 被采集 → 识别 → 翻译 → 再朗读,无限循环。

### 4.2 句子队列,而不是一个 `currentSource` 槽

**问题**:A 定稿后等译文,B 已到。单槽实现里 B 直接覆盖 A —— A 从未提交,
A 的译文回来又落到 B 头上(错配),且同句判重让纠正永远进不来。

**做法**:`PendingSentence{id, source, target?, settledAt}`,定稿入队,译文按 id 回填,
队首就绪才上屏,一次只上一句。

**取舍**:队首译文超过 `queueTranslateTimeout = 1.2 s` 未回,先用原文上屏,译文到达后
原地补上并回填历史记录(`Cue.sentenceID`)。保序的代价是最坏 1.2 秒的"先原文后译文"。

### 4.3 同一句只准提交一次

音频被打断(切桌面、暂停)时,识别框架会把最后一句反复定稿(几十毫秒一条)。
`commitCurrent` 入口按 `(原文, 时刻)` 判重,窗口 3 秒。

**判重必须双向验收**:既要挡住重复,也不能误杀"角色真的说了两遍"。
`verify-dup.sh` 同时断言这两条。

### 4.4 停留计时

- 当前句停留:`auto` = `1.6 + 0.125 × 主行字数`,夹 2.2–9 s;或固定 1.5–12 s。
- 到期清屏带单调令牌(`holdGeneration`),旧计时不许误伤新句。
- 当前（2026-12-28 恢复「老句上移」）：换句后上一句以老块留在新句正上方，保持清晰到
  「读完所需时间 − 已完整显示多久」满足，再按 `transition.oldFadeDuration` 淡出（默认 0.8 s，夹 0.3–2.0 s）。
  停留计时只决定当前块到期清屏；`hold.keepPrevious` 默认开，关掉时换句不留老块（精简设置页无独立开关，
  配置字段仍生效）。`previousHoldSeconds` 纯函数保留不参与过渡。

### 4.5 自动宽度优先

`autoWidth` 默认开:面板宽度按文字实际宽度算,上限是可用区域(两侧留 8 pt)。
关掉才看 `maxWidthRatio`(30–100%)。开启时该滑块置灰。

原因:长句被比例压窄就会截成「…」,该看清的恰恰是长句。

### 4.6 九宫格定位

屏幕(或可用区域)按 3×3 等分,锚点选格;`offsetX/offsetY ∈ [0,1]` 是**字幕中心在格内的相对位置**
(0 = 格左/下,0.5 = 中心,1 = 格右/上)。整块最后夹回范围内(留 8 pt)。

这样"偏移不会跨格",而边列/边排仍能贴到屏幕边缘。
默认基准是 `visibleFrame`(已排除菜单栏与 Dock);打开 `includeSystemBars` 才用整屏 `frame`。

### 4.7 字幕块的行:译文 + 原文(去重)

一个字幕块最多两行:译文行(主行)+ 原文行,分别受「显示译文 / 显示原文」控制。
上一句不叠放(见 4.8):浮层只画当前块 + 换句时上移到正上方的老块快照;`lines()` 的 previous 参数只有纯函数测试按旧口径传。

边界:译文未返回时 `shown = source`,target 与 source 相同 → 必须去重,否则画出两行相同文字。

### 4.8 切换方式可选(直接切换 / 老句上移)

旧实现是「窗口 frame 动画(`NSAnimationContext`) + SwiftUI `.animation(value: lines)` 内容动画」两层叠加,
加上 `GeometryReader` 左上对齐、自动宽度动画期间按中间宽度重算换行,表现为字幕上下跳、被框裁、飞出框、两行叠字。
2026-12-27 整体替换为「字幕块 + 固定透明画布」;同日先后试过「原地交叉淡化 → 老句上移 → 原地交叉淡化」,
**2026-12-28 按用户确认恢复「老句上移」**（界面「切换方式：直接切换 / 老句上移」+「过渡时长」；配置原值仍为 `fade` / `cut`）:

- 底层 `NSPanel` 是一块固定透明画布:创建 / 切屏 / 改定位设置时一次性 `setFrame` 定位到覆盖字幕区域的矩形,
  之后内容变化时窗口 frame 永不变(没有任何窗口级位置 / 尺寸动画);
- 每条字幕是一个独立的块组件(`SubtitleBlockView`):自己的文字(译文 + 原文)+ 自己的圆角背景框,
  按自身内容排版,内容裁剪在圆角框内;同句内文字变长撑高时框瞬时换成新尺寸,锚点边固定(底部定位时底边不动、向上长);
- 同一时刻最多两块:当前块 + 换句时上移的老块(切换前屏幕上那一整块的冻结快照,含当时的译文 / 原文 / 灰色状态);
  老块底边贴新句块顶边 + 8pt、与当前块同一锚点水平对齐,不重叠;
- 换句(`fade`,界面文案「老句上移」):
  - 新块在主位置出现,不透明度 0→1(`transition.duration`,默认 0.30 s,ease-in-out,60Hz 定时驱动);
  - 老块整块**一帧**上移到新句正上方,先保持完全清晰(a=1),直到「读完所需时间 − 已完整显示多久」满足,
    再按 `transition.oldFadeDuration`（默认 0.8 s,夹 0.3–2.0 s）淡出并移除；已经读够则上移后立即淡出；
  - 读完所需时间用 `holdSeconds(target:source:)`(自动 1.6+0.125×主行字数夹 2.2–9 s / 固定秒数),
    已完整显示时间从 `fullShownAt` 起算(灰色占位不算)；
- 老块补翻/复核回填:上一句文字变化时老块原地换字（底边仍贴当前块顶边 + 8pt），并从改字那一刻起重新补足可读时间；
- 同句当前块变高:老块瞬时跟着上让保持 8pt 间距；顶到屏幕上边放不下时直接移除老块(`nofit`)；
- 过渡没结束又来新句:只保留两块——当前块立即变成新老块，更早那块移除；
- 清屏 / 停留到期:当前块与上方老块**一起**按 `transition.duration` 淡出；
- `cut`(直接切换):同一帧换块,没有任何淡入淡出,也不保留老块；
- 首次 show / 设置页「预览浮层」:直接出现在最终位置,只做淡入(无位移 / 尺寸动画);结束只淡出；
- 同句内文字变长、灰色译文变白、翻译补全:原地换字,不做任何过渡；
- 配置字段 `hold.keepPrevious`(默认 true) 控制换句是否保留老块，`transition.oldFadeDuration`(默认 0.8 s) 控制老块淡出时长；
  两者继续解码/写回并生效，但沿 2026-12-27 精简设置页不增加「保留上一句 / 老句淡出时长」控件（`duration` 滑块仍在）。

数据层仍在换句那一刻立刻更新,只有渲染层的透明度(以及新句块尺寸的瞬时变化)在动。

**鼠标穿透与命中区(2026-12-27)**:`clickThrough = true`(默认)时整块画布 `ignoresMouseEvents = true`,不挡播放器;
关掉(要拖字幕)时不让整块透明画布吞鼠标 —— 30Hz 轮询 `NSEvent.mouseLocation`(只在可见且关闭穿透时存在),
鼠标落在任一可见块(当前块 / 上方老块,四周外扩 2pt)上或拖动中 → `ignoresMouseEvents = false`,其余时刻 `true`,
空白画布照常穿透给下面的 app。探针 `RTCAP_MOUSEPROBE`。

**同句字更新不闪烁(2026-12-27)**:`sameLine` 改用与 `sameSentence` 同一个 `ASRSentenceFusion.continues` 判据(0.5s 块改写不再退化成原文占位);
预览译文只在「屏上是占位(空 / 等于原文)」时才标灰(`targetIsProvisional = true`),不把已成形的白字打回灰;
「不许变短」只对非占位译文生效;补翻写入屏幕前统一校验 `(revision ?? currentSourceRevision) >= currentTargetRevision`;
定稿时「译文疑似截断」分支在屏上已有完整白字译文时不再把屏幕退回原文占位(否则会出现 1 帧
`tgt=源文字数 & src=0` 的一行英文闪回)。验收探针 `RTCAP_SCREENPROBE`(`screenupd: t= tgt= src= prov= box=WxH`,
屏上这块的字数 / 灰白 / 尺寸每变一次记一行)。

### 4.9 记录:内存常数级,文件只活一次会话

- 内存只留最近 100 条(`maxCuesInMemory`)供界面滚动;
- 全量流水实时追加到 `~/Library/Application Support/RealtimeCap/subtitle-history.txt`;
- 正常退出删除;**异常退出兜底** = `beginSession` 先删后建。

**为什么不写进 App 包**:`/Applications` 下 bundle 只读,写入还会破坏 codesign 密封
(ad-hoc 同样失效),下次启动可能被拒绝。

### 4.10 模型不打包、不删

识别与翻译模型是系统资产(受 SIP 保护)。App 只提供:状态显示、逐项下载、
已装清单与体积、「打开语言与地区」。**不提供删除入口** —— 系统没有删除接口,
做一个删不掉的按钮只会误导。

---

## 5. 配置项(style.json)

| 分组 | 字段 | 范围 / 默认 |
|---|---|---|
| 整体 | `opacity` | 0.2–1.0(仅背景;新用户默认 0.35;液态玻璃下语义为底色浓度 0.2→黑 0% / 1.0→黑 12%;旧配置已存值保留) |
| 背景 | `kind`(`blur` 毛玻璃 / `liquidGlass` 液态玻璃(路线 A：AppKit `NSGlassEffectView` 系统玻璃) / `none` 无背景;旧 `solid` → `liquidGlass`,未知 → `blur`)/ `cornerRadius`(新用户默认 22，旧配置保留)/ `paddingH` / `paddingV` / `blurAmount`(模糊强度 0–1,默认 0.25,仅毛玻璃用) / `colorDepth` `thickness`(旧字段保留兼容,不进界面) | `color` 固定黑、不参与界面 |
| 字体 / 字号 / 颜色 | **2026-12-27 起全部自动**(旧字段 `font.*` / `size.*` / `textColor` / `sourceColor` / `dynamicLines` / `autoAppearance` / `appearance` 仍照常解码写回,不参与渲染) | 自动字号 `clamp(round(屏宽/56),20,36)`;行距 `0.15×字号`;字重 Medium(5);系统字体;译文纯白、原文白 75%;无背景时描边 `max(1.2, 字号×0.06)` pt |
| 显示 | `showTarget` / `showSource` | 各自独立,四组合 |
| 停留 | `hold.mode(auto\|fixed)` / `hold.seconds`；`hold.keepPrevious`（默认 true，换句保留老块；精简界面无开关） | 1.5–12 s |
| 位置 | `position.anchor` / `offsetX` / `offsetY` / `autoWidth` / `maxWidthRatio` / `includeSystemBars` / `layoutVersion` | 九宫格;偏移 0–1 |
| 过渡 | `transition.mode(cut\|fade)` / `transition.duration` / `transition.oldFadeDuration` | duration 0.08–1.00 默认 0.30（新句淡入）；`fade` = 老句上移（老句一帧上移 8pt、读够后按 oldFadeDuration 0.3–2.0 默认 0.8 淡出） |
| 预设 | `presets[]` | 命名样式快照 |

写盘入口挂在数据层(`StyleStore.style.didSet`,400 ms 防抖),不挂视图的 `onChange`——
设置窗口关闭后改动会被静默丢弃(踩过)。

---

## 6. 线程与并发

- 采集与识别在后台;结果统一回主线程处理(`@MainActor` 的 `AppModel`)。
- 翻译是 `async`:部分结果并行请求(有 busy 与节流),定稿结果按 id 回填。
- 落盘走独立串行队列,主线程不碰 I/O。
- 朗读队列独立;新句 barge-in,不排队等旧句念完。

---

## 7. 权限、签名与分发

- 需要「系统音频录制」权限(首次采集时系统弹窗)。
- **ad-hoc 签名**:每次重建 `cdhash` 变化,系统会重新询问权限;这是环境限制,不是缺陷。
- `package.sh` 自带三道校验:扫模型文件、扫 >512 KB 载荷、扫非系统动态库;不满足即失败。
- 打包前必须 `xattr -cr`:仓库被 `ditto` 拷到其他目录后会带上 `com.apple.FinderInfo`,
  `codesign` 会拒绝("resource fork … not allowed")。

---

## 8. 构建与打包

```bash
cd RealtimeCap
./build.sh          # swift build --disable-sandbox,产出 build/实时翻译.app
./package.sh        # 生成 releases/*.dmg 与 *.zip,并做三道校验
```

本机只有 Command Line Tools(无 Xcode):`@State` 等宏插件缺失,界面状态一律放
ObservableObject;顶层代码需要 `-parse-as-library`。

---

## 9. 验收体系

每个脚本都是"外部取证":不采信 App 自报,而是读文件、读面板几何、读辅助功能接口。

| 脚本 | 断言 | 项数 |
|---|---|---|
| `verify-switches.sh` | 主界面底栏与设置页顶部两颗开关双向共享(按控件名,不按坐标) | 21 |
| `verify-display.sh` | 显示内容四组合:解析层 / 测量层 / 副作用 | 13 |
| `verify-settings.sh` | 写入→重启→比对内存实际值→还原 | 32 |
| `verify-hold.sh` | 停留时长、上一句上移、旧计时不误伤新句 | 13 |
| `verify-models.sh` | 模型状态、下载入口、自动/手动策略 | — |
| `verify-position.sh` | 九宫格:九格拼满不重叠、四边贴边、居中、中心不越格、自动/手动宽度 | 25 |
| `verify-dup.sh` | 打断后重复定稿:10 次只得 1 条、换句不被误杀 | 5 |
| `verify-queue.sh` | 快语速保序:顺序正确、前句不丢、译文不错配、积压降透明后恢复 | 6 |
| `verify-transition.sh` | 老句上移（2026-12-28 按恢复后的实现重写，49 项）：日志逐帧 + 截图逐帧(≥10 帧/秒)验证新块 0.30s 淡入、老块一帧上移 8pt 并保持到读够再按 0.8s 淡出、补翻重计时、当前块变高老块上让、快速连换 ≤2 块、清屏两块同淡、cut/预览/关闭保留/顶部无空间、同句更新无过渡、块内行不重叠 | 49 |
| `verify-lines.sh` | 双语/单语行组合、译文缺失不重复 | 9 |
| `verify-logfile.sh` | 内存 100 / 磁盘全量、正常退出删除、强杀后重启清空 | 8 |
| `verify-latency.sh` | 预热存在且 <400 ms、就绪队列每句 <150 ms | 4 |

诊断探针(调试键触发,不进正常路径):
`RTCAP_DEMO`(假字幕)、`RTCAP_ECHOTEST`、`RTCAP_TTSPROBE`、`RTCAP_AUTOSTART`、
`RTCAP_HOLDPROBE`、`RTCAP_MODELPROBE`、`RTCAP_POSPROBE`、`RTCAP_LONGPROBE`、
`RTCAP_DUPPROBE`、`RTCAP_RACEPROBE`、`RTCAP_FLOODPROBE`、`RTCAP_QUEUEPROBE`、
`RTCAP_LINEPROBE`、`RTCAP_LATPROBE`、`RTCAP_ENDPROBE`、`RTCAP_BACKLOGPROBE`、`RTCAP_ANIMPROBE`(字幕块过渡逐帧日志)、`RTCAP_MODEPROBE`(运行模式路由)、`RTCAP_MOUSEPROBE`(点击穿透命中区)、`RTCAP_SCREENPROBE`(同句字更新序列)。

---

## 10. 性能(实测)

| 段 | 数值 |
|---|---|
| 翻译往返(在线,热) | 134–181 ms |
| 翻译往返(首次,未预热) | 771 ms → 预热后 **110 ms** |
| 定稿 → 上屏(热) | 20–75 ms |
| 淡入(默认 0.18 s) | 视觉 +180 ms |
| 就绪队列排空 | 每句 20–38 ms |
| 积压尾部(五句乱序) | 736 ms(优化前 1218 ms) |

不可控:ASR 定稿延迟(框架的停顿判据)、网络 RTT。

---

## 11. 已知限制

1. **最低 macOS 27.0**(`SpeechTranscriber` 的稳定接口)。
2. **ad-hoc 签名**,每次重建会重新询问权限;跨机分发需右键 → 打开。
3. **在线翻译会离开本机**:译文文本发往公共接口,无 SLA、有频率限制;隐私敏感内容请切「本地」。
4. **端上语言包在部分系统上拿不到**(`prepareTranslation()` 返回成功却不下载),故保留在线通道;
   两种方式二选一,不会自动降级。
5. **模型无法由 App 删除**(系统资产、SIP 保护),设置页只提供指路。
6. **保序队列会有最坏 1.2 s 的"先原文后译文"**。
7. **双语时一屏最多 5–6 行**,积压超过 3 句整体降到 75% 不透明度作为提示。

---

## 12. 目录

```
Sources/RTCore/          采集、识别、翻译、朗读底层 + Log / RuntimePaths（无 UI 依赖）
Sources/RTModel/         共享值类型 + 端口协议（仅 Foundation）
Sources/RTASR/           本地识别后端（LocalASR / 句子融合 / 识别流策略）
Sources/RTTranslation/   翻译引擎 + LocalLLMTranslator
Sources/RTStyle/         字幕样式 + 持久化 + OverlayRendering 端口
Sources/RTVerify/        过程验证 + Transformer 复核 + 验证中心
Sources/RTPipeline/      流水线对象（SettingsStore / EndpointSplitter / SentenceQueue / SubtitleStage …）+ PipelineCoordinator
Sources/RTUI/            主窗 / 设置页 / 浮层 / 验证页视图 + AppFacade 协议
Sources/RTProbes/        39 项验收探针 + ProbeRegistry（只给验收）
Sources/RTCapApp/        @main + AppDelegate + AppModel 门面（装配根，≤300 行）
Sources/rtcap/           命令行延迟基准
Tests/RealtimeCapTests/  48 个 XCTest 单测
Resources/               Info.plist、AppIcon.icns、asr_bridge.py 等
docs/                    本文件、architecture-rules.md（低耦合模块化开发规范）、
                         spec.html、archive/工程历史记录.md（早期实测与解耦阶段 0–5 报告，已合并归档）
scripts/                 check-imports.sh（依赖方向门禁）、build-model-packs.py（模型包构建）
verify-*.sh              22 个验收脚本（preflight.sh --full 全部运行）
build.sh / package.sh / preflight.sh   构建、打包、预检
icon.swift               图标生成(字标「译」)
```

---

## 13. 一句话总结

它的难点不在"调通 API",而在三件事:**打断时别重复、快语速下别乱序、长句时别挡住画面**。
本仓库的验收脚本,大部分是为这三件事写的。


---

## 14. 2026-12-27 全链路验证后的加固 + 设置页「验证」

依据：《全链路验证结果与修改提示词.md》第六节。改动只涉及 `Sources/RTCapApp`、`verify-*.sh` 与文档；不动 `识别模型/`、`翻译模型/`、`Package.swift`、RTCore 与任何旧配置键。

### 14.1 修掉的 8 个问题

| # | 问题 | 做法 | 证据 |
|---|---|---|---|
| 1 | 落盘历史与内存不一致 + 重复行（P0） | `SubtitleLog.append` 返回行号（`Cue.logRow`）；回填/补翻/重复定稿拿到更完整译文时统一走 `updateCueTarget` → 内存 + 磁盘同步改；碎句改写合并走 `replaceRow`。判重从「仅上一条」扩到「最近 3 条 + 12s 时间窗」（`recentCommits` / `isRecentCommitted`），A→B→A 不再落两条 | `RTCAP_CUEPROBE` 探针 s1–s5 + final 全 true |
| 2 | 高负载重复拉起 llama-server（P1） | `LocalLLMTranslator.portReady` 超时 2s→5s、`probeHealthy` 重试 2 次；`ensureServer` 探活不通先 TCP 探测 `portListening`，端口已有人听 → 等 `/health` 就绪并复用（日志「复用已有服务」）；自己拉起的进程 120s 未就绪或提前退出 → `terminateSpawned` 清掉并记原因 | 日志 `llm: 复用已有服务` / `llm: 清理本次拉起的 llama-server` |
| 3 | 同句请求不合并、并发堆积（P1） | `LocalLLMTranslator` 加 in-flight 合并（按文本；本实例已绑定模型与语言对）+ 并发闸门 `LLMGate`（`RTCAP_LLM_MAX_INFLIGHT`，默认 1，可配 1–2）；`maybeCompleteOnScreen` 已有完整译文时不再补翻、每句最多 1 次（`completionTries < 1`，新句号 / 清屏清零）；`RTCAP_SIM_TRANSFORMER_MS > 0` 时只睡不打真实服务、不读写缓存 | `RTCAP_LLMPROBE`：同文本 6 路并发 `requests=1`、缓存命中 `requests=0`、sim 200ms `requests=0` |
| 4 | 0.8B 时间/数字译错（P1） | `LocalLLMTranslator.systemPrompt` 明确时间/数字/货币必须原样保留或等价表达（3:30 可写 3:30 或 三点半，不得省「半」）；返回后 `numberMismatch(source:translation:)` 确定性校验（规则见函数注释）→ 不通过用 `strictPrompt` 重试 1 次 → 仍失败写 `llm: 数字校验重试后仍未通过` 日志。默认模型仍是 0.8B | 回放 8.18s 英文：3:30 → 「三点半」 |
| 5 | auto_fallback 超时瞬间闪原文（P1） | `advanceQueue` 等译文超时（1.5s）后，`auto_fallback` / `fallback_only` 不直接上原文：`engine.machineFallback(text, timeout: 0.8)` 先走兜底机翻（本地 ~70ms、在线 ~650ms），拿到译文再上屏；兜底也失败才退回原文占位并打日志（`queue: #n 兜底机翻也失败…`）。`transformer` 模式保持原样 | 回放 auto_fallback + 2000ms：`translated=0` 0 次、`先用原文` 0 次 |
| 6 | 0.5s 块碎句 + A→B→A 重复（P2） | `commitCurrent`：上一条是同一句的短片段（同一句号，或上一条 ≤24 字且是这句的前缀/续写 `isShortPrefixRewrite`）→ 整行替换上一条（`replaceRow`）；判重窗口扩到最近 3 条 | `RTCAP_CUEPROBE` s2 / s3 / s4 |
| 7 | 验证脚本抗负载（P2） | `runModeProbe` 阶段 2 改用模拟延迟 100ms（模拟路径不打真实服务），`verify-model-modes.sh` 不再依赖真实服务快慢；`verify-transition.sh` 像素断言阈值 ≥3→≥1（日志层 `n_inter ≥3` 不变） | 两套脚本重跑全绿 |
| 8 | 旧注释过时（P2） | `AppModel.swift` 里「端侧语言包装不上」相关 3 处注释按实测更正（只改注释，不改逻辑）：语言包已装好时端侧 TranslationSession 可用（68–75ms），过时的是 App 内触发下载这条路径 | — |

### 14.2 新增：设置窗口独立「验证」页（历史：2026-12-27 晚已改为「体验验证」，现状见 §15；旧键 `verifyModeEnabled` / `verifySelectedSteps` / `verifySimTransformerMs` 不再使用但保留）

- `SettingsPane` 新增 `.verify`（label「验证」，symbol `checkmark.seal`，排在「模型」之后）；**主窗口不加任何切换栏**。
- 逻辑在 `Sources/RTCapApp/VerifyPane.swift`（`VerifyCenter` + `VerifyPaneView`），`Views.swift` 只加最小接入。
- 顶部区块「验证」：总开关「启用验证模式」（默认关，关着时运行按钮不可用）、「全选 / 全不选」、「运行全链路验证」↔「停止」、「复制报告」（结果汇总文本写剪贴板）、结果摘要「通过 x / y（跳过 k）· 总耗时 · 最近一次时间」。
- 11 个步骤卡片（步骤名 + 一句说明 + 独立勾选 + 「单独运行」+ 状态徽标「未运行/运行中/通过/失败/跳过」+ 耗时 + 失败原因）：
  1. 启动准备（模型文件检查、翻译通道探活 / 预热）
  2. 音频输入（系统声音 / 测试音频文件，可「选择文件…」「清除」）
  3. 识别（复用「模型」页当前识别模型；正在实时识别时不打扰）
  4. 断句与端点（直接调 AppModel 的判据：标点切句、sentence fusion、静音 2.2s、句末阈值（动态）、最长 14s）
  5. 预览翻译（partial 前缀走一次 `engine.translate`）
  6. 定稿翻译（复用当前翻译模型 + 兜底通道；可填「模拟 Transformer 延迟」ms，默认 2000；只在本步临时生效，结束恢复 sim 与自动兜底状态机）
  7. 队列与上屏（核对 3 / 0.75 / 1.5s / 0.8s 常量 + 合成保序队列 + 当前积压）
  8. 字幕浮层（预览浮层：显示 → 到时清屏；正在翻译时不触发）
  9. 停留与清屏（`SubtitleStyle.autoHoldSeconds` 公式 + `holdSeconds` 当前模式）
  10. 历史与落盘（逐行核对 `cues[].logRow` ↔ `SubtitleLog.snapshot()`；磁盘行数一致；无原文占位行）
  11. 朗读（默认关；开了才试听）
- 行为：全部开关默认关闭；「运行全链路验证」顺序执行已勾选步骤，未勾选的标「跳过」并用内置模拟数据跨过（`VerifyCenter.Demo`）；「单独运行」只跑该步；每步结果写日志（前缀 `verify:`）；失败带原因；不停止采集、不改模型选择。
- 持久化（**全新键**，不动旧键）：`verifyModeEnabled`（Bool，默认 false）、`verifySelectedSteps`（逗号分隔 rawValue）、`verifyAudioPath`（String）、`verifySimTransformerMs`（Int，默认 2000）、`verifyLastSummary`（String）。

### 14.3 新验收探针（仅验收用，默认不触发）

| 键 | 作用 | 日志前缀 |
|---|---|---|
| `RTCAP_VERIFYPROBE=YES` | 不开界面走「验证」页体验验证同一套代码：`verify.runAll(model:)` 5 项（识别/断句/端点/递进翻译/定稿翻译）→ 打印 `all / step N 名称 状态 毫秒 detail / verdict / report / done`（§15） | `verifyprobe:` |
| `RTCAP_CUEPROBE=YES` | 落盘一致 / 最近 3 条判重 / 短句改写合并 / 迟到回填同步 | `cueprobe:` |
| `RTCAP_LLMPROBE=YES` | in-flight 合并（6 路同文本 → 1 请求）、缓存命中、模拟延迟不打服务、闸门串行 | `llmprobe:` |

---

## 15. 2026-12-27 第三版：设置精简（4 页签）+ 字幕自动样式 + 液态玻璃 + 体验验证

依据：《设置精简与验证改版-修改方案.md》。前四文档已完成，不动；过渡相关在本节先按「老句上移」保留，**同日第四版按用户设计截图曾改回「原地交叉淡化」并重排四页（见 §16 历史记录）；2026-12-28 用户确认恢复「老句上移」，见 §20（当前以 §20 为准）**。

### 15.1 设置窗口 4 个自绘纯文字页签

- `SettingsPane`：`general` 通用 / `subtitles` 字幕 / `models` 模型 / `verify` 验证（原 `.speech` 删除，语音并入通用）。顶部分段 Picker 改成自绘纯文字页签 `settingsTabs`（`Color.primary.opacity(0.07)` 底 + `0.12` 描边，选中 `0.14` + 加粗；**不用系统玻璃/材质**）；主窗口仍无切换栏，设置是独立窗口。
- 通用：状态圆点（系统音频 / 语音识别 / 翻译）+ 快速开关（字幕 / 语音）+ 语音（音色 / 语速 / 音量 / 试听）+ 折叠「高级」（翻译方式 本地/在线、兜底机翻语言包状态、最近错误）。删掉 当前通道 / 语言对 / 脚注 / 在线延迟。
- 字幕：预览卡 + 显示译文 / 显示原文 + 折叠「外观」（背景类型 毛玻璃/液态玻璃/无背景、背景不透明度（kind≠none）、模糊强度（仅毛玻璃）、圆角）+ 折叠「停留与切换」 + 折叠「浮层位置与行为」（含折叠「位置微调」）+ 折叠「样式预设」。**删掉**字号 / 行距 / 字重 / 字体 / 原文比例 / 译文颜色 / 原文颜色 / 颜色深浅 / 厚度 / 背景颜色 / 动态行数 / 最大行数 / 自动设置 / 外观 等控件。

### 15.2 字幕自动样式与背景三分支（`SubtitleStyle.swift` / `SubtitleOverlay.swift`）

| 项 | 2026-12-27 起 |
|---|---|
| 字号 | `clamp(round(屏宽/56), 20, 36)`（1470 → 26、1920 → 34、2560 → 36）；`SubtitleMetrics` 与 `SubtitleBlockView` 全部按 `screenWidth` 算同一个值 |
| 行距 | `0.15 × 字号`（26 → 3.9） |
| 字重 / 字体 | 系统字体 + Medium(5) |
| 颜色 | 译文纯白；原文 / 未定稿灰 = 白 75%（`autoSourceColor`） |
| 行数 | 不限行（`lineLimit(nil)`，动态行数固定开） |
| 背景类型 | `blur` 毛玻璃（`materialFor(effectiveMaterial)` + 黑 overlay `effectiveOverlayAlpha`，沿用 `blurAmount`→材质档位）；`liquidGlass` 液态玻璃（2026-12-28 路线 A：`LiquidGlassBackground` 用 AppKit `NSGlassEffectView(.clear)`（Clear Glass，程序坞/聚焦搜索同档通透度）做玻璃底，可采样浮窗后的桌面/视频；底色浓度 `LiquidGlassMetrics.tintAlpha(forOpacity:)=(clamp(opacity,0.2,1.0)-0.2)/0.8×0.12`（0.2→黑0%，0.35→黑2.25%，1.0→黑12%），不再乘 0.55 黑、不整体衰减玻璃；不加自绘白色描边（2026-12-28 反馈后移除），仅保留黑色 30%/r12/y4 外投影；最外层不再整块 clipShape）；`none` 无背景（透明 + 8 向 `radius:0` 黑 `.shadow` 描边，宽 `max(1.2, 字号×0.06)`）；液态玻璃/毛玻璃文字加黑 0.32/r2/y1 轻阴影 |
| 旧配置 | `"kind":"solid"` → 解码为 `liquidGlass`；未知 → `blur`；旧字段照常解码、不报错、不参与渲染 |
| 预览卡 | 与浮层同一套 `fixedBox(screenWidth:)` / `SubtitleBlockView`，屏宽取 `NSScreen.main?.frame.width ?? 1470` |

2026-12-28 液态玻璃复查：旧 `.glassEffect` 在透明无边框 NSPanel 里退化成平灰块（且 55% 黑/外层 clipShape/整体 opacity 叠加）；隔离实验（独立 NSPanel + 亮色彩格/风景/白图背景）确认 `NSGlassEffectView` 能采到窗口后方画面 → 按路线 A 落地 `Sources/RTUI/LiquidGlassBackground.swift`，浮层与设置页预览共用 `SubtitleBlockView` 同源渲染；新用户默认 `opacity=0.35`、`cornerRadius=22`，旧配置值不强制改，`resetToDefault` 恢复新默认。隔离副本 30 秒 demo 对比：液态玻璃与毛玻璃 CPU 占用接近（约 29% vs 34%，无额外掉帧）。实机截图（隔离副本 `com.realtimecap.desktop.glasstest` / `glasssettingstest`）：透明浮层后的图表/风景透出并模糊、圆角 22、亮边+外投影正常，白字阴影清楚；`verify-transition` 的液态玻璃样式日志全过（像素外框检查因预期外投影超出旧块区而仅作参考，默认毛玻璃回归 49/49 通过）。

### 15.3 「验证」页 = 体验验证（`VerifyPane.swift` 重写）

- 界面：一处「开始检查」↔「停止」+ 上次检查时间；5 行依次 未测 → 检查中… → 正常/注意/异常 + 一句结果 + 需要时一句建议 + 毫秒；底部一行总评（「体验正常，可以放心用」/「有 N 项需要注意：…」/「有 N 项异常：…」）。**删掉**：勾选步骤、单独运行、运行全链路验证、复制报告、模拟 Transformer 延迟、报告文本块。
- 5 项：1 识别（测试音频 `verifyAudioPath` 按 0.1s 块匀速喂 `LocalASRBackend`；正在监听时不打扰只读最近一句；系统识别给出「配置检查通过」）→ 2 断句（按句末标点粗切，英文句号仅在后接空白/引号收尾/文末时切；<4 字为碎句给建议）→ 3 端点（`verifyEndpointSnapshot` 4 判据 + 尾静音/句末阈值/单句最长）→ 4 递进翻译（`AppModel.progressiveLatencyMs`：从这句开口 `cueStartedAt` 到第一份灰色渐进译文上屏；监听中说了还没任何译文 → 异常；未监听 → 注意）→ 5 定稿翻译（最近 3 条 `cues` 判空/占位/语言对/`LocalLLMTranslator.numberMismatch`；无历史则当场 `engine.translate(Demo.source)` 一次，auto_fallback 下先 `resetSwitch()` 结束恢复）。
- `AppModel` 新增最小状态：`@Published private(set) var progressiveLatencyMs`、`progressiveRecorded`（新句重置；占位译文首次上屏 / 缓存命中首次标灰时记录），不改原有状态机与默认值。
- 探针 `RTCAP_VERIFYPROBE=YES`：走同一 `runAll`；输出 `verifyprobe: all running=… elapsed=… summary=…` / `verifyprobe: step N 名称 状态 毫秒 detail=…` / `verifyprobe: verdict=…` / `verifyprobe: report len=… text=…` / `verifyprobe: done`；画面日志 `verify:` 前缀。实测（隔离副本，transformer 无音频）：正常 2 · 注意 3（识别/断句/递进）· 异常 0；带 `/tmp/rt_dev/en16k.wav`：识别 90 字 16.9s → 断句 2 句完整 → 定稿 311ms 译文正确。

### 15.4 本轮回归实测

| 脚本 | 结果 |
|---|---|
| `verify-settings.sh` | 32/32（断言 `bgKind` 由 `solid` 改为 `liquidGlass`；旧 fontSize/STKaiti/weight/sourceScale/lineSpacing 字段仍写入、断言不变） |
| `verify-display.sh` | 13/13 |
| `verify-lines.sh` | 9/9 |
| `verify-position.sh` | 8/8 |
| `verify-hold.sh` | 13/13 |
| `verify-model-modes.sh` | 31 PASS 全过 |
| `verify-transition.sh` | 106/106（§15 当时的老句上移版；§16 曾改回交叉淡化 91 项；2026-12-28 恢复老句上移为 49 项，见 §20） |

---

## 16. 2026-12-27 第四版：按设计截图重排设置四页 + 过渡改回「原地交叉淡化」

> **历史记录，已被 §20 取代**：2026-12-28 用户确认字幕换句恢复「老句上移」，过渡与验收口径以 §20 为准；本节的设置四页布局仍有效。

依据：用户提供的设置页设计截图（「设置页面按这个改」），与《设置精简与验证改版》§2.1 一致。动效与设置页冲突处以本节为准。

### 16.1 设置四页（按截图）

- **通用**：状态一行（`● 系统音频  ● 语音识别  ● 翻译`，右侧「打开系统设置」仅在缺权限/识别有问题时出现）；快速开关（字幕 / 语音）；语音（音色 自动（推荐）/ 语速 / 音量 / `试听` 右置）；脚注「兜底机翻（本地 / 在线）与语言包设置已移到「模型」页。」。**删除「高级」折叠**。
- **字幕**：预览 → 显示译文 / 显示原文 → **外观**（直接展开的 Section：背景类型 毛玻璃/液态玻璃/无背景、背景不透明度、模糊强度（仅毛玻璃）、圆角 + 脚注「字号、行距、字重、字体、文字颜色随屏幕与背景自动决定（不可调）。「模糊强度」仅毛玻璃可用；选无背景时文字自动加黑色描边。」）→ **停留与切换**（消失时间 自动/固定（固定时出现「停留」秒数滑块）、切换方式 直接切换/交叉淡化、过渡时长 0.08–1.00 默认 0.30s + 脚注「交叉淡化：换句时新块原地淡入、老块原地淡出，只变透明度，块不移动。」）→ **浮层位置与行为**（锚点九宫格、自动字幕宽度、最大宽度（自动宽度时置灰）、鼠标穿透、始终置于最前、覆盖菜单栏与 Dock、`位置微调 ›` 折叠行右侧摘要 `格内水平 XX% · 垂直 XX%`、`预览浮层` 按钮右置）→ **样式预设**（折叠默认收起）。**删除**：保留上一句、新句淡入时长、老句淡出时长、外观/停留/位置三个折叠（改为直接展开）。
- **模型**：`运行模式` 段（原有控件不变：运行模式分段、按模式显示的识别/翻译 Picker、延迟阈值、当前）+ 新增段 **「兜底机翻（从通用页移来）」**（翻译方式 本地/在线 + 说明；`兜底机翻语言包` 行显示 `英语(美国) → 中文(简体) · 已就绪/状态`，本地时下方保留语言包下载行，最近错误红字）+ `模型文件（本机 · 只读）` 原样。
- **验证**（`VerifyPane.swift` 视图重写，逻辑不变；**同日第五版已改为「过程验证」，见 §17**）：标题行左侧「体验验证 / 检查从听到 → 看懂，每一步是否正常」、右侧 `开始检查`（运行中 `停止`，borderedProminent）；5 行卡片（状态点 + 名称 88pt + 结果/建议 + 右侧状态字：正常绿 / 注意橙 / 异常红 / 未测灰）；卡片下 `测试音频 未选择 / 选择文件… / 清除` 行；总评（`● 体验正常，可以放心用` / `有 N 项需要注意：…` / `有 N 项异常：…`）；脚注「只看体验：识别、断句、端点、递进翻译、定稿翻译。没有勾选步骤 / 复制报告 / 模拟延迟。」。

### 16.2 过渡：改回原地交叉淡化（`SubtitleOverlay.swift` / `AppModel.swift` / `SubtitleStyle.swift`）

> **本节已被 §20 取代**：2026-12-28 恢复老句上移，`.fade` 文案为「老句上移」，`oldFadeDuration` 与 `keepPrevious` 恢复生效。

- `TransitionStyle.Mode.fade.label` = **交叉淡化**（配置 rawValue 仍 `fade`）。
- `SubtitleStageView`：老块用与当前块同一套 `frame(spec, canvas:)`（同一九宫格锚点）定位，去掉「老块贴当前块顶边 + 8pt」的上移布局。
- `SubtitleOverlayController.reconcile` 换句分支：新块 `currentAlpha=0 → 1`、`curFadeStart=now`、`curFadeDur=duration`；老块（切换前 `stage.current` 冻结快照）`outgoingAlpha=1 → 0`、`oldFadeStart=now`、`oldFadeDur=duration`（同一 `transition.duration`）；淡出结束 `clearOutgoing`。删除：老句保持 `oldHoldUntil`、`syncOldWithModel`（老块冻结不更新）、`oldFitsAbove` 上让、`keepPrevious` 分支、`oldFrameInScreen` 上移矩形（改为 `blockRectInScreen(old)`）。
- 同句更新分支只换 `stage.current`，不再顶老块、不再刷新老块文字。
- 清屏：当前块 + 正在淡出的老块一起按 `duration` 淡出（保留）。
- `runAnimProbe` 阶段改为 10 个：`firstShow / sameGrow / sameProvisional / nextSentence / rapid（0.1s×3） / clear（新句上来 0.10s 就清屏） / cut / restore / preview / done`；日志格式仍 `animprobe: f= t= kind= blocks= cur{...} old{...} oldphase= rem=`（`oldphase` 只有 `none/fade`）。
- 未动：RTCore、模型权重、UserDefaults 旧键、`hold.keepPrevious` / `transition.oldFadeDuration` 解码写回（不参与渲染）。

### 16.3 验证（2026-12-27 第四版）

| 项目 | 结果 |
|---|---|
| `./build.sh` | 通过（12.9s） |
| 设置四页截图（隔离副本 `com.realtimecap.desktop.doc5`，4 页 + 字幕页滚动） | 通用：状态一行/快速开关/语音（试听右置）/脚注已移到模型页；字幕：外观/停留与切换/浮层位置与行为 直接展开，控件只剩清单项，含交叉淡化脚注与 `位置微调 › 格内水平 50% · 垂直 50%`；模型：`运行模式` + `兜底机翻（从通用页移来）`（翻译方式 本地/在线、`兜底机翻语言包 英语(美国) → 中文(简体)`）+ 模型文件；验证：标题行右置「开始检查」、5 行卡片 + 状态列 |
| `verify-transition.sh`（重写为交叉淡化验收） | **91 PASS / 0 FAIL**（日志逐帧 50+ 项 + 截图像素逐帧约 40 项；新块 0→1 单调、老块 1→0 单调、同帧双中间帧 ≥2、两块 rect 全程不变、老块=切换前快照、淡入 0.30s / 淡出 0.30s、rapid 3 次 switch 均 ≤2 块、clear 两块同淡 0.30s、cut 无中间帧、首次/预览只淡入、圆角裁剪） |
| `verify-settings.sh` | 32/32 |
| `verify-display.sh` | 13/13 |
| `verify-lines.sh` | 9/9 |
| `verify-position.sh` | 8/8 |
| `verify-hold.sh` | 13/13（prev/cur 计数沿用；keepPrevious 不再影响浮层渲染） |
| `verify-model-modes.sh` | 31 PASS |

---

## 17. 2026-12-27 第五版：「验证」页改为「过程验证」（ProcessVerifier）

依据：《设置改版-交接文档.md》+ 预览图 ④。用户原话：「验证应该是去检查识别、断句、端点、递进翻译、定稿翻译的正确……在整个翻译过程中进行过程验证……中间翻译的时候有什么小瑕疵，经过验证之后搞翻译的结果就是最完美的状态」。**不是**问题检测页 / 验收工具。

### 17.1 新增 `Sources/RTCapApp/ProcessVerifier.swift`

- `ProcessVerdict`：`action: .ok / .fixed(String) / .deferUntilNextBlock(String) / .reject(String)`，可选 `output: String?`（修正后的文本）。
- `CorrectionRecord { id, time, stage, text }`；`ProcessVerificationLog`（@MainActor, ObservableObject）：`enabled`（UserDefaults `processVerificationEnabled`，默认 true；改时写盘 + 日志）、`checkedCount`（已校验句）、`fixedCount`（自动修正处）、`recent`（最近 10 条，新在前）；`suspendedForProbe`（旧探针实例临时挂起，不改开关不落盘）；`record(stage:text:fixed:)`、`resetForProbe()`。
- `ProcessVerifier` 五个环节（阈值集中常量：`minSentenceChars=4`、`repeatRunLimit=6`、`repeatUnitRepeats=3`、`endpointSilence=2.2`、`endpointWaitExtra=0.6`、`maxCueAge=14`、`progressiveMinLengthRatio=0.15`、`progressiveMaxLengthRatio=4.0`、`finalMinLengthRatio=0.12`、`languageCheckMinChars=8`）：
  | 环节 | 校验 | 修正 |
  |---|---|---|
  | 识别 `verifyRecognition` | 空 / 乱码（异常符号占比 >40%）/ 语言与识别语言不符 / 重复循环（同字符连续 ≥6 或短片段连续 ≥3 次） | 重复循环折叠为一份（`output` 返回修正文本，记录「重复循环「…」→ 已去掉重复尾段」）；空/乱码/语言不符 → `reject`（丢弃这段） |
  | 断句 `verifySegmentation` | 碎句（有效字数 <4 且无句末标点）；两句粘连（按标点切 ≥2 句） | 碎句 `deferUntilNextBlock`（暂不定稿，并到下一块）；粘连 `fixed(output=按 \n 拆开)` → 逐句入队 |
  | 端点 `verifyEndpoint` | 没标点刚过 2.2s 静音阈值（2.2–2.8s）→ 过早；>14s → 超长强切 | 过早：`deferUntilNextBlock` 多等 0.6s（每句只拦一次）；超长：照旧强切，只 `record(fixed:false)` 标记 |
  | 递进翻译 `verifyProgressive` | 空 / 照抄原文 / 目标语言不对 / 源文有数字草稿没有 / 长度比 <0.15 或 >4 | `reject` → 该帧不上屏（保留上一帧 / 原文占位），不写缓存；记录「渐进译文…→ 已压回、等定稿」（同句同因只记一次） |
  | 定稿翻译 `verifyFinalTranslation` | 空 / 照抄 / 目标语言不对 / 数字漏了（中文目标复用 `LocalLLMTranslator.numberMismatch`，压成「数字 3:30 漏了」）/ 疑似漏译（<12% 长度）/ 译文重复 | 返 `fixed`/`reject` 原因；真正修复在 `AppModel.processVerifiedFinal`：① 重试一次（`engine.translate`）→ ② 兜底机翻（`engine.machineFallback`，0.9s）→ ③ 取校验后最好的结果上屏 / 都不行返回原文（调用方判不可用 → 队列「原文上屏 + 降级」，绝不空白）。记录「…→ 已重译补全 / 已用兜底机翻补全 / 仍不达标取当前最好结果上屏 / 无法修正，保留原文并标「降级」」 |

### 17.2 AppModel 接入（只在现有链路输出处加调用；关掉开关 = 完全原样）

- `let processVerification = ProcessVerificationLog()`；`handle(.result)` 入口 `applyProcessRecognition`（去重/丢弃）；`enqueueSettled` 顶 `processSegGate`（碎句 defer / 粘连拆分）；`tickEndpoint` 判停前 `verifyEndpoint`（defer 一次 / 超长标记，`endpointWaitLogged/endpointLongLogged` 每句重置）；`requestTranslation`：`final` → `processVerifiedFinal`，非 final → `processProgressiveGate`（`reject` 则 `translated=""` 不上屏不缓存）；`finishTranslate` 补翻结果也过 `processVerifiedFinal(countChecked:false)`。
- 探针实例保护：除 `RTCAP_PROCPROBE` 外，带任何旧探针键（`RTCAP_ANIMPROBE / FEEDWAV / VERIFYPROBE / HOLDPROBE …` 一长串）启动时 `suspendedForProbe = true` → 旧探针断言「原流程逐字一致」不受影响。

### 17.3 设置「验证」页（`VerifyPaneView` 重写；旧 `VerifyCenter` 5 步 + `RTCAP_VERIFYPROBE` 保留只给探针）

`过程验证` 标题 + 副标题「翻译全程逐环节校验，发现小瑕疵当场修正，保证定稿是最完美的状态」+ 右上 `开启/关闭` 开关（`proc.enabled`）；统计卡 `已校验 N 句` / `自动修正 N 处`（>0 绿色）；`最近修正` 卡（阶段彩色徽标 定稿翻译蓝 / 递进翻译靛 / 断句青 / 端点橙 / 识别青 + 人话 + `HH:mm:ss`，最多 10 条；空时「还没有需要修正的地方 —— 过程验证正在后台盯着」）；脚注两行「关掉开关 = 完全按原流程直出，不做任何拦截修正。」「没有「开始检查 / 检测列表 / 复制报告」—— 验证是翻译过程的一部分，不是工具。」。**没有**开始检查 / 检测列表 / 勾选 / 复制报告 / 模拟延迟。

### 17.4 验证（第五版）

- 新增 `verify-process.sh`（独立副本 `com.realtimecap.desktop.proctest`，`RTCAP_PROCPROBE=YES`）：**25 PASS / 0 FAIL**（4 种瑕疵被修好：识别重复 8→2 字「哈哈」、2 字碎句 deferred、递进语言不对 gateBlocked=1、定稿数字 3:30 漏了→重译补全/兜底机翻补全/降级 toSource=1；关掉开关 recogSame=1 segDeferred=0 progBlocked=0 finalSame=1 fixed=0 checked=0；统计 checked=2 fixed=4 recent=4）。
- 过程验证页截图（隔离副本，`RTCAP_PROCPROBE + OPENSETTINGS`）：显示 已校验 2 句 / 自动修正 4 处（绿）/ 最近修正 4 条（定稿翻译 数字 3:30 漏了 → 已重译补全 · 递进翻译 渐进译文语言不对（目标是中文，结果不是中文）→ 已压回、等定稿 · 断句 2 字碎句「好的」→ 已并到下一句 · 识别 重复循环「哈哈哈哈哈哈…」→ 已去掉重复尾段）+ 两行脚注。
- 回归：`verify-settings` 32/32、`verify-display` 13/13、`verify-lines` 9/9、`verify-position` 8/8、`verify-hold` 13/13、`verify-model-modes` 31 PASS、`verify-transition` 91/91（旧探针在过程验证挂起下逐字一致）。
- 文档：`docs/program.md`、`docs/spec.html`、`docs/change-checklist.md`、`实时翻译方案.md` 同步。


---

## 18. 过程验证第二层：Transformer 复核（2026-12-28，版本 0.1.1）

依据《过程验证-Transformer复核方案.md》（v2，已确认口径）。第一层规则（§17 `ProcessVerifier`）定稿后「有疑点」的译文，复用当前翻译侧的同一个本机 Transformer 模型（`LocalLLMTranslator` / 同一个 llama-server）在翻译空闲空档旁路异步复核：没问题只回 `OK`；有修改回一条完整修正译文，经规则二次校验通过才原位换字；任何失败都只记日志、屏幕原样不动。

### 18.1 新增 `Sources/RTCapApp/ProcessReviewer.swift`

- `@MainActor final class ProcessReviewer`：`Request { source, translation, sentenceID, revision, ruleFlagged, index }`、`ParsedReply { passed / correction(String) / unusable(String) }`。
- 阈值（`static let`，方案 §14 默认口径）：`longSourceChars=32`、`longSourceWords=12`、`sampleEvery=5`、`idleWaitLimit=0.5`、`idlePollInterval=0.05`、`timeoutSmall=1.5`、`timeoutBig=3.0`、`adoptMinRatio=0.5`、`adoptMaxRatio=2.0`。
- 触发规则 `shouldReview(source:translation:ruleFlagged:index:)`：空 / 原文占位不送；规则曾不通过/被修过 → 送；原文或译文含数字 → 送；长句（字符 ≥32 或词 ≥12）→ 送；首词之后有专名（`[A-Z][a-z]{2,}`，`I'm` 不算）→ 送；`index % 5 == 0`（index 从 1 起）抽样送。
- 回复解析 `parseReply(raw)`：`LocalLLMTranslator.clean` 后字母归一化 == `ok` → `passed`；≤6 字符且以 `ok` 开头 → `passed`；空 → `unusable("空回复")`；`looksLikeExplanation`（没有问题 / 无需修改 / 建议改为 / 译文：/ 原文：/ 漏译了 / 翻译正确… 或 OK 开头长句）→ `unusable("像解释不像译文")`；否则 `correction(text)`。
- 二次校验 `validateCorrection`：非空、≠原译文、非解释、长度比 0.5–2.0、`ProcessVerifier.verifyFinalTranslation == .ok`。
- 调度：`consider` → `start`（新句顶掉在途旧复核）→ 等翻译空闲（50ms 轮询，累计 ≥0.5s → `onGiveUp("翻译正忙，空档不足 → 跳过这次复核")`）→ `runWithTimeout`（0.8B 1.5s / 4B 3.0s，跟随 `mtTransformerModel`）→ `handle`（pass / adopt / reject / giveup）；令牌校验 `Task.isCancelled + activeID + canRun()`，不符即丢弃。
- 依赖闭包（`AppModel.installProcessReviewerWiring` 注入）：`canRun / isTranslatorBusy / modelIsSmall / currentTargetLocale / invoke / onPass / onAdopt / onReject / onGiveUp`；`cancelActive(reason:)` 写日志 `procverify: Transformer 复核 · 取消在途复核（原因）`；`resetStateForProbe()`。
- 文件末尾 `extension AppModel { runReviewProbe() }`：`RTCAP_REVIEWPROBE=YES` 8 步探针。

### 18.2 `LocalLLMTranslator` 复核接口（不改翻译/缓存/单飞/闸门语义）

- `ReviewError { simMode / notReady(String) / empty }`；`reviewSystemPrompt(target:)`（「你是实时字幕翻译的质检员…没有问题只回复：OK。有问题只回复修正后的完整<目标语言>译文…」）、`reviewUserMessage(source:translation:)`（`原文：…\n译文：…`）。
- `review(source:translation:) async throws -> (raw, ms)`：模拟延迟（`RTCAP_SIM_TRANSFORMER_MS > 0`）抛 `simMode`；`/health` 1s 单次探活失败抛 `notReady`（**不调 ensureServer，绝不为复核拉起 llama-server**）；`call(temperature: 0.0, maxTokens: min(256, max(96, 译文长×2+48)))`；**不走** `cacheLookup/cacheStore`、`flights` 单飞、`gate` 并发闸门，不计 `transformerLatencyMs / lastRoute / mtSwitch`。
- 翻译优先信号：`runOnce` 真实分支在 `bumpBusy(1)` 前 `fireTranslationStart()`（`onTranslationStart` 钩子 → AppModel `cancelActive("翻译请求开始")`）；`translationBusy`（runOnce 真实分支 +1/-1）供 `isTranslatorBusy` 查询。`configure` / `selectTranslateModel` 重建 `llm` 时重挂钩子。
- `call(...)` 新增可选参数 `temperature: Double = 0.2, maxTokens: Int = 96`（旧调用不变）。

### 18.3 `AppModel` 接入

- `TranslationEngine`：`isTranslating`（= `llm.translationBusy`）、`transformerRouteActive`（fallbackOnly→false；transformer→true；autoFallback→`mtSwitch.phase != .fallback`）、`probeForceTransformerInactive`（探针）、`setTranslationStartHook(_:)`、`reviewTranslation(source:translation:)`。
- `AppModel`：`processReviewer`、`reviewScheduledKeys`（"句号#版本" 去重，>256 清空，无句号不去重）、`reviewIndexCounter`；`installProcessReviewerWiring()`（init 里调用）；`reviewAllowedNow` = 总开关 && 二级开关 && `simulatedLatencyMs <= 0` && `engine.transformerRouteActive`；`scheduleTranslationReview(...)`；`adoptReviewedTranslation(...)`（当前句 / 上一句原位换字 + `cues` 同 sentenceID + `SubtitleLog.updateCueTarget`；不动 hold / 淡入淡出 / 计时）。
- 挂点：`requestTranslation(final:)` 定稿分支 `processVerifiedFinal` 之后、`completePending` 之前（译文可用时）；`finishTranslate` 补翻成功处 `backfillHistory` 之前；`processVerifiedFinal` 返回值加 `flagged: Bool`（第一层规则曾不通过 / 被修过 → 送复核的依据；旧 `.text / .elapsed` 访问不变）。
- 回调：`onPass` → `countReviewed` + 日志 `通过 #id（Nms）`；`onAdopt` → `countReviewed + countAdopted` + 记录 `[Transformer 复核] 定稿译文经复核已修正（a→b 字）→ 已原位换字` + 日志 `已采纳修正 #id（a→b 字，Nms）`（该句不在屏幕 / 历史时日志加说明）；`onReject` → `countReviewed` + 记录 `复核给出的修改未通过校验（原因）→ 已忽略，不改屏` + 日志 `修正未采纳 #id（原因）`；`onGiveUp` → 只日志 `跳过（原因）`，不进统计 / 最近修正。
- 探针豁免：`RTCAP_REVIEWPROBE` 与 `RTCAP_PROCPROBE` 一样不挂起过程验证；新增 `RTCAP_REVIEWLIVE` 仅用于实机复核冒烟（`RTCAP_AUTOSTART + RTCAP_FEEDWAV + 过程验证/复核都开`），不设该键时行为与改造前逐字一致。`init` 里 `RTCAP_REVIEWPROBE` 分发 `runReviewProbe()`；探针辅助 `reviewProbeSetCurrent/Clear/AppendCue/CueTarget/ResetIndex`。

### 18.4 `ProcessVerificationLog` 与设置「验证」页

- 新增键 `processReviewEnabled`（默认 true → `reviewEnabled`，改时写盘 + 日志 `procverify: Transformer 复核开关 → 开/关`）；`isReviewActive = enabled && reviewEnabled && !suspendedForProbe`；`reviewedCount`（`countReviewed()`）、`adoptedCount`（`countAdopted()`）；`resetForProbe()` 一并清零。
- `VerifyPaneView`：总开关下方新增「Transformer 复核」二级开关卡片（说明「复用当前 Transformer 翻译模型，翻译空闲时对疑点句旁路复核；有修正且通过校验才原位换字」；总开关关时卡片淡化 0.45 仍可预置）；统计卡在 已校验 / 自动修正 下加 `复核 N 句` / `采纳 N 处`（>0 绿）；阶段徽标加 `Transformer 复核`（紫 `.purple`）；脚注加一行「复核 / 采纳 = 复用当前 Transformer 翻译模型对疑点句做旁路复核（只在翻译空闲时发，不影响翻译延迟）。」

### 18.5 验证（0.1.1）

- 新增 `verify-review.sh`（独立副本 `com.realtimecap.desktop.reviewtest`，`RTCAP_REVIEWPROBE=YES`，预置 en-US→zh-Hans / 过程验证开 / 复核开 / `runMode=transformer`）：**14 PASS / 0 FAIL**（探针 8 步：`rules plain=0 sample5=1 flagged=1 digit=1 long=1 proper=1 contraction=0`；`parse ok=pass ok2=pass corr=corr(…) empty=unusable(空回复) explanation=unusable(像解释不像译文)`；桩回 OK `reviewed=1 adopted=0 recent=0`；桩回合法修正 `screen=1 history=1 adopted=1 recent=定稿译文经复核已修正（9→15 字）→ 已原位换字`；桩回法语非法修正 `targetUnchanged=1 adopted=0 recent=未通过校验（译文语言不对…）→ 已忽略，不改屏`；翻译忙 `skipped=1 calls=0 reviewedUnchanged=1`；慢复核被新句取消 `staleNotApplied=1 reviewedDelta=0 adoptedDelta=0`；四道门禁 `disabledCalls=0 subOffCalls=0 fallbackCalls=0 simCalls=0`；真模型冒烟 0.8B：好译文 `live good=pass`、漏 3:30 译文 `live bad=corr/reject`（与原译文相同 → 忽略，不改屏）；收尾 `done`；二级开关恢复为开）。
- 实机隔离副本（`com.realtimecap.desktop.reviewlive`，`-runMode transformer -RTCAP_AUTOSTART YES -RTCAP_FEEDWAV en_test.wav -RTCAP_REVIEWLIVE YES`）：日志 `lat: #1 13ms / #2 14ms / #3 16ms` 未见拉高，`procverify: Transformer 复核 · 通过 #2（100ms）`、`修正未采纳 #3（与原译文相同）`、`取消在途复核（翻译请求开始）`、`通过 #4（131ms）`；无 `fallback:` 异常。
- 回归：`verify-process` 25/25、`verify-settings` 32/32、`verify-display` 13/13、`verify-lines` 9/9、`verify-position` 8/8、`verify-hold` 13/13、`verify-model-modes` 31/31、`verify-transition` 91/91。
- 验证页截图（隔离副本，`RTCAP_REVIEWPROBE + OPENSETTINGS`）：总开关下出现「Transformer 复核」卡片、统计 `已校验 0 句 / 自动修正 1 处 / 复核 2 句 / 采纳 0 处`、紫色徽标「Transformer 复核」一条「复核给出的修改未通过校验（与原译文相同）→ 已忽略，不改屏」、脚注三行。
- 测试基建小修（不影响产品行为）：`verify-hold.sh` 日志小时正则改为 `\d+`（跨零点单数字小时 `[0:12:34]` 之前匹配不到）；`verify-transition.sh` 动效探针 clear 阶段改为等当前块淡入到 ≥0.15 再清屏（`overlay.probeCurrentAlpha`，替代固定 sleep 100ms，机器负载高时 reconcile 迟到的竞态）；像素「老块淡出持续 ≥0.15s」在只有 1 个中间采样帧时用「前帧→后帧」括号时长（≥0.15s）佐证（采样抖动兜底，仍需至少 1 个中间帧）。
- 版本：`Resources/Info.plist` `CFBundleShortVersionString 0.1.1` / `CFBundleVersion 2`。

---

## 19. 2026-12-28 解耦与模块化改造（版本 0.1.1 之后，当前结构）

按交接包 `文档/07-解耦与模块化/项目解耦-模块化改造方案.md` 完成阶段 0–5，`AppModel.swift` 从 5,131 行降为 142 行门面，全仓拆为 11 个 SwiftPM target（`RTCore` / `RTModel` / `RTASR` / `RTTranslation` / `RTStyle` / `RTVerify` / `RTPipeline` / `RTUI` / `RTProbes` / `RTCapApp` / `rtcap`）。

- **阶段 0–5 报告**：`docs/archive/工程历史记录.md` 第 05～10 条（原 `refactor-phase0-baseline.md` ～ `refactor-phase5-report.md`，基线、纯搬运、去反向依赖、拆流水线对象、拆 target、补单测）。
- **RTPipeline 对象**（13 个）：`SettingsStore`、`EndpointSplitter`、`CueRecorder`（+`CueText`）、`SentenceQueue`、`TranslationDispatcher`、`SubtitleStage`、`SpeechController`、`SessionController`、`ModelAssetService`（+`ModelManager`/`OfflineModels`/`LocalModelFiles`）、`ProcessGateAdapter`、`PipelineCoordinator`、`SubtitleLog`、`RuntimeClock`。
- **端口协议**：`ASRBackend`（RTASR）、`OverlayRendering` + `OverlayContent`（RTStyle / RTModel）、`VerifySnapshotProviding` + `VerifySnapshot`（RTModel）、`Clock`（RTModel）、`AppFacade`（RTUI）、`ProbeHost`（RTProbes）；视图只认 `AppFacade`，探针只认 `ProbeHost`。
- **门禁**：`Package.swift` 的 target 依赖 + `scripts/check-imports.sh`（`preflight.sh` 开头自动跑）；`Tests/RealtimeCapTests` 43 个 XCTest 单测（`swift test`，约 6 秒）。
- **低耦合硬规则（长期生效，任何后续改动必须遵守）**：`docs/architecture-rules.md`（11 target 依赖允许表、9 条红线、反模式、改代码固定流程、红色自查命令）。交接包副本：`文档/07-解耦与模块化/低耦合模块化开发规范.md`。
- **行为不变**：未改算法、阈值、UserDefaults 键名、日志前缀、视觉交互；18 个 `verify-*.sh` 回归与阶段 3 基线一致（见各阶段报告验收表）。


---

## 20. 2026-12-28 字幕换句恢复「老句上移」（在 §19 解耦结构上）

用户核查换句效果时指出老块应在下一句出现时上移、而不是原地变化；确认修复后按「老句上移、读够再慢慢消失」恢复实现。

### 20.1 行为

- 新句在主位置 0→1 淡入（`transition.duration` 默认 0.30 s，ease-in-out，60Hz tick）。
- 老句冻结快照一帧移到新句正上方：底边贴新句顶边 + 8pt，水平按同一锚点对齐；上移时直接补到 `alpha=1`，不滑不动尺寸。
- 老句保持清晰直到「`holdSeconds(target:source:)` 读完所需时间 − 已完整显示多久」满足（已够则上移后立即淡出），再按 `transition.oldFadeDuration` 淡出（默认 0.8 s，夹 0.3–2.0 s）并移除；日志/探针记录 `old-shift`、`old-hold`、`old-fade`、`old-update`、`old-remove`。
- 老句补翻/复核回填：`previousTarget/Source` 变化 → 老块原地换字，并从改字那一刻起重新补足可读时间；`previousProvisional` 变化只改色不重置计时。
- 同句当前块变高：老块跟着上让保持 8pt 间距；顶部放不下时 `old-remove reason=nofit` 提前移除。
- 快速连换始终最多两块；清屏/停留到期：当前块与老块一起按 `duration` 淡出；`cut` 一帧换块无老块；首次显示/预览只淡入；同句更新仍原地换字无过渡。
- `hold.keepPrevious=false` 时换句不保留老块（探测阶段 `keepPrevOff` 验证）；设置页依 §16 精简布局不新增开关/滑块，字段仍可从配置读写。

### 20.2 改动文件

- `Sources/RTModel/Ports.swift`：`OverlayContent` 增加 `previousTarget / previousSource / previousProvisional`（带默认值兼容旧构造）。
- `Sources/RTPipeline/SubtitleStage.swift`：`pushOverlayContent()` 下发上一句文字/临时态；`previousTargetIsProvisional.didSet` 推送。
- `Sources/RTUI/SubtitleOverlay.swift`：恢复 `oldBlockFrame / oldFrameInScreen` 老块上移布局、`hold/fade` 状态机、补翻 `syncOldWithContent`、上让/`nofit`、清屏两块同淡、命中区与逐帧日志同步老块矩形。
- `Sources/RTStyle/SubtitleStyle.swift`：`.fade` label 改「老句上移」；`duration` 注释为新句淡入；`oldFadeDuration` 恢复生效（默认 0.8，夹 0.3–2.0）。
- `Sources/RTUI/Views/SettingsSubtitlesPane.swift`：过渡脚注改为「老句上移：换句时新句原地淡入，老句一帧移到新句上方保持清晰，读完所需时间后再淡出。」
- `Sources/RTPipeline/PipelineCoordinator.swift`：`pushCurrentUp` 注释同步。
- `Sources/RTProbes/OverlayProbes.swift`：`runAnimProbe` 扩为 15 阶段（`firstShow / sameGrow / sameProvisional / nextSentence / sameGrowOld / oldUpdate / nextRead / rapid / clear / cut / restore / keepPrevOff / topNoSpace / preview / done`），含旧配置兼容 `oldconf missing=0.80 clamped=2.00 label=老句上移`。
- `verify-transition.sh`：按老句上移重写，独立副本 `com.realtimecap.desktop.animtest`、`RTCAP_STYLE_PATH`/`RTCAP_LOG_PATH` 隔离、3 路 `screencapture` 抓帧；断言日志逐帧状态 + 截图像素（老块 hold 区域有墨迹、移除后无墨迹、间隙无墨迹）。

### 20.3 验收

- `swift test`：43 tests / 0 failures；`scripts/check-imports.sh`：72 个 Swift 文件 PASS；`./build.sh`：成功。
- `verify-transition.sh`：**49 PASS / 0 FAIL**（日志逐帧 + 截图像素，独立副本，用户配置未动；产物保留 `/tmp/rtcap-tr.1TnSyG`）。
- 回归：`verify-lines` 9/9、`verify-hold` 13/13、`verify-dup` 5/5、`verify-position` 8/8、`verify-logfile` 8/8；`verify-queue` 5/1 为阶段 3/4 报告记录的旧夹具语义红（`甲译/乙译` 2 字假译文被 `looksTruncated` 截断保护压回原文，本次未改）。
- 已安装：`/Applications/实时翻译.app` 更新为本次构建（`CFBundleShortVersionString 0.1.1` / `CFBundleVersion 2`，二进制 2026-12-28 13:25:22，`codesign --verify --deep --strict` 通过）。

---

## 21. 2026-12-28 采集来源与会议模式（v2，按 `文档/08-采集来源与会议模式/采集来源与会议模式-方案.md`）

### 21.1 行为（默认配置保持老行为）

- 主窗口语言条下新增「采集」栏：`电脑内部` / `外部` 独立胶囊开关；都关时「开始」置灰并提示「先打开「电脑内部」或「外部」」，会议模式开关置灰但保留原值；运行中四个采集控件锁定，点「暂停」解锁。
- 双源同时开时出现「双源识别方式」下拉：`合并成一路`（默认，混音后走一套识别）与 `分开识别并标来源`（两条独立识别车道，字幕/历史/浮层每句带「电脑」「现场」标签，主窗口舞台分两栏显示）。
- 外部采集开启时采集栏右侧轻提示「外部采集会收到扬声器里的声音，建议戴耳机」。
- 暂停 / 继续：工具栏与「会话」菜单提供暂停/继续（⌘⇧P，暂停期间采集控件可改、语言条仍禁用）；暂停时当前句定稿并保留屏幕内容、停采集源但保留识别后端；继续按新设置重建采集源；都关时继续禁用并保持暂停；暂停时运行日志与会议记录记录 `# HH:mm:ss 暂停 / 修改 / 继续` 标记。
- 会议模式：每次「开始 → 停止」在 `~/Documents/实时翻译/会议/<yyyy-MM-dd_HH-mm-ss>/`（重名加 `-2`）生成 `录音.wav`（16 kHz / mono / 16-bit PCM，44 字节头，每满 1 秒回填头，暂停期间不写、继续追加同一文件）与 `会议记录.txt`（合并/单源 3 列 `时间⇥原文⇥译文`；分开模式 4 列加来源「电脑/现场」；`# HH:mm:ss` 开始/暂停/修改/继续/停止统计；写失败只报 `errorText` 不打断字幕；停止后显示保存路径与「在访达中显示」）。
- 抗干扰四层（`echoGuardOn` 默认开）：L1 麦克风 `setVoiceProcessingEnabled(true)`（失败记降级日志/设置页提示）；L2 `EchoGuard` 参考相关（ρ≥0.6）+ 能量门控 + 300 ms hangover；L3 分开模式现场句对电脑车道 ±3 s 文本去重（日志 `echo: 丢弃现场重复句 …`）；L4 朗读窗口压低麦克风并在结束后 300 ms 恢复。
- 新增 5 个设置键（默认：`captureSystemOn=true`、`captureMicOn=false`、`meetingModeOn=false`、`dualCaptureMode="mix"`、`echoGuardOn=true`），旧配置兼容；监听中设置层拒绝修改（`captureLocked`），暂停解锁。

### 21.2 新增 / 改动文件

- 新增：`RTModel/CaptureTypes.swift`（`CaptureSourceTag` / `DualCaptureMode` / `CaptureStatusSnapshot` / `LaneCaption`）、`RTCore/PCM16k.swift`、`RTCore/MicrophoneCapture.swift`、`RTCore/EchoGuard.swift`、`RTCore/CaptureMixer.swift`、`RTPipeline/MeetingRecorder.swift`、`RTPipeline/MeetingRecordWriter.swift`、`RTPipeline/CaptureSession.swift`、`RTPipeline/RecognitionLane.swift`、`RTProbes/CaptureProbe.swift`。
- 改动：`RTModel/Cue.swift`（`origin`）、`RTModel/PendingSentence.swift`、`RTModel/Ports.swift`（`OverlayContent` 来源）、`RTCore/SpeechOutput.swift`（`TTSActivityLight`）、`RTPipeline/SettingsStore.swift`、`RTPipeline/SubtitleLog.swift`、`RTPipeline/SessionController.swift`、`RTPipeline/PipelineCoordinator.swift`、`RTPipeline/SubtitleStage.swift`、`RTUI/SubtitleOverlay.swift`、`RTUI/AppFacade.swift`、`RTUI/Views/MainWindow.swift`、`RTUI/Views/SettingsGeneralPane.swift`、`RTCapApp/AppModel+PipelineForwarding.swift`、`RTCapApp/AppDelegate.swift`、`RTCapApp/RealtimeCapApp.swift`、`Resources/Info.plist`（麦克风用途文案）。
- 探针：`ProbeRegistry` 注册 `RTCAP_CAPTUREPROBE` / `RTCAP_MEETINGPROBE` / `RTCAP_PAUSEPROBE` / `RTCAP_ECHOPROBE`；旧探针及新探针启动时自动挂起过程验证。
- 验收脚本（隔离副本 + 独立 bundle id + 隔离 log / 会议目录，`open -g -n` 后台不抢前台）：`verify-capture.sh`、`verify-meeting.sh`、`verify-pause.sh`、`verify-echo.sh`。
- 单测：`Tests/RealtimeCapTests/CaptureAndMeetingTests.swift`（设置默认/兼容/锁定、混音单路/限幅/漂移、回声门 E1–E4、录音格式/重名/暂停追加/头回填、会议记录 3 列/4 列/标记顺序/停止/写失败钩子）。

### 21.3 验收

- `swift test`：**48 tests / 0 failures**（原 43 + 新增 5）。
- `scripts/check-imports.sh`：PASS（82 个 Swift 文件）。
- 新增脚本：`verify-capture` 20 PASS / 0 FAIL（含默认值兼容、混音、双关不启动、分开双车道各出句/来源标签/舞台双栏/L3 去重）；`verify-meeting` 18 PASS / 0 FAIL；`verify-pause` 7 PASS / 0 FAIL；`verify-echo` 7 PASS / 0 FAIL。
- 全量回归（最终构建）：`./preflight.sh --full` 20 个脚本中 **19 PASS / 1 FAIL**；唯一失败 `verify-queue` 为 5 PASS / 1 FAIL 的既有阶段 3/4 旧夹具语义红（与 §20.3 相同，非本轮回归）。其余：capture 20、display 13、dup 5、echo 7、hold 13、latency 4、lines 9、logfile 8、meeting 18、model-modes 31、models 11、pause 7、position 8、process 25、repeat 5、review 14、settings 32、switches 19、transition 49 全过。
- 验收脚本小修（不改产品行为）：`verify-models.sh` 改为在「自动兜底 + 兜底识别=系统 SpeechTranscriber」前置下找开关（该开关只在系统兜底时出现）、适配 macOS 27 SwiftUI Toggle 的「AXStaticText 标签 + 空标签 AXCheckBox」无障碍结构，并把文案改为「自动安装系统语音资产」「下载系统语音资产」；`verify-switches.sh` 浮层窗口判定去掉「高度 < 700」旧上界（浮层现在是整屏透明固定画布，1470×956 屏可见高度 833，旧上界会误报没有浮层）。
- 版本与安装：`Resources/Info.plist` → `CFBundleShortVersionString 0.1.1` / `CFBundleVersion 3`；`/Applications/实时翻译.app` 更新为本次构建（二进制 2026-12-28 14:17:13，`codesign --verify --deep --strict` 通过，`open -g` 启动后进程存活；旧 build 2 备份于 `/tmp/rtcap-backup-20261228-141713.app`）。
- **仍需真机手测（自动探针不依赖 TCC / 真实声卡 / 外放环境）**：真实系统音频 + 麦克风权限弹窗与拒绝提示、外放回声与 E5–E7 真人场景、朗读外放不自激、系统识别（SpeechTranscriber）在分开模式双实例、真实会议录音 `afinfo`/QuickTime 可播、退出 App 中途保留录音记录、暂停期间修改会议模式关→开/开→关的实机流程。


---

## 22. 2026-12-28 设置「验证」页去记录（按 `文档/06-过程验证与全链路验证/过程验证-查证报告与设置页去记录方案.md` §3）

- 页面只保留：标题「过程验证」+ 副标题 + 总开关；「Transformer 复核」二级开关卡片（总开关关闭时仍淡化 0.45）；底部 3 行说明。
- 删除：统计卡（已校验 / 自动修正 / 复核 / 采纳）、「最近修正」标题与列表卡（含空状态文案），以及 `statRow / recentRow / badgeColor / timeFormatter`；第 2 行脚注改为「「Transformer 复核」= 复用当前 Transformer 翻译模型对疑点句做旁路复核（只在翻译空闲时发，不影响翻译延迟）。」
- 不改：过程验证规则/复核/统计模型、`ProcessVerificationLog` 字段、`procverify` 日志、探针与设置键默认值；`verify-process.sh` / `verify-review.sh` 断言不受影响。
- 验收：`swift test` 48/48；`check-imports.sh` 82 个 Swift 文件 PASS；`verify-process.sh`、`verify-review.sh`、`verify-settings.sh` 全过；隔离副本 `RTCAP_OPENSETTINGS + settingsPane=verify` 截图确认页面只剩两个开关与 3 行说明，无障碍树无「已校验 / 自动修正 / 复核 / 采纳 / 最近修正」文字。
- 版本与安装：`Resources/Info.plist` → `CFBundleShortVersionString 0.1.1` / `CFBundleVersion 4`；`/Applications/实时翻译.app` 更新为本次构建（二进制 2026-12-28 14:20:21，`codesign --verify --deep --strict` 通过，`open -g` 启动进程存活；旧 build 3 备份 `/tmp/rtcap-backup-20261228-142021.app`）。
- 方案 §4 的 F1–F7（复核空转、假重试、计数口径、拆句上限、端点验证、降级标记、复核描述）按方案边界**未改动**，待用户拍板。


---

## 23. 2026-12-28 全项目文档要求核对与缺口修复

按“所有本地文档要求逐项核对、冲突按最新编辑优先”复查后，补齐了 5 个实际缺口（不改既有算法/阈值/键名/探针格式）：

1. **分开识别补回定稿翻译 + 过程验证 + Transformer 复核**：此前双车道只做递进预览，定稿不验证/不复核、占位句可能无补翻。现 `RecognitionLane` 的递进翻译走 `processProgressiveGate`，定稿统一交给 `TranslationDispatcher.finalizeLaneSentence`（在线原样返回→端侧兜底→`processVerifiedFinal`→`scheduleTranslationReview`），结果按 logRow 原位更新历史与会议记录。
2. **暂停继续的识别装配失败不再静默继续**：`syncRecognitionMode` / `ensureMainBackend` 改为返回 Bool；分开车道准备或切回单路识别失败时保持暂停并显示错误，不带空识别恢复采集。
3. **双车道切换后端失败回收**：`switchLaneBackends` 第二个后端创建失败时回收已创建的电脑侧后端，避免进程泄漏。
4. **会议与暂停边界修正**：`CaptureSession` 启动失败/继续失败时清理本次新建的空会议目录（只清理本次新建）；`resume` 改为权限检查、起源成功后才写 `# 继续` 标记，权限被拒保持暂停不产生假标记；非会议模式启动清空上次会议保存位置，避免状态栏误显示旧会议；暂停/继续日志对齐方案 §7.4。
5. **红线与文档/许可证同步**：`AppDelegate` 两处 `TranslationEngine.writeLog` 改 `Log.write`；许可证按长期偏好改为 MITNC-1.0（LicenseRef-MITNC-1.0，署名 NONe1010-baaw）；同步 README、architecture-rules、交接包 README 中的文件/单测/脚本统计与文档索引。

明确保留未改：设置 › 验证页（按最新去记录方案，仅两开关 + 3 行说明）；字幕换句「老句上移」；`verify-loop` / `verify-near` 停用脚本；查证报告 §4 F1–F7 等待用户拍板；`SubtitleStyle` 内部标签开关未单独暴露（分开模式默认显示来源标签，设置精简后无入口，不影响现有 UI 口径）。

### 23.1 验收与安装

- `swift test`：48 tests / 0 failures；`scripts/check-imports.sh`：82 个 Swift 文件 PASS。
- `./preflight.sh --full`：20 个门禁脚本 19 PASS / 1 FAIL；唯一失败为既有 `verify-queue` 5 PASS / 1 FAIL 旧夹具语义红（2 字假译文被截断保护压回原文，非本轮回归）；capture 20、display 13、dup 5、echo 7、hold 13、latency 4、lines 9、logfile 8、meeting 18、model-modes 31、models 11、pause 7、position 8、process 25、repeat 5、review 14、settings 32、switches 19、transition 49 全过。
- 版本与安装：`Resources/Info.plist` → `0.1.1` / `CFBundleVersion 5`；`./build.sh` 成功；旧 build 4 备份 `/tmp/rtcap-backup-20261228-143939.app`；`/Applications/实时翻译.app` 更新为本次构建（二进制 2026-12-28 14:34:58，`codesign --verify --deep --strict` 通过，`open -g` 启动进程存活 PID 18807）。
- 完整核对报告：交接包 `文档/项目文档要求核对报告.md`。


## 24. 2026-12-28 0.1.2：预览浮层无响应修复 + 液态玻璃通透度

- **问题**：设置窗口打开并聚焦时，`SubtitleOverlayController.lowerBelowSettings()` 把浮层降到 `.normal` 并排到主窗口下面，而且原本监听的是主窗口 key 变化不是独立设置窗口；点「预览浮层 / 预览字幕样式」后 `show()` 立刻被压低，用户看起来就是「点了没反应」。
- **修复**：`OverlayRendering` 新增 `setPreviewing(_:)`；`SubtitleStage.previewOverlay` 发起预览时先 `setPreviewing(true)` 强制浮层压过设置窗口，预览结束/被新预览取代时 `setPreviewing(false)` 再按设置窗口状态恢复让位；新增 `previewGeneration` 防止重复点预览被旧定时提前清掉。`SubtitleOverlayController` 改为监听独立「设置」窗口的 key/resign/close：设置聚焦时让位到设置窗口下方，失焦或关闭立即恢复置顶；显式预览期间始终置顶。
- **单测**：`SubtitleStageTests` 新增 2 例（预览发 `setPreviewing(true→false)`、重复预览按最后一次计时）；`swift test` 72/72 通过；`preflight.sh --full` 20/20 通过。
- **液态玻璃**：`NSGlassEffectView` 使用 `.clear` 通透样式，移除自绘白色亮边，tint 公式 `(clamp(opacity,0.2,1)-0.2)/0.8×0.12`（默认 0.35→2.25%，0.2→0%）。
- **版本/安装**：`0.1.2` / build 12；已安装 `/Applications/实时翻译.app`（codesign 通过，进程存活），旧 0.1.1 build 11 备份 `/tmp/rtcap-backup-20261228-182639.app`。


## 25. 2026-12-28 0.1.2 build 14：静音时历史记录涌入字幕彻底修复

按《静音时历史记录涌入字幕-查证与修复方案》完成 P0-1/P0-2/P0-3/P1（详细改动见该文档第五节）：

- Python 断句器改为 `committed_prefix` 已切历史前缀，累计文本缩短/改写只忽略不归零重放，仅 lcp==0 真流重开才 reset；候选/段 >300 字或 >4 句直接丢弃；EOF `flush` 同样受保护。
- ASR 桥新增 `SilenceGate`（-45 dBFS、0.8s 暂停喂块、0.4s 预卷、2.5s 重置 Qwen3 流、前置静音不喂模型）。
- App 侧 `ProcessGateAdapter.historyReplayVerdict`（最近 200 条/10 分钟/本会话，≥2 句命中或重叠≥60%）+ `filterOversizedFinal`（>200 字/>4 句拆句过历史去重、最多留 6 句新句）+ `processSegGate` 超长分支历史过滤/`.drop` + `SentenceQueue` 最近 100 条/5 分钟句级去重；`handleMain`/`handleLaneResult` 写入屏幕前拦截回放；`Cue.spokenAt` 记录会话时间。
- 测试：Swift 79/79、Python 12/12、`preflight.sh --full` 20/20；真实 Qwen3-ASR 0.6B 桥 20s 纯静音无输出，静音后说话正常。
- 安装：`0.1.2` build 14 已装 `/Applications/实时翻译.app`；旧 build 13 备份 `/tmp/rtcap-backup-20261228-193235.app`。


## 26. 2026-12-28 0.1.2 build 15：静音修复后运行异常修复

按《静音修复后运行异常-排查与修复方案》修复：

- **外部采集 0 句**：`asr_bridge.py` 的固定 -45 dBFS 门控改为 `AdaptiveVoiceDetector`（8s 滑窗 20% 底噪 / 95% 峰值，相对底噪 +4 dB，绝对兜底 -65 dBFS，连续说话不自门控，恢复时只喂回非静音预卷块，pre-roll 1.0s）；`MicrophoneCapture` 监听 AVAudioEngine 配置变更重建引擎（3 次/10s 预算 + 启动后 0.6s 自检重试），多通道 voiceProcessing 输入显式取主通道→单声道；`LocalASR` 透传桥 `log` 并支持 `RTCAP_ASRDEBUG=YES`（`--debug-levels`）。
- **历史回放/去重误杀**：单句短句永不判回放；3 句短对白仅全命中/重叠≥85% 才丢；≥4 句或 ≥120 字长段按命中句数≥60% 判并逐句过滤保留新句；partial 不再查回放；`enqueueSettled` 仅 `historyFiltered:true` 时做 100 条/5 分钟去重，普通入队恢复最近 3 条+12 秒。
- 验收：Swift 84/84，Python 17/17，`preflight.sh --full` 20/20；真实桥 -52 dBFS 小音量语音识别正常、纯静音无输出；0.1.2 build 15 已装 `/Applications/实时翻译.app`（旧 build 14 备份 `/tmp/rtcap-backup-20261228-195959.app`）。


## 27. 2026-12-28 0.1.2 build 16：外部采集 + 断句卡死 + 历史标记禁回合并修复

按《外部采集+断句卡死+历史标记禁回-合并修复方案》逐条落实：

- **A 外部采集**：`MicrophoneCapture` 改为单引擎 + 配置变更 250ms 去抖同引擎校正 + VP 失败自动降级普通引擎 + 预分配 `MicrophoneRingBuffer` 与专用 `processQueue`（tap 只拷贝）+ stop 同步 drain；`SystemAudioTap` 新增预分配 `SystemAudioRingBuffer` 与串行处理队列 + stop 尾帧 drain；`CaptureSession` 独立 `voiceProcessingOn` 默认关、`stopSources` 顺序 flush 尾帧、both 分支补写会议录音、`capture-debug` 电平摘要；`CaptureMixer.flush`；`EchoGuard` 无参考音频不因 TTS 抑制；设置页新增语音处理开关；`LocalASR` 透传桥 log/调试。
- **B 断句器**：`asr_sentence_cutter.py` 逐句推进、单句超长保护、前缀改写锚点/新句起点重同步、`emitted_sentences` 最近 20 句去重（reset 不清）、`flush_sentences`/`force_resync`；`asr_bridge.py` 多条 final 逐条 emit、看门狗连续 10 块重同步、EOF flush、Qwen reset 清 preroll、Zipformer 端点去重。
- **C 历史标记**：新增 `HistoryMark.swift` 与 `HistoryMarkStore.swift`；`Cue/SubtitleLog/MeetingRecordWriter` 带 mark；`handleMain`、`RecognitionLane`、`ProcessGateAdapter`、`SentenceQueue`、`TranslationDispatcher`、`SubtitleStage`、`SpeechOutput/speakCue`、`CueRecorder` 全入口闸门；短句严格拦截；旧 `historyReplayVerdict` 只作辅助日志；双车道 L3 echo 日志保留。
- **验收**：`swift test` 99/99；Python 21/21；`check-imports.sh` 85 文件 PASS；`preflight.sh --full` 20/20；真实 Qwen3 桥 9.2s 安静音频出 2 final/3 partial 且电平日志正常。
- **安装**：`0.1.2` build `16` 已装 `/Applications/实时翻译.app`（codesign 通过，进程存活 PID 6131）；旧 build 15 备份 `/tmp/rtcap-backup-20261228-205114.app`。
- 实施记录见交接包该方案文档 §八；仍需真机人工确认真实麦克风/系统音频权限下外采、会议录音、双源分开识别。


## 28. 2026-12-28 0.1.2 build 17：内外部音频仍会中断识别根治

按《内外部音频仍会中断识别-根治方案》逐项落实：

- **P0-1 断句器**：`_resync_from_sentences` 首句新句在位置 0 也返回 0；`_align_full` 取消永久等待（只有真子集/缩短且无新完整句最多等 3 帧，等待帧 cut 夹在 [0,len]）；`_try_resync` 兜底链＝锚点（锚点前有新句则拒绝）→ 新句起点（含 0）→ 硬重置兜底（cut=0 保留 emitted）；去掉 lcp>=20 硬门槛；`force_resync` 必成功（异常/None/越界都硬重置并记原因）；`emitted_sentences` 容量 20→64；`reset()` 保留去重。
- **P0-2 桥看门狗**：新增 `CutterWatchdog`（5 块=1 秒、不要求全文变长、状态制：等待/不一致才计数，正常已对齐不误触发）；触发 `force_resync` 并在硬重置时记「看门狗兜底重置游标」；两次连续失败→`reset_stream()+cutter.reset()` 记「看门狗重置识别流（看门狗失败→重置流式上下文）」并清 prev/last_full/preroll；恢复记日志；SIGUSR1 App resync 指令（select 0.2s 循环 + pthread_sigmask 解除屏蔽）立即重同步/重置并强制喂 5 块 1 秒绕过静音门控。
- **P0-3 App 存活链**：`ASRBackend.requestResync()`（LocalASR 发 SIGUSR1）与 `forceTerminate()`；`CaptureStats.lastVoiceUptime`（-60 dBFS，仅看门狗用）+ `audioActivitySnapshot()` + `restartSourcesForWatchdog()`；`SessionController.tickASRWatchdog()` 4s→resync / +2s→重启识别桥 / +2s→重启采集，日志与 `asrWatchdogRecoveries/stage/lastAction` 统计，开始/继续/停止重置；`PipelineCoordinator.handle` 在 history-gate 前调用 `noteASROutput()`；桥「本地识别进程提前退出」failure 经 `routeASREvent`→`scheduleBridgeAutoRestart` 2s 去重自动重启并重连。
- **P1**：`SubtitleStage.setPrevious/setPreviousTarget/clearPreviousBlock` 赋值前查 `HistoryMarkStore`，带标直接不写入且清空上一句显示态；`pushCurrentUp`/`SentenceQueue`/`ProcessGateAdapter`/`TranslationDispatcher` 全部改用预检入口；`HistoryMarkStore.reject` 同指纹 1 秒日志节流。
- **测试**：Python 34 项（新增 20:53/20:52/20:54 复现、无锚点兜底、33 句重放、1000 组 fuzz、force_resync None 硬重置、看门狗 5 块/2 次失败重置流（含 full 持续增长）、正常对齐不误触发、10 分钟 3000 块模拟）；Swift 新增 `SessionWatchdogTests` 7 项，总计 106 项全过；`check-imports.sh` 85 文件 PASS；`preflight.sh --full` 20/20。
- **真实桥**：9.2s 音频 SIGUSR1 → App resync 日志 + 强制喂块 + 正常出字；598s（65×9.2s）长流 0 error/0 等待/0 误触发，64 次静音 reset，正常 done，RSS 预热后 951.5~952.0MB 稳定。
- **安装**：`0.1.2` build `17` 已装 `/Applications/实时翻译.app`（codesign 通过，进程存活 PID 21427）；旧 build 16 备份 `/tmp/rtcap-backup-20261228-212303.app`。实施记录见交接包该方案文档 §七；真机麦克风/系统音频/双源+会议长时验收仍需人工确认。


## 29. 2026-12-28 0.1.2 build 18：根因根治（B-0~B-5）+ 复核模型可选 + 率对照

按《根因分析报告-历史漏洞复核与根治方案》（优先）与《验证流程模型可选与识别翻译率下降-查证与修复方案》全量落实：

- **B-0/B-1 断句器与看门狗**：`asr_sentence_cutter.py` 新状态机 `reconcile()`/`ReconcileAction`/`CursorState`/`epoch`/`max_wait_frames=1`/不变量硬校验；`asr_bridge.py` 的 `CutterWatchdog` 改纯监控告警（5 块无输出→`看门狗告警`+一次 `reconcile`，不 reset_stream/不 force_resync 恢复）；`SessionController.tickASRWatchdog` 降为纯监控告警（不自动 resync/重启桥/重启采集，桥退出自动重启保留）。Python 36 项（doc1 精确复现/300 组 fuzz/边界/看门狗）全过；Swift `SessionWatchdogTests` 改告警语义。
- **B-2 单一字幕准入层**：新增 `SubtitleAdmissionService.swift`（含 `Utterance`、`Decision`、`Stats` 单列 `blockedNewUtteranceSameText`/`rejectedHistory`/`displayRejected`，内部 `HistoryMarkStore`）；所有入口统一 `admit`/`blockIfHistory`/`allowsDisplay`/`registerHistory`；删除 `SentenceQueue.isDuplicateInHistory` 与 `ProcessGateAdapter.historyReplayVerdict` 模糊拦截；`SubtitleStage` 纯投影。
- **B-3 采集状态机**：新增 `AudioInputStateMachine.swift`（idle/configuring/settling/tapping/running/reconciling/stopping/failed/fallback，VP 每新引擎一次、running/reconciling 拒绝），`MicrophoneCapture` 全生命周期接入；既有环形缓冲/串行 drain/stop flush/both 录音/仅外部无参考 EchoGuard 保留。
- **B-4 验证/翻译/模型**：`ProcessReviewModelChoice`（`processReviewModel`，auto/qwen3.5-4b/same-as-translation）→ `ReviewModelService`；设置 › 验证 › Transformer 复核卡片加「复核模型」Picker（缺失橙字、关/运行中禁用）；`LocalLLMTranslator.reviewModel` 按选择解析、8089 key 每进程随机；`LocalModelFiles.relevant` 纳入复核 4B；`TranslationOutcome`/`VerificationPolicy` + `ProcessGateAdapter.finalizeSentence` 统一单/双车道（空译文普通重试先于 strict、兜底机翻同原文/禁词不冒充译文并标 degraded）；`auto_fallback` 预热完成前不计失败、默认阈值 1800ms/failStreak 3（`verify-model-modes.sh` 同步）；`ProcessVerificationLog` 指标埋点 + `RatesProbe` + `verify-rates.sh` 输出 A/B/C/D CSV/汇总并全部门禁 PASS。
- **B-5 安全隐私**：`OnlineTranslationConsent` + 设置页同意/拒绝/撤回 UI，未同意 `RemoteTranslator.probe/translate` 抛 `consentRequired` 不联网；移除 TLS1.2 上限；会议记录/录音/流水目录 0700 文件 0600；清理 `try!` 与强制解包；会议模式默认本地端侧。
- **测试/安装**：`swift test` 114/114；Python 36/36；`check-imports.sh` 91 文件 PASS；`verify-process/review/settings/model-modes/rates` PASS；`0.1.2` build 18 已装 `/Applications/实时翻译.app`。


## 30. 2026-12-28 0.1.2 build 19：HV-32 重复语音/同文复读不输出根治（话语实例模型）

- **根因**：两层都把文本相等当事件同一——Python 断句器 `emitted_sentences` 跨 reset 按归一化文本吞句；App `HistoryMarkStore` 以文本指纹做上屏否决并 `aliasHistory` 自拒。
- **协议/模型**：`asr_bridge.py` partial/final 增加 `stream_epoch/seq/audio_start_ms/audio_end_ms/is_replay_candidate`；新增 `RTModel/UtteranceIdentity.swift`（`UtteranceMeta`/`UtteranceKey`）；`LocalASR` 透传、`HistoryMark`/`Cue`/`PendingSentence` 绑定 key；`HistoryMarkStore` 按 key 索引并每次新实例分配新 mark（指纹仅诊断）。
- **断句/准入/管道**：断句器删除 `_is_emitted` 跨实例跳过（保留 epoch 审计与 state machine/reconcile，增 `_stable_prefix` 防同流缩短重放）；`SubtitleAdmissionService` 改按 key/mark/回放候选/重叠区间判定，删除 `aliasHistory` 与 `.newUtteranceSameText`；`PipelineCoordinator`/`RecognitionLane`/`SentenceQueue`/`SubtitleStage`/`SpeechController`/`TranslationDispatcher` 全链路传 `UtteranceKey`，同文新实例换句入历史各拿新 mark；`ProcessVerifier.collapseRepetition` 不折叠带句末标点的重复句；旧带标 Cue/mark 仍全入口拒绝。
- **静音防线**：桥 `is_replay_candidate_full` 按“静音 reset 后新 epoch 无新音频推进却回填旧全文”标回放候选，App 计 `replaySameInterval` 拒收；保留静音门控/超长拆句/旧流水 #mark 兼容。
- **测试/验收**：Swift 新增 `RepeatUtteranceTests`(9) 并重构 HistoryReplay/HistoryMark/RootCause/SessionWatchdog 旧文本指纹断言 → **124/124 全过**；Python 新增 `test_repeat_utterance.py`(10) + 重构 cutter 契约 → **46/46 全过**；新增 `verify-utterance.sh`（Python + Swift + 真实 Qwen3 桥字段探针）通过；`check-imports.sh` 92 文件 PASS；`preflight.sh --full` **22/22 全过**（`/tmp/preflight-hv32-final.log`）；真实桥 9.2s 音频输出新字段正常。
- **版本/安装**：`0.1.2` build 19 已装 `/Applications/实时翻译.app`（codesign 通过，PID 51335；旧 build 18 备份 `/tmp/rtcap-backup-20261228-230014.app`）；方案文档已追加 §七 实施记录。


## 31. 2026-12-28 0.1.2 build 20：HV-33 新老句分块/分句不准根治（句子槽状态机唯一权威）

按《新老句分块与分句不准-根因分析与根治方案》B 全量落实：

- **模型/协议**：新增 `SentenceEvent.swift`（SentenceKey/State/Event）；`UtteranceMeta` 增 `revision/sentenceState/boundaryReason`；`UtteranceKey` 身份只按 `(sessionID,origin,streamEpoch,seq)`，音频区间变化不换实例。
- **断句/桥**：`asr_sentence_cutter.py` 整体重写为句子槽状态机（统一词法、2 新块稳定 `punctuation_stable`、~1s 静音 `silence`、14s `max_duration`、EOF `eof`、已定稿不可变不回扫、重复新 seq、多句同块独立非重叠真实音频区间、删 `cut/confirm_wait/_try_resync`）；`asr_bridge.py` 输出 `state/revision/seq/stream_epoch/audio_start_ms/audio_end_ms/boundary_reason` 事件，partial=`provisional`/final=`stable_final`，静音/EOF 驱动状态机定稿；Zipformer 后端接新 API。
- **App/管道**：`LocalASR` 解析新字段用真实音频区间；`PipelineCoordinator.handleMain`/`commitCurrent` 只按 sentenceKey 判句（同 key revision 原位更新屏上/历史同一行同 mark，新 key 才顶行；删文本相似度/前缀/变短/短句改写合并；超长多句 final 逐句派生 key/区间不截尾；final 日志带 key/rev/audio/boundary）；`RecognitionLane` stable_final 即定稿入史、echo 仅精确同文+时间重叠；`SentenceQueue` 按 key/revision 幂等并允许同 key 新 revision 更新；`CueRecorder` 去近似文本回填。
- **端点/验证**：`EndpointSplitter` 统一词法（英文 `.`+缩写排除），`tickEndpoint/tickLaneEndpoints` 不再决定源句边界；`ProcessGateAdapter.processSegGate` 不拆句/不延后/不折叠/不截尾；`ProcessVerifier.verifySegmentation` 只观测 ok，`filterOversizedFinal` 不截 6 句，`isOversizedFinal` 正常单句不触发，`collapseRepetition` 不改写真实重复，`splitSentences` 统一词法。
- **验收**：Swift 新增 `SentenceSegmenterTests`(9)，总 **132/132**；Python 重写两套契约测试 **24/24**；`check-imports.sh` 93 文件 PASS；`preflight.sh --full` **22/22**（`/tmp/preflight-hv33-final.log`）；真实 Qwen3 桥 9.2s 输出 provisional/stable_final 新字段及独立音频区间（`/tmp/rtcap-bridge-hv33-final.log`）；`0.1.2` build 20 安装到 `/Applications/实时翻译.app`。

> 版本更新（2026-12-28）：应用版本号升级为 `0.2.0`（build 21），已重新编译并安装到 `/Applications/实时翻译.app`；旧 build 20 备份 `/tmp/rtcap-backup-20261228-233341.app`。

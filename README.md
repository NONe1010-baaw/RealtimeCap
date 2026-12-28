# 实时翻译 · RealtimeCap

<img src="docs/images/icon.png" width="72" align="right" alt="App 图标">

> 把 Mac 正在播放的声音,实时变成「原文 + 译文」字幕浮在屏幕上。全端侧识别,延迟目标 ≤ 2s,可朗读译文。

![macOS 27+](https://img.shields.io/badge/macOS-27.0%2B-black)
![Swift 6](https://img.shields.io/badge/Swift-6.0-orange)
![Dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
![License](https://img.shields.io/badge/license-MITNC--1.0-orange)

<p align="center">
  <img src="docs/images/overlay.png" alt="字幕浮层" width="820">
</p>

看剧、看会议录像、听英文播客时,字幕不在播放器里 —— 它是一层覆盖在所有窗口之上的浮窗,不影响播放器控件,也不需要改视频文件。

**平台与模型:这是 macOS 原生应用,采集/朗读/浮层用系统框架,识别与翻译支持系统能力与本机模型可选。**

采集用 Core Audio Process Tap + AVAudioEngine；识别可选系统 `Speech.framework` (`SpeechTranscriber`) 或本机识别后端（Qwen3-ASR / SenseVoice / Zipformer，经本地 Python 桥）；翻译可选兜底机翻（系统 `Translation.framework` 或在线接口）并由本地 Transformer 翻译模型（Qwen3.5 0.8B / 4B，llama-server）优化译文。安装包不带模型文件，模型按当前模式从「模型」页查看与配置。

<p align="center">
  <img src="docs/images/settings.png" alt="设置页" width="760">
</p>

识别与翻译模型按运行模式切换：`transformer` 用本地 Transformer、`fallback_only` 只走兜底、`auto_fallback` 超时自动切兜底；设置 › 模型里能看到运行模式、系统语音资产与本地模型文件状态：

<p align="center">
  <img src="docs/images/models.png" alt="本地模型管理" width="640">
</p>

## 功能

| | |
|---|---|
| **采集来源** | 电脑内部（Core Audio Process Tap，只申请系统音频录制权限）与外部麦克风（AVAudioEngine，可选语音处理）；两路都开时可选「合并成一路」或「分开识别并标来源」；监听中先暂停再改采集来源/会议模式 |
| **识别** | 系统 `SpeechTranscriber` 兜底，或本地流式识别（Qwen3-ASR 0.6B/1.7B、SenseVoice、Zipformer）；支持 transformer / fallback_only / auto_fallback 三种运行模式 |
| **翻译** | 兜底机翻可选本地 `Translation.framework` 或在线接口（腾讯交互翻译 / 有道 / MyMemory），上方由本地 Transformer（Qwen3.5 0.8B/4B）优化；过程验证逐环节校验并在定稿时用 Transformer 旁路复核 |
| **字幕浮层** | 字号/行距/字重/字体/文字颜色随屏幕与背景自动决定；背景三选一（毛玻璃 / 纯色 / 无，无背景自动加黑色描边）、背景不透明度、模糊强度、圆角；九宫格锚点 + 格内位置 0–100%、自动字幕宽度、鼠标穿透、始终置顶、是否覆盖菜单栏与 Dock；分开识别时每句带「电脑」/「现场」标签 |
| **显示内容** | 「显示译文」「显示原文」两个独立开关 → 双语 / 只译文 / 只原文 / 都不显示 |
| **字幕停留与切换** | 消失时间可选自动（按主行字数估算 2.2–9 秒）或固定 1.5–12 秒；切换方式可选直接切换或**老句上移**（新句原地 0.08–1.00 秒淡入；老句整块一帧移到新句正上方 8pt，保持清晰到读完所需时间后再 0.8 秒淡出；快速连换最多保留新旧两块） |
| **朗读** | `AVSpeechSynthesizer`,音色 / 语速 / 音量;新句永远打断旧句(barge-in),不排队 |
| **样式预设** | 把整套外观 + 位置 + 显示内容 + 停留存成预设,换场景一键切回 |
| **会议模式** | 开启后把本次声音写成 `文稿 › 实时翻译 › 会议 › 日期_时间/录音.wav`（16 kHz 单声道 16-bit PCM）与 `会议记录.txt`（时间/原文/译文，分开识别多一列来源）；支持暂停/继续、暂停期间改采集开关，记录带 `# 暂停 / 修改 / 继续 / 停止` 标记 |
| **抗干扰** | 四层防回声：系统语音处理（不可用自动降级并说明）、软件回声门（相关 + 能量比 + 300 ms 挂起）、现场/电脑文本去重（±3 秒 L3）、朗读窗口压低麦克风并延后恢复 |
| **双语行规则** | 一个字幕块最多两行:译文 + 原文(各自可关)。译文未返回时只画一行,不重复同一句 |
| **保序与积压** | 定稿句子先入队再上屏,快语速不会「后句覆盖前句」;译文按句回填,迟到的译文补到原句(不串行);积压超过 3 句时整块不透明度降到 75%,队列消化后自动恢复 |
| **本地模型管理** | 查看识别 / 翻译包的安装状态与磁盘占用,逐项下载;可关闭「自动安装」改为纯手动。**系统不提供删除资产的接口**,App 不提供删除入口,只在需要释放空间时指到「语言与地区」 |

新句出现时,上一句不是被硬切掉:老句整块一帧移到新句正上方,保持清晰到读完所需时间后再慢慢淡出;新句在原位淡入,两块都不做滑动或尺寸动画。停留时长可选「自动」(按主行字数估算)或「固定」秒数。

## 系统要求

- macOS **27.0** 或更高(`SpeechTranscriber` / `SpeechAnalyzer` 与新版 `Translation` 接口)
- Apple Silicon(发布包只出 arm64;Intel 未验证)
- 编译需要 Swift 6 工具链。**只装 Command Line Tools 即可,不必装 Xcode** —— 本项目的 `.app` 是脚本手工组装的
- 系统识别/系统兜底机翻依赖 Apple 的端侧资产通道（`AssetInventory` / 语言与地区），本地识别与本地 Transformer 翻译依赖本机模型文件；没有本地模型时可先用系统兜底链路

## 构建与运行

```bash
git clone <this-repo> && cd 实时翻译-交接包

./build.sh      # 编译 + 组装 build/RealtimeCap.app + ad-hoc 签名
open build/RealtimeCap.app
```

出交付件(自动校验「不带模型」,不满足直接失败):

```bash
./package.sh    # → releases/实时翻译-<版本>-<架构>.{zip,dmg}
```

首次启动:

1. 点「开始监听」,按需要打开「电脑内部」/「外部」采集开关，系统会请求 **系统音频录制**（以及外部采集的 **麦克风**）权限；
2. 到 **设置 › 模型** 选运行模式（transformer / fallback_only / auto_fallback）与识别/翻译模型；系统语音资产可自动安装或手动下载；
3. 字幕开关在底栏「字幕」,朗读在「语音」。两者各自独立,四种组合都能用；采集条右侧可开「会议模式」。

## 目录结构

```
实时翻译-交接包/                     # GitHub 仓库根（SwiftPM + git）
├── README.md                       # 项目说明
├── LICENSE                         # MITNC-1.0（MIT + NO CLAUDE）
├── Package.swift                   # SwiftPM 清单（macOS 27+，Swift 5 语言模式）
├── Sources/                        # 11 个 SwiftPM target 源码
├── Tests/                          # XCTest 单测 + Python 断句器测试
├── Resources/                      # 随包资源（asr_bridge.py、asr_sentence_cutter.py、Info.plist、图标等）
├── docs/                           # 工程文档、项目日志、预览图与 README 截图（索引见 docs/README.md）
│   ├── 项目日志.md                  # 2026-10-27、12-27～28 全部 36 份过程文档按时间合并
│   ├── previews/                   # 设置页/模型页/验证页等预览图
│   └── images/                     # README 截图
├── scripts/                        # check-imports.sh（模块依赖门禁）
├── build.sh / package.sh           # 编译组装 / 出交付件（→ releases/）
├── preflight.sh / verify-*.sh      # 验收脚本（preflight.sh --full 跑门禁）
├── models/                         # 本机模型权重（.gitignore 忽略，不提交）
│   ├── asr/                        # 识别模型（Qwen3-ASR / SenseVoice / Zipformer）
│   └── mt/                         # 翻译模型（Qwen3.5 0.8B / 4B）
├── releases/                       # 安装包产物（.gitignore 忽略）
└── build/ .build/                  # 本地构建产物（.gitignore 忽略）
```

本机模型路径约定：`models/asr/` 与 `models/mt/` 由 `Sources/RTCore/RuntimePaths.swift` 解析（同时兼容旧目录名 `识别模型/`、`翻译模型/` 和 App 内嵌离线模型）；`releases/` 为安装包输出目录。

## 架构

**2026-12-28 解耦与模块化改造后：11 个 SwiftPM target，依赖只能向下。红线规则与门禁见 [docs/architecture-rules.md](docs/architecture-rules.md)。**

```
 系统正在播放的声音
         │  Core Audio Process Tap
         ▼
   SystemAudioTap ──PCM──▶ StreamTranscriber ──事件──▶ SessionController
   (RTCore)                (RTASR / LocalASR)            (RTPipeline)
                                                          │
                                              PipelineCoordinator.handle
                                                          │
               ┌──────────────────────────────────────────┼──────────────────────────┐
               ▼                                          ▼                          ▼
        EndpointSplitter                          TranslationDispatcher        SubtitleStage
        (断句)                                    (节流/缓存/兜底)             (上屏状态/停留)
               │                                          │                          │
               │                              SentenceQueue（按 id 回填译文）        │
               │                                          │                          │
               └──────▶ commitCurrent ────────────────────┴──▶ CueRecorder / SpeechController / SubtitleOverlay
                                                               (落盘)        (朗读)          (RTUI 浮层)
```

| Target | 职责 | 主要文件 |
|---|---|---|
| `RTCore` | 系统采集 / 识别 / 翻译 / 朗读底层适配、`Log`、`RuntimePaths` | `SystemAudioTap` `MicrophoneCapture` `CaptureMixer` `EchoGuard` `PCM16k` `StreamTranscriber` `LanguageTranslator` `RemoteTranslator` `AudioProcesses` `SpeechOutput` `Log` `RuntimePaths` |
| `RTModel` | 共享纯值类型 + 端口协议（`Clock` / `OverlayContent` / `VerifySnapshot`） | `Cue` `PendingSentence` `CaptureTypes` `RoutingConfig` `Ports` `SettingsEnums` `AudioClockStart` `VerifySnapshot` |
| `RTASR` | 本地识别后端与识别事件 | `LocalASR` `ASRSentenceFusion` `ASRStreamingPolicy` |
| `RTTranslation` | 翻译引擎 + 本地 Transformer 客户端 | `TranslationEngine` `LocalLLMTranslator` |
| `RTStyle` | 字幕样式值类型 + 持久化 + 浮层渲染端口 | `SubtitleStyle` `OverlayRendering` |
| `RTVerify` | 过程验证 / Transformer 复核 / 验证中心 | `ProcessVerifier` `ProcessReviewer` `VerifyCenter` |
| `RTPipeline` | 流水线每一段一个对象 + 编排（`SettingsStore` 是配置唯一读写口） | `PipelineCoordinator` `SettingsStore` `CaptureSession` `RecognitionLane` `MeetingRecorder` `MeetingRecordWriter` `EndpointSplitter` `SentenceQueue` `TranslationDispatcher` `SubtitleStage` `CueRecorder` `SpeechController` `SessionController` `ModelAssetService` `ProcessGateAdapter` `SubtitleLog` |
| `RTUI` | 主界面 / 设置页 / 浮层 / 验证页视图；只通过 `AppFacade` 协议读状态 | `Views/*` `SubtitleOverlay` `VerifyPaneView` `SettingsUIState` `AppFacade` |
| `RTProbes` | 39 项验收探针 + `ProbeRegistry` 表驱动（只给验收用） | `ProbeRegistry` `ProbeHost` `*Probe.swift` |
| `RTCapApp` | `@main` + `AppDelegate` + `AppModel`（门面 / 装配根，≤ 300 行） | `RealtimeCapApp` `AppDelegate` `AppModel` `AppModel+PipelineForwarding` `AppModel+VerifySnapshot` `AppModel+Conformances` |
| `rtcap` | 命令行延迟基准 | `main.swift` |

**低耦合红线（摘要，全文与例表见 [docs/architecture-rules.md](docs/architecture-rules.md)）**：

- 依赖只能向下：`Package.swift` 的 `dependencies` 与 `scripts/check-imports.sh` 的允许表双重固化，反向 import 直接拦；只有 `RTCapApp` 能 import `RTCapApp`，只有 `RTProbes`/`RTUI`/`RTCapApp` 能 import `RTProbes`。
- `AppModel` 只做门面与装配根：业务模块（RTCore/RTModel/RTASR/RTTranslation/RTStyle/RTVerify/RTPipeline/RTUI）的代码行不许出现 `AppModel`；视图只认 `AppFacade` 协议；探针只认 `ProbeHost` 协议。
- 状态唯一归属：一份可变状态只有一个 owner，跨模块只给只读快照（`Equatable` 值类型）或窄协议，禁止反向持有上游对象、禁止 `didSet` 跨对象推送。
- 设置只在 `SettingsStore` 读写；新文件不许直接摸 `UserDefaults`（现有遗留文件白名单只减不增）。
- 探针只在 `RTProbes`；日志只走 `Log.write`；单文件 ≤ 2000 行；零第三方依赖。
- 每次改代码先跑：`swift test`、`./preflight.sh`（开头含 `scripts/check-imports.sh` 依赖方向门禁），并按 [docs/architecture-rules.md](docs/architecture-rules.md) §7 的红色自查命令逐条核对。

## 几个刻意的设计决定

- **开关只在一个地方生效。** 「显示译文 / 显示原文」不是六个 `if`,而是统一收敛到 `SubtitleStyle.lines(target:source:)` → `Lines`。浮层、主窗口、设置页预览、尺寸测量都吃同一份 `Lines`,避免出现「设置里关了、字幕还在」。
- **「字幕」和「语音」是两个维度,四种组合都要能点出来。** 只字幕(安静看)、只语音(不看屏幕)、都开、都关。禁止强制联动 —— 开朗读就顺手开字幕,等于砍掉「只听不看」。
- **主界面和设置页的两颗开关绑的是同一份 `@Published`。** 不是镜像、没有同步逻辑,在哪边改另一边下一帧就变。
- **持久化挂在数据层。** 写盘入口是 `StyleStore.style.didSet`,不是视图的 `onChange` —— 设置窗口一关,`onChange` 就不触发了。
- **Codable 加字段一律 `decodeIfPresent`。** 合成解码器遇到缺字段会抛 `keyNotFound`,把用户存好的样式整份丢掉。
- **交付件不带模型。** 识别与翻译的模型都是系统资产,`package.sh` 有三道硬校验(模型文件、可疑大文件、非系统库依赖),违例直接 `exit 1`。
- **不做「自动」翻译方式。** 自动 = 一条用户看不见的降级链:以为在本地,其实每句都上传了。缺包就明确失败,并指向上面的下载按钮。

## 验证

仓库里的脚本不是演示,是验收:改完要 `修前能复现、修后能通过`,并且由外部取证,不采信 App 自报。

| 脚本 | 覆盖 |
|---|---|
| `verify-switches.sh` / `verify-settings.sh` / `verify-display.sh` | 主界面与设置页共享开关、设置写入重启回读、显示译文/原文组合 |
| `verify-models.sh` / `verify-model-modes.sh` | 系统语音资产与本地模型文件管理、三种运行模式与自动兜底 |
| `verify-lines.sh` / `verify-hold.sh` / `verify-queue.sh` / `verify-dup.sh` / `verify-repeat.sh` / `verify-logfile.sh` | 行组合、停留清屏、保序队列、重复/区间判重、字幕流水落盘 |
| `verify-position.sh` / `verify-transition.sh` / `verify-switches.sh` | 九宫格定位、老句上移逐帧日志 + 截帧、浮层点击穿透/闪烁 |
| `verify-process.sh` / `verify-review.sh` | 过程验证（识别/断句/渐进/定稿/端点）与 Transformer 复核 |
| `verify-capture.sh` / `verify-meeting.sh` / `verify-pause.sh` / `verify-echo.sh` | 采集来源/双车道、会议录音与记录、暂停/继续、四层抗干扰 |
| `verify-latency.sh` | 延迟指标 |

`verify-loop.sh` / `verify-near.sh` 为停用的旧语义回归，不计入 `preflight.sh --full` 的 20 个门禁脚本。

```bash
./verify-switches.sh
```

注意事项:

- 脚本会临时改写 `UserDefaults` 并在结束时还原,运行前请先退出 App。
- 走**辅助功能接口**(`AXUIElement` + `AXPress`)而不是屏幕坐标点击 —— 坐标点击在多显示器缩放、浮层遮挡、后台窗口首击被吃的情况下对不上。
- **锁屏时 macOS 会让辅助功能接口失效**(`AXWindowsAttribute` 报 `AXApplication`、`size` 报 -25205,`screencapture -l` 直接失败)。脚本会先自检,锁屏时明确 SKIP 而不是假失败。

## 已知限制

- **最低系统 macOS 27.0。** 识别层用的是 27 才稳定的 `SpeechTranscriber` 接口;要支持 26 需要换一套识别实现。
- **ad-hoc 签名。** 每次重建 `cdhash` 都变,系统会重新询问权限;拷到别的 Mac 首次打开被拦时,右键 → 打开,或 `xattr -dr com.apple.quarantine`。
- **在线翻译走公共接口。** 实测平均 ~157ms,但没有 SLA、有频率限制,并且**译文的文本会离开本机**。隐私敏感内容请切到「本地」翻译方式。
- **端侧翻译的语言包在部分 macOS 版本上可能拿不到**(`prepareTranslation()` 立即返回成功却不产生下载)。这也是保留在线通道的原因;设置里是二选一,不会悄悄切换。
- 交付件约 1.9 MB / 3 个文件,不含模型;16×16 图标是字符字形,略糊。
- **音频中断时识别器会重复定稿。** 切桌面、暂停播放、音频流断开后，识别框架会把最后一句反复吐出 final 结果：实测 `asr` 延迟与 `rangeEnd` 完全不变，只是墙钟在走。因此判重不能只看时间窗 —— 现在按「同文本 + 音频区间未前进（±50 ms）」直接忽略（`verify-repeat.sh`），并保留 3 秒墙钟判重兜底（`verify-dup.sh`）。若两次识别只差一两个字（水缸 / 龟缸、末尾多省略号），两道闸都判不出来 —— 再按「去标点后长度比 ≥85% 且编辑距离 ≤3、间隔 ≤8 秒」合并成一条，保留更完整的那条（`verify-near.sh`）。
- **字幕流水不写进 App 包。** 装到 /Applications 后 bundle 只读,写入还会破坏 codesign 密封(ad-hoc 同样失效)。
  流水落在 `~/Library/Application Support/RealtimeCap/subtitle-history.txt`,语义与会话一致:运行期实时追加、正常退出删除、下次启动先清(异常退出兜底)。
  内存只留最近 100 条供界面显示。
- **模型无法由 App 删除。** 识别包与翻译语言包位于 `/System/Library/AssetsV2`,受 SIP 保护;`Speech.framework` 只提供 `reserve` / `release` 预留接口,`Translation.framework` 连预留都没有。设置页因此只提供「打开语言与地区」作为出口,不做删不掉的删除按钮。

## Windows 移植

**不能「转」,只能重写平台层。** 采集、识别、翻译、朗读、悬浮窗五项能力全绑在 Apple 独有框架上(Process Tap、`Speech.framework`、`Translation.framework`、`AVSpeechSynthesizer`、`NSPanel`),没有可编译的等价抽象;真正能搬的是样式模型、预设、位置计算和调度状态机这一层纯逻辑。

逐项对照、三条路线与工作量评估见 **[docs/windows-port.md](docs/windows-port.md)**。一句话结论:UI 和识别层要重做,在线翻译那一层几乎可以原样搬;主要风险不在界面,在「Windows 上识别不再是系统白送的」。

## 目录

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
Sources/RTCapApp/        @main + AppDelegate + AppModel 门面（装配根）
Sources/rtcap/           命令行延迟基准
Tests/RealtimeCapTests/  48 个 XCTest 单测
Resources/               Info.plist、AppIcon.icns
docs/architecture-rules.md 低耦合模块化开发规范（硬规则 + 门禁）
docs/program.md          程序说明(完整版):架构、数据流、设计取舍、配置项、验收与限制
docs/refactor-phase*.md  解耦与模块化改造阶段报告（阶段 0–5）
docs/spec.html           技术方案与可行性分析(含延迟预算、页序与交互推理)
docs/windows-port.md     Windows 移植评估
docs/images/             README 截图
scripts/                 check-imports.sh（依赖方向门禁）
*.sh                     构建、打包、22 个 verify-*.sh 验收脚本与 preflight.sh
icon.swift               图标生成器(程序化绘制,输出 icns)
```

## 说明

- 本项目与 Apple 无隶属关系,依赖的系统框架版权归 Apple。
- 在线翻译默认调用第三方公开接口,使用即表示你接受对应服务方的条款;商用请自行替换为自有服务。

## License

[MITNC-1.0](LICENSE)（MIT + NO CLAUDE License，SPDX: `LicenseRef-MITNC-1.0`）

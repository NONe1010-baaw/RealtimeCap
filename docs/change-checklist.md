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
> - 改完先跑 `swift test`（48 个纯逻辑单测）+ `./preflight.sh`；规范 §7 有红色自查命令，有任何一条不符不许提交。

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
| 设置页「验证」= 过程验证（2026-12-27 第五版） | `RTVerify/ProcessVerifier.swift`（`ProcessVerdict` / `ProcessVerifier` / `ProcessVerificationLog`） `RTPipeline/ProcessGateAdapter.swift` `RTUI/VerifyPaneView.swift` | `verify-process.sh`（`RTCAP_PROCPROBE`，25 项）；旧探针带任何旧键启动时自动 `suspendedForProbe` | 设置页「验证」只留 总开关 + Transformer 复核卡片 + 3 行说明（2026-12-28 去记录，统计/最近修正已删）；总开关 UserDefaults `processVerificationEnabled` 默认 true |
| Transformer 复核（过程验证第二层） | `RTVerify/ProcessReviewer.swift` `RTVerify/ProcessVerifier.swift`（复核开关） `RTTranslation/LocalLLMTranslator.swift`（`review`） | `verify-review.sh`（`RTCAP_REVIEWPROBE`，14 项） | — |
| 验证中心（旧体验验证，探针保留） | `RTVerify/VerifyCenter.swift` `RTModel/VerifySnapshot.swift` | `RTCAP_VERIFYPROBE` | — |
| 设置窗口 4 页签（通用/字幕/模型/验证） | `RTUI/Views/SettingsView.swift` `SettingsGeneralPane.swift` `SettingsSubtitlesPane.swift` `SettingsModelsPane.swift` `SettingsVerifyPane.swift` `RTModel/SettingsEnums.swift` | `settings` `switches` | 截图 4 页签纯文字（无玻璃胶囊）、字幕页无字号/颜色类控件 |
| 模型管理 | `RTPipeline/ModelManager.swift` `RTPipeline/OfflineModels.swift` `RTPipeline/LocalModelFiles.swift` `RTPipeline/ModelAssetService.swift` | `models` | — |
| 字幕浮层开关 | `RTPipeline/SettingsStore.swift`（`overlayOn`） `RTUI/SubtitleOverlay.swift` | `switches` | — |
| 采集来源 / 分开识别 / 暂停（2026-12-28） | `RTModel/CaptureTypes.swift` `RTCore/MicrophoneCapture.swift` `RTCore/PCM16k.swift` `RTPipeline/CaptureSession.swift` `RTPipeline/RecognitionLane.swift` `RTPipeline/SessionController.swift` `RTPipeline/PipelineCoordinator.swift` `RTPipeline/SubtitleStage.swift` `RTUI/Views/MainWindow.swift` `RTUI/SubtitleOverlay.swift` | `verify-capture.sh`（20 项：设置/锁定/混音/双关/双车道/L3） `verify-pause.sh`（7 项） | **手测**:真实 TCC/双源/系统识别双实例/暂停继续会议文件 |
| 会议模式 / 抗干扰（2026-12-28） | `RTPipeline/MeetingRecorder.swift` `RTPipeline/MeetingRecordWriter.swift` `RTCore/EchoGuard.swift` `RTCore/SpeechOutput.swift` `RTPipeline/SubtitleLog.swift` | `verify-meeting.sh`（18 项） `verify-echo.sh`（7 项） | **手测**:外放回声/朗读不自激/录音可播 |
| 装配根 / 门面 | `RTCapApp/AppModel.swift` `AppModel+PipelineForwarding.swift` `AppModel+VerifySnapshot.swift` `AppModel+Conformances.swift` `AppDelegate.swift` | 全量 `preflight.sh --full` | 启动冒烟 |
| 探针 / 验收脚本 | `RTProbes/*` `verify-*.sh` `preflight.sh` `scripts/check-imports.sh` | `check-imports.sh` + 相关脚本 | — |

---

## 二、跑哪些脚本

```bash
./scripts/check-imports.sh  # 模块依赖方向门禁（preflight.sh 开头自动跑）
swift test                  # 48 个纯逻辑单测（约 6 秒）
./preflight.sh          # 快检:6 个核心脚本,约 1.5 分钟
./preflight.sh --full   # 全量:20 个脚本,约 5 分钟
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
| `verify-loop` | 依赖"跨句 8 秒近似合并",该合并会误杀相邻真句子,已停用 | 2026-12-29 已删除（git `091a801` 可查）；由 `verify-repeat`(同段音频)覆盖 |
| `verify-near` | 同上;近似合并只在 `rangeEnd` 未前进时生效 | 同上 |
| `verify-transition` | 2026-12-28 按恢复后的「老句上移」实现重写(日志逐帧 + screencapture 逐帧 ≥10 帧/秒;49 项),重新计入 `preflight --full` 门禁 | 已恢复门禁 |

`verify-loop` / `verify-near` 已从仓库删除；现行 22 个 `verify-*.sh` 全部计入 `preflight.sh --full`。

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

完整规范见 **`docs/architecture-rules.md`**（历史副本见 `docs/项目日志.md` 第 19 条，以 `docs/architecture-rules.md` 为准）。每次改代码前对照：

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


## 八、2026-12-28 采集来源与会议模式验收收尾

- 全量回归（最终构建）：20 个脚本 19 PASS；`verify-queue` 为既有 5 PASS / 1 FAIL 旧夹具语义红（非本轮回归）。
- 脚本小修（不改产品行为）：`verify-models.sh` 适配系统兜底前置、macOS 27 SwiftUI Toggle 无障碍结构（文字 AXStaticText + 空标签 AXCheckBox）与新文案（自动安装系统语音资产 / 下载系统语音资产）→ 11/11；`verify-switches.sh` 浮层判定去掉旧 `<700` 高度上界以适配整屏固定画布 → 19/19。
- `swift test` 48/48；`scripts/check-imports.sh` 82 个 Swift 文件 PASS。
- 版本：`0.1.1` build `3`；已安装 `/Applications/实时翻译.app`（2026-12-28 14:17:13，`codesign --verify --deep --strict` 通过，`open -g` 启动进程存活；旧 build 2 备份 `/tmp/rtcap-backup-20261228-141713.app`）。
- 仍需真机手测：真实 TCC 权限、外放回声 E5–E7、朗读不自激、系统识别双实例、真实录音可播、退出 App 收尾、暂停期间会议模式开关流程。


## 九、2026-12-28 设置「验证」页去记录

- 按《过程验证-查证报告与设置页去记录方案》§3：`VerifyPaneView.swift` 删除统计卡与「最近修正」列表及 4 个辅助函数，保留标题/副标题/总开关、Transformer 复核卡片与 3 行说明；后台统计/日志/探针未改。
- 验收：`swift test` 48/48；`check-imports.sh` PASS；`verify-process`、`verify-review`、`verify-settings` 全过；截图与无障碍树确认页面无统计与记录文字。
- 版本：`0.1.1` build `4`；已安装 `/Applications/实时翻译.app`（2026-12-28 14:20:21，`codesign --verify --deep --strict` 通过，`open -g` 进程存活；旧 build 3 备份 `/tmp/rtcap-backup-20261228-142021.app`）。
- §4 的 F1–F7 未动，待用户拍板。


## 十、2026-12-28 全项目文档要求核对与缺口修复

- **冲突裁决**：全部以最新编辑为准：验证页按去记录方案（只留两开关 + 3 行说明）；字幕换句按「老句上移」；模型/采集/设置以 02、08 最新文档为准；许可证按长期偏好改 MITNC-1.0。
- **修复**：① 分开识别补回过程验证 / 定稿翻译 / Transformer 复核（`RecognitionLane` + `TranslationDispatcher.finalizeLaneSentence`）；② 暂停继续时识别装配失败保持暂停并报错（`syncRecognitionMode` / `ensureMainBackend` 返回 Bool）；③ 双车道切换后端失败回收已建后端；④ 采集启动/继续失败清理本次新建会议目录、继续先验权限再起源成功后才写 `# 继续` 标记、非会议启动清空旧会议保存位置、暂停/继续日志对齐方案 §7.4；⑤ `AppDelegate` 两处 `TranslationEngine.writeLog` 改 `Log.write`，红线⑥清零；同步 README / architecture-rules / program / 本文件统计与索引。
- **验收**：`swift test` 48/48；`check-imports.sh` PASS（82 文件）；`./preflight.sh --full` 20 个门禁脚本 19 PASS / 1 FAIL，唯一失败为既有 `verify-queue` 5/1 旧夹具语义红；capture 20 / meeting 18 / pause 7 / echo 7 / process 25 / review 14 / settings 32 / switches 19 / transition 49 全过。
- **版本与安装**：`0.1.1` build `5`；旧 build 4 备份 `/tmp/rtcap-backup-20261228-143939.app`；已安装 `/Applications/实时翻译.app`（2026-12-28 14:34:58，`codesign --verify --deep --strict` 通过，`open -g` 进程存活 PID 18807）。
- 完整逐项报告见 `docs/项目日志.md` 第 20 条（原《项目文档要求核对报告》）；§四 F1–F7 与真机手测项保持不变。


## 六、2026-12-28（0.1.2）

- 修复设置窗口聚焦时点「预览浮层 / 预览字幕样式」无反应：显式预览期间强制置顶，预览结束恢复设置窗口让位；重复点预览按最后一次计时；设置窗口失焦/关闭时立即恢复浮层置顶。
- 液态玻璃改为 `NSGlassEffectView(.clear)`，移除自绘白色亮边，tint 上限 12%（0.2→0%）。
- 正在翻译/有字幕内容时浮层始终压在设置窗口之上（不再给设置窗口让位）；只有空浮层或设置窗口失焦时才让位。
- 版本 `0.1.2` build `13`，已安装 `/Applications/实时翻译.app`；`swift test` 72/72。


## 七、2026-12-28（0.1.2 build 14）静音历史回放修复

- 断句游标不归零重放；超长段丢弃；Qwen3 静音门控/重置；App 入口历史回放判定 + 超长 final 过滤 + 句级历史去重（单/双车道共用）。
- Swift 79/79、Python 12/12、`preflight.sh --full` 20/20；0.1.2 build 14 已安装 `/Applications/实时翻译.app`（备份 `/tmp/rtcap-backup-20261228-193235.app`）。


## 八、2026-12-28（0.1.2 build 15）静音修复后运行异常修复

- 自适应静音门控（-65 兜底 + 相对底噪）、1.0s 预卷只回喂非静音块、桥日志透传且支持 RTCAP_ASRDEBUG 电平日志。
- 麦克风配置变更自动重建引擎（3 次/10s 预算 + 启动自检）、多通道输入显式取主通道单声道。
- 历史回放只拦整段/长段，单句短句/3 句 2 旧不误杀；partial 不判回放；普通入队恢复最近 3 条 + 12 秒判重。
- Swift 84/84、Python 17/17、preflight 20/20；0.1.2 build 15 已安装（备份 `/tmp/rtcap-backup-20261228-195959.app`）。


## 十一、2026-12-28（0.1.2 build 16）外部采集 + 断句卡死 + 历史标记禁回合并修复

- A：麦克风单引擎/去抖同引擎校正/VP 自动降级/预分配环形缓冲 + 串行队列 + stop drain；系统音频 tap 同样改环形缓冲 + 串行 drain；采集停止 flush 尾帧；both 会议录音补全；仅外部无参考不因 TTS 抑制；独立 `voiceProcessingOn` 默认关；`RTCAP_ASRDEBUG` 电平日志。
- B：断句器逐句推进/单句保护/前缀改写自动重同步/已发句去重/看门狗/EOF flush；桥多条 final、Qwen reset 清 preroll、Zipformer 端点去重。
- C：`HistoryMark` + `HistoryMarkStore` 全量打标；`SubtitleLog`/会议记录 `#mark`；所有识别/拆句/入队/翻译/上屏/朗读/回填入口闸门严格拒回带标与同指纹句；短句同样严格；旧模糊回放规则仅辅助日志；双车道 L3 echo 日志保留。
- 验收：Swift 99/99、Python 21/21、`check-imports.sh` 85 文件 PASS、`preflight.sh --full` 20/20；真实 Qwen3 桥安静语音 9.2s → 2 final / 3 partial；0.1.2 build 16 已安装并进程存活（旧 build 15 备份 `/tmp/rtcap-backup-20261228-205114.app`）。


## 十二、2026-12-28（0.1.2 build 17）内外部音频仍会中断识别根治

- **P0-1**：断句器 `_align_full` 永不再永久等待；`_resync_from_sentences` 首句新句在位置 0 返回 0；锚点前有新句时拒绝锚点；`force_resync` 必成功（None/异常/越界→硬重置 cut=0 保留 emitted）；`emitted_sentences` 容量 64；去掉 lcp≥20 硬门槛；等待最多 3 帧且 cut 夹在 [0,len]。
- **P0-2**：`CutterWatchdog` 5 块/1 秒、状态制（等待/不一致才计数，正常已对齐不误触发）；失败走硬重置并记「看门狗兜底重置游标」；连续 2 次失败 reset_stream + cutter.reset（保留 emitted）记「看门狗重置识别流（看门狗失败→重置流式上下文）」；恢复记日志；stdin 改 select 0.2s；SIGUSR1 App resync 立即重同步/重置并强制喂 5 块 1 秒；`pthread_sigmask` 解除继承屏蔽。
- **P0-3**：`ASRBackend.requestResync()`（LocalASR SIGUSR1）+ `forceTerminate()`；`CaptureStats.lastVoiceUptime`（-60 dBFS）+ `audioActivitySnapshot` + `restartSourcesForWatchdog`；`SessionController.tickASRWatchdog` 4s→resync→+2s 重启桥→+2s 重启采集，日志/计数/状态；`PipelineCoordinator.handle` 在 history-gate 前 `noteASROutput()`；桥意外退出 failure → `routeASREvent` → `scheduleBridgeAutoRestart`（2s 去重）自动重启并重连。
- **P1**：`SubtitleStage.setPrevious/setPreviousTarget/clearPreviousBlock` 赋值前预检历史标记，带标不写入并清空旧上一句；`pushCurrentUp`/`SentenceQueue`/`ProcessGateAdapter`/`TranslationDispatcher` 改用预检入口；`HistoryMarkStore.reject` 同指纹 1 秒日志节流。
- **验收**：Swift 106/106（新增 `SessionWatchdogTests` 7 项）、Python 34/34（新增复现、fuzz 1000 组、10 分钟 3000 块模拟等 13 项）、`check-imports.sh` 85 文件 PASS、`preflight.sh --full` 20/20；真实 Qwen3 桥 9.2s 音频 SIGUSR1 resync 成功、598s 长流 0 error/0 等待/0 误触发看门狗、64 次静音 reset、RSS 预热后 951.5~952.0MB 稳定；`0.1.2` build 17 已装（旧 build 16 备份 `/tmp/rtcap-backup-20261228-212303.app`，后台进程存活 PID 21427）。


## 十三、2026-12-28（0.1.2 build 18）根因根治 + 复核模型可选 + 率对照

- B-0/B-1：断句 `reconcile` 状态机（永不返回 None、等待 1 帧、不变量校验、epoch），看门狗纯监控告警（Python 桥 + App 级均不再承担业务恢复）。
- B-2：新增 `SubtitleAdmissionService`+`Utterance`；全入口统一准入；删除 `isDuplicateInHistory`/`historyReplayVerdict` 拦截；`SubtitleStage` 纯投影；短句同文拦截单列统计。
- B-3：新增 `AudioInputStateMachine`（9 态）并接入 `MicrophoneCapture`，VP 每引擎一次、配置变更只 reconcile、失败 fallback。
- B-4：复核模型 Picker（`processReviewModel`，auto/4B/与当前翻译模型相同）+ `ReviewModelService` + 缺失/关闭/运行中处理；`TranslationOutcome`/`VerificationPolicy`/`finalizeSentence` 统一编排；空译文先普通重试、机翻同原文/禁词标降级、预热前不计失败、默认阈值 1800ms/连续 3 次；指标埋点 + `verify-rates.sh` 四配置 CSV/汇总 PASS。
- B-5：在线翻译首次同意门（`OnlineTranslationConsent` + 设置 UI）；移除 TLS1.2 上限；8089 key 每进程随机；会议目录 0700/文件 0600；清理 `try!`/强制解包；会议默认本地翻译。
- 验收：Swift 114/114、Python 36/36、`check-imports.sh` 91 文件 PASS；关键 verify 脚本（process/review/settings/model-modes/rates）PASS；0.1.2 build 18 安装到 `/Applications/实时翻译.app`（旧 build 17 备份 /tmp/rtcap-backup-20261228-221344.app）。


## 十四、2026-12-28（0.1.2 build 19）HV-32 重复语音/同文复读不输出根治

- **改动**：新增 `Sources/RTModel/UtteranceIdentity.swift`；`Resources/asr_bridge.py` 增加 `stream_epoch/seq/audio_start_ms/audio_end_ms/is_replay_candidate` 与 `is_replay_candidate_full()`；`Resources/asr_sentence_cutter.py` 删除跨实例 `_is_emitted` 跳过、保留 epoch 审计与 reconcile/稳定前缀；重写 `SubtitleAdmissionService.swift` / `HistoryMarkStore.swift`（按 UtteranceKey/回放标记/显式 mark/重叠区间判定，每次新实例新 mark，删除 aliasHistory 与 `.newUtteranceSameText`）；`PipelineCoordinator`/`RecognitionLane`/`SentenceQueue`/`SubtitleStage`/`SpeechController`/`TranslationDispatcher`/`CueRecorder`/`ProcessGateAdapter` 全链路传 key；`ProcessVerifier.collapseRepetition` 不折叠带句末标点的重复句。
- **测试**：新增 `Tests/Python/test_repeat_utterance.py`（10 项）、`Tests/RealtimeCapTests/RepeatUtteranceTests.swift`（9 项）、`verify-utterance.sh`；重构旧文本指纹断言为实例语义 + 回放防线。Python 46/46、Swift 124/124、`check-imports.sh` 92 文件 PASS、`preflight.sh --full` 22/22 PASS（`/tmp/preflight-hv32-final.log`）、真实 Qwen3 桥协议字段探针 PASS。
- **安装**：`0.1.2` build 19 安装到 `/Applications/实时翻译.app`（旧 build 18 备份 `/tmp/rtcap-backup-20261228-230014.app`，codesign 通过，后台进程 PID 51335）。


## 十五、2026-12-28（0.1.2 build 20）HV-33 新老句分块与分句不准根治

- **协议/模型**：新增 `SentenceEvent.swift`；`UtteranceMeta` 加 `revision/sentenceState/boundaryReason`；`UtteranceKey` 仅按 `(sessionID,origin,streamEpoch,seq)` 等价（音频区间参与重叠判断不参与身份）。
- **断句/桥**：`asr_sentence_cutter.py` 重写为句子槽状态机（统一词法、2 新块稳定、静音 1s、14s 上限、EOF、已定稿不可变、重复新 seq、多句同块独立真实音频区间、删 `cut/confirm_wait/_try_resync`）；`asr_bridge.py` 输出 `state/revision/seq/epoch/audio_start_ms/audio_end_ms/boundary_reason/is_replay_candidate`，partial→provisional / final→stable_final，Zipformer 接新 API。
- **App/队列/历史**：`LocalASR` 解析真实音频区间；`PipelineCoordinator` 主路/`RecognitionLane` 双车道只按 sentenceKey 换句、同 key revision 原位更新同一历史行/同一 mark；删 `ASRSentenceFusion.continues`/`isNearDuplicate`/`isShortPrefixRewrite`/短句改写合并/文本变短换句；同文新 key 允许重复；超长多句 final 逐句独立 key/区间不截尾；`SentenceQueue` 按 key/revision 幂等（同 key 新 revision 可更新），删跨 key 文本判重生产路径；`CueRecorder` 去近似文本回填；echo 仅精确同文+±3s 来源时间重叠。
- **端点/验证**：`EndpointSplitter.endsSentence` 统一词法（英文 `.`、缩写/省略号排除），`tickEndpoint/tickLaneEndpoints` 不再用源句静音/译文标点/14s 墙钟提交源句；`ProcessGateAdapter.processSegGate` 不拆句/不延后/不折叠/不截尾；`ProcessVerifier.verifySegmentation` 只观测固定 ok、`filterOversizedFinal` 不截 6 句、`isOversizedFinal` 正常长单句不触发、`collapseRepetition` 不改写真实重复、`splitSentences` 统一词法。
- **测试/验收**：Swift 新增 `SentenceSegmenterTests`(9)，总 132/132；Python 新契约 24/24（原 46 项旧游标/旧去重断言按新契约重写并保留安全断言）；`check-imports.sh` 93 文件 PASS；`preflight.sh --full` 22/22 PASS（`/tmp/preflight-hv33-final.log`）；真实 Qwen3 桥 9.2s 音频输出新事件字段 PASS；`verify-process.sh` 按新契约更新（真实重复不折叠/断句只观测/超长不截尾）PASS。
- **安装**：`0.1.2` build 20 安装到 `/Applications/实时翻译.app`（旧 build 19 备份 `/tmp/rtcap-backup-20261228-233200.app`，codesign 通过，后台进程存活）。

> 版本更新（2026-12-28）：应用版本号升级为 `0.2.0`（build 21），已重新编译并安装到 `/Applications/实时翻译.app`；旧 build 20 备份 `/tmp/rtcap-backup-20261228-233341.app`。

---

## 0.2.3 新增检查项（2026-12-29 根因修复 + 总纲工程项）

改到以下区域时按对应条目核对并跑门禁四连（`swift test` → `scripts/check-imports.sh` → `preflight.sh` → `preflight.sh --full`）：

| 改动区域 | 必须跑的检查 | 关键断言/不变量 |
|---|---|---|
| 翻译结果契约（`TranslationOutcome` / `PendingSentence` / `ProcessVerifier`） | `Tests/RealtimeCapTests/TranslationContractTests` + `verify-process`/`verify-hold` | 合法短译文不被长度比拒绝；空/同原文/请求失败不渲染为定稿；`degraded/sourcePlaceholder` 有标记 |
| 翻译调度（`TranslationDispatcher` / `TranslationJob` / `SentenceQueue`） | `TranslationSingleFlightTests` + `verify-queue`/`verify-dup` | 同 `sentenceID#revision` 单飞（1 基础 + 最多 1 修复重译）；旧 revision 不覆盖新结果；失败缓存不无限重试 |
| ASR 断句/静音端点（`Resources/asr_sentence_cutter.py` / `asr_bridge.py`） | Python 40 项 + `eval/run.sh` 相关场景 | 所有 final 出口走 `_can_finalize`（stable_ok + 同文确认 ≥2 次 + 声学证据）；不稳定尾部标点不定稿；短答 `Okay.` 两次确认可 final |
| 复核调度（`ProcessReviewer` / `ProcessGateAdapter`） | `ProcessReviewSchedulingTests` + `verify-review` | 默认不无条件抽样；仅风险触发且受预算限制；过期/翻页请求不得采纳 |
| 延迟时基（`LatencyClock` / `UtteranceMeta` / `PipelineCoordinator`） | `LatencyClockTests` + `verify-latency` | ASR 全局音频时基换算；>10s 写 `latency-anomaly` |
| 模型路由/扫描预设（`RoutingConfig` / `ModelPackCatalog` / `SettingsStore`） | `ModelPolicyAndPackTests` + `verify-models`/`verify-settings` | 标准包默认 0.8B 官方；高精度包默认 4B 官方；无审查版独立卡片/手动选择不被覆盖 |
| 提示词或调用参数（`Resources/prompts/`） | `PromptLibraryTests` + L3 `eval/run.sh` | `PromptLibrary.version` 与 `params-<v>.json`、模板 `<v>` 一致；换版本需跑 L3 并存档对比 |
| 模型包/发布锁（`RTModels`、`releases/models.lock.json`） | `scripts/verify-model-lock.py`（发布时 `--no-local` 外加本机实算） | 5 个包 / 13 条模型记录；sha256、manifestChecksum、bundleSizeBytes 与已安装模型一致 |
| 发布构建 | `./build.sh` → `./package.sh` | DMG 不含模型/大体积载荷/非系统库；`releases/README.md` 登记 SHA-256；`Resources/prompts` 已拷入 App `Contents/Resources/prompts` |

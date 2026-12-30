# TestLens 全量功能与体验测试报告（第二轮）＋根因与“怎么改”方案
## RealtimeCap（实时翻译）0.2.5 build 31

- 测试日期：2026-12-29（第二轮，约 19:52–20:18）
- 被测版本：`/Applications/实时翻译.app`，0.2.5（build 31）
- 工程根目录：`/Users/man/Desktop/项目/实时翻译-交接包`
- 测试方式：屏幕录制 + 真机点击操作 + 播放英文测试影片，模拟真人看剧/开会；TestLens 对截屏、局部裁剪图、录音、屏幕视频做模型判定
- 判定模型：
  - 全模态模型 `lfm3-omni-2b`（text/image/audio/video）：音频判定；图片/视频多次因输出非法 JSON 枚举被 TestLens 标为存疑
  - 视觉模型 `qwen3-vl-4b`（text/image/video）：图片、局部裁剪图、视频交叉判定
- 证据目录：`/tmp/rtcap-e2e/evidence2/`
- 第一轮报告：`docs/TestLens全量测试报告-0.2.5-20261229.md`
- 本版更新：已通读项目源码调用链（识别桥 → 句子槽 → 准入 → 字幕舞台 → 翻译/复核 → 历史/浮层/设置/模型管理）；**本轮只更新测试结论与根因修复方案，未修改任何源码、未修改任何测试期望**，等待确认后再实施。

> 重要更正（源码复核后撤回两项误判）：
> 1. **R2-1“录音 37 秒后静音”撤回，不是 App 缺陷**：测试源 `/tmp/rtcap-e2e/midnight_express.mp4` 自身从 36.780159s 到 55s 为全静音（18.22s）；会议录音 `录音.wav` 的静音从 37.218187s 开始，整体相对源音频偏移约 +0.44s（首段语音源 0.808–4.229s，录音 1.248–4.664s），与源素材完全对应。录音忠实于输入，后半段静音是源片尾部无对白。
> 2. **R2-8“AEC 文案与默认值不一致”撤回，无需修复**：`SettingsStore.swift:240` 为 `voiceProcessingOn = (defaults.object(forKey:) as? Bool) ?? false`，与设置页文案“默认关”（`SettingsGeneralPane.swift:50`）一致。日志 `voiceProcessing=true` 是本机偏好此前被开启后的持久化值，不是默认值写错。
> 3. **R2-2 的定性修正**：`style.json` 当前 `showSource=false`，界面本应只显示译文。截图 `07_play_14s.png` 不是“同一块残留英文原文”，而是上下两块：上方老句只显示中文译文；下方新句在等待翻译期间通过 `currentTarget = text` 把英文原文写进了**译文位**。它与 R2-3 是同一个根因。

---

## 一、结论总览（更正后）

| 编号 | 问题 | 第二轮结果 | 严重度 | 处理 |
|---|---|---|---|---|
| R2-1 | 单路会议录音约 37.2 秒后静音 | **撤回：素材尾部本身静音** | — | 不修复 |
| R2-2 | 关闭原文行时，译文位仍显示原文，出现中英两块同屏 | 复现（定性修正） | 高 | 与 R2-3 合并修复 |
| R2-3 | 译文出现原文语言（`No way.`→`No way.`） | 复现 | 高 | 合并修复 |
| R2-4 | 错译/生硬/漏词（`No way.`→“这真是一句。”；`…kidding m` 截断未译） | 复现并新增证据 | 高 | 翻译质量合同 + 独立复核 + ASR 终态完整性 |
| R2-5 | 双源采集 + 管线检查器把顶部栏挤爆 | 复现（有效置顶截图） | 中 | 自适应布局与最小宽度约束 |
| R2-6 | 停止后字幕舞台残留“…”占位 | 复现（历史标题本身无“…”） | 中 | 舞台状态机修复 |
| R2-7 | 模型管理已安装 5 个包全部标“当前使用”；禁用下载按钮仍是蓝色主按钮外观 | 复现 | 中 | 领域状态拆分 + 按钮状态投影 |
| R2-8 | 通用页 AEC 文案“默认关”与实际 on 不一致 | **撤回：文案与代码默认值一致** | — | 不修复 |
| R2-9 | 双源长会话外部麦克风 42 条全“现场”、35 条重复幻觉句 | 第一轮复现；第二轮 48 秒短会话未复现（仅 2 条正确分路记录） | 高 | ASR 重复/幻觉治理 + 音频回声路由 |

**核心根因一句话**：0.2.5 的翻译链路里，“译文还没准备好”与“译文就是原文”在数据模型上被压成同一个 `String`（原文占位）；字幕舞台又把“历史里有内容”当成“实时舞台有内容”；模型页把“某包内版本已激活”当成“运行时正在使用”；ASR 句子槽只按新 `seq` 就认为新句，不要求新的语音证据。四套状态全部缺少**明确的状态枚举/不变量**，调用点只能各自打补丁，于是同类问题从单路、双路、历史、浮层反复冒出来。

---

## 二、模拟真人操作流程（与第一轮一致）

1. **清理状态**：清空历史，确认主界面空状态正常。
2. **模型管理-已安装**：查看已安装包列表与“当前使用”标记、下载按钮状态。
3. **单路会议模式**：
   - 19:56:45 开始，播放 `/tmp/rtcap-e2e/midnight_express.mp4`（约 55 秒英文电影音频，尾部 18.2 秒静音）；
   - 19:58:52 暂停，19:59:14 继续，19:59:18 停止；
   - 产物：`~/Documents/实时翻译/会议/2026-12-29_19-56-45/`，`会议记录.txt` 14 句，`录音.wav` 106.826 秒。
4. **双源采集（电脑内部 + 外部，分开识别并标来源）**：
   - 20:00:21 开始，播放 `/tmp/rtcap-e2e/dual_hello.wav`（2.45 秒 “Hello, this is a dual source test.”）；
   - 20:01:11 停止，会话 48 秒；产物 `会议/2026-12-29_20-00-21/`，记录 2 句，录音 48.920 秒。
5. **界面挤压验证**：双源采集 + 打开管线检查器 + 置顶 App 截图并裁剪顶部栏。
6. **屏幕录制**：`screen_full.mov` 覆盖点击、单路播放与字幕浮层；截图前 `open -a "/Applications/实时翻译.app"` 置顶。

---

## 三、TestLens 判定结果（保留有效证据）

### 3.1 音频判定（`lfm3-omni-2b`）

| Run ID | 证据 | 判定 | 耗时 | 说明 |
|---|---|---|---|---|
| `C007EAC4-CE80-4907-9A36-C0763A90EC71` | `audio_single_0-30s.wav` | pass | 16.07s | 转写与测试音轨一致（Good evening everyone / The train leaves in 5 minutes / Can you send me the iPhone photos…） |
| `E44E60DA-DE6F-49DA-A790-294845CC24F1` | `audio_single_105-135s.wav` | uncertain | 31.75s | 该段对应源素材尾部静音，不是录音缺陷；TestLens 输出解析失败另记 |
| `28FA6930-C8B9-472E-9D5D-517B183389D6` | `audio_dual_full.wav` | uncertain | 22.29s | 模型输出非法枚举；ffmpeg 验证语音完整，录音文件本身正常 |

### 3.2 图片/局部裁剪判定（`qwen3-vl-4b` 交叉 `lfm3-omni-2b`）

| Run ID | 证据 | 模型 | 判定 | 说明 |
|---|---|---|---|---|
| `9EF49737-5165-4C95-AD81-34C5C9D58958` | `compact/07_play_14s_sub.jpg` | qwen3-vl-4b | fail | 字幕同时出现中文和英文；源码复核后确认是“老句中文块 + 新句原文占位块”，根因同 R2-3 |
| `51C7A3F0-F72C-4A92-85FD-DA39682D283E` | 同上 | lfm3-omni-2b | uncertain | 输出非法 JSON |
| `A5B911B1-B980-4069-B79F-737AE4FD8C36` | `compact/09_play_24s_sub.jpg` | qwen3-vl-4b | fail | “这真是一句。”为明显错译 |
| `F3E5BCED-6B55-4909-BB70-C0BD94185F79` | 同上 | lfm3-omni-2b | uncertain | 已识别出“这真是一句。”，但 verdict 格式不合法 |
| `8F0F6BCF-EB72-46F0-AA44-DC5FCE275243` | `compact/22_dual_result_crop.jpg` | qwen3-vl-4b | pass | 有“现场/电脑”标签；双源短会话分路正确 |
| `77A0CE29-BAD2-462D-A30D-1C9C8FBF5FCD` | `compact/23_dual_cramped_top.png` | qwen3-vl-4b | fail | 采集按钮只剩勾号，文字被挤没；人工核对还有“外…”截断与“会议模式”竖排 |

### 3.3 视频判定

| Run ID                                                                          | 证据                            | 结果        | 说明                                                                              |
| ------------------------------------------------------------------------------- | ----------------------------- | --------- | ------------------------------------------------------------------------------- |
| `3BCA0E7E-DBDA-4F6E-973E-203B08961B0B`                                          | `screen_clip_15-25.mp4`       | fail      | 拍到 Doubao Work 前台，证据选择不当                                                        |
| `DAFCD31D-D580-47A4-BD39-E151AAB9DB46`                                          | 同上                            | uncertain | lfm3 输出非法枚举                                                                     |
| `B62FC0D1-8942-440F-AB3C-5C08211260C3` / `1DD0CBCE-F96F-4D76-9EF8-C747529C597E` | 短片                            | 服务错误      | llama-server 500（`failed to process mtmd chunk` / `Compute error`），TestLens 侧问题 |
| `30304DA6-AD1C-4CE3-8D4A-BE0E3228D80D`                                          | `screen_clip_40-48_small.mp4` | uncertain | 模型完成推理但输出非法 JSON；人工看 `frame45.jpg` 确认底部字幕浮层正常显示“列车将在五分钟后发车，请抓紧。”                |

TestLens 工具限制：全模态模型易把 verdict 写成多枚举串联导致解析失败；视频推理服务不稳定。报告同时保留人工截图/ffmpeg 证据，不以 uncertain 当产品缺陷。

---

## 四、已确认问题详情与最小复现证据

### R2-2 / R2-3（D3，同一根因）关闭原文行时，译文位显示原文
- **现象**：`style.json` 中 `showSource=false`。播放到 14s 时，上方老句中文“我发来的照片是周五的苹果手机。”，下方新句只显示英文 `The Wi-Fi is down in Conference Room B.`；单路 `会议记录.txt` 中 `No way.` 的译文仍是 `No way.`。
- **证据**：`evidence2/07_play_14s.png`、`compact/07_play_14s_sub.jpg`；`会议/2026-12-29_19-56-45/会议记录.txt`；TestLens `9EF49737…` fail。
- **最小复现**：设置 › 字幕关闭“显示原文” → 开始监听英文语音 → 新句到达后、翻译返回前的 0.3–1s 内，译文位置出现英文原句；翻译返回“与原文相同”或不可用时，历史与屏幕都把原文写成译文。
- **证据链（源码）**：
  - `PipelineCoordinator.swift:735,750`：`stage.currentTarget = text`（用识别原文占位）
  - `PipelineCoordinator.swift:510`：`let shown = dst.isEmpty ? src : dst`（不可用译文退回原文写历史/屏显）
  - `RecognitionLane.swift:316,319`：`lane.currentTarget = text`（双车道同样占位）
  - `RecognitionLane.swift:503–505`：`commitLane` 不可用译文 `target = src`
  - `SentenceQueue.swift:415–442`：无可用译文时注明“先用原文上屏”，`stage.currentTarget = first.source`
  - `TranslationDispatcher.swift:710`：`finalTarget = usable ? clean : text`
  - `SubtitleStyle.swift:560–562` 注释明确写着“commit 会拿原文顶上(shown = source)”

### R2-4（D4）错译、生硬与截断未译
- **现象**：`No way.` 被译成“这真是一句。”；`You sent me the iPhone photos by Friday.` 漏译 “Can you” 后语义反转；`You have got to be kidding m` 截断成半个单词并保留英文；`Keep me at three thirty at the station.` 直译生硬。
- **证据**：会议记录、`compact/09_play_24s_sub.jpg`、TestLens `A5B911B1…` fail。
- **源码证据**：
  - `ProcessReviewer.swift:264–276`：`hasAbnormalLength` 仅在 `source.count >= 10` 时检查；`No way.`（7 字符）永远不命中。
  - `ProcessReviewer.swift:319–343`：`riskReasons` 只检查 ruleFlagged / lowConfidence / 数字时间 / 语言不匹配 / 长度 / 重复 / 短问句；普通短句返回 `[]`，**“这真是一句。”不会被送复核**。
  - 当前运行配置 `mtTransformerModel=qwen3.5-0.8b`、`reviewPreference=same-as-translation`：翻译和复核是同一个 0.8B 模型，存在相同盲区。
  - `asr_sentence_cutter.py:441–461` `_can_finalize` 只校验文本非空、声学证据和稳定确认，不校验英文尾词是否被截断；`You have got to be kidding m` 可成为 `stable_final`。

### R2-5（D5）双源 + 管线检查器顶部栏挤压
- **现象**：采集按钮文字消失只剩勾号、“分开识别并标来源”挤在中间、右侧“外…”截断、“会议模式”竖排换行；单路 + 检查器时也出现“✓ 电…”。
- **证据**：`23_dual_cramped_raised.png`、`compact/23_dual_cramped_top.png`、`compact/21_dual_layout_crop.png`；TestLens `77A0CE29…` fail。
- **源码证据**：`CaptureBarView.swift:24–89` 把标签、两个采集按钮、双源胶囊、外部采集提示（`.lineLimit(1)`）、Spacer、Divider、会议模式标签+说明+开关全部塞进一个 `HStack`；只有 `dualModePill` 有 `.fixedSize()`（153 行），采集按钮没有固定宽度或布局优先级；`WorkbenchRootView` 检查器 260–380、侧栏 150–230，窗口 1470 宽时中间栏被压到低于内容固有宽度。

### R2-6（D6）停止后字幕舞台残留“…”
- **现象**：单路/双源停止后主窗口字幕舞台仍显示“…”；AX 树读到“文本 … 历史记录”。源码核实 `HistoryListView.swift:28` 只有 `Text("历史记录")`，标题本身没有“…”；AX 里的“…”来自舞台占位文本合并。
- **证据**：`evidence2/20_app_raised.png`（停止状态）、`14_stopped.png`。
- **源码证据**：
  - `SubtitleStageView.swift:42–43`：`hasContent = !(model.currentSource.isEmpty && model.cues.isEmpty) || !model.laneCaptions.isEmpty`
  - `SessionController.stop()` 调 `stage.clearOnScreen()` 清空 `currentSource/currentTarget/laneCaptions`（`SubtitleStage.swift:467–496`），但 `model.cues` 历史仍在 → `hasContent` 仍为 true → 进入 `currentCaption`；
  - `SubtitleStageView.swift:58–72`：`showTarget` 为真且 `lines.target` 为空时画 `Text("…")`。

### R2-7（D7）模型管理状态展示不准确
- **现象**：已安装 5 个包全部标“当前使用”；“获取模型”里已安装包按钮被 `.disabled` 但仍是蓝色 `.borderedProminent` 外观。
- **证据**：`evidence2/01_model_installed.png`、`compact/01_model_installed.jpg`。
- **源码证据**：
  - `ModelPackRegistry.swift:135`：`InstalledModelPack.isActive = activeVersions[m.packID] == m.version`，语义只是“该 packID 下当前激活的版本”；
  - 5 个内置包是 5 个不同 `packID`，各自安装后都为 `true` → `ModelManagementView.swift:247` 对每个 `pack.isActive` 都画“当前使用”；
  - `ModelPackStore.swift:191` 的 `isPackInstalled` 也复用 `isActive`，把“当前版本”当“已安装”；
  - `ModelPackRegistry.swift:236–237` 的 `assetRows` 也按 `p.isActive` 排序，语义混用已扩散；
  - 可用包卡片使用 `.buttonStyle(.borderedProminent)` + `.disabled(installed)`，导致禁用态保留主按钮蓝色。

### R2-9（D1）双源长会话重复幻觉
- **现象**：第一轮双源长会话，现场麦克风产生 42 条记录且全标“现场”，其中 35 条重复 `This is three tables./这是三张桌子。`。第二轮 48 秒短会话仅 2 条（`现场 可以直接集成到现在那个 Cloud Code 吗？`、`电脑 This is a dual-source test.`），短会话不能证明已修复。
- **源码证据**：
  - `asr_sentence_cutter.py:472–518`：每次 `_finalize_slots` 对每个槽生成新的 `seq` 和独立 `SentenceEvent`；没有“上一次已定稿文本/音频区间是否已有新语音”的检查。
  - `SubtitleAdmissionService.swift:255–295` 第 5 条策略：“新 UtteranceKey + 新区间 → 接受，即使文本与历史某句完全一致（新实例新 mark）”。这是为合法重复语保留的规则，但幻觉句也被当成新实例全量放行。
  - `Resources/asr_bridge.py:780–834`：`process_qwen_block` 把每块解码全文交给句子槽；Qwen3 流式上下文要等 2.5s 静音才重置（`SilenceGate.RESET`）；音乐/噪声/回声被 Silero 判成语音时，模型可在旧上下文上反复吐同一句。
  - 回声层：`EchoGuard.swift:139–150` 只有同时满足“相关系数≥0.6 且麦克风能量 < 参考能量×0.8”才判回声；扬声器声音经麦克风收进来往往能量不低，条件不成立；`RecognitionLane.swift:445–455` 的兜底只是 ±3s 内**归一化文本完全相同**才丢现场句，ASR 文本稍有差异或幻觉就漏过。

### R2-1 / R2-8 撤回证据
- **R2-1**：`ffmpeg -af silencedetect`：
  - 源 `/tmp/rtcap-e2e/midnight_express.mp4`：首段语音 0.808027–4.228571s；`silence_start: 36.780159` → `silence_end: 55`（18.219841s 静音）。
  - 会议录音 `录音.wav`：首段语音 1.2475–4.664438s；`silence_start: 37.218187` → `silence_end: 106.6755`（69.457313s）；总长 106.826313s。静音起点 = 源静音起点 + 约 0.44s 启动偏移 ；录音比源长是等待/暂停期间的时间轴。结论：录音功能正常，不进入修复清单。
- **R2-8**：`SettingsStore.swift:240` 默认 `false`；`SettingsGeneralPane.swift:50` 文案“默认关”；`defaults read` 得到 `voiceProcessingOn = 1` 说明本机曾手动开启。结论：无需改代码；下轮测试前在测试脚本里 `defaults delete com.realtimecap.desktop voiceProcessingOn` 保持环境干净即可。

---

## 五、怎么改：根因修复方案（按问题给出，全部未实施）

> 总原则：修复必须落在**数据模型 / 状态机 / 接口契约 / 布局约束**层，不在渲染层过滤、不加关键词黑名单、不改旧测试期望、不吞异常、不靠超时/降级/重试掩盖。下面每条都列出禁止的补丁做法与不修复的复发路径。

### 方案 A：R2-2/R2-3 译文位不变量（P0，合并修复）

**现象 → 直接原因 → 根因**
- 现象：关闭原文行时英文进入译文位；历史 `No way.` 原样写入译文列。
- 直接原因：`PipelineCoordinator`、`RecognitionLane`、`SentenceQueue`、`TranslationDispatcher` 在“暂无可用译文”时把 `source` 赋给 `target`。
- 根本原因：`SubtitleStage.currentTarget`、`LaneCaption.target`、`Cue.target` 都是裸 `String`，“未翻译 / 翻译中 / 失败 / 正式译文”四种状态共用一个字段；上游把合同校验失败（`TranslationText.isUsableTranslation == false`）当成“空字符串”，下游再用 `src` 补空，导致**不变量“译文列只能出现目标语言合法译文”在数据模型上不可表达**。
- 触发条件：新句到达但翻译预览未返回；翻译返回照抄原文、夹带原文语言、空串、或与原文同形（`No way.`）；双车道定稿译文不可用；历史草稿补翻超时。
- 影响范围：主窗口舞台、字幕浮层、双车道字幕、历史列表/`会议记录.txt`、`SubtitleLog`、TTS 补念（若把原文当译文会念英文）。
- **为什么现有设计允许它发生**：`SubtitleStyle.swift:560` 注释已明说 `commit 会拿原文顶上(shown = source)`，并且双语去重逻辑专门为“target==source 的占位”做了容错；`TranslationText.isUsableTranslation` 只返回 Bool，调用方自行决定失败后填什么，于是各路径分别填 `src`。这不是某一行写错，而是“译文缺失”没有独立状态。

**根因假设与验证**
- H1（已验证，根因）：`target` 字段被当作“译文或原文占位”混用，存在 6 条独立赋值路径（上文源码证据），且 UI/历史共用。验证：全仓 grep `target = text / shown = dst.isEmpty ? src : dst / finalTarget = usable ? clean : text`，命中 `PipelineCoordinator:510,735,750`、`RecognitionLane:316,319,505`、`SentenceQueue:442`、`TranslationDispatcher:710`。
- H2（已排除）：以为浮层高度残留旧原文层。验证：`style.json` `showSource=false`；`SubtitleOverlay` 的旧块是冻结快照（`stage.outgoing`），截图是上下两块独立背景，下方块内容是新句 `currentTarget=text` 占位；不是旧层未清。

**候选方案**
- A 临时缓解（单独标记，不冒充根治）：UI/历史导出时对 `target` 再做一次语言检测，不合格就不显示或显示“翻译中…”。只能挡屏幕，不能挡 `Cue.target`、TTS、日志和后续新调用方；移除条件：B 完成后立即删除此过滤。
- **B 根因修复（推荐）**：在 `RTModel` 引入不可混用的译文槽值类型与状态机，把“原文占位”从类型上消灭。
- C 不修复风险：违反用户明确要求“译文不能出现原文的语言”；英文会被当作译文写入会议记录、历史、甚至朗读。

**推荐实现（最小充分，改动点与抽象层）**
1. **领域模型 `Sources/RTModel/TranslationText.swift`（或新文件 `TranslationSlot.swift`）**
   ```swift
   public enum TargetState: Equatable, Sendable {
       case pending(revision: Int)
       case provisional(text: String, revision: Int)
       case final(text: String, revision: Int, verified: Bool)
       case failed(reason: String, revision: Int)
   }
   public struct TranslationSlot: Equatable, Sendable {
       public let source: String
       public let targetLocale: String
       public private(set) var state: TargetState
       // 唯一构造入口：只有通过 languageViolation == nil 的文本才能进入 provisional/final
       public init(source: String, targetLocale: String)
       public mutating func applyPreview(_ text: String, revision: Int)
       public mutating func applyFinal(_ text: String, revision: Int, verified: Bool)
       public var displayableText: String?   // 仅 provisional/final 且通过语言合同
       public var isPending: Bool
   }
   ```
   所有对 `target` 的展示读取 `displayableText`，不再允许裸 `String` 赋值。`TranslationText.languageViolation` 作为构造不变量唯一入口保留。
2. **字幕舞台 `Sources/RTPipeline/SubtitleStage.swift`**
   - 用单个 `DisplayedSentence` 值类型替换 `currentSource/currentTarget/currentOrigin/...` 这些分别 `didSet → pushOverlayContent()` 的字段（一次 `@Published var activeSentence: DisplayedSentence?` 原子更新，一次推浮层/视图）。双车道 `LaneCaption` 同样持有 `TranslationSlot`。
   - 屏显契约：**新句只有在 `displayableText != nil` 时才替换当前块**。翻译预览未到时继续保留上一句完整块（老句不丢、不塞英文）；若句已终态仍无可用译文，译文位显示目标语言的“翻译中…”/“翻译失败”（`isPending` 状态渲染），**绝不显示 source**。这同时消除 `07_play_14s` 的“中文老句 + 英文新句”闪动。
   - `showSource=true` 时原文行独立由 `source` 渲染，译文行仍只受 `TranslationSlot` 控制；`showSource=false` 时原文不进任何行。
3. **删除所有原文回填，改为状态流转**
   - `PipelineCoordinator.swift:735,750`：不再 `stage.currentTarget = text`；改为 `slot = .pending`，翻译预览/终态经 `applyPreview/applyFinal`。
   - `PipelineCoordinator.swift:510`：`shown = dst.isEmpty ? src : dst` 改为 `dst`；`Cue` 改用 `TranslationSlot`/`targetState`，历史行在无译文时 `target=""` 且 `targetState=.pending/.failed`，列表显示“翻译中…”/“翻译失败”，不把 source 伪装成译文；`会议记录.txt` 同样只输出合法译文列（可为空或标注未译）。
   - `RecognitionLane.swift:316,319,505`、`SentenceQueue.swift:442`、`TranslationDispatcher.swift:710`：同规则，双车道和队列全部走 `TranslationSlot`。
   - `SubtitleStageView`/`SubtitleOverlay`/`SubtitleStyle.lines`：`lines(target:source:)` 改为接收 `TranslationSlot` 或 `targetText: String?`，移除“target==source 去重”的占位容错（该容错本身是缺陷的补偿）。
4. **防止旧结果回写**：`applyPreview/applyFinal` 同时校验 `sentenceID + revision + source + utteranceKey`，旧句译文只能改对应槽，不允许写进新句槽（现有 `TranslationDispatcher` 有部分校验，统一收口到 `TranslationSlot.apply` 的 revision 单调规则）。

**改动文件（计划）**
- 新增/改：`Sources/RTModel/TranslationSlot.swift`（新）
- `Sources/RTPipeline/SubtitleStage.swift`、`PipelineCoordinator.swift`、`RecognitionLane.swift`、`SentenceQueue.swift`、`TranslationDispatcher.swift`、`CueRecorder.swift`、`SubtitleLog.swift`
- `Sources/RTUI/Views/SubtitleStageView.swift`、`HistoryListView.swift`、`SubtitleOverlay.swift`、`Sources/RTStyle/SubtitleStyle.swift`
- 兼容旧接口：保留只读 `currentTarget: String` 计算属性给旧探针/测试，值来自 `activeSentence?.slot.displayableText ?? ""`，不再有 setter 写原文。

**测试（新增，禁止改旧期望来变绿）**
- 原始失败用例：`showSource=false`、`source="No way."`、翻译输出 `"No way."` → `TranslationSlot.applyFinal` 拒绝（languageViolation），屏幕/历史/日志 target 均不是 `"No way."`；状态为 `.failed` 或 `.pending`。
- 原始截图场景：句子 A 已有中文译文，句子 B 预览未返回 → 舞台仍显示 A；B 返回中文预览后才替换为 B（或显示目标语言占位），过程中不存在英文块。
- 变体 1：翻译输出空串/纯空白。
- 变体 2：翻译输出夹带英文 `"这是测试 Hello world"`（中文目标）→ 拒绝。
- 变体 3：语言无关文本 `"3:30"` → 允许作为译文。
- 变体 4：`showSource=true` 时双语正常显示，但 target 行仍然只能是合法译文，source 行只在原文行。
- 变体 5：双车道（电脑/现场）各自 pending/translated 状态互不串位。
- 变体 6：迟到的复核 FIX 只更新 `sentenceID+revision+source` 匹配的句，旧句不覆盖新句。
- 不变量/回归测试：
  1. 对任意可显示状态，`targetState` 为 `.provisional/.final` 时 `TranslationText.languageViolation(source: target, targetLocale:) == nil`；
  2. 非语言中性原文时，`Cue.target`、`SubtitleLog` 译文列、`会议记录.txt` 译文列永不等于 `source`；
  3. 一次句子更新只产生一次舞台快照（无半更新中间态可见）；
  4. stop/pause 期间不会因为 pending 槽生成新历史行。
- 验收命令：`swift test --filter TranslationSlotTests`、`SubtitleDisplayInvariantTests` + 原有 `TranslationLanguageContractTests`、`TranslationContractTests` 全绿（不允许删除断言）。

**为何治本 / 若打补丁未来如何复发**
- 治本：类型上禁止 source 放入 target，所有显示/历史/日志共用同一槽状态；新调用方编译期就无法把原文塞进译文。
- 若只在 UI 过滤：下一轮历史导出、TTS、新加的通道（如会议记录、通知）仍会拿到 `src`；或在浮层修了、主窗口还漏。

---

### 方案 B：R2-4 翻译/复核正确率与 ASR 终态完整性（P0）

**现象 → 直接原因 → 根因**
- 现象：`No way.`→“这真是一句。”被接受；`You have got to be kidding m` 以半个单词定稿并保留英文；`You sent me…` 漏主语语义反转。
- 直接原因：
  1. 短句不触发复核：`ProcessReviewer.riskReasons` 对 7 字符的 `No way.` 只做重复/问句/长度（且长度检查要求 source≥10）等规则，返回空数组，`scheduleTranslationReview` 直接 return；`reviewBudget` 还会以 25% 预算跳过部分句子；复核模型与翻译模型同是 `qwen3.5-0.8b`（`reviewPreference=same-as-translation`）。
  2. ASR `_can_finalize` 没有英文词尾完整性约束；Qwen3 流式未完成右上下文时 `stable_final` 可以是 `…kidding m`。
- 根本原因：质量评估被做成“事后规则抽样”，不是**提交前必须满足的语义/完整性合同**；确定性规则只能抓格式异常，抓不到短句语义错；同模型自复核与翻译共享同一盲区。ASR 合同只要求“非空且有语音证据”，不要求词法完整。
- 触发条件：任何短口语、习语、反义疑问、口语缩略；翻译模型能力不足或上下文缺失；ASR 在句末解码预算不足/流式右上下文不足。
- 影响范围：所有翻译字幕与历史记录；越短的常用口语越容易漏检（因为规则几乎都按长度/模式触发）。
- **为什么现有设计允许它发生**：`riskReasons` 明确以“普通清晰短句不触发复核”为省算力策略（`ProcessReviewer.swift:318` 注释），预算默认每 4 句最多 1 条；系统没有“最终译文必须是独立复核过或标明未复核”的状态字段。`validateCorrection` 只验证候选格式/长度，不对原译文做语义判定。

**根因假设与验证**
- H1（已验证）：`No way.` 未进复核且同模型无法自纠。验证：`hasAbnormalLength` 对 source<10 直接 false；`riskReasons` 无任何命中；当前 `reviewPreference=same-as-translation`、`mtTransformerModel=qwen3.5-0.8b`。
- H2（已验证）：截断 final 来自 ASR 合同缺失。验证：日志/记录存在 `You have got to be kidding m`；`asr_sentence_cutter.py:_can_finalize` 仅查 `has_valid_text`、声学证据、stable 确认；`flush_qwen_endpoint` 依赖 `finish_streaming` 输出，未做词尾完整性检查/右上下文补解码。
- H3（排除）：不是 `TranslationText` 语言合同失效。`No way.`→`No way.` 会被 `languageViolation` 判“照抄原文”；问题在于拒绝后没有重新翻译/复核路径，反而走了方案 A 的原文回填。

**候选方案**
- A 临时缓解：把 `"这真是一句"` 之类加入黑名单或套句型模板。只挡已知样本，换一句口语即复发；**禁止作为主方案**。可临时在下轮测试中把复核预算调到 100% 观察，但不算修复。
- **B 根因修复（推荐）**：分两条合同处理。
  1. **翻译质量合同（独立复核）**
     - 引入 `ReviewDecision`（`pass` / `fix(String)` / `unsure` / `notRun`）并存入 `Cue`/`TranslationSlot`；所有 `final` 译文必须经过复核（用户可在设置关闭复核，关闭时 UI 明示“未复核”）。
     - 复核模型必须独立于翻译模型：默认 `reviewPreference = .fixed(.qwen3_4b_official)`（本机已安装 4B 时）；`sameAsTranslation` 保留但 UI 明确写“同模型快速复核，不保证纠错”，不能作为准确率验收口径。4B 复核和 0.8B 翻译并行/异步执行，不阻塞首屏；复核队列改为按风险优先（短句/口语/数字/专名/低置信度优先），**不再用 25% 比例预算把风险句直接丢掉**；低优先级普通长句可在过载时降级为 `notRun` 并在设置统计中显示。
     - 复核器输入补齐：原文、上下文上一句、译文、术语表、目标语言；输出结构化 `VERDICT(FIX/PASS/UNSURE) + 完整译文 + CONFIDENCE`；采纳前仍走 `TranslationText.languageViolation` + `ProcessReviewer.validateCorrection`；`UNSURE` 不假装通过，保留译文并标 `degraded=true`（块上小徽标可提示），随后可提高优先级再复核一次。
     - 对极短口语（≤6 词）增加**双译一致性检查**：同一源句用两个不同提示（直译/口语意译）各翻一次，若目标文本差异超过编辑阈值或语言合同失败，送复核模型裁决；这一步只对极短句（占比小），不拖慢长句主链路。
     - 速度保障：复核只处理 `final`（非 provisional）；相同 `source+revision+route` 结果缓存；复核异步写回同 `sentenceID+revision` 槽；UI 原地换字不闪。复核模型常驻加载一次，不每句起进程。
  2. **ASR 终态完整性合同（桥 + 句子槽）**
     - `asr_bridge.py`：静音端点收尾统一走 `finish_streaming`，在 `finish` 前补 0.4–0.6s 右上下文静音再解码，取 `raw_text` 完整句；不要用未完成右上下文的 `stable_text` 前缀定稿。
     - `asr_sentence_cutter.py:_can_finalize`：增加 `tail_complete` 证据——拉丁语文本必须以句末标点/闭合引号结尾，或以完整单词结尾且具备最低无声时长；`kidding m` 这种最后一个词长度 1 且前面是空格、无标点的候选判为未完成，继续等下一 decode；如果是真正的单字母词/缩写（如 “a”, “I”, “U.S.”）由词表/大写规则放行。该判断放在 ASR 句子槽层，不在翻译层补救。
     - App 侧 `RecognitionLane`/`PipelineCoordinator` 对 `stable_final` 只接收携带 `tail_complete == true` 的事件；不完整候选继续显示 provisional，等桥端补齐。
- C 不修复风险：错误译文进入会议记录与字幕；用户无法信任翻译；截断句会引发更多不可预测错译。

**改动文件（计划）**
- `Resources/asr_bridge.py`、`Resources/asr_sentence_cutter.py`、`Sources/RTASR/LocalASR.swift`（事件解码/字段）
- `Sources/RTVerify/ProcessReviewer.swift`（决策协议/覆盖策略）、`Sources/RTVerify/ProcessVerifier.swift`
- `Sources/RTPipeline/TranslationDispatcher.swift`、`ProcessGateAdapter.swift`、`SubtitleStage.swift`
- `Sources/RTTranslation/LocalLLMTranslator.swift`、`PromptLibrary.swift`（双语提示模板）
- `Sources/RTModels/ModelPackRegistry.swift` / `SettingsStore.swift`（复核默认模型与 UI 标注）

**测试（新增，真实模型 + 桩双套）**
- 原始失败用例：
  1. `source="No way."`，翻译桩返回 `"这真是一句。"`，复核桩（独立模型）返回 `FIX: 不可能。` → 最终屏显/历史为 `不可能。`；若复核返回 `UNSURE` → 标记 degraded，但绝不回退成英文。
  2. `source="No way."`，翻译桩返回 `"No way."` → 语言合同拒绝，不进入 final，进入失败/重新翻译流程，屏显不出现英文。
  3. `source="You have got to be kidding m"` 的 ASR final 事件 → 被 `tail_complete` 拒绝，不产生历史；`finish` 后 `"You have got to be kidding me."` 才定稿并翻译。
- 变体 1：短感叹 `No way.` 正确译 `不可能。` → PASS，不误报。
- 变体 2：习语 `Break a leg.` → 独立复核检查语义，接受 `祝你好运。`。
- 变体 3：语言无关 `3:30` → 不触发复核也不判语言失败。
- 变体 4：复核候选夹带英文/空/与原译相同 → `applyReview` 拒绝，保留原译并标未采纳原因。
- 变体 5：旧 revision 的复核结果晚到 → 不覆盖新句。
- 变体 6：双车道中一条句子复核 FIX → 只更新对应 lane 的 `sentenceID+revision`，不切活跃车道。
- 变体 7：ASR `"I"` / `"U.S."` / `"OK."` 等合法短尾不被 `tail_complete` 误杀。
- 不变量测试：
  1. 复核开启时，任何 `final` 必须伴随 `ReviewDecision != .notRun`；
  2. `ReviewDecision.fix` 采纳后必须再次通过 `languageViolation` 与 `validateCorrection`；
  3. 复核结果应用条件必须同时匹配 `sentenceID + revision + source`（已有部分校验，补 `utteranceKey`）；
  4. 短句（≤6 词）复核覆盖率 100%（预算不得跳过）；
  5. 截断词尾候选不得进入 `stable_final`。
- 性能基准：同一测试片 55s，记录首屏延迟、复核队列等待、端到端 P95；复核在后台不得让首屏多等超过设定阈值（例如 100ms），不达标先查复核是否抢锁/抢模型内存。

**为何治本 / 若打补丁如何复发**
- 治本：把“语义正确”从启发式规则变成独立模型复核决策，把“词完整”变成 ASR 终态合同；状态和调用方都必须遵守。
- 若只加黑名单或只调预算：新错译（任何一句没被规则命中的短句）立即复发；同模型自复核仍会一起错；ASR 截断仍会送入翻译。

---

### 方案 C：R2-5 顶部栏与检查器布局（P1）

**现象 → 直接原因 → 根因**
- 现象：双源 + 检查器时采集按钮只剩勾号、提示“外…”截断、会议模式竖排。
- 直接原因：`CaptureBarView` 单行 `HStack` 所有控件无优先级；检查器占 260–380、侧栏占 150–230 后中间栏不足；`lineLimit(1)` 把文字压没；按钮没有 `.fixedSize(horizontal: true)`。
- 根本原因：界面没有**响应式布局状态/最小宽度合同**——只有单行固定排布，没有“宽度不足切换双行”的状态；窗口最小宽度没有约束到“侧栏 + 内容栏最小宽 + 检查器”的总和；关键操作按钮和说明文本没有可压缩优先级。
- 触发条件：窗口宽度在 1470 左右及以下，同时打开检查器；双源按钮 + 胶囊 + 提示同时出现；会议由“保留录音与记录”长文案。
- 影响范围：顶部核心操作不可读/不可辨认，用户可能误改采集源或看不出当前状态。
- **为什么现有设计允许**：`CaptureBarView.swift:24–89` 中 `HStack` 自己就是唯一布局，没有任何 `ViewThatFits`/`Layout`/宽度断点；`WorkbenchRootView` 的 inspector 最小宽 260、侧栏最小 150 与 `CaptureBar` 固有宽度未联动；`.fixedSize` 只加在 `dualModePill` 上，反而让其他控件先被压缩。

**候选方案**
- A 临时缓解：把提示文案 `.help` 收进 tooltip / 把会议说明隐藏。只能缓解文字长度，窗口再窄或本地化变长仍复发。
- **B 根因修复（推荐）**：在 UI 层建响应式布局状态，并用可测试的宽度预算约束。
  1. `CaptureBarView` 拆成 `CaptureControlsGroup`（标签 + 两采集按钮 + 双源胶囊）与 `MeetingGroup`（标签 + 说明 + 开关）。用 `ViewThatFits(in: .horizontal)` 或 `GeometryReader` + 宽度断点：
     - 宽布局（≥ 内容栏 `minSingleRowWidth`）：单行，与现状一致；
     - 窄布局：两行——第一行采集组（按钮 `.fixedSize(horizontal: true)` 保证文字完整、双源胶囊可换行到第二行或右侧），第二行会议模式 + 提示（`ViewThatFits` 把提示收进 `.help`）；所有按钮保持可点击面积。
  2. `WorkbenchRootView`：设置 `contentMinWidth`（如 920）并给窗口 `frame(minWidth: max(windowMin, sidebarMin + contentMinWidth + inspectorMin))`；检查器在窗口宽度 < 阈值时从固定列改为可折叠/overlay，或默认不自动展开；不让内容栏被压到低于按钮组固有宽度。
  3. 文本优先级：采集按钮/会议模式标签 `.layoutPriority(1)` + `.fixedSize(horizontal: true)`；说明文本优先级 0、可截断或换行；不要把关键按钮交给 SwiftUI 默认先压文字。
  4. 不靠缩小字号/删功能：所有标签用语义字体，禁用态仍完整显示文字。
- C 不修复风险：核心采集源/会议模式状态不可读，误操作；外接显示器小窗口更严重。

**改动文件（计划）**
- `Sources/RTUI/Views/CaptureBarView.swift`（拆组 + 响应式）
- `Sources/RTUI/Views/WorkbenchRootView.swift` / `MainWindow.swift`（最小宽度、检查器可折叠策略）
- 只涉及 UI 层，不改业务状态。

**测试**
- 原始失败用例：窗口 1470 宽、双源、检查器打开 → 渲染托管视图（`NSHostingView` + `ImageRenderer` 或现有 UI 探针）测量每个按钮的 `intrinsicContentWidth` 与实际 frame，断言文字完整、不出现省略号；“会议模式”单行。
- 变体 1：单路 + 检查器开；
- 变体 2：双源 + 检查器关；
- 变体 3：窗口 1180/1280/1470/1920 四档；
- 变体 4：会议模式文案三种状态（关/开/运行中锁定）与中英文长度；
- 变体 5：底部状态栏/提示存在时；
- 不变量：窗口宽度 ≥ 最小宽度时，所有关键控件的实际宽度 ≥ 其文字固有宽度 + padding；窗口再小时由窗口最小宽度兜底，不出现竖排单字/省略号。回归：保留现有截图对比，允许布局从单行变双行但不允许删控件。

**为何治本 / 若打补丁如何复发**
- 治本：布局有了宽度预算和断点状态，任何新控件加入时走同一策略。
- 若只调 `.lineLimit` 或缩字体：系统字号变化、中文/英文文案变化或检查器宽度调整会再次挤爆。

---

### 方案 D：R2-6 停止后舞台占位（P1）

**现象 → 直接原因 → 根因**
- 现象：停止后主窗口字幕舞台仍显示“…”；AX 树把舞台占位与历史标题连起来读成“文本 … 历史记录”。
- 直接原因：`SubtitleStageView.hasContent` 把 `model.cues`（历史）当作舞台是否有内容的判断条件；停止时 `clearOnScreen()` 清了 `currentSource/currentTarget/laneCaptions`，但历史仍在 → 进入 `currentCaption`，`showTarget=true` 且 target 空 → 画 `Text("…")`。
- 根本原因：字幕舞台没有独立“存活状态”（idle/listening/paused/stopped）与“是否正在等待译文”的状态；视图用“历史/舞台混合状态”推断是否显示占位，导致占位在停止后仍合法地出现。
- 触发条件：只要有过历史记录，停止监听、暂停、清屏后都会触发；双源停止后 laneCaptions 清空同样走到主路 `currentCaption`。
- 影响范围：误导用户以为还在监听/卡住；字幕区空状态不干净。
- **为什么现有设计允许**：`hasContent` 是一个视图级组合布尔值，把 `cues` 和 `currentSource` 混在一起；`SubtitleStage` 没有对外暴露 `isLive/displayState`；`Text("…")` 的渲染条件只判断 `showTarget && lines.target.isEmpty`，不知道当前是否“正在翻译”或“已停止”。

**候选方案**
- A 临时缓解：停止时把 `model.cues` 临时清空或视图里判断 `!model.isRunning` 隐藏“…” → 会把历史也清掉/逻辑分散，属于指标式补丁。
- **B 根因修复（推荐）**：
  1. `SubtitleStage` 增加显式状态 `public enum DisplayState { case idle, live, paused, stopped }`（或由 `SessionController` 注入统一 `StageLifecycle`），`activeSentence: DisplayedSentence?` 为唯一实时数据源；`clearOnScreen()` 原子设置 `.idle` + `activeSentence=nil`，清空 lane 活跃句；历史 `cues` 与舞台完全解耦。
  2. `SubtitleStageView.hasContent` 只看 `activeSentence`（或 lane 活跃句）是否存在，**不再看 `model.cues`**；有历史但未在监听时显示明确的空状态（如“开始监听后字幕会显示在这里”）。`Text("…")` 只在 `displayState == .live && activeSentence?.slot.isPending == true && showTarget` 时渲染；停止/暂停/失败一律不渲染占位。
  3. 清理 `HistoryListView` 的 AX 混合：舞台与历史容器加独立 accessibilityIdentifier/元素，避免 AX 把舞台占位并进历史标题；`历史记录` 标题源码无需改。
- C 不修复风险：每次停止都出现假“加载中”，用户反复怀疑 App 卡住；占位还可能被误认为新句。

**改动文件（计划）**
- `Sources/RTPipeline/SubtitleStage.swift`、`SessionController.swift`（状态注入）
- `Sources/RTUI/Views/SubtitleStageView.swift`、`LiveTranslationView.swift`（如果它读 `hasContent`/`cues` 的同款判断）
- 新增无障碍标识，不改业务翻译链路。

**测试**
- 原始失败用例：写入 2 条 `Cue`，停止会话 → `stage.displayState == .idle`、`activeSentence == nil`，视图无 `…`，历史仍显示 2 条。
- 变体 1：正在翻译（pending）时停止 → 清空且无“…”；
- 变体 2：暂停状态 → 不显示“…”；继续后新句正常；
- 变体 3：双源停止（laneCaptions 清空）→ 不回落主路占位；
- 变体 4：浮层预览结束 → 恢复时无残留“…”；
- 变体 5：历史为空/非空两种停止态。
- 不变量：`displayState != .live` 时视图树不存在占位 `Text("…")`；`cues.isEmpty` 不再参与舞台是否显示判断；停止操作只产生一次状态转换。

**为何治本 / 若打补丁如何复发**
- 治本：舞台状态成为显式状态机，视图只投影状态，不猜历史。
- 若只在 `hasContent` 加 `|| !model.isRunning`：下次暂停、预览、双源 lane 清空、重播会从另一条路径复发。

---

### 方案 E：R2-7 模型管理“当前使用”与下载按钮状态（P1）

**现象 → 直接原因 → 根因**
- 现象：5 个已安装包全标“当前使用”；“获取模型”中已安装按钮禁用但蓝色可点外观。
- 直接原因：`InstalledModelPack.isActive` 表示“该 packID 下激活的是这个版本”，`ModelManagementView.swift:247` 直接把它画成“当前使用”；5 个内置包各有独立 `packID`，所以 5 个都 `isActive=true`。`isPackInstalled`/`assetRows` 也复用该字段造成语义扩散；可用包卡片只用 `.disabled` 表达已安装。
- 根本原因：领域模型缺少“安装/版本状态”与“运行时被选中使用”的区分；`isActive` 是**每 packID 作用域**的槽位，却被 UI 当**全局运行时占用**；按钮状态没有独立状态枚举，用 disabled 冒充视觉状态。
- 触发条件：安装超过 1 个包（尤其同时装标准/高精度/无审查/兜底）；运行模式切换；模型组件被设为默认；回滚旧版本后旧包也会被当“当前使用/历史版本”混淆。
- 影响范围：用户无法知道当前识别/翻译/复核实际加载哪个文件，容易误删/误切换；下载按钮看似可点却点不动。
- **为什么现有设计允许**：`activeVersions[packID]` 字典本身只表达“每包当前版本”，`InstalledModelPack` 把布尔值命名成 `isActive`，没有第二层“当前配置选择”（`ModelDefaults`: runMode/asrTransformer/asrFallback/mtTransformer/reviewPreference）；UI 只能拿 `isActive` 充数。按钮用 `.buttonStyle(.borderedProminent)` 固定蓝色，再 `.disabled(true)` 不换样式，SwiftUI 只降低透明度仍保留主按钮外观。

**候选方案**
- A 临时缓解：只把文案从“当前使用”改为“当前版本”。能减少误解，但用户仍不知道运行时选的是哪个；且 `isPackInstalled` 语义问题仍在。
- **B 根因修复（推荐）**：拆分两个领域概念，UI 只读投影。
  1. `InstalledModelPack`：`isActive` 改名/语义限定为 `isActiveVersionOfPack`（或 `versionStatus: .active / .historical`），表示“该 packID 的当前安装版本”；`isPackInstalled(pack)` 改为 `installedPacks.contains { $0.manifest.packID == pack.id }` 并区分任意版本存在 vs 当前版本可读。
  2. 新增 `ModelRuntimeUsage`（在 `RTModels` 或 `AppModel` 投影）由 `currentModelDefaults` 计算：
     - `runMode == .fallbackOnly` → 只算兜底链路，不把 transformer 识别/翻译包算在用；
     - 否则按 `asrTransformer`、`mtTransformer`、`reviewModel`（`reviewPreference` 解析后的模型）映射到 `(role, modelID)`；
     - 每个 pack 只要有任一组件匹配 `(role, modelID)` 且已安装当前版本 → `usedRoles: [ModelComponentRole]`；**允许多个包同时“正在使用”**，但徽标显示“正在使用：识别/翻译/复核”具体角色；
     - 兜底包单独显示“兜底待命”（auto 模式）或“兜底正在使用”（fallbackOnly），不抢“当前使用”。
  3. `ModelManagementView.swift:241–287`：`installedPackCard` 根据 `usage.usedRoles` 显示角色化徽标；历史版本只显示“历史版本”；不再用 `pack.isActive` 直接画“当前使用”。
  4. 下载卡片建模 `PackCardState`：`.downloadable`（主按钮）、`.installed`（普通 Label/“已安装”次级样式，不显示可点按钮）、`.runningBusy`（禁用并说明“先停止翻译”）、`.noLink`（显示配置 `models_link.json` 原因）。颜色/buttonStyle 由 state 决定，不依赖 `.disabled` 的弱化。
  5. 复核默认模型切换后同步刷新 usage（`setDefault` 之后 `refresh()` 已调用，补投影重建）。
- C 不修复风险：用户分不清当前加载的模型，可能删掉正在用的包/误以为无审查模型在用；下载按钮误导。

**改动文件（计划）**
- `Sources/RTModels/ModelPackRegistry.swift`、`ModelPackStore.swift`、`ModelPack.swift`
- `Sources/RTUI/Views/ModelManagementView.swift`
- `Sources/RTCapApp/AppModel.swift`（`currentModelDefaults` 投影）

**测试**
- 原始失败用例：5 个包全安装、当前配置 `asrTransformer=qwen3-asr-1.7b`、`mtTransformer=qwen3.5-0.8b`、`review=sameAsTranslation`、`runMode != fallbackOnly` → 仅包含这两个组件的包显示“正在使用：识别/翻译”；其他包显示“已安装”，不得 5 个全“当前使用”。
- 变体 1：切到 4B 翻译 / 固定 4B 复核 → 使用徽标迁移，旧包自动变“已安装”。
- 变体 2：`runMode == .fallbackOnly` → 只有兜底包“正在使用”，普通包为“已安装”。
- 变体 3：同一 packID 装了两个版本 → 只有 active 版本“已安装当前版本”，另一个“历史版本”。
- 变体 4：包已安装但文件缺失 → 不算运行时使用，提示可重新下载。
- 变体 5：下载卡片四态按钮文案/样式/可点性。
- 不变量：`usage.usedRoles` 与 `currentModelDefaults` 逐项一致；不存在仅由 `pack.isActive` 驱动的“正在使用”徽标；同一 packID 至多一个 active 版本，但全局可多个 pack 同时被不同角色使用。

**为何治本 / 若打补丁如何复发**
- 治本：把“包内版本激活”和“运行时角色占用”拆成两个领域值，任何新 UI（状态栏、导出、场景预设）读同一投影。
- 若只改徽标文案：`isPackInstalled`、`assetRows` 排序仍会把语义扩散到下个功能；新增“当前使用”入口再犯。

---

### 方案 F：R2-9 双源长会话重复幻觉（P0，回归重点）

**现象 → 直接原因 → 根因**
- 现象：第一轮双源长会话外部麦克风 42 条全标“现场”，35 条重复 `This is three tables./这是三张桌子。`；第二轮 48 秒短双源仅 2 条正确分路记录，无法证明长会话修复。
- 直接原因：
  1. 句子槽每定稿一次就给新 `seq`，没有“本次定稿相对上次定稿是否有新语音/新内容”的约束；准入策略明确允许新 key 的同文句，落进历史。
  2. Qwen3 流式状态保留 30s 上下文；噪声/音乐被 VAD 判为语音时，解码器可重复吐同一句；`process_qwen_block` 每块全文进槽。
  3. 双源回声保护：`EchoGuard` 需同时“高相关 + mic 能量 < 参考×0.8”，扬声器稍大声/房间反射就不触发；之后仅靠 `isEchoDuplicateForMic` 的 ±3s 精确文本相同判断，ASR 稍有差异或幻觉就绕过去。
- 根本原因：
  1. ASR 产出合同只认“模型输出文本 + 新 seq”，不要求**声学新颖性**（新语音证据、新的音频区间）和**重复检查**；把“新实例”误当成“新话语”。
  2. 双源回声分离发生在 ASR 之后的文本层（且是精确匹配），没有在音频路由层把回声压制/分离，麦克风通道与系统通道会同时识别同一段声音。
- 触发条件：双源（电脑内部 + 外部）同时开；播放长视频/音乐或外部环境持续噪声；扬声器外放被麦克风拾取；静音段被 VAD 误判或模型循环。短会话（48s）不一定触发。
- 影响范围：重复幻觉刷屏、错误历史、模型/内存浪费、来源标签失真（全成“现场”）；长会议不可用。
- **为什么现有设计允许**：`SubtitleAdmissionService.admit` 第 5 条刻意“同文新 key 放行”，防误杀合法重复话（如连续说两次“Thank you”），但没有任何“声学新颖性”字段供准入判断，只能放行；回声门用固定能量比是早期简化，测试只覆盖单路/短双源；`SentenceCutter` 也没有 last-final 记忆。

**根因假设与验证**
- H1（已验证，主因）：句子槽没有重复/新颖性护栏。验证：`_emit_batch` 生成新 seq；`admit` 对同文新 key 直接 accept；第一轮历史 35 条同文不同 mark。
- H2（已验证，放大因素）：音频回声路由不充分。验证：`EchoGuard.swift` 能量比条件；`RecognitionLane.isEchoDuplicateForMic` 仅精确文本 + ±3s；第一轮 42 条全现场，说明多来自麦克风路。
- H3（待长会话复测确认）：Qwen3 在噪声上输出循环短语的触发概率受上下文长度和重置策略影响。验证：用同一 55s 音频循环 5 分钟，开启 `debug_levels` 记录 `full/stable/slots` 与 `voiced/prob`，观察重复句出现前后的 VAD 概率与解码文本。

**候选方案**
- A 临时缓解（明确标记）：在 UI/历史层丢弃与上一条完全相同的文本，或把静音 reset 阈值从 2.5s 缩短为 1s。只能压制显示/增加重置频率，不能阻止模型重复解码、翻译浪费和来源错误；根治上线后移除。
- **B 根因修复（推荐）**：双层合同——ASR 端“只有新语音证据才允许新 final + 重复循环复位”，音频端“回声在进入 ASR 前分离/抑制”。
  1. **句子槽状态机（`asr_sentence_cutter.py`）**
     - 记录 `last_final_text`、`last_final_audio_end_ms`、`last_final_voiced_ms`；
     - 新槽/待定稿文本规范化后与 `last_final_text` 相同，且其独立新增 `voiced_ms` 不足（例如 <300ms）或新增音频跨度不足（例如 <0.6s）→ 判为模型重复回声：不产出 final（或合并进上一句），增加 `repeat_final_streak`；连续 2 次触发则 `reset_stream_context`（或桥侧 `_reset_stream_context`）清掉 Qwen3 状态并记录日志；
     - **合法重复**：若新词相同但新增音频区间有足够新的 voiced_ms（≥300ms）且 `audio_start_ms >= last_final_audio_end_ms` 不重叠 → 正常定稿；不按文本黑名单封杀；
     - 每个槽的 `voiced_ms` 只累计本槽区间新增语音，不用 epoch 累计值；`_consume_voice_delta` 需要按 final 边界重置基线，避免上一句语音给下一句“续命”。
  2. **音频路由/回声（`EchoGuard.swift` + `CaptureSession.swift` / `AudioInputStateMachine`）**
     - 用自适应回声估计替代固定 `micEnergy < refEnergy×0.8`：对参考块做延迟搜索并估计回声增益，按 gain 预测麦克风中的回声分量，计算残差；高相关且残差能量低 → 压制；残差明显高于预测 → 保留为近端人声。实现为块级 NLMS/频域自适应滤波（20ms 块、300ms 延迟窗口），单测覆盖 mic 能量为 ref 的 0.3×/1.0×/2.0×。
     - 双源且系统 tap 活跃时：如果麦克风块被判为回声主导（残差比低于阈值），**不把它送入/继续送入识别车道**（在路由层丢/标记，不是等 ASR 出字再按文本去重）；只有近端人声残差才喂 mic 车道。
     - `voiceProcessingOn` 开启时优先使用系统 AEC 输出作为 mic 输入，`EchoGuard` 处理残余回声；默认关闭保持不变（R2-8 已撤回）。
     - 保留 `isEchoDuplicateForMic` 只作为最后一道文本去重，不作为主防线；记录 echo 路由统计（被抑制块数/残差能量）。
  3. **准入层（`SubtitleAdmissionService`）**
     - 保持“同文新实例可接受”的规则不被黑名单破坏；只增加消费 ASR 事件里的 `audioNoveltyMs`/`repeatGuard` 元数据，若桥端标记为重复循环则拒收并日志说明；不再在 App 层按文本猜。
  4. **来源归属一致性**
     - 双源时每条 final 绑定来源车道与音频区间；若 system 与 mic 同一时间区间高相关且文本相似 → 归 system（电脑正在播放），mic 侧丢弃；若 mic 残差有独立人声 → 归现场。避免同一句两边都出或全标现场。
- C 不修复风险：长会议字幕被幻觉句灌满，历史不可用，翻译模型白耗；用户无法信任来源标签。

**改动文件（计划）**
- `Resources/asr_sentence_cutter.py`、`Resources/asr_bridge.py`、`Sources/RTASR/LocalASR.swift`（事件字段 `audioNoveltyMs`/`repeatGuard`）
- `Sources/RTCore/EchoGuard.swift`、`Sources/RTPipeline/CaptureSession.swift`、`Sources/RTPipeline/RecognitionLane.swift`、`Sources/RTPipeline/SubtitleAdmissionService.swift`
- `Sources/RTPipeline/ProcessGateAdapter.swift`（接收新证据字段）

**测试**
- 原始失败用例：双源模拟源音频循环 3 分钟（speaker 播放 + 模拟 mic 拾取），重复句 `This is three tables.` 不得产生第二条无新语音证据的历史；若周期内确有两遍新发音，应产出两条且都带正确来源。
- 变体 1：同一段音频同 seq 重复回调（无新 decode/无新语音）→ 0 条重复 final；
- 变体 2：连续两次真实说 `Thank you.`（独立语音区间、voiced_ms 足够）→ 2 条都保留；
- 变体 3：mic 能量 = 1.5× reference 的扬声器回声 → 被残差路由抑制，不打到 mic 车道；
- 变体 4：播放中用户近距离说话（mic 残差高、相关低）→ 保留 mic 句，来源“现场”；
- 变体 5：系统静音只有现场人声 → 不漏现场句；
- 变体 6：Qwen3 连续 2 次同文 final → 触发上下文复位，下一句不继承旧文；
- 变体 7：长静音、音乐无人声、噪声段 → 0 条 final（沿用现有声学门槛并验证）。
- 不变量测试：
  1. 每条被接受的 final 都有与本句非重叠的音频区间和本槽新增 `voiced_ms ≥ 阈值`；
  2. 同一 epoch 内无新语音证据时，相同文本 final 数量 ≤ 1；
  3. 双源同一时间窗内同一句话不产生两条不同来源的 final（回声归 system，近端人声归 mic）；
  4. 合法重复文本 y 在新语音证据下不被误杀（回归已有行为）。
- 复测要求：≥3 分钟双源长会话，期间混合播放、静音、纯现场说话，核对 `会议记录.txt` 来源、重复率、总句数，并与音频 RMS/人声区间对照。

**为何治本 / 若打补丁如何复发**
- 治本：把“新语音证据”作为 final 的必要条件，把回声处理前移到音频路由；模型再吐旧句也不会被当成新话语。
- 若只在历史列表去重：字幕仍实时刷屏、翻译/TTS 仍消耗、来源仍错；换一种幻觉句（`This is three tables`→别的循环）立刻复发。若只在文本准入封杀同文：合法重复语被误删，回声源不同但文本略改仍漏。

---

## 六、全项目同类路径排查（确认不遗漏）

下面列出同根因的所有入口，修复时必须全部收口；只改其中一处会从另一处复发。

| 根因类别 | 已核查路径 | 处理 |
|---|---|---|
| 译文位塞原文 | `PipelineCoordinator.swift:510,735,750`；`RecognitionLane.swift:316,319,503–505`；`SentenceQueue.swift:415–442`；`TranslationDispatcher.swift:710`；`SubtitleStyle.swift:560–562`；`SubtitleStageView.swift:58–72`；`SubtitleOverlay.liveSpec` | 全部改走 `TranslationSlot`，删除 source fallback；UI/历史/日志/TTS 统一读 `displayableText` |
| 舞台与历史状态混用 | `SubtitleStageView.swift:42–43`；`SubtitleStage.clearOnScreen()`、`clearLiveDisplay`、`clearActiveLaneProjection`、`applyLaneProjection`；`SubtitleStage.applyLaneProjection` 分别写 currentSource/currentTarget | 引入 `DisplayState + activeSentence(DisplayedSentence)` 原子快照；视图只看实时状态 |
| 模型 `isActive` 语义混用 | `ModelPack.swift`；`ModelPackRegistry.swift:135,236–237,458`；`ModelPackStore.swift:191,511–529,619–628`；`ModelManagementView.swift:247,515` 附近 | 拆 `versionStatus` 与 `ModelRuntimeUsage`；`isPackInstalled` 按 pack 任意当前版本判断 |
| 布局单行硬塞 | `CaptureBarView.swift:24–89,153`；`WorkbenchRootView` inspector 260–300–380、sidebar 150–180–230；`LiveTranslationView` 顶部承载关系 | 响应式两行 + 最小窗口宽度 + 控件优先级；检查器可折叠 |
| 复核规则漏短句 | `ProcessReviewer.swift:264–276,319–343`；`ProcessGateAdapter.scheduleTranslationReview`；`TranslationDispatcher.deliverFinal` 预算/风险调用；`SettingsStore.reviewPreference`、`AppModel.currentModelDefaults` | 独立复核默认 4B；final 全覆盖（关闭需显式）；改风险优先队列，取消比例预算丢高风险句 |
| ASR 终态不完整 | `asr_sentence_cutter.py:_can_finalize` / `_make_provisional` / `_finalize_slots`；`asr_bridge.py:process_qwen_block/flush_qwen_endpoint/confirm_pending_on_silence`、`Qwen3Backend.finish` | 增加 `tail_complete` 与右上下文收尾；不完整候选保持 provisional |
| 重复幻觉进入历史 | `asr_sentence_cutter.py:_emit_batch` / `SentenceCutter.feed`；`SubtitleAdmissionService.admit:255–295`；`RecognitionLane.handleLaneResult:241–260`、`commitLane:479–489`；`EchoGuard.swift:139–150`；`asr_bridge.py` 静音 reset | ASR 新颖性门 + 重复复位；音频残差回声路由；文本去重降为兜底 |

> 说明：`HistoryListView.swift:28` 标题源码只有 `Text("历史记录")`，没有“…”；R2-6 清理后 AX 误导一并消失。

---

## 七、实施顺序、风险与回滚

| 顺序 | 方案 | 优先级 | 主要风险 | 回滚方式 |
|---|---|---|---|---|
| 1 | A 译文槽/舞台原子快照（R2-2/R2-3 + R2-6 可共用） | P0 | 改动面跨 8 个源文件，旧探针/测试可能依赖 `currentTarget` 可写属性 | 新增类型+旧只读兼容属性；按模块提交，保留旧字段只读计算；单测+全量回归通过再合并；出问题按 commit revert（不改用户数据） |
| 2 | B 翻译复核 + ASR 终态（R2-4） | P0 | 4B 复核增加内存/CPU；复核覆盖全部 final 增加延迟 | 复核默认固定 4B 可在设置回退“同模型快速复核”（明确标注不保证）；复核异步不阻塞首屏；保留旧策略开关，性能不达标回滚默认模型但不回滚合同 |
| 3 | F ASR 幻觉 + 回声（R2-9） | P0 | `EchoGuard` 自适应滤波若调参激进而误压近端人声 | 保留原 `EchoGuard` 路径开关/灰度；以单测+3 分钟回归验收；出问题切回原门控（注明临时缓解） |
| 4 | C 顶部自适应布局（R2-5） | P1 | 两行布局改变视觉，截图对比需更新 | 纯 UI 局部提交，可按视图开关回退单行 |
| 5 | E 模型状态投影（R2-7） | P1 | 修改 `InstalledModelPack.isActive` 语义会触达多处调用 | 先加别名新属性、迁调用点，最后移除旧语义；逐个编译验证 |

**每项上线前验收硬门槛**
- 原始失败用例复现通过（自动化用例或截图/AX 断言）
- 至少 3 个变体/边界用例通过
- 不变量/回归测试通过，且**没有删除测试、改旧期望、屏蔽告警**
- 修复点位于上述抽象层；代码审查能回答“同类问题为何不能从另一条路径再出现”
- 记录改动前/后日志与测试输出

---

## 八、等待确认的决策点

1. **方案 A 屏显策略**：新句译文未到时，是“保留上一句完整块直到新译文可用”（推荐，完全不出现原文占位），还是“显示目标语言的翻译中占位”？两种都不显示 source，但前者更稳、无空窗。
2. **方案 B 复核默认模型**：是否接受默认把复核改为固定 `qwen3_4b_official`（与 0.8B 翻译分离）？如果要求所有句子复核都跑 4B，需接受一定内存/耗时；如果不接受，只能标“同模型复核不保证纠错”，准确率不能按本轮标准验收。
3. **R2-9 长会话回归素材**：是否用本轮 55s 影片循环 3–5 分钟 + 现场人声混合作为验收音频？需要的话测试时用 afplay 循环并记录日志。

> 本报告只输出测试结论、根因分析与“怎么改”方案；确认后再改代码，改完按用户模板输出实施报告（根因/改动层/新增测试/为何非补丁/剩余风险）。
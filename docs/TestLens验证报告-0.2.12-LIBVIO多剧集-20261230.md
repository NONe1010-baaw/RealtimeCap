# RealtimeCap 0.2.12 · LIBVIO 多剧集实测与 VouchLens 验证报告（2026-12-30）

> 被测 App：`/Applications/实时翻译.app`（`0.2.12`，build `41`，arm64，ad-hoc 签名）
> 测试片源：LIBVIO《老友记 第一季》S01 E01–E04（Chrome 真实播放页 + 系统音频采集）
> 测试设备：MacBook Air M2 / 16GB（当前环境 `client:582478:3408898610172824`）
> 判定器：本机 VouchLens，模型 `qwen3-vl-4b`（通过 stdio 桥 `vouchlens_judge.py` 实际调用）

---

## 1. 结论

0.2.11 收尾交接文档中的两项根因在本轮已修复并实机复测：

1. **P0-1 小块音频被桥端误当 0.2s 块 → 队列错位/持续丢块/静音时钟 ×10**
   修复：`FramedAudioAssembler` 按绝对样本号把 Swift framed stdin 小帧重组为固定 3200 样本（0.2s）块，gap 前 flush 尾块，`finish()` flush 残留；桥端合并聚合 gap 后统一重置流式上下文与时钟。
   （`Resources/asr_audio_timeline.py:86`，`Resources/asr_bridge.py:1003/1032/1078`）
2. **P1 暂停/继续未补偿 paused 时长 → 继续后 ASR 延迟虚增 22–33s、4B 复核连续压力暂缓**
   修复：`LatencyClock.activeAudioOffset(clockStartOffset:pausedSeconds:)`；`SessionController` 记录 `pausedAccumulated`/`pausedAt`，`pause()` 记录起点、`resume()` 成功后累加暂停时长、`start()` 归零，`audioOffset` 使用活跃音频时基。
   （`Sources/RTModel/LatencyClock.swift:24`，`Sources/RTPipeline/SessionController.swift:87/92/956`）

实测结果（0.2.12 build 41，LIBVIO E04 真实播放 17:45:44–17:48:17，4B 复核开启）：
- 音频丢块 / `audio_gap`：**0 次**（原 0.2.11 约 1 分钟 28 次）
- 定稿 cue：**98 条**（51 句不同原文）｜历史写入：**50 行**
- ASR 延迟：**P50 911ms / P95 1947ms / Max 3868ms**
- 4B 复核：31 条记录、**采纳修正 6 次**、压力暂缓 2 次
- `SIGTERM` 正常退出：同时清理 8088、8090 两个 llama-server，无残留（`lsof` 0 条监听）

VouchLens 正式判定 **14/14 检查点通过，0 不通过，0 存疑**：

| 判定 | runId | 耗时 | 统计 | 结果 |
|---|---|---:|---|---|
| LIBVIO 真实播放 + 主窗口历史/浮层 + 0.2.12 日志指标（A2） | `076155b2c946d7ff6d66ff63d53f8d71` | 160.6s | 4/4 | **pass** |
| 暂停/继续 + 会议模式录音 + 退出清理（B） | `b5b4241a2dcd720668901d5319f6c032` | 136.7s | 5/5 | **pass** |
| 设置页验证/模型/模型文件状态（C） | `db95d828e31b21a2f4965691f602786f` | 74.9s | 5/5 | **pass** |
| 首次统计卡判定（A，已作废重判） | `857c715e98e9b4a088eb5ecc29b1f576` | 99.9s | 2/3 | fail（证据卡数字歧义，非产品失败） |

报告原文副本均已保存在 `docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/`（文件名 `vouchlens-report-<tag>-<runId>.md`）。

---

## 2. 版本与变更

- `Resources/Info.plist`：`0.2.11 (40)` → **`0.2.12 (41)`**
- 代码改动（相对 0.2.11）：
  - `Resources/asr_audio_timeline.py`：新增 `FramedAudioAssembler`（`block_samples=3200`，`feed(kind,seq,start_sample,n_samples,payload)` / `finish()`（74 行）
  - `Resources/asr_bridge.py`：`frame_assembler = FramedAudioAssembler(BLOCK) if args.framed_stdin else None`；`_stdin_reader` 走 `_enqueue_assembled` 并在 finally flush；主循环合并 `take_gaps_before()` 返回的所有 gap 后一次 `_handle_audio_gap`
  - `Sources/RTModel/LatencyClock.swift`：`activeAudioOffset(clockStartOffset:pausedSeconds:)`
  - `Sources/RTPipeline/SessionController.swift`：`pausedAccumulated`/`pausedAt` 生命周期与 `audioOffset` 修正
  - `Tests/Python/test_asr_audio_timeline.py`：新增 `FramedAudioAssemblerTests` 3 个回归测试
  - `Tests/RealtimeCapTests/LatencyClockTests.swift`：`testPausedDurationIsExcludedFromAudioOffset`
- 回归：`swift test --disable-sandbox --quiet` **283 tests / 0 failures**；Python **58 tests OK**；`check-imports.sh` PASS（130 Swift 文件）；`verify-model-lock.py` PASS（5 包 / 13 条）
- 打包：`./package.sh` → `releases/实时翻译-0.2.12-arm64.dmg`（4.9M，SHA-256 `a359bcbfdf7e887938f306217d81ddc5b89412040a8488807bca1d772072fa50`）、`releases/实时翻译-0.2.12-arm64.zip`（4.4M）并已安装到 `/Applications/实时翻译.app`

---

## 3. 实机测试记录

### 3.1 LIBVIO 多剧集真实播放

| 时段 / 构建 | 剧集 | 结果 |
|---|---|---|
| 0.2.11 修复前 | E01 | 1 分钟 28 次 queue_drop，116 秒仅 3 条历史 → 暴露 P0-1 |
| 0.2.11 + Python assembler | E01/E02（短测） | 35 秒 0 drops / 4 finals，asr 400–463ms |
| 0.2.11 + assembler + 4B | E02→E03→E04（约 8 分钟） | 2 次瞬时 drop（0.2s/0.4s，发生在 4B 启动/推理压力期），之后 6 分钟 0 drops、23+ 复核；页面切集后识别与历史继续 |
| 0.2.11 + paused 时基修复（同 0.2.12 源码） | E04 + 会议模式开 | 17:42:13 暂停 → 17:42:46 继续（33s）；恢复后 asr=818/497/1108/826/707ms，无 latency-anomaly；会议记录.txt 1.7K、录音.wav 2.1M 已保存 |
| **0.2.12 build 41** | **E04（17:45:44–17:48:17）** | **0 drops / 98 cues / 50 history / asr P50 911ms P95 1947ms Max 3868ms / 4B 复核 31 条记录 采纳修正 6 次** |

说明：0.2.12 前置验证（暂停/继续、会议模式、设置页）在 build 40 上完成，build 40 与 0.2.12 源码相同，仅版本号 +1；0.2.12 最终构建重新跑了 E04 真实播放与退出清理。

### 3.2 暂停 / 继续 / 会议模式

日志 `/tmp/rtcap-libvio-multi/fix2/live.log`（节选）：

```
[17:42:13] meeting: 录音暂停写入
[17:42:13] pause: 暂停（原因：主窗口按钮）
[17:42:46] meeting: 录音继续写入
[17:42:46] pause: 继续 采集=电脑内部 识别=合并成一路 会议=开
[17:42:49] cue: Yeah, for first job, you can => 好的，第一份工作完全没问题。 | asr=818ms mt=442ms
[17:42:59] cue: I swear, I've seen birds do  => 我发誓，我在《野生王国》里见过鸟儿做这件事。 | asr=497ms mt=210ms
[17:43:02] cue: What are you guys doing here => 你们在干嘛呢？ | asr=1108ms mt=210ms
```

会议录音/记录落盘：`/tmp/rtcap-libvio-multi/fix2/meetings/2026-12-30_17-41-37/{会议记录.txt,录音.wav}`；副本日志见 `docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/live-pause-resume-fix2.log`。

### 3.3 停止与退出清理

0.2.12 最终构建（`/tmp/rtcap-libvio-final/live.log`）：

```
[17:51:12] app: 收到终止信号 15，走正常退出清理
[17:51:13] llm: 退出清理本次拉起的 llama-server port=8088 pid=35802（应用退出）
[17:51:13] llm: 退出清理本次拉起的 llama-server port=8090 pid=35842（应用退出）
[17:51:13] stop: 停止采集(原因:应用退出)
[17:51:13] subtitlelog: endSession 删除会话流水
```

终止后验证：`pgrep -x RealtimeCap` 为空、`pgrep asr_bridge/llama-server` 为空、`lsof -iTCP:8088 -iTCP:8090 -sTCP:LISTEN` 0 条。另做一次 17:52–17:53 无音频场景（E06 标签页因锁屏未播放）SIGTERM 退出：8088 已清理，8090 未拉起，同样无残留。

### 3.4 设置 / 验证 / 模型页

通过前台 GCU 打开设置窗口检查：
- 验证页：过程验证 开启、Transformer 复核 开启、复核模型 Qwen3.5 4B（官方，默认）；资源卡显示 **Qwen3.5 4B（官方）· 3014 MB（端口 8090，运行中）**、可用内存 4.9 / 16 GB、电源适配器。
- 模型页：运行模式 Transformer，识别 Qwen3-ASR 1.7B、翻译 Qwen3.5 0.8B（官方）、兜底机翻本地 英语(美国)→中文(简体) 已就绪（260 MB）；ASR 1.7B 2.0GB / Qwen3.5 0.8B 1.0GB / Qwen3.5 4B 2.5GB 模型文件均已就绪。

---

## 4. VouchLens 逐检查点结果

### 4.1 正式判定 A2：LIBVIO 真实播放、主窗口历史/浮层与 0.2.12 日志指标

- runId：`076155b2c946d7ff6d66ff63d53f8d71`
- verdict：**pass**；统计：4 passed / 0 failed / 0 uncertain / total 4
- 模型：qwen3-vl-4b；durationSec：160.6
- reportPath：`/Users/man/Library/Application Support/VouchLens/runs/076155b2c946d7ff6d66ff63d53f8d71/report.md`
- 证据：`01_libvio_e03_browser.png`、`02_app_main_history.png`、`04_final_e04_stats.png`

| # | 检查点 | 判定 | 置信度 | 理由 |
|---|---|---|---|---|
| 0 | 图1 可辨认 LIBVIO 老友记第03集页面、地址 libvio.host/w/4553-1-3.html 和剧集列表 | pass | 0.98 | 图1显示 LIBVIO 老友记第03集页面及剧集列表，地址正确 |
| 1 | 图2 显示实时翻译窗口「监听中·电脑内部」，历史记录有多句中英对照字幕，底部有字幕浮层 | pass | 0.95 | 图2显示历史记录有多句中英对照字幕，底部有字幕浮层 |
| 2 | 图3 统计卡显示：音频丢块 0 次、定稿 cue 98 条、历史写入 50 行 | pass | 0.98 | 图3显示音频丢块0次、定稿cue98条、历史写入50行，与期望一致 |
| 3 | 图3 统计卡显示：ASR 延迟 P95 1947ms、4B 复核采纳修正 6 次 | pass | 0.98 | 图3显示ASR延迟P95为1947ms，4B复核采纳修正6次，符合期望 |

**首次判定 A（作废重判）**：runId `857c715e98e9b4a088eb5ecc29b1f576`，2/3 pass，检查点3 fail（0.80）。理由：统计卡数字过多且期望表述有歧义，模型把「98 条定稿 cue」与卡片里的「31 条复核记录」混读。**未改产品代码/未改原始日志**，只把统计卡精简为与检查点一一对应的关键数字后重判 A2，4/4 通过。该次失败记录保留在 `judge_A_result.json` 与 `vouchlens-report-A-857c715e98e9b4a088eb5ecc29b1f576.md`。

### 4.2 正式判定 B：暂停/继续、会议模式与退出清理

- runId：`b5b4241a2dcd720668901d5319f6c032`
- verdict：**pass**；统计：5 passed / 0 failed / 0 uncertain / total 5
- 模型：qwen3-vl-4b；durationSec：136.7
- reportPath：`/Users/man/Library/Application Support/VouchLens/runs/b5b4241a2dcd720668901d5319f6c032/report.md`
- 证据：`05_pause_resume_meeting.png`、`06_clean_exit.png`

| # | 检查点 | 判定 | 置信度 | 理由 |
|---|---|---|---|---|
| 0 | 图1 显示 17:42:13 暂停且录音暂停写入，17:42:46 继续且录音继续写入、会议=开 | pass | 0.98 | 图1日志显示17:42:13暂停、17:42:46继续，会议=开，录音状态与ASR延迟均符合预期 |
| 1 | 图1 显示继续后 ASR 延迟 818/497/1108/826/707 ms 且 latency-anomaly 0 次、无 22 秒以上虚假延迟 | pass | 0.98 | 图1显示继续后ASR延迟818/497/1108/826/707ms且latency-anomaly 0次，符合期望 |
| 2 | 图1 显示会议记录.txt 与录音.wav 已保存及路径 | pass | 0.98 | 图1日志明确显示会议文件已保存至指定路径，含会议记录.txt与录音.wav |
| 3 | 图2 显示收到终止信号 15 后退出清理 8088 与 8090 两个 llama-server，并停止采集 | pass | 0.98 | 图2显示收到终止信号15后关闭8088与8090 llama-server，停止采集，无残留 |
| 4 | 图2 显示终止后无 RealtimeCap/asr_bridge/llama-server 残留、8088/8090 无监听 | pass | 0.98 | 图2显示SIGTERM后无残留，lsof验证8088/8090无监听 |

### 4.3 正式判定 C：设置页验证/模型/模型文件状态

- runId：`db95d828e31b21a2f4965691f602786f`
- verdict：**pass**；统计：5 passed / 0 failed / 0 uncertain / total 5
- 模型：qwen3-vl-4b；durationSec：74.9
- reportPath：`/Users/man/Library/Application Support/VouchLens/runs/db95d828e31b21a2f4965691f602786f/report.md`
- 证据：`07_ui_settings_ax.png`

| # | 检查点 | 判定 | 置信度 | 理由 |
|---|---|---|---|---|
| 0 | 设置›验证页显示 过程验证 开启、Transformer 复核 开启、复核模型 Qwen3.5 4B（官方，默认） | pass | 0.98 | 图1显示验证页含'过程验证: 开启'、'Transformer 复核: 开启'、'复核模型: Qwen3.5 4B（官方，默认）' |
| 1 | 复核模型内存卡显示 Qwen3.5 4B（官方）3014 MB、端口 8090 运行中；可用内存 4.9/16 GB、电源适配器 | pass | 0.98 | 图1显示复核模型内存卡信息与期望完全一致 |
| 2 | 设置›模型页显示运行模式 Transformer、识别 Qwen3-ASR 1.7B、翻译 Qwen3.5 0.8B（官方） | pass | 0.98 | 模型页显示运行模式Transformer、识别Qwen3-ASR 1.7B、翻译Qwen3.5 0.8B（官方） |
| 3 | 模型页显示兜底机翻本地 英语(美国)→中文(简体) 已就绪（260 MB） | pass | 0.98 | 证据显示兜底机翻本地已就绪（260 MB），符合期望 |
| 4 | 模型文件列表显示 ASR 1.7B 2.0GB、Qwen3.5 0.8B 1.0GB、Qwen3.5 4B 2.5GB 均已就绪 | pass | 0.98 | 证据显示模型文件均已就绪，与期望结果一致 |

---

## 5. 证据目录

`docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/`：
- `01_libvio_e03_browser.png` — LIBVIO 老友记 S01E03 正在播放的真实浏览器截图（含中英字幕、地址栏、剧集列表）
- `02_app_main_history.png` — 实时翻译主窗口（监听中 · 电脑内部；历史记录中英对照；底部字幕浮层）
- `04_final_e04_stats.png` — 0.2.12 build41 E04 实机日志统计卡
- `05_pause_resume_meeting.png` — 暂停 33s → 继续（会议模式开）日志与会议文件保存记录
- `06_clean_exit.png` — SIGTERM 退出清理日志
- `07_ui_settings_ax.png` — 设置页验证/模型页 AX 文本摘录卡
- `live-0.2.12-E04.log` — 0.2.12 E04 完整实机日志（含退出清理）
- `live-pause-resume-fix2.log` — 暂停/继续修复后的实机日志
- `live-0.2.11-E02-E04-review.log` — 4B 复核开启下 LIBVIO E02→E03→E04 约 8 分钟日志（含 2 次瞬时 drop 对照）
- `judge_*.json`、`judge_*_result.json`、`vouchlens-report-*.md` — VouchLens 请求与返回、报告副本

---

## 6. 未覆盖 / 剩余问题（须如实保留）

1. **最终 0.2.12 的连续实测时长为 2.5 分钟（E04）**，未完成 5–10 分钟连续压力矩阵；0.2.11 同源代码 8 分钟（E02–E04、4B 开启）有 2 次瞬时 drop（0.2s/0.4s），说明 4B 推理峰值下仍有边界风险。E04 最终构建 Max ASR=3868ms（超 2.5s，未超 4s），4B 复核压力暂缓 2 次。
2. **最终版前台截图缺失**：测试收尾阶段 Mac 自动锁屏，无法补拍 0.2.12 的前台界面；`01/02` 截图为同一 UI 代码的 build 40 实机截图，`07` 为 build 40 界面 AX 摘录；0.2.12 build 41 本身已用真实日志与退出清理验证。
3. **语义/翻译质量残留**（模型层，不在本轮根因修复范围）：
   - 预览/定稿仍见个别误译、人名不一致、语气偏差，如 `Keep the change.` 预览“保持变更。”、定稿“找零。”；`Chandler`→“查尔丹/查恩德尔”；`Only he were a woman`→“只有他是女人”；`Joey ate my last stick of gum...` 被识别成“棒棒糖”相关误译；`Laughter.` 作为独立句上屏“笑声。”。
   - 0.6B 长音频碎片/幻觉（0.5s/1.0s/2.0s 块长对比已做过，未改默认块长）未根治。
4. **未在真实 LIBVIO 矩阵中端到端验证**：`auto_fallback` 真实 Qwen3→SenseVoice 双后端切换（仅假桥单测）、`external` 外部采集、真实 SIGKILL 看门狗残留、0.6B 长音频两遍幻觉、新 4bit `models_link.json` 链接的真实下载与加载、`检查更新`。
5. **锁屏后 Chrome** 留下通过 `open -a` 打开的多个 LIBVIO 标签页；未关闭用户原有 Chrome 进程。

---

## 7. 关键日志与路径

- 最终 E04 运行：`/tmp/rtcap-libvio-final/live.log`（副本已进证据目录）
- 初次故障对照：`/tmp/rtcap-libvio-multi/live.log`、`base-no-review/live.log`
- 修复验证：`/tmp/rtcap-libvio-multi/fix1/live.log`、`fix1-review/live.log`、`fix2/live.log`
- 多剧集截图：`/tmp/rtcap-libvio-multi/shots/full_e03.png`、`full_main.png`、`full_paused.png`
- VouchLens 报告：`~/Library/Application Support/VouchLens/runs/<runId>/report.md`（副本见证据目录）

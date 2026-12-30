# TestLens（VouchLens）验证报告 — 0.2.14 音频中断重复 final 修复（2026-12-30）

## 结论

VouchLens 判定：**通过**。1 次正式判定共 **5 个检查点全部通过**（`passed=5 / failed=0 / uncertain=0 / total=5`），覆盖 App 暂停/继续、LIBVIO 视频暂停/恢复、恢复后新句仅入历史一次与翻译复核继续正常、日志无重复刷屏、7 项重复 final 护栏回归测试。

- 版本：`0.2.14` build `43`（`/Applications/实时翻译.app` 已更新，ad-hoc 签名验证通过）
- 判定模型：`qwen3-vl-4b`
- 证据目录：`docs/产品实测证据-20261230/0.2.14中断重复定稿修复/`
- 原始报告：同目录 `vouchlens_report.md`；完整结构化结果：`judge_result.json`；提交用例：`judge_case.json`

## VouchLens 判定结果

- `runId`：`f2f46a93184c650137e75c0ed1bbf333`
- `verdict`：`pass`，5/5 检查点通过
- `durationSec`：680.80
- `reportPath`：`/Users/man/Library/Application Support/VouchLens/runs/f2f46a93184c650137e75c0ed1bbf333/report.md`

| # | 检查点 | 判定 | 置信度 | 理由 | 关联证据 |
|---|---|---|---|---|---|
| 1 | App 暂停中断场景：暂停后历史记录停在 #19「It's over.」，暂停期间没有反复刷同一句或新增重复历史；恢复后下一句 #20 只出现一次 | 通过 | 0.98 | 日志显示暂停期间无重复刷句，恢复后新增唯一历史条目，测试全部通过 | 图5、图6（原图1–4同批提交） |
| 2 | 视频播放暂停中断场景：LIBVIO 暂停 12 秒前后 history-mark 计数保持 43 不变，日志出现 silence 连续静音重置 Qwen3 流式上下文，主窗口显示「未检测到声音」且历史末句不重复 | 通过 | 0.98 | 日志显示 LIBVIO 暂停 12 秒 history-mark 保持 43，恢复后新增唯一句，无重复 | 图5、图6（原图1–4同批提交） |
| 3 | 恢复播放后：watchdog 检测到输入恢复并清除未检测到声音提示；新句 history-mark #44 仅写入 1 条，译文为「他说他真想念你们。」且 Transformer 复核通过 #69 | 通过 | 0.98 | 日志显示恢复后新增 history-mark #44 仅 1 条，译文正确，Transformer 复核通过，测试全部通过 | 图5、图6（原图1–4同批提交） |
| 4 | 日志整体无同一句重复刷屏：暂停区间无新增 sentence-final/history-mark，恢复后新增 #44 仅一条，没有 #43 重复 | 通过 | 0.98 | 日志显示恢复后仅新增 #44，无 #43 重复，测试通过 | 图5、图6（原图1–4同批提交） |
| 5 | 音频中断重复 final 护栏的 7 项 Swift 回归测试全部 PASS，`Executed 7 tests, with 0 failures` | 通过 | 0.98 | 7 项回归测试全部通过，日志显示无重复 final 与历史条目，符合预期 | 图6 |

提交给 VouchLens 的 6 张证据图（按提交顺序）：

1. `03_app_paused.png`（本地归档 `01_app_paused.png`）— 真机：App 主窗口暂停状态桌面截图（Chrome 播放 LIBVIO E03）。
2. `04_after_app_resume.png`（本地归档 `02_after_app_resume.png`）— 真机：App 恢复监听后桌面截图，出现新句字幕。
3. `05_main_paused_player.png`（本地归档 `03_main_paused_player.png`）— 真机：LIBVIO 视频暂停 12 秒期间实时翻译主窗口截图，顶部显示「未检测到声音」，历史末句「你好。/ Hi.」仅一条。
4. `06_main_after_resume_e03_end.png`（本地归档 `04_main_after_resume_e03_end.png`）— 真机：恢复播放后主窗口截图。
5. `evidence_log_timeline.png`（本地归档 `05_log_timeline.png`）— 真机 `live.log` 日志摘录与计数核对（19:25:33 快照）。
6. `evidence_unit_tests.png`（本地归档 `06_unit_tests.png`）— `swift test --filter InterruptionRepeatFinalTests` 输出：7/7 PASS、0 failures。

## 真机实测记录（LIBVIO《老友记》S01E03，macOS 本机）

测试配置：`runMode=transformer`、`asrTransformerModel=qwen3-asr-1.7b`、`mtTransformerModel=qwen3.5-0.8b`、`sourceLocale=en-US`、`targetLocale=zh-Hans`、`overlayOn=1`、`captureSystemOn=1`、`captureMicOn=0`、`processReviewEnabled=1`、`processReviewPreference=official-qwen3.5-4b`。以隔离环境变量启动：`RTCAP_LOG_PATH=/tmp/rtcap-interrupt-0214/live.log`、`RTCAP_HISTORY_PATH=/tmp/rtcap-interrupt-0214/history.jsonl`、`RTCAP_MEETING_ROOT=/tmp/rtcap-interrupt-0214/meetings`，`-RTCAP_AUTOSTART 1 -RTCAP_REVIEWLIVE 1`。Chrome 打开 `https://libvio.host/w/4553-1-3.html` 真实播放。

### 1. App 主窗口暂停 → 继续

- 19:22:37 点击主窗口暂停，日志 `pause: 暂停（原因：主窗口按钮）`、`pause: 暂停 采集源已停`。
- 暂停触发时已有一句在途 final：19:22:38 `sentence-final epoch1000003#seq21 audio=[19000,22000]`，19:22:39 `history-mark: #19 [It's over.]`（正常在途句，不是重复刷屏）。
- 19:22:39–19:22:57 的 **18 秒暂停窗口**：live.log 无任何新的 `sentence-final` / `history-mark`，历史停在 #19；主窗口截图 `01_app_paused.png` / 后续 `03_main_paused_player.png` 均未出现重复条目。
- 19:22:57 `pause: 继续（采集：电脑内部；识别：合并；会议：关）`；19:22:59 下一句首次出现（`epoch1000003#seq22 audio=[22000,23000]`），19:23:00 `history-mark: #20 [Just like that.]` 仅一条。后续 #21、#22 正常递增。

### 2. LIBVIO 视频暂停 12 秒 → 恢复

- 在 Chrome 内点击 LIBVIO 播放器画面暂停：AX 显示按钮从「暂停」变为「播放」，进度 `22:07 / 22:50`（截图 `03_main_paused_player.png` 对应的主线操作）。
- 暂停前最后一条历史：19:24:30 `history-mark: #43 [Did he mention us?]`（`keySeq=50`）。
- 暂停期间：19:24:31 桥端 `asr: 桥: silence: 连续静音 2.6s，重置 Qwen3 流式上下文`；19:24:33 `hold: 到期,清掉当前句`；19:24:37 `watchdog: 未检测到声音 8s（无有效输入/ASR 输出）→ 显示未检测到声音提示`。
- 暂停操作前后用 `grep -c 'history-mark:' live.log` 实测计数 **43 → 暂停 12 秒后仍为 43**；主窗口截图 `03_main_paused_player.png` 显示「未检测到声音」提示，历史记录末尾为单条「你好。/ Hi.」，无同一句重复刷屏。
- 19:25:23 恢复播放：`watchdog: 检测到输入恢复 → 清除未检测到声音提示`。
- 19:25:33 新句定稿：`sentence-final: key=epoch1000010#seq51 rev=2 audio=[53800,61800]` → `history-mark: #44 [He says he's really gonna miss you guys.]` 仅 1 条；译文 `他说他真想念你们。`，`asr=504ms mt=525ms`；19:25:34 `procverify: Transformer 复核 · 通过 #69（323ms）`。无 #43 的重复 final，也没有卡住。
- 恢复后继续自然播放，历史正常递增到 #76（19:28:20）。

### 3. 真机护栏命中（VouchLens 判定后补充证据）

- 19:28:18 同一段真实播放中，识别框架对同一句 `Look!` 连续吐出 3 个不重叠小块 final（`epoch1000026#seq107 audio=[6650,6900]`、`seq108 audio=[6900,7150]`、`seq109 audio=[7150,7400]`）。
- 护栏实际命中 3 次（live.log 第 1712–1723 行）：
  - `admission: 音频中断重复 final 拦截 epoch1000026#seq107 [Look!] (无新增有效语音)`
  - `admission: 音频中断重复 final 拦截 epoch1000026#seq108 [Look!] (无新增有效语音)`
  - `admission: 音频中断重复 final 拦截 epoch1000026#seq109 [Look!] (无新增有效语音)`
- 这 3 个重复 final 均未写入历史；随后历史 #76 只保留 1 条 `Look!`。全量 76 条历史记录相邻同文重复 = **0 条**。
- 说明：VouchLens 判定用的日志摘录卡 `05_log_timeline.png` 制作于 19:25:33 恢复后快照，当时真机尚未出现该 3 次拦截，卡上写「触发 0 次」是当时事实；后续补充证据为 `07_guard_hits_after_resume.png`，完整原始 `live.log` 已一并归档（共 76 条 history-mark）。该补充项不在 VouchLens 5 个检查点内，作为同一 `runId` 之外的真机补充事实记录。

### 4. 回归测试

- `swift test --filter InterruptionRepeatFinalTests`：**7 tests / 0 failures**（19:26:56 实跑；新增 `InterruptionRepeatFinalTests`，覆盖新 epoch 静音重复 final、同 epoch 100ms 不重叠 final、系统无 meta 50ms 重复、双车道路径、真实停顿后重说与下一句不被误杀；基线版本曾实际复现 3 条/2 条历史重复，修复后全通过）。
- 修复前基线（同一测试文件）曾观察到：新 epoch 静音重复 final 产生 3 条历史；同 epoch 100ms 不重叠 final 产生 2 条历史；系统无 meta 50ms 重复产生 2 条历史；双车道路径产生 3 条历史。
- 全量回归（本轮修复时记录）：`swift test` **295 tests / 0 failures**；Python **58 tests OK**；`./scripts/check-imports.sh` **PASS（132 个 Swift 文件）**；`python3 scripts/verify-model-lock.py` **PASS（5 个模型包 / 13 条权重）**；`./verify-dup.sh` **5/5 PASS**。

## 修复根因与实现位置

- 根因：真实 ASR final 进入 `PipelineCoordinator.handleMain` / `RecognitionLane.handleLaneResult` 后会以新 epoch/新 seq/不重叠音频区间构造新的 `UtteranceKey`，而 `SubtitleAdmissionService.isReplayOverlap` 只在同 epoch 且音频区间重叠时拦截；`SentenceCutter.reset()` 又会清空桥端 R2-9 护栏，因此音频中断后的重复 final 会绕过既有判重，历史被写成多条。系统 `SpeechTranscriber` 无 meta 路径同理。
- 新增 `Sources/RTModel/RepeatedFinalGuard.swift`：对连续同文 final 要求独立新增语音证据——同一 epoch 新增音频窗口 ≥250ms；新 epoch 用本句自身区间跨度 ≥250ms；带声学证据时 `voicedMs >= 300`；`voicedMs < 0` 只按窗口判定。按 `HistoryMark.normalizedText` 比较；不拦截非连续新句，不误杀真实停顿后重说及正常换句。
- `PipelineCoordinator` 接入：`repeatedFinalGuard` 在 `beginNewListeningSession()` / `clearHistory()` 重置；`handleMain` 在 sentence-final 日志后、超长 final 拆分前对 `isFinalEvent && !replayCandidate && admission.utterance(for:) == nil` 调用 `shouldDrop`，命中记录 `admission: 音频中断重复 final 拦截 epoch…#seq# [原文前缀] (无新增有效语音)` 并 return；通过后的 final（含 oversized 分支）调用 `noteAccepted`。
- `RecognitionLane` 接入每车道独立 `repeatedFinalGuard`，在 `handleLaneResult` 的 final 分支前拦截、最终结算分支记录 anchor。

## 自动化回归与交付件

- 版本：`Resources/Info.plist` → `0.2.14` build `43`。
- 打包：`./package.sh` 生成：
  - `releases/实时翻译-0.2.14-arm64.dmg`（5.1 MB）
  - `releases/实时翻译-0.2.14-arm64.zip`（4.6 MB）
  - `.dmg.sha256`：`b4da831556e7a33279f30bd6f6644d3801cb60c51a290aa64bf3bb7961f9af65`
- `/Applications/实时翻译.app`：已替换为 0.2.14 build 43，`codesign --verify --deep --strict` 通过。
- 本次真机测试结束：通过 `osascript -e 'tell application id "com.realtimecap.desktop" to quit'` 正常退出 App；退出后无 RealtimeCap 进程、无 8088/8090 监听（仅保留 VouchLens 自己的 11435 端口 llama-server）。

## 证据文件清单（`docs/产品实测证据-20261230/0.2.14中断重复定稿修复/`）

| 文件 | 说明 |
|---|---|
| `01_app_paused.png` | 真机 App 主窗口暂停状态桌面截图 |
| `02_after_app_resume.png` | 真机 App 恢复监听后桌面截图 |
| `03_main_paused_player.png` | LIBVIO 视频暂停期间 App 主窗口「未检测到声音」、历史末句不重复 |
| `04_main_after_resume_e03_end.png` | 恢复播放后 App 主窗口 |
| `05_log_timeline.png` | VouchLens 使用的日志摘录卡（19:25:33 快照） |
| `06_unit_tests.png` | VouchLens 使用的 7 项单测结果卡 |
| `07_guard_hits_after_resume.png` | 补充：19:28:18 真机 3 次护栏拦截日志摘录 |
| `live.log` | 完整真机日志（76 条 history-mark，3 次护栏拦截） |
| `history.jsonl` | 真机历史流水（76 条，相邻同文重复 0） |
| `unit_tests_output.txt` | `swift test --filter InterruptionRepeatFinalTests` 原始输出 |
| `judge_case.json` / `judge_result.json` | VouchLens 提交用例与结构化返回 |
| `vouchlens_report.md` | VouchLens 原始报告副本 |

## 已知限制

- 本次 VouchLens 判定 5/5 通过，针对 0.2.14 音频中断重复 final 修复；`0.6B 长音频碎片/幻觉`、`auto_fallback 真实双后端切换`、`1.7B 流式 ASR + 4B 复核并发积压`、`SIGTERM 强杀遗留 llama-server` 等其他已知问题不在本轮修复范围，仍按原交接文档遗留。
- 真机测试期间使用 1.7B ASR + 4B 复核长时间播放，19:30 日志仍出现一次 `latency-anomaly asr=121426ms` 与资源保护降级 4B→0.8B；这属于前述并发积压/内存压力已知问题，本轮重复 final 修复不涉及该根因。

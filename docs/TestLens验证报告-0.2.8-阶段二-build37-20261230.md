# TestLens 验证报告：实时翻译 0.2.8 阶段二（build 37）

- 日期：2026-12-30
- 被测版本：实时翻译 0.2.8 (build 37)
- 判定模型：Qwen3-VL-4B（`qwen3-vl-4b`，本机）
- 判定入口：TestLens CLI `vouchlens run`（TestLens 项目 `.build/release/vouchlens`，与 TestLens App 共用 Model / 报告库）
- **runId：`E1AB8D8A-3236-4E65-A51C-9E58EF50A1D6`**
- 耗时：620.4 秒
- **总判定：通过（5/5 检查点通过，0 不通过，0 存疑）**
- 原始报告：`~/Library/Application Support/VouchLens/runs/E1AB8D8A-3236-4E65-A51C-9E58EF50A1D6/report.md`
- 报告副本：`docs/产品实测证据-20261230/阶段二验证-build37/testlens-run/report.md`
- 判定输出日志：`docs/产品实测证据-20261230/阶段二验证-build37/testlens-run/cli.log`

## 判定摘要

| # | 检查点 | 判定 | 置信度 | 判定理由（原文） |
|---|---|---|---|---|
| 1 | P1-5 长句约 9 秒：实时渐进预览中文无空白，每句换屏 3 次（≤3）；定稿历史完整中文无英文；取消 0 次（≤2）、latency-anomaly 0 条，延迟 551ms/624ms | 通过 | 0.98 | 图1显示渐进预览无空白，图2显示定稿历史完整无英文残留，图3日志确认延迟551ms/624ms及0次取消被取代作业 |
| 2 | P2-6 静音满 8s 出现橙色“未检测到声音”提示；恢复后 2 秒内消失、字幕恢复、底栏 5 格输入电平条可见 | 通过 | 0.98 | 图2显示静音8s时橙色提示，图3日志确认提示出现，图4日志确认恢复后提示消失、字幕恢复、电平条可见 |
| 3 | P1-4 复核 2.5s 回改窗口：窗口内改屏+历史；3.0s 超窗只更新历史且含“仅更新历史”；已上移上一句不改屏 | 通过 | 0.95 | 日志显示2.5s内改屏+历史，3.0s超窗仅更新历史，且含'仅更新历史'文案 |
| 4 | P1-4 双译一致性：阈值 0.30；“I teach chemistry.” 两版合法译文相似度 0.50 不冲突不追加复核；明显错译 0 冲突仍拦截 | 通过 | 0.98 | 日志显示双译相似度0.50冲突false，错译相似度0冲突拦截，符合预期 |
| 5 | P2-6 授权等待态与回归：等待授权标题“等待系统授权…”且说明含“系统弹窗”；正常停止仍“开始播放后点按「开始」”；首次 start 置 awaitingAuthorization/status；Stage2 13/13、swift 260/260、Python 49/49、依赖检查 PASS；0.2.8 build 37 | 通过 | 0.98 | 日志显示授权等待态、测试通过、版本匹配，符合期望 |

## 判定证据（`docs/产品实测证据-20261230/阶段二验证-build37/`）

1. `compact_01_ui_long.png`：真实隔离 App（0.2.8 build 37）长句进行中的渐进预览字幕 + 定稿后历史中文全文、底栏 `上句 识别 551ms · 翻译 624ms`。
2. `compact_02_ui_silent.png`：静音第 8 秒橙色“未检测到声音”横幅 + 恢复播放后横幅消失、字幕恢复、底栏输入电平条。
3. `compact_03_logs.png`：P1-5 / P2-6 原始日志节选与统计（取消 0 次、渐进 3 次、latency-anomaly 0 条；8s 提示→2s 内清除）。
4. `compact_04_tests.png`：P1-4 / P2-6 自动化断言、`RTCAP_REVIEWPROBE` 实测、回归计数与版本。

原始材料：`rtcap-cont.log`、`rtcap-silent.log`、`rtcap-reviewprobe.log`、`swift-stage2.txt`、`swift-all.txt`、`python-all.txt`、`imports.txt`、`cont_mid.png`、`cont_end.png`、`silent_warning.png`、`recovered.png`、`long_cont_padded.wav`、`silence_then_speech.wav`。

## 验证说明与备注

- **P1-5 真实长句**：隔离副本用 `RTCAP_FEEDWAV` 回放自合成连续英文单句（语音 8.86s + 2.5s 尾静音，接近 10s 目标；Qwen3-ASR 0.6B、auto_fallback）。日志：`合并预览请求 #1 rev=2（保留 1 在途 + 1 排队，不取消在途）`；`渐进: 应用预览译文` 3 次；`sentence-final audio=[650,9250]`；`lat 624ms`；无取消、无 latency-anomaly。
- **P2-6 真实静音/恢复**：`silence_then_speech.wav`（9s 静音 + 7.68s 英文）；`[11:59:03] watchdog: 未检测到声音 8s → 显示提示`，`[11:59:05] watchdog: 识别恢复输出 → 清除提示`，`[11:59:05] 渐进: 应用预览译文`。恢复清除由 ASR 输出触发，当天实测约 2s；真实采集路径另有 `noteLevel` 立即恢复通道。
- **首次授权等待态**：隔离副本为避免弹出系统 TCC 授权弹窗干扰用户，未触发真实首次授权弹窗；由 `testAwaitingAuthorizationCopyAndStartState` 断言 `StageEmptyCopy(awaitingAuthorization: true)` 文案为“等待系统授权…”且说明含“系统弹窗”，并验证 `SessionController.start()` 在 mic `.notDetermined` 时置 `awaitingAuthorization = true`、`status = "等待系统授权…"` 及失败复位。
- **过程说明**：首次通过 TestLens MCP 桥提交的 run `81A0C5AF-E07D-4F70-99C5-EA276D2FDEA0` 使用 7 张高分辨率图和 9 个检查点（TestLens 检查点上限 6，且每检查点重喂全部证据导致单点约 3 分钟），运行中途 TestLens App 被关闭、引擎收到 interrupt，未产生报告，不计入结果。随后把证据压缩为 4 张图、检查点合并为 5 个，改用 TestLens 项目 CLI（`vouchlens run`，同一判定引擎）完成并通过 5/5。
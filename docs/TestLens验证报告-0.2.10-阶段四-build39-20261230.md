# VouchLens/TestLens 验证报告：0.2.10 阶段四（build 39）

- 日期：2026-12-30
- 被测版本：实时翻译 0.2.10（build 39），`/Applications/实时翻译.app`，DMG SHA-256 `316a441e5b163ee11667f23be312becd62061e98e0bba34e31232de5200868e3`
- 判定工具：本机 VouchLens（`/Applications/VouchLens.app`，通过 `vouchlens-testing/scripts/vouchlens_judge.py` 经 stdio 桥调用）
- 模型：Qwen3-VL-4B（`qwen3-vl-4b`）
- runId：**`ee40b460d212b5aa8d3121d762f8678f`**
- 总判定：**通过（pass），5/5 检查点通过，0 不通过，0 存疑**；耗时 224.3 秒
- reportPath：`/Users/man/Library/Application Support/VouchLens/runs/ee40b460d212b5aa8d3121d762f8678f/report.md`
- 报告副本：`docs/产品实测证据-20261230/阶段四验证-build39/testlens-run/report.md`、`result.json`

## 逐检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
| --- | --- | --- | --- | --- | --- |
| 1 | 设置页验证面板显示「复核模型内存：Qwen3.5 4B（官方）· 2852 MB（端口 8090，运行中）」，并显示系统资源可用内存 2.9/16 GB、电源适配器，以及低内存/低电量/≤8GB 自动降 0.8B 的说明。 | 通过 | 0.98 | 图1显示复核模型内存 Qwen3.5 4B·2852MB（端口8090，运行中）及低内存降0.8B说明 | 图1 |
| 2 | 实时翻译主窗口截图显示正在监听电脑内部音频，并有历史记录中英对照字幕条目（如英文原文 And there's five hundred extra dollars in. 对应中文译文）。 | 通过 | 0.95 | 图1显示复核模型内存2852MB/端口8090，图2显示监听电脑内部音频并有中英对照字幕，符合期望 | 图1、图2 |
| 3 | 首次系统音频授权弹窗显示「实时翻译.app」想访问以录制你的系统音频，说明本机处理不会上传，并有不允许/允许两个按钮。 | 通过 | 0.98 | 图3显示弹窗文案与按钮完整，符合期望 | 图3 |
| 4 | 日志摘要图显示真实播放中静音 8s 未检测到声音提示后能检测到输入恢复、4B 复核已采纳修正、译文照抄原文触发严格重试 1 次，以及 4B 复核 RSS 峰值 3111 MB 与 0 次 401 失败。 | 通过 | 0.98 | 日志摘要图显示静音恢复、4B复核采纳修正、严格重试1次、RSS峰值3111MB、0次401失败 | 图4 |
| 5 | 测试摘要图显示 Swift 272 tests / 0 failures、Python 49 tests OK、依赖检查 PASS 128 文件，以及老友记盲测识别率 71.0%、译文可用率 100%、翻译 P50 428.3ms/P95 644.5ms、复核 P50 545.9ms/P95 1179.3ms。 | 通过 | 0.98 | 图1显示复核内存2852MB/端口8090，图4日志摘要含峰值3111MB，图5测试结果含71%识别率，均符合期望 | 图1、图4、图5 |

## 证据文件（均在 `docs/产品实测证据-20261230/阶段四验证-build39/`）

| 文件 | 内容 |
| --- | --- |
| `compact_01_verify_resource.png` / `0210_verify_page_resource_card.png` | 0.2.10 设置 › 验证页实机截图：4B 复核运行中、内存 2852 MB、端口 8090、系统资源与自动降 0.8B 说明 |
| `compact_02_tcc_prompt.png` / `0210_real_first_tcc_prompt.png` | 0.2.10 安装后首次启动真实触发的系统音频 TCC 授权弹窗（非单测/非旧版） |
| `compact_03_main_history.png` / `0210_main_realtime_history.png` | LIBVIO 真实播放期间主窗口：监听中·电脑内部、历史记录中英对照字幕 |
| `compact_04_log_summary.png` / `rtcap-live4b2.log` | 真实播放日志：静音 8s 提示与恢复、暂停后恢复、4B 复核通过 94 次/采纳修正 29 次、照抄原文严格重试 1 次、HTTP 401 0 次 |
| `compact_05_tests_blind.png` | 自动化测试 272/49/128 与 Friends 真实音频盲测摘要 |
| `4b_mem_summary.txt` / `4b_review_mem_samples.csv` | 4B 复核服务 180 秒内存采样：RSS 峰值 3111 MB、最低 2836 MB；可用内存最低 1976 MB；footprint 622 MB（模型 mmap 2480 MB） |
| `2026-12-30-142628-stage4-friends-blind.{json,md}`、`friends.jsonl`、`eval/audio/friends-0*.wav` | 《老友记》S01E01 真实音频 6 段/54 句盲测与语料 |
| `swift-all.txt`、`python-all.txt`、`imports.txt` | `swift test` 272 tests/0 failures；Python 49 tests OK；check-imports PASS 128 Swift 文件 |
| `rtcap-live-no4b.log` | 关闭 4B 复核后的对照实机日志（见下节发现） |

## 阶段四收尾的 7 项对应结果

| 原未完成项 | 本轮结果与证据 |
| --- | --- |
| 1. 《老友记》真实音频未测 | 已采集 S01E01 159.7s 真实录音，切 6 段 + 真实剧本校对参考句，盲测识别率 71.0%、出句率 100%、译文可用率 100%、复核 54 句 FIX 13/24.1%、翻译 P50/P95 428/645ms、复核 P50/P95 546/1179ms |
| 2. 真实 B 站/TED 官网播放–暂停–重播未手测 | 本轮已在真实 Chrome 打开 LIBVIO《老友记》S01E03 实际播放、暂停、恢复走查并归档主窗/日志/TCC 证据；发现持续播放时 1.7B ASR 积压新问题（见下） |
| 3. 长音频流式 0.6B 碎片/幻觉未根治 | 做了 0.5/1.0/2.0s 块长对比（识别率 71.1/73.3/68.9%，总耗时 53.9/32.2/21.8s），未改默认块长；本轮无 4B 对照运行又出现 1.7B 预览 39 字后翻译达到 token 上限 172 的错误，列为未根治项 |
| 4. auto_fallback 尾音丢失 | 已修：`LocalASR.finish()` 置 `inputClosed`、排空 writerQueue、保留 stdout 到 EOF 收 final/done；新增 `testFinishKeepsStdoutHandlerAndDeliversTailFinal`（假桥单测），未做真实双后端切换端到端 |
| 5. 4B 复核内存峰值与验证页资源卡片/自动降 0.8B | 已实现并真机验证：验证页显示 4B 2852 MB/端口 8090/系统资源/降级说明；180 秒采样 RSS 峰值 3111 MB；低内存 1.1GB 时实机触发 `资源保护自动降级复核模型 4B→0.8B` 且未启动 4B |
| 6. 首次 TCC UI 走查 | 0.2.10 新签名安装后真实触发首次系统音频弹窗并截图归档；弹窗文案/按钮/说明完整，VouchLens 0.98 通过 |
| 7. 孤儿 llama-server 401 | 已修：8089/8090/8091 持久化固定 api-key（0600）、401/403 时仅清理同 UID 且命令行匹配 `llama-server --port <port> --api-key rtcap-` 的旧孤儿并重启；真机 4B 复核 HTTP 401 0 次；但 SIGTERM 强杀 App 仍会遗留 8088/8090 子进程（见下） |

## 本轮新发现、尚未在 0.2.10 根治的问题（如实记录）

1. **1.7B 流式 ASR + 4B 复核同时运行在 16GB M2 上会持续积压**：`rtcap-live4b2.log` 中 338 次 decode 的 `decodeMs` P50 1252ms / P90 2223ms；早期 cue 的 `asr` 延迟 P50 2339ms，持续播放后升至 P50 60006ms / P90 80206ms / 最大 84645ms；主窗截图底部出现“上句 识别 31175ms”。同时 4B 服务 RSS 峰值 3111MB、系统可用内存最低 1976MB。桥端 `audio_q` 满 50 块时丢弃最旧块，但丢弃的音频时长没有计入全局 epoch 时钟，导致 rangeEnd 与采集时钟脱节（日志 60–80s anomaly 含该累计漂移）、丢块后仍沿用旧流式上下文可能拼接错句。**建议下一阶段根因修复**：丢弃块时把被丢样本计入全局音频时钟；发生丢块时重置流式上下文跳到最新语音；对 4B 复核做并发/时机节流或当 ASR 积压时临时降 0.8B 复核，并复测连续 5 分钟真实播放的端到端延迟。
2. **1.7B 流式长预览仍可能触发翻译 token 上限**：关闭 4B 的对照运行 `rtcap-live-no4b.log` 中出现预览 39 字后 `llm: 译文达到 token 上限（172）→ 加大预算重试 1 次`、`translate error: 翻译服务输出达到 token 上限被截断`，随后静音 8s。说明长音频流式碎片/幻觉以及超长预览的翻译收敛仍未根治。
3. **强杀 App 遗留 llama-server**：本轮 `kill -TERM` 结束 0.2.10 App 后 4B 复核 server（PID 78822）与旧 0.8B server（PID 77945）成为 PPID 1 孤儿；持久化 key 解决了复用 401，但进程清理只在正常退出路径，建议增加父进程死亡看门狗/启动时精确清理。
4. **翻译质量仍有小模型语义瑕疵**：Friends 盲测中 `Push her down the stairs` 被识别为 `Push that man's chair`、`Wait`→`Baby`、`Doorbells`→`Floor bells`；实机中 `Minions at work.`→“小黄人在工作。”、`It's ridiculous.`→“这真是不好笑。”；属模型能力与上下文问题，非本版代码回归。
5. **ProcessVerifier 资源降级日志重复**：低内存触发自动降 0.8B 时 `procverify: 资源保护自动降级复核模型 …` 每 5 秒资源刷新会重复打印，建议日志去重。

## 结论句

VouchLens 判定：**通过**，5 个检查点 5 通过 0 不通过 0 存疑，runId=`ee40b460d212b5aa8d3121d762f8678f`，报告=`~/Library/Application Support/VouchLens/runs/ee40b460d212b5aa8d3121d762f8678f/report.md`。该判定覆盖本报告列出的截图/日志/测试证据；上节新发现的 ASR 持续积压等问题不因判定通过而消失，需进入下一阶段修复。
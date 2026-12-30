# TestLens 验证报告：实时翻译 0.2.9 阶段三（build 38）

- 日期：2026-12-30
- 被测版本：实时翻译 0.2.9 (build 38)
- 判定模型：Qwen3-VL-4B（`qwen3-vl-4b`，本机）
- 判定入口：TestLens CLI `vouchlens run`（TestLens 项目 `.build/release/vouchlens`，与 TestLens App 共用 Model / 报告库）
- **runId：`89EFA867-C80D-4465-9E22-5153405F0B71`**
- 耗时：373.8 秒
- **总判定：通过（5/5 检查点通过，0 不通过，0 存疑）**
- 原始报告：`~/Library/Application Support/VouchLens/runs/89EFA867-C80D-4465-9E22-5153405F0B71/report.md`
- 报告副本：`docs/产品实测证据-20261230/阶段三验证-build38/testlens-run/report.md`
- 判定输出日志：`docs/产品实测证据-20261230/阶段三验证-build38/testlens-run/cli.log`

## 判定摘要

| # | 检查点 | 判定 | 置信度 | 判定理由（原文） |
|---|---|---|---|---|
| 1 | 字幕体验与实机实时翻译：监听中长句实时中文字幕完整、底栏上句识别 433ms/翻译 680ms、首轮历史含“我教化学。/除了爆炸，化学无处不在。/有些人点头表示同意。”且无英文残留 | 通过 | 0.98 | 图1显示中文字幕完整、识别/翻译时长准确、首轮历史含指定句子且无英文残留 |
| 2 | 两轮历史不重复且复核生效：第一轮 4 句 + 第二轮麦迪/一炷香/规则第一条共 7 条历史、0 拒收 0 重复、全部纯中文无英文残留、Maddie 统一“麦迪”、复核 7/7 实机生效（5 通过 + 2 采纳修正） | 通过 | 0.98 | 图2显示7条历史全中文无英文残留，Maddie统一为“麦迪”，复核7/7生效 |
| 3 | 真实 TED 盲测：23 片段 29 参考句 30 句、识别率 98.5%、出句率 100%、译文可用率 100%（纯中文无英文残留）、翻译 P50/P95 495.9/739.7ms、复核 P50/P95 648.5/2095.7ms、复核 30 句 FIX 11(36.7%)/OK17/UNSURE0/拒绝2/严格重译0；关键句 ted-09 Maddie→麦迪、ted-04 复核改为“有些人点头表示同意”、ted-01“我教化学。” | 通过 | 0.98 | 图3显示识别率98.5%、纯中文无残留、关键句修正正确，符合期望 |
| 4 | 实机日志：历史行 7 条、history-gate 拒收 0、HTTP 401 为 0、复核实机 7/7（通过 5 + 采纳修正 2）、识别后端 epoch1000000→1000001→1000002 隔离、多句粘连 final 拆句、静音 8s 提示与识别恢复输出 | 通过 | 0.98 | 图4日志显示7条历史、0拒收、0HTTP401、7/7复核生效、epoch隔离、静音提示与恢复正常 |
| 5 | 自动化回归与版本：最新根因修复后 swift test 267 项 0 失败（Stage3QualityTests 7/7 含 epoch 隔离与多句超长 final 拆句）、Python 49 项 OK、check-imports PASS 127 个 Swift 文件、版本 0.2.9 build 38、既有 260 项全部保留通过 | 通过 | 0.98 | 图5显示swift test 267项0失败，Python 49项OK，check-imports PASS，版本0.2.9 build 38，260项保留通过 |

## 判定证据（`docs/产品实测证据-20261230/阶段三验证-build38/`）

1. `compact_01_ui_rounds.png`：隔离副本 0.2.9 build 38 实机监听长句中文字幕（底栏 上句识别 433ms · 翻译 680ms）+ 两轮 TED 历史拼接（第一轮 4 句 + 第二轮 3 句，Maddie 统一“麦迪”、复核 7/7 生效、0 拒收 0 重复）。
2. `compact_05_history_all.png`：两轮结束历史 7 句全集放大图（第一轮“我教化学。/除了爆炸…/有些人点头表示同意。” + 第二轮“麦迪/一炷香/规则第一条”）。
3. `compact_02_blind_test.png`：真实 TED 盲测汇总（23 段/29 参考句/30 句，识别率 98.5%、出句率 100%、译文可用率 100%、翻译/复核 P50/P95、复核 FIX 11/36.7%、关键句）。
4. `compact_03_logs.png`：`rtcap-live4.log` 实机日志节选与 grep 计数（历史 7、拒收 0、HTTP 401 0、复核实机 7/7、epoch1000000→1000001→1000002、多句粘连 final 拆句、静音 8s 提示与恢复）。
5. `compact_04_tests.png`：自动化测试汇总（swift 267/0、Stage3QualityTests 7 项、Python 49、check-imports PASS、0.2.9 build 38）。

原始材料：`rtcap-live4.log`、`round1_history_first_rows.png`、`live_long_sentence.png`、`history_overview.png`、`final_history.png`、`2026-12-30-132607-stage3-ted-blind-final3.{md,json}`、`swift-all.txt`、`python-all.txt`、`imports.txt`。

## 验证说明与备注

- 本轮按《产品实测改动交接》阶段 3 完成根因修复：专名/术语有界上下文（`TerminologyContext` + `TranslationDispatcher.reviewContextForCurrentSource` 只给 glossary）、复核解析契约拒绝多条 FIX（`ProcessReviewer.parseReply` + eval 同口径）、`Resources/prompts/` 11 个模板语言合同与复核边界、`asr_bridge.py` 块字节/批量输入契约、`LocalASRBackend` 静态原子 epoch base 命名空间隔离、`ProcessGateAdapter.isOversizedFinal` 多句超长 final 逐句拆。
- 盲测最终版 `eval/results/2026-12-30-132607-stage3-ted-blind-final3.{json,md}`；前两次调试/旧上下文复制问题版本不作为结论。终稿仍存少量 0.8B 语义瑕疵（`ted-07` 周三期班、`ted-13` 自毁于、`ted-17` 三点事、`ted-18` 关于程序），无英文残留，列为后续质量项。
- 验证期间清理了 `live2` 遗留的我们自建 4B llama-server（PID 62766，127.0.0.1:8090），随后 `live4` 重新拉起 4B 服务（PID 64171）并完成 7/7 实机复核；`live3` 的 HTTP 401 是该孤儿服务 api-key 不一致所致，已在交接文档列为残留风险（`ensureServer` 端口健康即复用、跨进程 api-key 随机）。
- 真实《老友记》片源不在本机，未纳入；真实 B 站/TED 官网播放–暂停–重播因不抢鼠标原则未直接操作，由隔离副本 `RTCAP_FEEDWAV` 回放真实 TED 两轮音频替代。
- 全部素材与判定均在本机完成，未使用云端模型。

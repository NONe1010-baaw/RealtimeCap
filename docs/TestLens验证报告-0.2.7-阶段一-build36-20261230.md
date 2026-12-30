# TestLens 测试报告：实时翻译 0.2.7 阶段一根因修复验证（build 36）

- 时间：2026-12-30 11:24:01
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：359.7 秒
- **总判定：通过**

## 期望结果

验证实时翻译 0.2.7 (build 36) 阶段一修复是否达到验收标准：1) 同一会话停止再开始后，同一段音频应作为新会话正常产出第二轮历史记录，第二轮是新增 5 条（#6-#10）而不是重复/拒收；2) 草稿历史行在终稿到达后应原位更新为终稿，不追加重复行；3) 历史记录译文为中文，不出现空译文或裸英文原文；4) 监听中空态显示「正在聆听…」，停止后空态显示「开始播放后点按「开始」」；5) 底部延迟指标「上句 识别 Xms · 翻译 Yms」在启停后刷新且为正常范围；6) 日志中不存在 markedInstance/replaySameInterval/整段丢弃/尚无历史记录 等拒绝或异常；7) 自动化测试 247 项通过 0 失败。请只依据所给证据判定，证据不足则某项标 uncertain。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 第一轮历史记录为 5 条且译文均为中文，无空译文/裸英文 | 通过 | 0.98 | 图1显示第一轮5条历史记录译文均为中文，无空译文或裸英文 | 图1 |
| 2 | 停止后再次开始，同一段音频正常产出第二轮新增 5 条（#6-#10），共 10 行 | 通过 | 0.98 | 图1显示第二轮新增5条历史记录，图4日志确认#6-#10为新行非重复，符合预期 | 图1；图4 |
| 3 | 草稿历史行原位更新为终稿，未追加重复行（日志 final=0 draft=1 → 原位更新 final=1 draft=0） | 通过 | 0.95 | 图1显示草稿行原位更新为终稿，图4日志明确标注'原位更新'，无重复行 | 图1；图4 |
| 4 | 日志中 markedInstance / replaySameInterval / 整段丢弃 / 尚无历史记录 计数均为 0 | 通过 | 0.98 | 日志显示 markedInstance/replaySameInterval/整段丢弃/尚无历史记录 计数均为0，符合期望 | 图4 |
| 5 | 监听中空态显示「正在聆听…」，停止后空态显示「开始播放后点按「开始」」 | 通过 | 0.98 | 图2显示监听中空态为「正在聆听…」，停止后空态为「开始播放后点按「开始」」，符合期望 | 图2 |
| 6 | 底部延迟指标在启停后刷新且处于合理范围（约 1-2 秒，非异常大值） | 通过 | 0.95 | 图3显示启停后延迟指标刷新，识别/翻译时间在1-2秒合理范围 | 图3 |

## 证据

- 图1（AE335597_01_two_rounds_history.png）：![图1（AE335597_01_two_rounds_history.png）](/Users/man/Library/Application Support/TestLens/attachments/AE335597_01_two_rounds_history.png)  
  文件：`/Users/man/Library/Application Support/TestLens/attachments/AE335597_01_two_rounds_history.png`
- 图2（7517DE1E_02_live_vs_stopped_copy.png）：![图2（7517DE1E_02_live_vs_stopped_copy.png）](/Users/man/Library/Application Support/TestLens/attachments/7517DE1E_02_live_vs_stopped_copy.png)  
  文件：`/Users/man/Library/Application Support/TestLens/attachments/7517DE1E_02_live_vs_stopped_copy.png`
- 图3（96520101_03_latency_refresh.png）：![图3（96520101_03_latency_refresh.png）](/Users/man/Library/Application Support/TestLens/attachments/96520101_03_latency_refresh.png)  
  文件：`/Users/man/Library/Application Support/TestLens/attachments/96520101_03_latency_refresh.png`
- 图4（7BB207E4_04_log_and_tests.png）：![图4（7BB207E4_04_log_and_tests.png）](/Users/man/Library/Application Support/TestLens/attachments/7BB207E4_04_log_and_tests.png)  
  文件：`/Users/man/Library/Application Support/TestLens/attachments/7BB207E4_04_log_and_tests.png`

---
由 TestLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。

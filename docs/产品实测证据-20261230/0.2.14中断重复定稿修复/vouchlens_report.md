# VouchLens 测试报告：RealtimeCap 0.2.14 音频中断重复 final 修复验证

- 时间：2026-12-30 19:28:18
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：680.8 秒
- **总判定：通过**

## 操作步骤/说明

在 macOS 真机安装 RealtimeCap 0.2.14 build 43，以隔离日志/RTCAP_AUTOSTART 启动，Chrome 打开 LIBVIO《老友记》S01E03 播放并产生中英字幕。步骤1：在主窗口点击暂停约 20 秒后再继续，观察历史记录与日志。步骤2：在 LIBVIO 播放器点击视频暂停 12 秒（播放器时间 22:07/22:50，显示播放按钮），主窗口显示未检测到声音，核对 history-mark 计数 43→43；随后恢复播放，等待新句定稿。步骤3：核对 live.log 中 pause/silence/sentence-final/history-mark/procverify 与最终历史条数；运行 swift test --filter InterruptionRepeatFinalTests。证据包括真实界面截图与原始日志摘录图、回归测试输出摘录图。

## 期望结果

音频中断（App 暂停与 LIBVIO 视频暂停）期间不会重复刷同一句 final 或重复写历史；恢复后只新增下一句一次，翻译、复核继续正常；音频中断重复 final 护栏的 7 项回归测试全部通过。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | App 暂停中断场景：暂停后历史记录停在 #19「It's over.」，暂停期间没有反复刷同一句或新增重复历史；恢复后下一句 #20 只出现一次 | 通过 | 0.98 | 日志显示暂停期间无重复刷句，恢复后新增唯一历史条目，测试全部通过 | 图5；图6 |
| 2 | 视频播放暂停中断场景：LIBVIO 暂停 12 秒前后 history-mark 计数保持 43 不变，日志出现 silence 连续静音重置 Qwen3 流式上下文，主窗口显示「未检测到声音」且历史末句不重复 | 通过 | 0.98 | 日志显示LIBVIO暂停12秒history-mark保持43，恢复后新增唯一句，无重复 | 图5；图6 |
| 3 | 恢复播放后：watchdog 检测到输入恢复并清除未检测到声音提示；新句 history-mark #44 仅写入 1 条，译文为「他说他真想念你们。」且 Transformer 复核通过 #69 | 通过 | 0.98 | 日志显示恢复后新增 history-mark #44 仅1条，译文正确，Transformer复核通过，测试全部通过 | 图5；图6 |
| 4 | 日志整体无同一句重复刷屏：暂停区间无新增 sentence-final/history-mark，恢复后新增 #44 仅一条，没有 #43 重复 | 通过 | 0.98 | 日志显示恢复后仅新增#44，无#43重复，测试通过 | 图5；图6 |
| 5 | 音频中断重复 final 护栏的 7 项 Swift 回归测试全部 PASS，Executed 7 tests, with 0 failures | 通过 | 0.98 | 7项回归测试全部通过，日志显示无重复final与历史条目，符合预期 | 图6 |

## 证据

- 图1（03_app_paused.png）：![图1（03_app_paused.png）](/tmp/rtcap-interrupt-0214/shots/03_app_paused.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/03_app_paused.png`
- 图2（04_after_app_resume.png）：![图2（04_after_app_resume.png）](/tmp/rtcap-interrupt-0214/shots/04_after_app_resume.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/04_after_app_resume.png`
- 图3（05_main_paused_player.png）：![图3（05_main_paused_player.png）](/tmp/rtcap-interrupt-0214/shots/05_main_paused_player.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/05_main_paused_player.png`
- 图4（06_main_after_resume_e03_end.png）：![图4（06_main_after_resume_e03_end.png）](/tmp/rtcap-interrupt-0214/shots/06_main_after_resume_e03_end.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/06_main_after_resume_e03_end.png`
- 图5（evidence_log_timeline.png）：![图5（evidence_log_timeline.png）](/tmp/rtcap-interrupt-0214/shots/evidence_log_timeline.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/evidence_log_timeline.png`
- 图6（evidence_unit_tests.png）：![图6（evidence_unit_tests.png）](/tmp/rtcap-interrupt-0214/shots/evidence_unit_tests.png)  
  文件：`/tmp/rtcap-interrupt-0214/shots/evidence_unit_tests.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
# VouchLens 测试报告：LIBVIO实测-暂停继续、会议模式与退出清理（0.2.12）

- 时间：2026-12-30 17:59:59
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：136.7 秒
- **总判定：通过**

## 操作步骤/说明

图1：在 /Applications/实时翻译.app 修复后构建（版本号升0.2.12前，源码相同）上播放 LIBVIO 老友记 E03/E04，会议模式开，17:42:13 点暂停、17:42:46 点继续，随后停止；日志 /tmp/rtcap-libvio-multi/fix2/live.log，会议文件位于 fix2/meetings/2026-12-30_17-41-37。图2：0.2.12 build41 播放 LIBVIO E04 后 SIGTERM 退出，日志 /tmp/rtcap-libvio-final/live.log，退出后用 pgrep/lsof 验证无残留。

## 期望结果

检查两张日志证据卡：图1 为 0.2.12 同源代码在会议模式开启时的暂停/继续实测日志，应显示 17:42:13 暂停（录音暂停写入）、17:42:46 继续（录音继续写入、会议=开），继续后 ASR 延迟为 818 / 497 / 1108 / 826 / 707 ms，latency-anomaly 0 次，会议记录.txt 与录音.wav 已保存；图2 为 0.2.12 最终构建 SIGTERM 正常退出日志，应显示收到终止信号15后退出清理 8088 与 8090 两个 llama-server、停止采集、endSession，终止后无 RealtimeCap/asr_bridge/llama-server 残留且 8088/8090 无监听。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1 显示 17:42:13 暂停且录音暂停写入，17:42:46 继续且录音继续写入、会议=开 | 通过 | 0.98 | 图1日志显示17:42:13暂停、17:42:46继续，会议=开，录音状态与ASR延迟均符合预期 | 图1 |
| 2 | 图1 显示继续后 ASR 延迟 818/497/1108/826/707 ms 且 latency-anomaly 0 次、无 22 秒以上虚假延迟 | 通过 | 0.98 | 图1显示继续后ASR延迟818/497/1108/826/707ms且latency-anomaly 0次，符合期望 | 图1 |
| 3 | 图1 显示会议记录.txt 与录音.wav 已保存及路径 | 通过 | 0.98 | 图1日志明确显示会议文件已保存至指定路径，含会议记录.txt与录音.wav | 图1 |
| 4 | 图2 显示收到终止信号 15 后退出清理 8088 与 8090 两个 llama-server，并停止采集 | 通过 | 0.98 | 图2显示收到终止信号15后关闭8088与8090 llama-server，停止采集，无残留 | 图2 |
| 5 | 图2 显示终止后无 RealtimeCap/asr_bridge/llama-server 残留、8088/8090 无监听 | 通过 | 0.98 | 图2显示SIGTERM后无残留，lsof验证8088/8090无监听 | 图2 |

## 证据

- 图1（05_pause_resume_meeting.png）：![图1（05_pause_resume_meeting.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/05_pause_resume_meeting.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/05_pause_resume_meeting.png`
- 图2（06_clean_exit.png）：![图2（06_clean_exit.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/06_clean_exit.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/06_clean_exit.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
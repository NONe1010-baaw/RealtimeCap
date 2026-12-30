# VouchLens 测试报告：LIBVIO多剧集-真实播放、字幕与日志指标（0.2.12）

- 时间：2026-12-30 17:57:06
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：160.6 秒
- **总判定：通过**

## 操作步骤/说明

2026-12-30 在 Chrome 实际打开 LIBVIO 老友记第一季 E01–E04 播放；运行 /Applications/实时翻译.app 0.2.12 build41，启用 Transformer 1.7B ASR、0.8B 翻译、Qwen3.5 4B 官方复核，监听电脑内部音频；图3 由最终构建 E04 原始 live.log 统计生成。

## 期望结果

检查四张证据图：图1 为 Chrome 打开 LIBVIO《老友记 第一季 第03集》的播放页（地址 libvio.host/w/4553-1-3.html，有剧集列表）；图2 为 RealtimeCap 主窗口「监听中·电脑内部」，历史记录有多句中英对照字幕、底部有字幕浮层；图3 为 0.2.12 build41 在 LIBVIO S01E04 连续播放的实机日志统计卡，应清楚显示：丢块 0 次、定稿 cue 98 条、历史写入 50 行、ASR 延迟 P95 1947ms、4B 复核采纳修正 6 次。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1 可辨认 LIBVIO 老友记第03集页面、地址 libvio.host/w/4553-1-3.html 和剧集列表 | 通过 | 0.98 | 图1显示LIBVIO老友记第03集页面及剧集列表，地址正确 | 图1 |
| 2 | 图2 显示实时翻译窗口「监听中·电脑内部」，历史记录有多句中英对照字幕，底部有字幕浮层 | 通过 | 0.95 | 图2显示历史记录有多句中英对照字幕，底部有字幕浮层 | 图2 |
| 3 | 图3 统计卡显示：音频丢块 0 次、定稿 cue 98 条、历史写入 50 行 | 通过 | 0.98 | 图3显示音频丢块0次、定稿cue98条、历史写入50行，与期望一致 | 图3 |
| 4 | 图3 统计卡显示：ASR 延迟 P95 1947ms、4B 复核采纳修正 6 次 | 通过 | 0.98 | 图3显示ASR延迟P95为1947ms，4B复核采纳修正6次，符合期望 | 图3 |

## 证据

- 图1（01_libvio_e03_browser.png）：![图1（01_libvio_e03_browser.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/01_libvio_e03_browser.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/01_libvio_e03_browser.png`
- 图2（02_app_main_history.png）：![图2（02_app_main_history.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/02_app_main_history.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/02_app_main_history.png`
- 图3（04_final_e04_stats.png）：![图3（04_final_e04_stats.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/04_final_e04_stats.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/04_final_e04_stats.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
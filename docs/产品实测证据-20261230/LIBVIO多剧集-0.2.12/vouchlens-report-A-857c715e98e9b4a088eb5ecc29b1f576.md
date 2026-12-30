# VouchLens 测试报告：LIBVIO多剧集-真实播放与实时字幕（0.2.12）

- 时间：2026-12-30 17:55:09
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：99.9 秒
- **总判定：不通过**

## 操作步骤/说明

实际在 Chrome 打开 LIBVIO 老友记第一季 E01–E04，开启 RealtimeCap 实时翻译（Transformer 1.7B 识别 + 0.8B 翻译 + Qwen3.5 4B 复核）监听电脑内部音频；截图来自真实播放与实时翻译窗口；最终构建 0.2.12 在 E04 连续播放后由原始 live.log 统计生成日志统计卡。

## 期望结果

1) 浏览器显示 LIBVIO《老友记 第一季 第03集》播放页，地址为 libvio.host/w/4553-1-3.html，页面有剧集列表和第03集高亮；
2) 实时翻译主窗口处于「监听中·电脑内部」，历史记录显示多句中英对照字幕（例如 Hey, buddy, what's up? / 嗨，哥们儿，咋样？），底部有实时中文字幕浮层；
3) 0.2.12 build 41 在 LIBVIO 第04集连续播放 17:45:44–17:48:17 的实机日志统计卡显示：音频丢块 0 次、定稿 cue 98 条、历史写入 50 行、ASR 延迟 P50 911ms / P95 1947ms / Max 3868ms、4B 复核采纳修正 6 次。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 浏览器证据可辨认 LIBVIO 老友记第03集页面、地址 libvio.host/w/4553-1-3.html 和剧集列表 | 通过 | 0.98 | 图1显示第03集页面及地址，图2显示实时翻译监听中及历史记录，图3显示日志统计 | 图1；图2；图3 |
| 2 | 实时翻译主窗口处于监听中，历史记录里有多句中英对照字幕，底部有中文字幕浮层 | 通过 | 0.95 | 图1显示第03集高亮，图2显示实时翻译窗口监听中且有历史记录，底部有字幕浮层 | 图1；图2 |
| 3 | 日志统计卡显示 0 次丢块、98 条定稿 cue、50 行历史、ASR P95 1947ms、4B 复核采纳修正 6 次 | 不通过 | 0.80 | 日志显示4B复核采纳修正6次，但统计卡写31条记录采纳修正6次，与期望不符 | 图3 |

## 证据

- 图1（01_libvio_e03_browser.png）：![图1（01_libvio_e03_browser.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/01_libvio_e03_browser.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/01_libvio_e03_browser.png`
- 图2（02_app_main_history.png）：![图2（02_app_main_history.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/02_app_main_history.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/02_app_main_history.png`
- 图3（04_final_e04_stats.png）：![图3（04_final_e04_stats.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/04_final_e04_stats.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/LIBVIO多剧集-0.2.12/04_final_e04_stats.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
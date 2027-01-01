# VouchLens 测试报告：0.2.22 · 自动兜底首帧仅英文（qwen3.5 交叉复核）

- 时间：2027-01-01 19:13:18
- 模型：Qwen3.5-4B (`qwen3.5-4b`)
- 耗时：12.4 秒
- **总判定：通过**

## 操作步骤/说明

0.2.22 构建，自动兜底模式、双语显示、同一段英语对白回放 2.490 秒时的悬浮字幕窗帧。只核对文字内容。

## 期望结果

图1是自动兜底模式双语字幕出现原文的第一帧：画面只有英文原文，没有中文译文。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1只有英文「Maybe. Wait a minute.」，没有任何中文。 | 通过 | 0.95 | 图1清晰显示英文原文’Maybe. Wait a minute.’，无中文译文，符合期望。 | 图1 |

## 证据

- 图1（02490.png）：![图1（02490.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02490.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02490.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
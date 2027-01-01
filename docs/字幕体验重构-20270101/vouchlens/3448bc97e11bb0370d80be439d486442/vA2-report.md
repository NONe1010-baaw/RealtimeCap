# VouchLens 测试报告：0.2.22 · 仅原文显示时只有英文

- 时间：2027-01-01 19:06:51
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：2.8 秒
- **总判定：通过**

## 操作步骤/说明

0.2.22 构建 Transformer 模式、显示方式选仅原文，同一段英语对白回放 2.451 秒时的悬浮字幕窗帧。只核对文字内容。

## 期望结果

图1是仅原文显示：画面只出现英文，不出现任何中文文字。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1只有英文原文「Maybe. Wait a minute.」，没有任何中文。 | 通过 | 0.98 | 图1显示英文原文，无中文文字，符合期望 | 图1 |

## 证据

- 图1（02451.png）：![图1（02451.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-src-short/region-overlay/02451.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-src-short/region-overlay/02451.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
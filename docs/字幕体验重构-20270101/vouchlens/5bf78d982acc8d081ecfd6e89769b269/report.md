# VouchLens 测试报告：0.2.22 改后 · 三种模式的首条原文与同条译文（悬浮窗）

- 时间：2027-01-01 19:04:43
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：57.1 秒
- **总判定：不通过**

## 操作步骤/说明

0.2.22 构建用同一段约 30 秒对白实时回放，证据为悬浮字幕窗裁剪帧，文件名是回放时间（毫秒）。图1–2 是 Transformer 双语（02.511 秒、02.839 秒）；图3–4 是自动兜底双语（02.490 秒、02.833 秒）；图5–6 是仅兜底双语（01.804 秒、02.779 秒）；图7 是仅原文（02.451 秒）；图8 是仅译文（02.461 秒）。只核对画面中出现的文字。

## 期望结果

同一段英语对白在 Transformer、自动兜底、仅兜底三种运行模式下，原文先出现在悬浮字幕里，随后同一条字幕内补出中文译文；仅原文显示时只有英文没有中文，仅译文显示时只有中文没有英文。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1只有英文「Maybe. Wait a minute.」，没有中文。 | 通过 | 0.98 | 图1显示仅英文，符合仅原文模式期望 | 图1 |
| 2 | 图2同一条字幕同时含中文「也许。等一下。」和英文「Maybe. Wait a minute.」。 | 不通过 | 0.95 | 图2显示同条字幕同时含中英文，违背仅原文模式下应无中文的期望 | 图2 |
| 3 | 图3只有英文「Maybe. Wait a minute.」；图4同条同时含中文「或许。等一下。」和英文「Maybe. Wait a minute.」。 | 通过 | 0.98 | 图3仅英文，图4同条含中英，符合预期 | 图3；图4 |
| 4 | 图5与图6都能同时看到中文（「或许」或「也许」）和英文「Maybe」出现在同一条字幕里。 | 不通过 | 0.98 | 图5、图6显示中英文同框，违背仅原文/译文模式应仅显示一种语言的要求 | 图5；图6 |
| 5 | 图7只有英文原文，没有中文译文。 | 通过 | 0.98 | 图7显示仅英文原文，无中文译文，符合期望 | 图7 |
| 6 | 图8只有中文译文，没有英文原文。 | 不通过 | 0.98 | 图8仅显示中文译文，无英文原文，不符合期望结果 | 图8 |

## 证据

- 图1（02511.png）：![图1（02511.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/02511.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/02511.png`
- 图2（02839.png）：![图2（02839.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/02839.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/02839.png`
- 图3（02490.png）：![图3（02490.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02490.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02490.png`
- 图4（02833.png）：![图4（02833.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02833.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-live/region-overlay/02833.png`
- 图5（01804.png）：![图5（01804.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-fallback_only-live/region-overlay/01804.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-fallback_only-live/region-overlay/01804.png`
- 图6（02779.png）：![图6（02779.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-fallback_only-live/region-overlay/02779.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-fallback_only-live/region-overlay/02779.png`
- 图7（02451.png）：![图7（02451.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-src-short/region-overlay/02451.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-src-short/region-overlay/02451.png`
- 图8（02461.png）：![图8（02461.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-dst-brief/region-overlay/02461.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-auto_fallback-dst-brief/region-overlay/02461.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
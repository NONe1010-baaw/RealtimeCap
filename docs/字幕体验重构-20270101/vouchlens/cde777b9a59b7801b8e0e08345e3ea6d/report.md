# VouchLens 测试报告：0.2.22 · 双语模式下原文先出、同条补中文（三种运行模式）

- 时间：2027-01-01 19:12:57
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：15.1 秒
- **总判定：不通过**

## 操作步骤/说明

0.2.22 构建用同一段约 30 秒英语对白实时回放。证据为悬浮字幕窗裁剪帧，文件名是回放时间（毫秒）。图1–2 来自 Transformer 模式（02.511 秒、02.839 秒）；图3–4 来自自动兜底模式（02.490 秒、02.833 秒）；图5–6 来自仅兜底模式（01.804 秒、02.779 秒）。只核对画面里的文字。

## 期望结果

这些画面是双语悬浮字幕：每条字幕先只显示英文原文，随后在同一条字幕里补出中文译文，形成中文在上、英文在下的双语字幕。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1只有英文「Maybe. Wait a minute.」，没有中文。 | 通过 | 0.95 | 图1仅显示英文，符合先出英文的要求 | 图1 |
| 2 | 图2同一条字幕上同时有中文「也许。等一下。」和英文「Maybe. Wait a minute.」。 | 通过 | 0.98 | 图2显示同一条字幕内中文在上英文在下，符合双语补译要求 | 图2 |
| 3 | 图3只有英文「Maybe. Wait a minute.」，没有中文。 | 不通过 | 0.95 | 图3仅显示英文，无中文补全 | 图3 |
| 4 | 图4同一条字幕上同时有中文「或许。等一下。」和英文「Maybe. Wait a minute.」。 | 通过 | 0.98 | 图4显示中文在上英文在下，符合双语字幕要求 | 图4 |
| 5 | 图5同一条字幕上同时有中文（「或许」或「也许」）和英文「Maybe」。 | 通过 | 0.98 | 图5显示'或许。Maybe.'，符合先英文后补中文的要求 | 图5 |
| 6 | 图6同一条字幕上同时有中文和英文「Maybe wait a minute. you're not.」。 | 通过 | 0.98 | 图6显示同一条字幕内中文在上英文在下，符合双语补译要求 | 图6 |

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

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
# VouchLens 测试报告：0.2.22 · 长句译文持续递进、上一条稳定、主窗口双语

- 时间：2027-01-01 19:07:03
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：115.7 秒
- **总判定：通过**

## 操作步骤/说明

0.2.22 构建 Transformer 模式、双语显示、同一段英语对白回放。证据为悬浮窗或主窗口裁剪帧，文件名是回放时间（毫秒）。图1–4 是同一段长句的连续四个时刻（08.622、08.947、09.277、09.605 秒）；图5–6 为 14.208 秒与 15.185 秒；图7 为悬浮窗 18.783 秒；图8 为主窗口 18.591 秒。只核对画面里的文字，不比较亮度。

## 期望结果

这组双语字幕画面显示：同一条长句的译文在中文字幕里逐步变长直到完整；上方上一条字幕保持同一段文字且被补上对应中文译文；下方当前条中文和英文配对；主窗口显示同样的上下两条双语字幕。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 图1至图4下方那条的英文都是「Yes. Oh, this is a dear diary moment.」，其中文从「是的，哦，这是亲爱。」逐步补全到「是的。哦，这是一段珍贵日记时刻。」（至少三张图的中文长度不相同）。 | 通过 | 0.98 | 图1-4中下方中文逐步补全，上方字幕稳定，主窗口与悬浮窗显示一致 | 图1；图2；图3；图4 |
| 2 | 图5与图6的上方那条文字完全相同：中文「富仔，等一下。我可以取消。」配英文「Rich, wait. I can cancel.」。 | 通过 | 0.98 | 图5与图6上方文字完全一致，均为「富仔，等一下。我可以取消。」配英文，符合期望 | 图5；图6 |
| 3 | 图6的下方当前条同时含中文「请别走，我会没事的。」和英文「Please no, go. I'll be fine.」。 | 通过 | 0.95 | 图6显示当前条含中英配对，上方条目文字稳定，符合双语递进要求 | 图6 |
| 4 | 图7上方那条同时含中文「我会没事的，我是罗斯，你还好吗？」和英文「I'll be fine. I, Ross, are you okay?」；下方那条同时含中文「我意思是，你要留在这里吗？」和英文「I mean, do you want me to stay?」。 | 通过 | 0.98 | 图7上方字幕稳定，下方字幕递进完整，主窗口图8显示相同双语，符合期望 | 图7；图8 |
| 5 | 图8是主窗口画面，同样同时显示上下两条中英双语字幕。 | 通过 | 0.98 | 图8显示主窗口同时呈现上下双语字幕，符合期望 | 图8 |

## 证据

- 图1（08622.png）：![图1（08622.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/08622.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/08622.png`
- 图2（08947.png）：![图2（08947.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/08947.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/08947.png`
- 图3（09277.png）：![图3（09277.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/09277.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/09277.png`
- 图4（09605.png）：![图4（09605.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/09605.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/09605.png`
- 图5（14208.png）：![图5（14208.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/14208.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/14208.png`
- 图6（15185.png）：![图6（15185.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/15185.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/15185.png`
- 图7（18783.png）：![图7（18783.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/18783.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-overlay/18783.png`
- 图8（18591.png）：![图8（18591.png）](/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-main/18591.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/clean-transformer-live/region-main/18591.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
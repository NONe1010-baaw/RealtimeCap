# VouchLens 测试报告：0.2.22 改后 · 指标卡与交付信息核对

- 时间：2027-01-01 19:09:02
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：209.8 秒
- **总判定：通过**

## 操作步骤/说明

四张卡片是按实测日志与统计生成的中文数据卡：卡1 改前 0.2.21；卡2 改后 0.2.22 三模式主指标；卡3 改后阅读保护与显示方式；卡4 改后回归测试与交付。请按编号读文字并核对数字。

## 期望结果

四张数据卡分别写明改前基线、改后三模式指标、阅读保护与显示方式、回归测试与交付信息，数字与改前/改后实测一致。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 卡1写有：回填上一条 11 次、补翻中位 643 ms、可读仅 0.82 秒、第 2.48 秒已有识别 16.80 秒才首次提交字幕。 | 通过 | 0.98 | 图1显示改前数据与期望一致，如'回填上一条 11 次'等 | 图1 |
| 2 | 卡2表中「定稿条数 = 历史条数」三列分别是 3 = 3、3 = 3、6 = 6；「回填上一条 / 改写 / 跨句错配」三列都是 0。 | 通过 | 0.98 | 图2中明确显示「定稿条数 = 历史条数」三列均为3=3、3=3、6=6，且「回填上一条 / 改写 / 跨句错配」三列均为0 | 图2 |
| 3 | 卡2表中「短译文可读 ≥1.2 秒」为 12/12 最短 1.209、12/12 最短 1.205、10/10 最短 1.217；「相邻提交 <1 秒」都是 0；「原文上屏 ≤150 毫秒」为 11/12、11/12、7/10。 | 通过 | 0.98 | 图2中「短译文可读 ≥1.2 秒」显示12/12最短1.209等，与期望一致 | 图2 |
| 4 | 卡3写有：47 条离屏字幕连续可读最短 1.205 秒、每句 3 次更新上限已移除、会议双路定稿前历史 0 条定稿后 2 条。 | 通过 | 0.98 | 图3显示'47条离屏字幕连续可读最短1.205秒'等信息与期望一致 | 图3 |
| 5 | 卡4写有：Swift 371 项执行 1 项跳过 0 失败、Python 83 项全部通过、0.2.22 build 52。 | 通过 | 0.98 | 图4显示Swift 371项执行1项跳过0失败、Python83项全部通过、0.2.22 build 52，与期望一致 | 图4 |

## 证据

- 图1（card-1-before.png）：![图1（card-1-before.png）](/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-1-before.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-1-before.png`
- 图2（card-2-after-main.png）：![图2（card-2-after-main.png）](/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-2-after-main.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-2-after-main.png`
- 图3（card-3-after-reading.png）：![图3（card-3-after-reading.png）](/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-3-after-reading.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-3-after-reading.png`
- 图4（card-4-tests-delivery.png）：![图4（card-4-tests-delivery.png）](/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-4-tests-delivery.png)  
  文件：`/private/tmp/rtcap-fix.MNB9i9Pc/cards/card-4-tests-delivery.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
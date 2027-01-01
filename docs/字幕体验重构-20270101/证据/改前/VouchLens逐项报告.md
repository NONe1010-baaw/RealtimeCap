# VouchLens 逐项报告

共 18 轮，22 个检查点。VouchLens 原始判定为 11 个通过、11 个不通过、0 个存疑。以单帧有无特定文字为目标的检查包含前后对照。此处的通过数不能用来估算产品合格率。

VouchLens 0.2.2 在本机执行。原有 MCP 连接返回 HTTP 401，改用应用自带的本地 stdio 接口。每轮先检查状态，提交判定、等待完成，再读取报告。以下保留模型输出原文，包括个别误读。各图链接指向本地归档的截图副本，原始请求和工具报告的路径仍指向采集时的位置。

## 如何核对

- 第 1 至 3 轮按时间排列。前后两帧没有目标译文，中间帧有。同一段中文能连续看见多久，要结合采集时间计算。第 3 轮理由把字幕称为按钮，这个描述不采用。
- 第 4 轮捕捉到已上移译文更改。第 5 和第 8 轮跨帧比对漏判。第 6、7 轮复核第 5 轮的两张原图，单帧分别识别出不同的整行中文。第 8 轮是仅译文模式的另一段采样，可直接点开原图核对。
- 第 9 轮确认当前英文的末尾被撤回。第 10 至 12 轮对应工作区实际应用的主窗口。第 13 轮是安装版的仅兜底对照。第 14 轮是会议双路事件注入，使用真实字幕视图和本机翻译，未走现场采集。
- 第 15、16 轮只问短答上移时有无中文。先出原文符合最终要求，单帧缺中文不直接判为体验故障。第 17、18 轮为早期探索，使用默认阈值和不同的复核配置，部分读图结果与后续单帧判定冲突，单列留档。

所有停留和延迟结论都由采集时间与应用事件复核。具体判据、方法和修复设计见同目录《字幕诊断与实施方案》。

## 01　安装版 Transformer · 可读时段取样 7866　`read1`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`bb12ffdc7eac82db955b1c3a250997e4`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 4.19 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/bb12ffdc7eac82db955b1c3a250997e4/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/bb12ffdc7eac82db955b1c3a250997e4/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read1/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read1/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read1/case.json)

本轮期望　在这一帧可直接读到指定的中文译文。

- [图1 · 07866.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/07866.png)　installed-transformer-actual，回放约 7.866 秒，悬浮字幕

**1. 图中显示了“他终于约你出来”这一段中文字，若下方只有英文或没有该句中文则判不通过。请抄录所见中文。**

不通过（置信度 0.95）　图中显示英文，未见“他终于约你出来”中文

关联证据　[图1 · 07866.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/07866.png)

## 02　安装版 Transformer · 可读时段取样 8225　`read2`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`2c7f5c8dccdc2de6d0cc9b5bf6774d7a`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 4.60 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/2c7f5c8dccdc2de6d0cc9b5bf6774d7a/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/2c7f5c8dccdc2de6d0cc9b5bf6774d7a/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read2/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read2/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read2/case.json)

本轮期望　在这一帧可直接读到指定的中文译文。

- [图1 · 08225.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/08225.png)　installed-transformer-actual，回放约 8.225 秒，悬浮字幕

**1. 图中显示了“他终于约你出来”这一段中文字，若下方只有英文或没有该句中文则判不通过。请抄录所见中文。**

通过（置信度 0.98）　图1中清晰显示中文“他终于约你出来。”

关联证据　[图1 · 08225.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/08225.png)

## 03　安装版 Transformer · 可读时段取样 8549　`read3`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`23acf8a798075dfa6e984f8c01ef5723`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 2.66 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/23acf8a798075dfa6e984f8c01ef5723/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/23acf8a798075dfa6e984f8c01ef5723/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read3/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read3/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/read3/case.json)

本轮期望　在这一帧可直接读到指定的中文译文。

- [图1 · 08549.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/08549.png)　installed-transformer-actual，回放约 8.549 秒，悬浮字幕

**1. 图中显示了“他终于约你出来”这一段中文字，若下方只有英文或没有该句中文则判不通过。请抄录所见中文。**

不通过（置信度 0.95）　图1中无指定中文，仅有英文和“Yes.”按钮

关联证据　[图1 · 08549.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-overlay/08549.png)

## 04　上一条文字一致性复判 · transformer　`t2`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`1324abbda66707519e20aed2b7b0802f`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 10.60 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/1324abbda66707519e20aed2b7b0802f/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/1324abbda66707519e20aed2b7b0802f/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/t2/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/t2/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/t2/case.json)

本轮期望　双语字幕上移后不反复重译。对照两帧，判断第一行中文有无任何增删改字。

- [图1 · 03554.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/03554.png)　installed-transformer-actual，回放约 3.554 秒，悬浮字幕
- [图2 · 04203.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/04203.png)　installed-transformer-actual，回放约 4.203 秒，悬浮字幕

**1. 两张截图最上面一行的中文文字完全一致。请分别读出两张图的中文原文，逐字比较。**

不通过（置信度 0.95）　图1中文为'等一下嘛。'，图2为'等一下。'，末字不同

关联证据　[图1 · 03554.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/03554.png)　[图2 · 04203.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/04203.png)

## 05　上一条文字一致性复判 · auto_fallback　`a2`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`4a05a8599aecad6f728d4b453d37972a`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 4.76 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/4a05a8599aecad6f728d4b453d37972a/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/4a05a8599aecad6f728d4b453d37972a/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a2/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a2/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a2/case.json)

本轮期望　双语字幕上移后不反复重译。对照两帧，判断第一行中文有无任何增删改字。

- [图1 · 07324.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07324.png)　installed-auto_fallback-actual，回放约 7.324 秒，悬浮字幕
- [图2 · 07989.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07989.png)　installed-auto_fallback-actual，回放约 7.989 秒，悬浮字幕

**1. 两张截图最上面一行的中文文字完全一致。请分别读出两张图的中文原文，逐字比较。**

通过（置信度 0.98）　两图中文均无增删改字，内容一致

关联证据　[图1 · 07324.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07324.png)　[图2 · 07989.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07989.png)

## 06　自动兜底 · 上条中文单帧辨认 7324　`a3`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`d0ec6986e3130a486815aaebfdbdc19c`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 3.42 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/d0ec6986e3130a486815aaebfdbdc19c/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/d0ec6986e3130a486815aaebfdbdc19c/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a3/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a3/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a3/case.json)

本轮期望　读取画面上方的一行简体中文，检查其中是否包含给定字串。

- [图1 · 07324.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07324.png)　installed-auto_fallback-actual，回放约 7.324 秒，悬浮字幕

**1. 图中文字包含“在一起。”这一连续片段。请在判定理由里写出整行中文。**

通过（置信度 0.98）　图1显示文字为“和酒人保罗在一起。”，包含“在一起。”片段

关联证据　[图1 · 07324.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07324.png)

## 07　自动兜底 · 上条中文单帧辨认 7989　`a4`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`2a5d902afe39caad46a053b6d5215f8b`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 3.30 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/2a5d902afe39caad46a053b6d5215f8b/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/2a5d902afe39caad46a053b6d5215f8b/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a4/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a4/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/a4/case.json)

本轮期望　读取画面上方的一行简体中文，检查其中是否包含给定字串。

- [图1 · 07989.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07989.png)　installed-auto_fallback-actual，回放约 7.989 秒，悬浮字幕

**1. 图中文字包含“酒鬼吗？”这一连续片段。请在判定理由里写出整行中文。**

通过（置信度 0.98）　图1显示中文“保罗是酒鬼吗？”包含“酒鬼吗？”片段

关联证据　[图1 · 07989.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/07989.png)

## 08　只显示译文 · 已安装版自动兜底两帧的上行　`dst`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`5f041bab993ba8263e6f6cc8d7b41de3`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 4.53 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/5f041bab993ba8263e6f6cc8d7b41de3/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/5f041bab993ba8263e6f6cc8d7b41de3/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/dst/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/dst/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/dst/case.json)

本轮期望　已移至上方的完整中文句子在同一位置保持不变。

- [图1 · 07421.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-dst-short/region-overlay/07421.png)　installed-auto_fallback-dst-short，回放约 7.421 秒，悬浮字幕
- [图2 · 08070.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-dst-short/region-overlay/08070.png)　installed-auto_fallback-dst-short，回放约 8.070 秒，悬浮字幕

**1. 两张截图的上方第一行文字逐字不变。请分别列出上行的内容，若有字词变化，判为不通过。**

通过（置信度 0.98）　图1与图2上方第一行文字均未变化，符合期望

关联证据　[图1 · 07421.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-dst-short/region-overlay/07421.png)　[图2 · 08070.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-dst-short/region-overlay/08070.png)

## 09　安装版仅原文 · 跨帧末尾变化　`so`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`6116e39890e33f421844080e72df9acf`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 5.61 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/6116e39890e33f421844080e72df9acf/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/6116e39890e33f421844080e72df9acf/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/so/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/so/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/so/case.json)

本轮期望　上、下分别为前一句和当前句，仅比较两张图最下面一行的英文末尾。

- [图1 · 04074.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-src-brief/region-overlay/04074.png)　installed-transformer-src-brief，回放约 4.074 秒，悬浮字幕
- [图2 · 04794.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-src-brief/region-overlay/04794.png)　installed-transformer-src-brief，回放约 4.794 秒，悬浮字幕

**1. 图1最下一行末尾的两个单词都保留在图2最下一行中。请分别读出两图最下一行的最后两个单词。**

不通过（置信度 0.95）　图2末尾缺失'is with.'，与图1末尾不一致

关联证据　[图2 · 04794.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-src-brief/region-overlay/04794.png)

## 10　当前工作区 · 实时主窗口的第一条字幕　`wt`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`9217b6e9f9915f464f45bac7444def38`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 5.30 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/9217b6e9f9915f464f45bac7444def38/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/9217b6e9f9915f464f45bac7444def38/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wt/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wt/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wt/case.json)

本轮期望　前 15 秒有连续英文对白，已经产生识别结果，主窗口应显示英文原文。

- [图1 · 15230.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-transformer-actual/region-main/15230.png)　work-transformer-actual，回放约 15.230 秒，主窗口当前字幕

**1. 回放约 15 秒时，画面已显示英语对白的原文。只出现界面提示不算。**

不通过（置信度 0.8）　图1显示仅提示文字，无实际英文对白原文显示

关联证据　[图1 · 15230.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-transformer-actual/region-main/15230.png)

## 11　工作区自动兜底 · 单独运行　`wa`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`738ce9e1467c66fa505f837d30bf0517`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 5.18 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/738ce9e1467c66fa505f837d30bf0517/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/738ce9e1467c66fa505f837d30bf0517/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wa/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wa/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/wa/case.json)

本轮期望　连续英语音频输入 15 秒后主窗口应显示字幕。

- [图1 · 15039.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-auto_fallback-clean/region-main/15039.png)　work-auto_fallback-clean，回放约 15.039 秒，主窗口当前字幕

**1. 画面已有英语对白原文，只有界面提示则不通过。**

不通过（置信度 0.95）　图1显示仅提示文字，无实际字幕原文

关联证据　[图1 · 15039.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-auto_fallback-clean/region-main/15039.png)

## 12　只显示原文 · 工作区首条字幕　`src`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`dc4ad49b5305a2b9ae44a7cabd2ae7bf`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 5.18 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/dc4ad49b5305a2b9ae44a7cabd2ae7bf/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/dc4ad49b5305a2b9ae44a7cabd2ae7bf/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/src/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/src/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/src/case.json)

本轮期望　开启只显示原文，语音已有可用识别结果时应有英文对白。

- [图1 · 15168.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-transformer-src-short/region-main/15168.png)　work-transformer-src-short，回放约 15.168 秒，主窗口当前字幕

**1. 在当前字幕区域已经显示有英语原文，只有界面说明文字不满足。**

不通过（置信度 0.8）　图1显示“正在聆听...”提示，未见英文原文，与期望不符

关联证据　[图1 · 15168.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/work-transformer-src-short/region-main/15168.png)

## 13　仅兜底 · 首条字幕随语音递进　`f2`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`b20474dc03f4fd2af07a1d4439e48321`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 6.76 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/b20474dc03f4fd2af07a1d4439e48321/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/b20474dc03f4fd2af07a1d4439e48321/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/f2/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/f2/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/f2/case.json)

本轮期望　首条字幕有逐步增长的英文原文和中文译文。

- [图1 · 01881.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/01881.png)　installed-fallback_only-actual，回放约 1.881 秒，悬浮字幕
- [图2 · 03176.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/03176.png)　installed-fallback_only-actual，回放约 3.176 秒，悬浮字幕
- [图3 · 04151.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/04151.png)　installed-fallback_only-actual，回放约 4.151 秒，悬浮字幕

**1. 三张图都是同一条字幕，均有中英两行，而且第三张比第一张显示了更多中英文内容。**

通过（置信度 0.98）　三图均显示中英双语，且第三图内容比第一图更长

关联证据　[图1 · 01881.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/01881.png)　[图2 · 03176.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/03176.png)　[图3 · 04151.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-fallback_only-actual/region-overlay/04151.png)

## 14　会议模式 · 主窗口电脑和现场双路的递进显示　`lane`

VouchLens 判定为**通过**（pass）。共 1 个检查点，1 个通过，0 个不通过，0 个存疑。

- runId　`8697ff1113b3b2888ab69736078c1754`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 17.78 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/8697ff1113b3b2888ab69736078c1754/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/8697ff1113b3b2888ab69736078c1754/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/lane/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/lane/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/lane/case.json)

本轮期望　双路在定稿前分别显示原文，随后同一栏补译、继续递进。

- [图1 · 00002.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00002.png)　图1 两路原文到达，均未定稿
- [图2 · 00003.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00003.png)　图2 第一轮译文返回，均未定稿
- [图3 · 00004.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00004.png)　图3 两路都继续发言，均未定稿

**1. 图1中电脑和现场两栏分别有英文原文，图2在两栏原来的英文旁增加了对应中文，图3仍分成电脑和现场两栏且两句都扩展了。**

通过（置信度 0.98）　图1-3显示双路原文先显示，后补译并递进，符合期望

关联证据　[图1 · 00002.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00002.png)　[图2 · 00003.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00003.png)　[图3 · 00004.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/lanes/region-main/00004.png)

## 15　短答上移时的译文状态 · 单帧复判　`yes1`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`2f3255a71690bb807428f3217a45e86e`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 2.67 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/2f3255a71690bb807428f3217a45e86e/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/2f3255a71690bb807428f3217a45e86e/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes1/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes1/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes1/case.json)

本轮期望　短答由当前条移入上一条时，原文与译文均已显示。

- [图1 · 08874.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/08874.png)　installed-transformer-actual，回放约 8.874 秒，悬浮字幕

**1. 截图中能读到“是的”这两个汉字。**

不通过（置信度 0.7）　截图仅显示英文“Yes.”，未见原文与译文同时显示

关联证据　[图1 · 08874.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer-actual/region-upper/08874.png)

## 16　自动兜底的短答上移状态 · 单帧复判　`yes2`

VouchLens 判定为**不通过**（fail）。共 1 个检查点，0 个通过，1 个不通过，0 个存疑。

- runId　`d4192de9821f8e0b5bc62e6f9bc55422`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 4.19 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/d4192de9821f8e0b5bc62e6f9bc55422/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/d4192de9821f8e0b5bc62e6f9bc55422/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes2/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes2/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/yes2/case.json)

本轮期望　短答由当前条移入上一条时，原文与译文均已显示。

- [图1 · 08961.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/08961.png)　installed-auto_fallback-actual，回放约 8.961 秒，悬浮字幕

**1. 截图中能读到“是的”这两个汉字。**

不通过（置信度 0.8）　截图中仅显示英文“Yes.”，未见中文短答及译文

关联证据　[图1 · 08961.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback-actual/region-upper/08961.png)

## 17　已安装版 · Transformer 双语悬浮字幕的换句稳定性　`overlay-t1`

VouchLens 判定为**不通过**（fail）。共 3 个检查点，1 个通过，2 个不通过，0 个存疑。

- runId　`51b65255856f1d04003c5b619d2a5dd5`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 35.06 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/51b65255856f1d04003c5b619d2a5dd5/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/51b65255856f1d04003c5b619d2a5dd5/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-t1/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-t1/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-t1/case.json)

本轮期望　在英译中双语悬浮字幕中，已经移到上方的上一条应当在后续帧中文字完全固定。上下各条应有配对的中英文。

- [图1 · 03676.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/03676.png)　installed-transformer，回放约 3.676 秒，悬浮字幕
- [图2 · 04326.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/04326.png)　installed-transformer，回放约 4.326 秒，悬浮字幕
- [图3 · 08973.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/08973.png)　installed-transformer，回放约 8.973 秒，悬浮字幕
- [图4 · 09647.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/09647.png)　installed-transformer，回放约 9.647 秒，悬浮字幕

**1. 图1和图2的上方英文 Wait a minute. 对应的中文逐字相同。**

不通过（置信度 0.9）　图2中上条中文'等一下。'与图1'等一下嘛。'不同，且下条英文出现错误拼写，违反配对要求

关联证据　[图1 · 03676.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/03676.png)　[图2 · 04326.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/04326.png)

**2. 图3和图4的上方 Yes. 在两帧中都有中文译文。**

通过（置信度 0.98）　图3和图4上方'Yes.'均有对应中文'是的。'，且上下配对中英文完整

关联证据　[图3 · 08973.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/08973.png)　[图4 · 09647.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/09647.png)

**3. 图1的下方当前条同时含中文译文和英文原文。**

不通过（置信度 0.8）　图2中下条英文出现错词'is with.'，与期望的配对中英不符

关联证据　[图2 · 04326.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-transformer/region-overlay/04326.png)

## 18　已安装版 · 自动兜底 双语悬浮字幕的换句稳定性　`overlay-a1`

VouchLens 判定为**通过**（pass）。共 3 个检查点，3 个通过，0 个不通过，0 个存疑。

- runId　`a10be4be67dbf8fe7e6746d870a1b456`
- 模型　Qwen3-VL-4B（qwen3-vl-4b）　耗时 44.80 秒
- reportPath　[/Users/man/Library/Application Support/VouchLens/runs/a10be4be67dbf8fe7e6746d870a1b456/report.md](/Users/man/Library/Application%20Support/VouchLens/runs/a10be4be67dbf8fe7e6746d870a1b456/report.md)
- 归档　[原报告副本](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-a1/report.md)　[原始结果](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-a1/result.json)　[判定请求](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/VouchLens/overlay-a1/case.json)

本轮期望　在英译中双语悬浮字幕中，已经移到上方的上一条应当在后续帧中文字完全固定。上下各条应有配对的中英文。

- [图1 · 07304.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/07304.png)　installed-auto_fallback，回放约 7.304 秒，悬浮字幕
- [图2 · 08101.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/08101.png)　installed-auto_fallback，回放约 8.101 秒，悬浮字幕
- [图3 · 09394.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/09394.png)　installed-auto_fallback，回放约 9.394 秒，悬浮字幕
- [图4 · 10044.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/10044.png)　installed-auto_fallback，回放约 10.044 秒，悬浮字幕

**1. 图1和图2的上方 Paul 那条，中文逐字相同。**

通过（置信度 0.98）　图1与图2上方Paul字幕中文完全一致，符合预期

关联证据　[图1 · 07304.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/07304.png)　[图2 · 08101.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/08101.png)

**2. 图1和图2的下方 He finally 那条，中文逐字相同。**

通过（置信度 0.98）　图1与图2中下方字幕'他终于约你出去了。'中文完全一致，符合期望

关联证据　[图1 · 07304.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/07304.png)　[图2 · 08101.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/08101.png)

**3. 图3和图4上方的 Yes. 在两帧中都有中文译文。**

通过（置信度 0.98）　图3与图4中上方'Yes.'均配有中文译文，且上下条配对中英文完整

关联证据　[图3 · 09394.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/09394.png)　[图4 · 10044.png](/Users/man/.codex/visualizations/2027/01/01/01a2d0a4-818f-7052-a5ca-238f26f3c360/证据/installed-auto_fallback/region-overlay/10044.png)

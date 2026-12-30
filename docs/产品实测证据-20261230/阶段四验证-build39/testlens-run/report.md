# VouchLens 测试报告：阶段四 0.2.10 真实片源与7项收尾验收

- 时间：2026-12-30 15:07:09
- 模型：Qwen3-VL-4B (`qwen3-vl-4b`)
- 耗时：224.3 秒
- **总判定：通过**

## 操作步骤/说明

真机 macOS M2 16GB：安装 0.2.10 build 39 后启动，Chrome 打开 LIBVIO《老友记》S01E03 播放并暂停再恢复；设置页验证查看资源卡片；运行 swift test、Python unittest、check-imports 与 eval Friends 盲测。

## 期望结果

检查 0.2.10 阶段四证据：1) 验证页显示 4B 复核运行中、内存 2852 MB/端口8090/系统资源及低内存自动降0.8B说明；2) 主窗口实时监听历史中英对照字幕正常；3) 首次 TCC 系统音频授权弹窗文案与按钮完整；4) 日志摘要显示静音提示恢复、4B复核已采纳修正、照抄原文严格重试与内存峰值3111MB；5) 自动化测试272/49/128与老友记盲测识别率71%、译文可用率100%、翻译/复核延迟数据。

## 检查点判定

| # | 检查点 | 判定 | 置信度 | 理由 | 证据 |
|---|---|---|---|---|---|
| 1 | 设置页验证面板显示「复核模型内存：Qwen3.5 4B（官方）· 2852 MB（端口 8090，运行中）」，并显示系统资源可用内存 2.9/16 GB、电源适配器，以及低内存/低电量/≤8GB 自动降 0.8B 的说明。 | 通过 | 0.98 | 图1显示复核模型内存Qwen3.5 4B·2852MB（端口8090，运行中）及低内存降0.8B说明 | 图1 |
| 2 | 实时翻译主窗口截图显示正在监听电脑内部音频，并有历史记录中英对照字幕条目（如英文原文 And there's five hundred extra dollars in. 对应中文译文）。 | 通过 | 0.95 | 图1显示复核模型内存2852MB/端口8090，图2显示监听电脑内部音频并有中英对照字幕，符合期望 | 图1；图2 |
| 3 | 首次系统音频授权弹窗显示「实时翻译.app」想访问以录制你的系统音频，说明本机处理不会上传，并有不 允许/允许两个按钮。 | 通过 | 0.98 | 图3显示弹窗文案与按钮完整，符合期望 | 图3 |
| 4 | 日志摘要图显示真实播放中静音 8s 未检测到声音提示后能检测到输入恢复、4B 复核已采纳修正、译文照抄原文触发严格重试 1 次，以及 4B 复核 RSS 峰值 3111 MB 与 0 次 401 失败。 | 通过 | 0.98 | 日志摘要图显示静音恢复、4B复核采纳修正、严格重试1次、RSS峰值3111MB、0次401失败 | 图4 |
| 5 | 测试摘要图显示 Swift 272 tests / 0 failures、Python 49 tests OK、依赖检查 PASS 128 文件，以及老友记盲测识别率 71.0%、译文可用率 100%、翻译 P50 428.3ms/P95 644.5ms、复核 P50 545.9ms/P95 1179.3ms。 | 通过 | 0.98 | 图1显示复核内存2852MB/端口8090，图4日志摘要含峰值3111MB，图5测试结果含71%识别率，均符合期望 | 图1；图4；图5 |

## 证据

- 图1（compact_01_verify_resource.png）：![图1（compact_01_verify_resource.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_01_verify_resource.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_01_verify_resource.png`
- 图2（compact_03_main_history.png）：![图2（compact_03_main_history.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_03_main_history.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_03_main_history.png`
- 图3（compact_02_tcc_prompt.png）：![图3（compact_02_tcc_prompt.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_02_tcc_prompt.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_02_tcc_prompt.png`
- 图4（compact_04_log_summary.png）：![图4（compact_04_log_summary.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_04_log_summary.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_04_log_summary.png`
- 图5（compact_05_tests_blind.png）：![图5（compact_05_tests_blind.png）](/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_05_tests_blind.png)  
  文件：`/Users/man/Desktop/项目/实时翻译-交接包/docs/产品实测证据-20261230/阶段四验证-build39/compact_05_tests_blind.png`

---
由 VouchLens 本机多模态模型自动判定，仅作辅助参考；全部素材与推理均在本地完成。
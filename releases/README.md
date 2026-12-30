# 安装包（releases/）

本目录是 `package.sh` 输出的 Apple Silicon（arm64）安装包，已随仓库提交，可直接下载：

- `实时翻译-<版本>-arm64.dmg` / `.zip`：**不含模型与运行时**（约 5 MB）。首次启动后在 App 内「模型管理 › 运行时」一键安装 Python + llama.cpp，再到「获取模型」下载模型包。
- `实时翻译-<版本>-arm64.dmg.sha256`：对应 DMG 的 SHA-256 校验文件（在本目录执行 `shasum -a 256 -c 实时翻译-0.2.17-arm64.dmg.sha256`）。
- `models.lock.json`：模型锁（5 个模型包 / 13 条模型记录）。
- `backup-*/`（若存在）：`package.sh` 备份旧构建的临时目录，不提交。

## 版本清单（最新在前）

| 版本 | DMG | ZIP | 说明 |
|---|---:|---:|---|
| 0.2.17 | 5.3M | 4.8M | 字幕修订 / 双语双显、提示词 v3 |
| 0.2.16 | 5.3M | 4.8M | 本机模型推荐、自由版文案、渐进式翻译与原文字幕 |
| 0.2.15 | 5.1M | 4.6M | 识别 / 翻译延迟根因修复（B1–B4） |
| 0.2.14 | 5.1M | 4.6M | 音频中断重复 final 修复 |
| 0.2.13 | 5.1M | 4.6M | App 内一键安装运行时（Python + llama.cpp）、系统语音资产清理 |
| 0.2.12 | 4.9M | 4.4M | LIBVIO 多剧集实测修复（小块重组、暂停/继续时基、SIGTERM 清理 llama-server） |
| 0.2.11 | 4.9M | 4.4M | ASR 时基 / 翻译预算 / llama-server 清理根因修复 |
| 0.2.10 | 4.8M | 4.4M | 阶段四收尾（真实《老友记》/ LIBVIO 实测） |
| 0.2.9 | 4.8M | 4.3M | 阶段三质量根因修复（真实 TED 盲测） |
| 0.2.8 | 4.8M | 4.3M | 阶段二体验 / 性能根因修复 |
| 0.2.7 | 4.8M | 4.3M | 阶段一止血修复 |
| 0.2.6 | 4.8M | 4.3M | TestLens 第二轮剩余项收尾 |
| 0.2.5 | 4.7M | 4.3M | TestLens 第二轮根因修复 |
| 0.2.4 | 4.6M | 4.2M | 识别 / 翻译 / 复核速度与准确率根因修复 |
| 0.2.3 | 4.6M | 4.1M | 老友记报告 P0 / P1 / P2 根因修复 |
| 0.2.2 | 4.5M | 4.1M | 模型包下载源 + 侧边栏选中态 |

模型默认安装并保存在 `~/Library/Application Support/RealtimeCap/Models/<包ID>/<版本>/`。新安装按 `Resources/models_link.json` 下载 4bit / Q4_K_S 权重：标准包约 1.22G、标准包自由版约 0.50G、高精度包约 4.19G、高精度包自由版约 2.92G、兜底识别包 0.44G。

重新出轻量包（输出到本目录）：

```bash
./package.sh
```

重新生成模型包（默认输出到 `~/Library/Application Support/RealtimeCap/ModelPackSources/`）：

```bash
python3 scripts/build-model-packs.py
```

# 安装包（releases/）

本目录只保留最新版本 **0.2.23（build 53）** 的 Apple Silicon（arm64）安装包；旧版本安装包已于 2027-01-02 清理（工作区与 Git 历史中均不再保留）。

- `实时翻译-0.2.23-arm64.dmg`（约 5.4 MB）/ `实时翻译-0.2.23-arm64.zip`（约 4.9 MB）：**不含模型与运行时**。首次启动后在 App 内「模型管理 › 运行时」一键安装 Python + llama.cpp，再到「获取模型」下载模型包。
- `实时翻译-0.2.23-arm64.dmg.sha256`：DMG 的 SHA-256 校验文件（在本目录执行 `shasum -a 256 -c 实时翻译-0.2.23-arm64.dmg.sha256`）。
- `models.lock.json`：模型锁（5 个模型包 / 13 条模型记录）。

0.2.23 的改动与验收数据见[验收报告](../docs/字幕体验打磨-20270102/验收报告.md)。模型默认安装并保存在 `~/Library/Application Support/RealtimeCap/Models/<包ID>/<版本>/`。新安装按 `Resources/models_link.json` 下载 4bit / Q4_K_S 权重：标准包约 1.22G、标准包自由版约 0.50G、高精度包约 4.19G、高精度包自由版约 2.92G、兜底识别包 0.44G。

重新出轻量包（输出到本目录）：

```bash
./package.sh
```

重新生成模型包（默认输出到 `~/Library/Application Support/RealtimeCap/ModelPackSources/`）：

```bash
python3 scripts/build-model-packs.py
```

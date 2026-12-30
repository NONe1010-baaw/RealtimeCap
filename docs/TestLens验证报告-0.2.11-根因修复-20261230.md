# VouchLens 验证报告 — RealtimeCap 0.2.11 根因修复（2026-12-30）

- 被测版本：RealtimeCap 0.2.11（build 40），`/Applications/实时翻译.app`
- 判定工具：本机 VouchLens，模型 `qwen3-vl-4b`
- 证据目录：`docs/产品实测证据-20261230/0.2.11根因修复/`
- 汇总：4 次判定，7 个检查点全部通过（7 pass / 0 fail / 0 uncertain）

## 判定记录

| 轮次 | runId | verdict | 检查点 | 报告路径 |
|---|---|---|---|---|
| A 实机界面 | `fc168b93f8009255091500f53b76bfbf` | pass | 1/1 | `~/Library/Application Support/VouchLens/runs/fc168b93f8009255091500f53b76bfbf/report.md` |
| B 回归与打包 | `fe9d22b7349f421841c0b78b97d5e4b4` | pass | 2/2 | `~/Library/Application Support/VouchLens/runs/fe9d22b7349f421841c0b78b97d5e4b4/report.md` |
| C 根因代码与退出清理 | `6b00acd286de960b49cf7b3de5ce02da` | pass | 3/3 | `~/Library/Application Support/VouchLens/runs/6b00acd286de960b49cf7b3de5ce02da/report.md` |
| D 模型小量化配置 | `8249f7099735beacda964ce61cdfcce3` | pass | 1/1 | `~/Library/Application Support/VouchLens/runs/8249f7099735beacda964ce61cdfcce3/report.md` |

## 逐检查点

### A 实机界面（ui_small.png）
- 通过：截图显示 RealtimeCap 0.2.11 build 40 设置›验证页正常渲染：过程验证开关、Transformer 复核开关、复核模型卡片及说明文字清晰可读，无崩溃或乱码。置信度 0.98。

### B 回归与打包（tests_small.png）
- 通过：`/Applications` 安装版本 0.2.11 build 40；Swift 282 tests / 0 failures；Python 55 tests OK；check-imports PASS；verify-model-lock PASS。置信度 0.98。
- 通过：已生成 `实时翻译-0.2.11-arm64.dmg`（4.9M）与 `.zip`（4.4M），DMG SHA-256 `99e2a0110549f9335d26a784d3ef626cd859e4c78c06379cc25e23c1a658be77`。置信度 0.98。

### C 根因代码与退出清理（code_small.png）
- 通过：P0-1 RCA1 帧协议、AudioInputQueue 丢块/gap 帧、LocalASR pending 256→16、ASR 延迟 >1500ms 暂缓 4B 复核。置信度 0.95。
- 通过：P0-2 preview ≤80 字符/96 tokens、final ≤192 tokens、退化重复检测、截断/退化丢弃不显示半句并严格提示词重试一次。置信度 0.98。
- 通过：P1-1 llama_ledger 仅存 keyHash/0600、精确匹配清理、看门狗父死 EOF 后 kill -TERM/-KILL、SIGTERM/SIGINT 正常退出清理，并记录到“收到终止信号 15”的实测日志且无残留。置信度 0.98。

### D 模型小量化配置（models_small.png）
- 通过：`models_link.json` 已换为更小分块/量化版本：识别 4bit（原 8bit）、翻译 Q4_K_S（原 Q4_K_M），标准/高精度/无审查包均已更新，包内路径保持不变。置信度 0.98。

## 本轮实测输出摘要

- 版本：0.2.11 / build 40
- `swift test --disable-sandbox`：Executed 282 tests, with 0 failures
- `python3 -m unittest discover -s Tests/Python`：Ran 55 tests OK
- `./scripts/check-imports.sh`：PASS（130 个 Swift 文件）
- `python3 scripts/verify-model-lock.py`：PASS（13 条权重校验）
- 产物：`releases/实时翻译-0.2.11-arm64.dmg` 4.9M；`releases/实时翻译-0.2.11-arm64.zip` 4.4M；`.dmg.sha256` 已生成
- SIGTERM 实测：`app: 收到终止信号 15，走正常退出清理`，进程退出，无 ledger 残留

## 限制与未实测项

- 尚未做 5–10 分钟 LIBVIO 真实播放矩阵复测（ASR P95<2.5s / max<4s / decodeMs P50≤800ms / 队列峰值≤2s）与真实双后端切换、0.6B 长音频两遍识别幻觉复测。
- 新 `models_link.json` 的 4bit ASR 与 Q4_K_S GGUF 仅复验 URL 可达（206），未实际下载安装并加载推理；本机已安装模型仍为旧版，`verify-model-lock.py` 校验的是当前已安装模型清单。
- 真实 llama-server 由 App 主动 spawn 后 SIGKILL 父进程的看门狗路径仅有单测与 SIGTERM 退出实测，尚未单独做真实 SIGKILL 残留检查。

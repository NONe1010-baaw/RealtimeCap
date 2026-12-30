# TestLens（VouchLens）验证报告 — 0.2.13 三门槛修复（2026-12-30）

## 结论

VouchLens 判定：**通过**。2 次正式判定共 **8 个检查点全部通过**（`passed=8 / failed=0 / uncertain=0 / total=8`），覆盖 App 内一键运行时安装与真机实时翻译、系统语音资产列表/删除确认/删除成功/打开系统设置。

- 版本：`0.2.13` build `42`（`/Applications/实时翻译.app` 已更新，ad-hoc 签名验证通过）
- 判定模型：`qwen3-vl-4b`
- 证据目录：`docs/产品实测证据-20261230/0.2.13三门槛修复/`
- 原始报告：同目录 `vouchlens_A_report.md`、`vouchlens_B_report.md`；逐次 JSON：`judge_A_result.json`、`judge_B_result.json`

## 判定 1：运行时 App 内安装 + 新运行时真机实时翻译

- `runId`：`2176f97869783faf6c1339d6aeab21a9`
- `verdict`：`pass`，4/4 检查点通过
- `durationSec`：85.20
- `reportPath`：`/Users/man/Library/Application Support/VouchLens/runs/2176f97869783faf6c1339d6aeab21a9/report.md`

| # | 检查点 | 判定 | 置信度 | 理由 |
|---|---|---|---|---|
| 1 | 图1 Python 运行时“正在使用”、Python 3.12、来源“App 内安装”、约 393 MB | 通过 | 0.95 | 图1显示 Python 运行时状态为“正在使用”，版本 3.12，来源“App 内安装”，符合期望 |
| 2 | 图1 llama.cpp 运行时“正在使用”、b13171、来源“App 内安装”，绿色路径指向 Application Support/RealtimeCap/Runtime/llama-b13171/llama-server | 通过 | 0.95 | 图1显示 llama.cpp 运行时“正在使用”、版本 b13171、来源“App 内安装”，路径正确 |
| 3 | 图1 顶部说明 App 自动下载安装到 Runtime、无需命令行/无需预装 Python 或 llama-server；有一键安装按钮与“运行时已齐备” | 通过 | 0.98 | 图1显示运行时已齐备，图2显示实时翻译功能正常运行 |
| 4 | 图2 实时翻译“监听中 · 电脑内部”，多组中英对照历史字幕，主字幕区与底部字幕浮层显示中文译文 | 通过 | 0.98 | 图2显示监听中·电脑内部，历史记录含中英对照，主字幕区及浮层显示中文译文 |

证据：

1. `01_运行时App内安装完成.png` — “模型管理 › 运行时”页：Python 与 llama.cpp 均显示“正在使用 / 来源 App 内安装”，显示就绪路径与一键安装按钮。
2. `02_新运行时实时翻译.png` — 在 App 内安装的新运行时下播放 `eval/audio/friends-06.wav`，主界面“监听中 · 电脑内部”，历史出现 `Ross, are you okay? / 罗斯，你还好吗？`、`No, go on. / 好的，继续。` 等双语字幕，底部浮层显示中文译文。

## 判定 2：系统语音资产列表、删除确认、删除成功、打开系统设置

- `runId`：`4eaac911b1e352209a4b0070ed88e95a`
- `verdict`：`pass`，4/4 检查点通过
- `durationSec`：98.77
- `reportPath`：`/Users/man/Library/Application Support/VouchLens/runs/4eaac911b1e352209a4b0070ed88e95a/report.md`

| # | 检查点 | 判定 | 置信度 | 理由 |
|---|---|---|---|---|
| 1 | 资产区列出 asr.en_US 405 MB、asr.zh_CN 360 MB 等，合计 1.6 GB / 识别语言 11 个，每项有“删除”按钮，并说明直接删除需管理员授权、也可打开系统设置 | 通过 | 0.95 | 图1显示资产列表及删除按钮，并说明管理员授权与系统设置入口 |
| 2 | 弹出“删除系统语音资产？”确认框，说明 asr.en_US 约 405 MB、目录由 macOS 管理、直接删除会弹管理员授权，并提供删除（需要管理员授权）/打开系统设置清理/取消 | 通过 | 0.95 | 图2确认框显示删除 asr.en_US 需管理员授权，含三个按钮，符合预期 |
| 3 | 绿色成功提示“已删除 1 项系统语音资产，释放约 2 MB。”，合计 0 MB 且显示“未检测到系统语音资产。” | 通过 | 0.95 | 图3显示绿色成功提示及 0 MB 占用，符合删除后状态 |
| 4 | 系统设置已打开并显示“语言与地区”页面 | 通过 | 0.95 | 图4显示系统设置页面为“语言与地区”，符合期望 |

证据：

1. `03_系统语音资产列表.png` — 实际 `/System/Library/AssetsV2` 资产列表与逐项删除按钮（未删除任何真实系统资产）。
2. `04_删除确认框.png` — 点击 `asr.en_US` 删除后弹出的确认框，含管理员授权与打开系统设置入口。
3. `05_删除成功.png` — 用 `RTCAP_SYSTEM_ASSETS_ROOT` 指向测试临时目录（含 2 MB 假资产）重启 App，点击“删除「语音识别 cleanup」”并确认后的绿色成功提示；测试目录随后核验已消失。
4. `07_打开系统设置原图.png` — 点击“打开系统设置清理”后系统设置打开“语言与地区”页面。

## 真机实测记录（VouchLens 之外的事实证据）

### 1. App 内安装运行时（无需命令行）

- 在 `build/RealtimeCap.app`（0.2.13）的“模型管理 › 运行时”点击“重新安装 Python 运行时”：
  - 界面进度显示“正在下载 Python 安装器（uv）…”，随后下载 Python 3.12 并安装 `mlx-qwen3-asr==0.4.4`、`sherpa-onnx==2.0.4`；
  - 完成后界面提示“Python 识别运行时已就绪：/Users/man/Library/Application Support/RealtimeCap/Runtime/python-3.12/python/bin/python3.12”，来源变为“App 内安装”，版本 Python 3.12，大小 393 MB；
  - 日期 2026-12-30 18:44–18:45，落盘约 411 MB（`base` + `python` venv），另 `tools/uv` 27 MB。
- 点击“重新安装 llama.cpp 运行时”：
  - 界面进度显示“正在下载 llama.cpp b13171…”；
  - 完成后提示“llama.cpp 翻译运行时已就绪：/Users/man/…/Runtime/llama-b13171/llama-server”，来源“App 内安装”，版本 llama.cpp b13171，大小 43 MB。
- 独立核验：
  - `Runtime/python-3.12/python/bin/python3.12 -c "import mlx_qwen3_asr, sherpa_onnx"` 成功，`mlx_qwen3_asr` 版本 0.4.4；
  - `Runtime/llama-b13171/llama-server --version` 输出 `version: 1.1.1-dev (build 13171, commit 88405c1af)`。

### 2. 新运行时真机翻译与退出清理

- 正常启动 App 后点击“开始”：进程列表确认使用：
  - `~/Library/Application Support/RealtimeCap/Runtime/python-3.12/python/bin/python3.12 .../asr_bridge.py --backend qwen3 ... --chunk-sec 1.0 --lang en`
  - `~/Library/Application Support/RealtimeCap/Runtime/llama-b13171/llama-server -m .../qwen3.5-0.8b/... -c 8192 --port 8088 ...`
- 首次点击开始弹出系统“访问系统音频”权限框，点击允许后界面进入“监听中 · 电脑内部”；用 `afplay eval/audio/friends-06.wav` 播放后，界面显示中英双语字幕，`llama-8088.log` 出现多次翻译任务完成记录，界面延迟条显示“识别 987ms · 翻译 970ms”等。
- 点击“停止”后 ASR Python 进程退出；llama-server 保持热启动直到退出 App；正常退出 App 后 `Runtime/python`、`Runtime/llama` 进程全部清理。

### 3. 系统语音资产删除边界（如实记录）

- Apple Speech SDK（macOS 27.3）的 `AssetInventory` 只有预留/释放/状态/安装请求，无删除 API；`/System/Library/AssetsV2` 下资产为 root 所有。
- 因此 App 的实现是：列表 + 确认框 + 正式目录通过 `osascript ... with administrator privileges` 执行删除；同时提供“打开系统设置清理”。
- **未实测的部分**：当前会话没有管理员密码，未在真实系统资产上完成管理员授权删除；真实 `/System/Library/AssetsV2` 资产未被改动。同一套路径白名单、确认、删除、删除后校验与列表刷新流程已通过 `RTCAP_SYSTEM_ASSETS_ROOT` 临时目录在真机 UI 完整验证；管理员脚本的白名单与 `with administrator privileges` 由 `RuntimeInstallerTests.testSystemAssetCleanerWhitelistAndTempRootDeletion` 单测覆盖。

## 自动化回归与交付件

- `swift test --disable-sandbox`：**288 tests / 0 failures**（新增 5 个 `RuntimeInstallerTests`）
- `python3 -m unittest discover -s Tests/Python -p 'test_*.py'`：**58 tests OK**
- `bash scripts/check-imports.sh`：**PASS（131 个 Swift 文件）**
- `python3 scripts/verify-model-lock.py`：**PASS（5 个模型包 / 13 条模型记录，13 条权重校验）**
- `./package.sh`：
  - `releases/实时翻译-0.2.13-arm64.dmg`（5.1 MB，无模型/无运行时，硬校验 PASS，签名自校验 PASS）
  - `releases/实时翻译-0.2.13-arm64.zip`（5.0 MB）
  - SHA-256：`03ee13042c1769cd2f6385826f9b4a78037bf8958460e5de0d0ebe8026804a56`（见 `.dmg.sha256`）
- `/Applications/实时翻译.app`：0.2.13 build 42，`codesign --verify --deep --strict` 通过；旧版备份 `/tmp/rtcap-backup-20261230-1857.app`。

## 已知限制

- 系统语音资产正式目录的管理员授权弹窗无法在无人值守会话中输入密码；需要用户在弹窗时输入管理员密码才能执行真实系统资产删除。
- `RuntimeInstaller` 目前只支持 Apple Silicon arm64；非 arm64 明确报 unsupportedPlatform。
- 运行时安装需要联网（uv 约 17 MB、llama 压缩包约 17 MB、Python 与两个 pip 包合计约 300–400 MB 下载）。
- 本轮仅验证模拟语音资产临时目录和真实系统资产列表，未删除用户现有任何系统语音资产。

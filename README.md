# 实时翻译 · RealtimeCap

<img src="docs/images/icon.png" width="72" align="right" alt="App 图标">

> **面向 macOS 的实时双语字幕与翻译浮层**：把 Mac 正在播放的声音或现场麦克风声音，实时变成「原文 + 译文」字幕浮在屏幕上，可选朗读译文、保存会议录音与文稿。识别和翻译都可使用本机模型；在线翻译只是显式可选的兜底通道。

![macOS 27+](https://img.shields.io/badge/macOS-27.0%2B-black)
![Swift 6](https://img.shields.io/badge/Swift-6.0-orange)
![Dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
![License](https://img.shields.io/badge/license-MITNC--1.0-orange)

**平台边界（先看这一句）：当前仓库只有 macOS 应用和 macOS CLI 基准目标，没有 iOS target；`Package.swift` 最低平台为 macOS 27.0，发布包只出 Apple Silicon（arm64）。**

## 产品定位

| 场景 | 用户得到什么 |
| --- | --- |
| 看剧 / 看视频 | 监听电脑内部播放声音，字幕浮层始终置顶且鼠标穿透，不遮挡播放器控件；原文 + 译文两行，支持老句上移后再淡出 |
| 会议 / 网课 / 播客 | 电脑内部与麦克风可同时采集（混合或分开识别并标来源）；可开会议模式保存 WAV 录音和带时间戳的文稿 |
| 只听不看 / 安静看 | 字幕与语音是两个独立开关，可只字幕、只语音、都开或都关 |
| 离线 / 隐私敏感 | 标准或高精度本机模型 + 本机运行时齐备后，识别、翻译、复核、字幕、朗读都不需要联网；在线兜底翻译必须用户确认才会发送文本 |

<p align="center">
  <img src="docs/images/overlay.png" alt="双语字幕浮层" width="820">
  <br><sub>双语字幕浮层：译文主行 + 原文副行；浮层可设鼠标穿透、始终置顶、位置与样式预设（0.2.17 真实播放截取）</sub>
</p>

<p align="center">
  <img src="docs/images/settings-general.png" alt="设置 › 通用" width="360">
  &nbsp;&nbsp;
  <img src="docs/images/settings-subtitles.png" alt="设置 › 字幕" width="360">
  <br>
  <img src="docs/images/settings-model.png" alt="设置 › 模型" width="360">
  &nbsp;&nbsp;
  <img src="docs/images/verify.png" alt="设置 › 验证" width="360">
  <br><sub>0.2.17 实机界面：设置 › 通用 / 字幕（预览 · 显示译文 · 原文字幕；0.2.22 起递进式翻译为固定能力，开关已移除）/ 模型（运行模式 · 本机推荐 · 延迟阈值 · 兜底机翻）/ 验证（复核模型 · 资源状态）</sub>
</p>

<p align="center">
  <img src="docs/images/main-window.png" alt="主窗口：实时翻译" width="720">
  <br><sub>0.2.17 实机主窗口：实时双语字幕与历史记录（监听中）</sub>
</p>

<p align="center">
  <img src="docs/images/model-management.png" alt="模型管理 › 已安装" width="360">
  &nbsp;&nbsp;
  <img src="docs/images/model-management-runtime.png" alt="模型管理 › 运行时" width="360">
  <br>
  <img src="docs/images/model-management-available.png" alt="模型管理 › 获取模型" width="360">
  &nbsp;&nbsp;
  <img src="docs/images/model-management-offline.png" alt="模型管理 › 离线包" width="360">
  <br><sub>0.2.17 实机界面：模型管理四段 —— 已安装 / 获取模型 / 运行时（一键安装 Python + llama.cpp）/ 离线包</sub>
</p>

## 功能

| | |
| --- | --- |
| **采集来源** | 电脑内部（Core Audio Process Tap，只申请系统音频录制权限）与外部麦克风（AVAudioEngine，可选语音处理）；两路都开时可选「合并成一路」或「分开识别并标来源」；监听中先暂停再改采集来源/会议模式 |
| **识别** | 系统 `SpeechTranscriber` 兜底，或本地流式识别（Qwen3-ASR 0.6B/1.7B、SenseVoice、Zipformer）；支持 `transformer` / `fallback_only` / `auto_fallback` 三种运行模式 |
| **翻译** | 兜底机翻可选本地 `Translation.framework` 或在线接口（腾讯 / 有道 / MyMemory，需用户确认）；上方由本地 Transformer（Qwen3.5 0.8B / 4B 官方或自由版）优化译文 |
| **过程验证与复核** | 过程验证逐环节校验；Transformer 复核可独立选择 4B/0.8B、官方/自由版，低内存/低电量/≤8GB 机器 4B 自动降 0.8B；复核档位分高 / 中 / 低三档（每 4 句最多复核 2 / 1 / 1 句，高档加查长句和专名）；译文语言校验失败会无上下文严格重试 |
| **字幕浮层** | 字号/行距/字重/字体/文字颜色随屏幕与背景自动决定；背景三选一（毛玻璃 / 纯色 / 无，无背景自动加黑色描边）、背景不透明度、模糊强度、圆角；九宫格锚点 + 格内位置 0–100%、自动字幕宽度、鼠标穿透、始终置顶、是否覆盖菜单栏与 Dock；分开识别时每句带「电脑」/「现场」标签 |
| **显示内容** | 「显示译文」「显示原文」两个独立开关 → 双语 / 只译文 / 只原文 / 都不显示 |
| **字幕停留与切换** | 消失时间可选自动（按主行字数估算 2.2–9 秒）或固定 1.5–12 秒；切换方式可选直接切换或老句上移（新句原地淡入；老句整块移到新句正上方，保持到读完所需时间后再淡出；快速连换最多保留新旧两块） |
| **朗读** | `AVSpeechSynthesizer`，音色 / 语速 / 音量；新句永远打断旧句（barge-in），不排队 |
| **样式预设** | 把整套外观 + 位置 + 显示内容 + 停留存成预设，换场景一键切回 |
| **会议模式** | 开启后把本次声音写成 `文稿 › 实时翻译 › 会议 › 日期_时间/录音.wav`（16 kHz 单声道 16-bit PCM）与 `会议记录.txt`（时间/原文/译文，分开识别多一列来源）；支持暂停/继续、暂停期间改采集开关，记录带 `# 暂停 / 修改 / 继续 / 停止` 标记 |
| **抗干扰** | 四层防回声：系统语音处理（不可用自动降级并说明）、软件回声门（相关 + 能量比 + 300 ms 挂起）、现场/电脑文本去重、朗读窗口压低麦克风并延后恢复 |
| **字幕行与保序** | 每块最多两行：译文 + 原文（各自可关）；译文未返回时只画一行不重复；定稿句先入队再上屏，按句回填译文；积压超过 3 句时整块不透明度降到 75% |
| **模型管理** | 主工作台侧边栏「模型管理」：已安装 / 获取模型 / 运行时 / 离线包四段；支持模型包下载、导入/导出、回滚、历史、存储占用；识别只用官方版；翻译与复核默认官方版，复核默认官方 4B、翻译初始默认官方 0.8B（安装高精度包后，若用户未手动选过翻译模型，自动切到官方 4B 的看剧·高保真预设），自由版独立可选；缺模型明确提示不静默替换 |
| **模型下载配置** | 下载链接不硬编码在代码里：构建时读取 `Resources/models_link.json`，运行时可被 `~/Library/Application Support/RealtimeCap/models_link.json` 覆盖 |

## 翻译引擎与离线能力边界

### 引擎总表

| 引擎 | 代码位置 | 需要联网？ | 前置条件 | 使用位置 |
| --- | --- | --- | --- | --- |
| 系统语音识别 `SpeechTranscriber` | `Sources/RTCore/StreamTranscriber.swift` | 资产就绪后否；下载系统语音资产需联网 | macOS 27+ 与 Apple 语音资产 | 兜底识别，可选 `ASRFallbackModel.system` |
| 本机 Qwen3-ASR 0.6B / 1.7B | `Sources/RTASR/LocalASR.swift` + `Resources/asr_bridge.py` | 否（模型装好后） | Python 运行时 + `mlx_qwen3_asr` 等依赖 + MLX 模型权重 | Transformer 识别 |
| 本机 SenseVoice / Zipformer | 同上 | 否（模型装好后） | Python 运行时 + `sherpa_onnx` + 模型文件 | 本地老式兜底识别 |
| 本机 Qwen3.5 0.8B / 4B（llama-server） | `Sources/RTTranslation/LocalLLMTranslator.swift` | 否（模型与运行时齐备后） | `llama-server` + GGUF 权重；回环 127.0.0.1:8088/8089/8090/8091 | Transformer 翻译、复核 |
| 本机兜底机翻 `Translation.framework` | `Sources/RTCore/LanguageTranslator.swift` | 装好语言包后否；系统下载语言包需联网 | Apple 端侧翻译语言包 | `translationMode = local` 的兜底机翻 |
| 在线兜底机翻（腾讯 / 有道 / MyMemory） | `Sources/RTCore/RemoteTranslator.swift` | **是** | 网络 + `OnlineTranslationConsent` 用户同意 | `translationMode = online` 的兜底机翻 |

### 三种运行模式

| 模式（`RunMode`） | 识别 | 翻译 | 行为 |
| --- | --- | --- | --- |
| `transformer` | Qwen3-ASR 0.6B/1.7B | 本地 Qwen3.5 | 全走 Transformer，延迟再高也不自动兜底 |
| `fallback_only` | 系统 `SpeechTranscriber` / SenseVoice / Zipformer | 本地或在线兜底机翻 | 不加载、不调用 Transformer 权重 |
| `auto_fallback` | 优先 Qwen3-ASR | 优先 Qwen3.5 | 连续延迟超阈值（默认 1800 ms、连续 3 次）切换兜底识别 + 兜底机翻；之后每 15 秒试切一次，连续 3 次正常后切回 |

### 离线边界（明确版）

**可以离线完成（模型与运行时已就绪、在线翻译未开启）：**

- 电脑内部声音采集、麦克风采集、双源混音/分开识别；
- 本机 Qwen3-ASR / SenseVoice / Zipformer 识别；
- 本机 Qwen3.5 翻译与复核（llama-server 只监听本机回环地址）；
- 字幕浮层、样式预设、系统朗读、会议录音与会议记录；
- 导入 `.rtmodelpack` 离线包、回滚和查看模型占用。

**必须联网：**

- 在「模型管理 › 获取模型」下载权重（访问 `models_link.json` 指向的 HuggingFace / Ollama 公开文件）；
- 使用在线兜底机翻（会把识别文本发给腾讯 / 有道 / MyMemory，且代码要求先同意）；
- 下载 Apple 系统语音资产或系统翻译语言包（由 macOS 管理，取决于系统行为）。

**容易误解的两点：**

1. **0.2.22 的 DMG 不包含任何模型，也不包含 Python 与 llama-server 运行时**（`package.sh` 有“无模型/无大体积载荷”硬校验）。但「模型管理 › 运行时」页和首次启动页提供 **「一键安装运行时（Python + llama.cpp）」** 与逐项重新安装：App 从 `models_link.json` 的 `runtime` 段下载并校验 uv、Python 3.12、`mlx_qwen3_asr`、`sherpa_onnx` 与 `llama-server`，安装到 `~/Library/Application Support/RealtimeCap/Runtime/`，无需用户自行准备 Python 环境或命令行拉起 `llama-server`。已有的 `~/LocalEngines` 旧运行时仍兼容并优先显示为“正在使用”。
2. 程序不会在本地路线失败时偷偷改用在线翻译：`translationMode` 是显式二选一；缺模型/缺运行时会明确报错，不会静默替换模型。
3. **兜底机翻的新配置初始值**：`SettingsStore.initialTranslationMode` 在没有已保存选择时默认 `online`，但在线通道受 `OnlineTranslationConsent` 拦截——未手动同意前不会发送识别文本，设置页会显示同意/拒绝按钮；要完全离线，请选「本地」并确认 Apple 语言包就绪。

## 支持语言

### 界面可选列表（完整枚举）

| 方向 | 语言（数量） |
| --- | --- |
| **识别语言**（`asrLocales`，14 项） | 英语（美国）、英语（英国）、英语（澳洲）、日语、韩语、中文（简体）、中文（繁体）、粤语、西班牙语、法语、德语、意大利语、葡萄牙语、印地语 |
| **翻译目标语言**（`mtLanguages`，20 项） | 中文（简体）、中文（繁体）、英语、日语、韩语、西班牙语、法语、德语、意大利语、葡萄牙语、俄语、荷兰语、波兰语、土耳其语、乌克兰语、越南语、泰语、印尼语、印地语、阿拉伯语 |

识别与翻译的互换受 `SettingsStore.asrToMTLocale` / `mtToASRLocale` 映射限制：目标语言为俄语、荷兰语、波兰语、土耳其语、乌克兰语、越南语、泰语、印尼语、阿拉伯语，或识别语言为粤语时，中间互换箭头不可用。

### 实际验证范围（不夸大）

- 模型包清单中，识别组件（Qwen3-ASR）标注 `zh / en / ja / ko / yue / multi`，翻译/复核组件（Qwen3.5 官方与自由版）和兜底组件标注 `zh / en / ja / ko / multi`；“multi” 是模型自述能力，不等于本项目已逐语言验证。
- 仓库内可复查的质量基线集中在**英语 → 简体中文**：
  - `eval/results/2026-12-29-125422-baseline-0.2.md`：30 条 6 场景基线（识别率 92.9%、译文可用率 96.4%）；
  - `eval/results/2026-12-30-142628-stage4-friends-blind.md`：真实《老友记》音频 6 段 / 54 参考句盲测（识别率 71.0%、译文可用率 100%、复核改动率 24.1%）。
- 其他界面语言组合没有同等规模的盲测数据；系统识别/机翻与在线接口的实际语言覆盖还会受 macOS 语言包与第三方服务影响。

## 系统要求与前置条件

- **macOS 27.0 或更高**（依赖 `SpeechTranscriber`、新版 `Translation`、Core Audio Process Tap）；发布包只支持 Apple Silicon arm64，Intel 未验证。
- **Swift 6 工具链**：只装 Command Line Tools 即可构建，不必装 Xcode；`.app` 由脚本手工组装。
- **端侧模型运行时（使用本地 Transformer / 本地识别时必需，可在 App 内一键安装）**：
  - 「模型管理 › 运行时」页或首次启动页点击「一键安装运行时（Python + llama.cpp）」，App 自动下载并安装 Python 3.12（含 `mlx_qwen3_asr`、`sherpa_onnx`）与 `llama-server`，无需命令行、无需用户自备 Python/ffmpeg；下载地址与 SHA-256 在 `Resources/models_link.json` 的 `runtime` 段配置（可用 App Support 同名文件覆盖）。
  - 安装目录：`~/Library/Application Support/RealtimeCap/Runtime/python-3.12/` 与 `~/Library/Application Support/RealtimeCap/Runtime/llama-b13171/`。
  - 兼容旧布局：`~/LocalEngines/asr-test/venv/bin/python`、`~/LocalEngines/llama-b13171/llama-server`（也可用 `RTCAP_PYTHON` / `RTCAP_LLAMA_SERVER` 覆盖）。
- **模型权重**：通过「模型管理 › 获取模型」下载，或导入 `.rtmodelpack` 离线包；默认在 `~/Library/Application Support/RealtimeCap/Models/<包ID>/<版本>/models/{asr,mt}/`。

## 安装、构建与运行

### 1. 构建并运行 App

```bash
git clone ssh://git@github.com/NONe1010-baaw/RealtimeCap.git
cd RealtimeCap
./build.sh          # 编译 + 组装 build/RealtimeCap.app + 代码签名
open build/RealtimeCap.app
```

`build.sh` 优先使用本机证书 `RealtimeCap Dev`，没有该证书时回退 ad-hoc 签名。

### 2. 打轻量交付件

```bash
./package.sh        # → releases/实时翻译-<版本>-<架构>.{zip,dmg}
```

当前版本产物（已随仓库提交到 `releases/`，GitHub 上保留 0.2.18、0.2.20、0.2.21、0.2.22 四个版本，更早的 0.2.2–0.2.17 已从仓库移除）：

- `releases/实时翻译-0.2.22-arm64.dmg`（约 5.4 MB；**不含模型和运行时，首次在 App 内一键安装**；字幕体验重构，见 `docs/字幕体验重构-20270101/`）
- `releases/实时翻译-0.2.22-arm64.zip`（约 4.9 MB）
- DMG SHA-256：见 `releases/实时翻译-0.2.22-arm64.dmg.sha256`（`1bf5b34140c0324c961a40703c3c5d2ba9f145b42b8a571fc38f3dbe4f1c3fcc`）

安装步骤：双击 DMG → 把「实时翻译.app」拖入 Applications → 首次打开若被系统拦截，右键 → 打开，或执行：

```bash
xattr -dr com.apple.quarantine "/Applications/实时翻译.app"
```

### 3. 模型包与模型下载链接

| 模型包（`realtimecap-*`） | 组成 | 标注大小 | 最低内存 | 说明 |
| --- | --- | --- | --- | --- |
| `realtimecap-standard` 标准包（推荐） | Qwen3-ASR 0.6B 官方（4bit）+ Qwen3.5 0.8B 官方（Q4_K_S） | 约 1.22 GB | 8 GB | 适合大多数 Mac |
| `realtimecap-high-precision` 高精度包 | Qwen3-ASR 1.7B 官方（4bit）+ Qwen3.5 4B 官方（Q4_K_S） | 约 4.19 GB | 16 GB | 翻译/复核用 4B |
| `realtimecap-standard-uncensored` 标准包自由版 | Qwen3.5 0.8B 自由版（Q4_K_S，仅翻译/复核） | 约 0.50 GB | 8 GB | 需配合标准包或高精度包提供识别模型 |
| `realtimecap-high-precision-uncensored` 高精度包自由版 | Qwen3.5 4B 自由版（Q4_K_S，仅翻译/复核）+ mmproj | 约 2.92 GB | 16 GB | 需配合标准包或高精度包提供识别模型 |
| `realtimecap-fallback` 仅兜底包 | 系统语音资产 + 本机机翻语言包（不下载 Transformer 权重） | 系统自带 | 2 GB | 不下载权重 |

模型下载链接统一放在 `Resources/models_link.json`（构建时复制到 `Contents/Resources/models_link.json`）。格式：

```json
{
  "schemaVersion": 1,
  "models": {
    "realtimecap-standard": {
      "files": {
        "models/asr/qwen3-asr-mlx-8bit/config.json": "https://huggingface.co/...",
        "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf": "https://huggingface.co/..."
      }
    },
    "realtimecap-high-precision-uncensored": "https://.../archive.rtmodelpack"
  }
}
```

- 也可用 `~/Library/Application Support/RealtimeCap/models_link.json` 覆盖，改完无需重编译；链接支持 `http(s)://`、`file://`、绝对路径和相对配置文件目录的路径。
- 当前标准包、高精度包、两个自由版包配置的是 HuggingFace / Ollama 的公开模型文件链接，不指向本机；仅兜底包为空（使用系统能力）。
- 下载前可在 App 的「模型管理 › 获取模型」查看包大小、最低内存与语言标签；导入离线包走「离线包」页，不依赖网络。

### 4. 首次使用流程

1. 启动 App；首次启动若未检测到可用模型，会弹出首次启动页（也可稍后再说）。
2. 在「模型管理 › 获取模型」下载并安装模型包，或导入 `.rtmodelpack`；在「运行时」页点击「一键安装运行时（Python + llama.cpp）」（或逐项安装），确认两项都显示“正在使用 / 来源 App 内安装”。
3. 在主工具栏选择识别语言与翻译语言（中间循环箭头可互换，仅监听停止时可改）。
4. 在设置 › 模型选择运行模式（`transformer` / `fallback_only` / `auto_fallback`）及识别/翻译模型；在设置 › 验证按需开启过程验证和复核模型。
5. 选择采集来源（电脑内部 / 外部麦克风），按需打开会议模式；点击「开始」并按系统提示允许系统音频录制（以及外部采集时的麦克风权限）。
6. 字幕浮层会自动显示；工具栏「字幕」「语音」可分别开关，设置 › 字幕可调外观、位置、停留和预设；`⌘↩` 开始/停止，`⌘⇧P` 暂停/继续。

### 5. 命令行基准 `rtcap`

```bash
.build/release/rtcap --help
# 或构建后：
swift build -c release --disable-sandbox
.build/release/rtcap --locale en-US --target zh-CN --seconds 20 --strategy low
```

`rtcap` 只用于延迟基准：采集系统音频 → 系统 `SpeechTranscriber` 识别 → 系统 `Translation` 翻译，结果摘要写 `/tmp/rtcap_<locale>_<target>.json`；它不调用 Qwen 模型，也不是通用文档翻译 CLI。

## 具体用户故事与验收标准

> **用户故事**：我在 Chrome 里看一段英文访谈，想不切播放器、不把视频下载下来，就看到屏幕上的中英双语字幕；遇到重点内容可以暂停、继续，并希望把这次访谈保存成录音和带时间戳的文字记录。我的 Mac 是 Apple Silicon，已安装标准包模型及本机运行时。

| # | 验收标准（可操作、可复现） |
| --- | --- |
| AC-1 | `./build.sh` 成功；`open build/RealtimeCap.app` 打开主工作台；`/Applications/实时翻译.app/Contents/Info.plist` 的版本为 `0.2.22`（build 52）。 |
| AC-2 | 首次启动在未检测到模型时出现安装模型包页；选择标准包可下载安装，或从 `.rtmodelpack` 导入；「运行时」页支持一键安装/重新安装 Python 与 llama.cpp 并显示进度、结果与来源；模型与运行时下载只读取 `Resources/models_link.json`（或 App Support 同名覆盖）。 |
| AC-3 | 在「实时翻译」页选择识别语言英语（美国）、翻译语言中文（简体），采集打开「电脑内部」，点击开始后系统请求系统音频录制权限，允许后开始监听。 |
| AC-4 | 播放英文语音时，浮层出现原文 + 中文字幕；同一识别段内原文先上屏、译文在同一条内递进补齐（三模式都强制递进，无开关）；新句出现时老句上移后淡出，最多保留新旧两块；已读过的上一条稳定译文不改写，短译文至少可读 1.2 秒；鼠标穿透开启时点击浮层下方播放器控件不被拦截。 |
| AC-5 | 暂停期间不再新增识别/翻译字幕；继续后恢复；停止后浮层清空、历史记录保留；字幕/语音开关任意组合可切换且互不强制联动。 |
| AC-6 | 开启会议模式并开始监听，结束后在 `文稿 › 实时翻译 › 会议 › <日期_时间>/` 下生成 `录音.wav`（16 kHz 单声道 16-bit）与 `会议记录.txt`（含时间、原文、译文；分开识别时含来源列）。 |
| AC-7 | 模型与运行时齐备且 `translationMode = local` 时，断开网络后重复 AC-4（本机 Qwen3-ASR + Qwen3.5）仍可识别、翻译并显示字幕；不出现自动切换到在线翻译。 |
| AC-8 | 用英语→中文测试集回放，译文不残留英文原句（数字、专名等允许项除外）；若首译触发语言校验失败，日志出现严格重试且最终不展示原文语言。 |
| AC-9 | 「模型管理 › 运行时」页的系统语音资产区能列出 Apple Speech/Translation `.asset` 及大小；每个资产有「删除」入口，点按先弹确认框说明需管理员授权，并提供「打开系统设置清理」；确认后删除成功提示并刷新列表。 |

**本次可复查的验证记录（2026-12-30 ～ 2027-01-01）：**

- 0.2.22 字幕体验重构（2027-01-01）：`swift test --disable-sandbox` **371 tests / 1 skipped / 0 failures**；Python **83 tests OK**；`./scripts/check-imports.sh` **PASS（139 个 Swift 文件）**；`python3 scripts/verify-model-lock.py` **PASS**；`shasum -a 256 -c 实时翻译-0.2.22-arm64.dmg.sha256` → **OK**，`/Applications/实时翻译.app` 为 0.2.22 build 52；同一段 friends-06 音频空载回放三模式：首条原文上屏 2.466 / 2.467 / 1.561 s（改前安装版 2.983 / 3.010 / 5.542 s），47 条离屏字幕最短可读 1.205 s，跨句错配 / 迟到译文改写上一条 / 重复历史均为 0；VouchLens 有效判定 8 轮 20 检查点 19 通过（1 条判词与 verdict 矛盾，单条复判与交叉复核通过）；详见 `docs/字幕体验重构-20270101/验收报告-字幕体验重构-20270101.md`。
- 0.2.21 安装包校验：`shasum -a 256 -c 实时翻译-0.2.21-arm64.dmg.sha256` → **OK**；`Resources/Info.plist` 版本 `0.2.21`（build 51）。
- 0.2.19 复核测速口径修正（2026-12-31）：`swift test --disable-sandbox` **343 tests / 1 skipped / 0 failures**；Python **73 tests OK**；`./scripts/check-imports.sh` **PASS（138 个 Swift 文件）**；复核 P90：0.8B 官方 205.2 ms（推荐）、0.8B 自由版 206.0 ms、4B 官方 711.7 ms、4B 自由版 743.5 ms；详见 `docs/复核测速口径修正-20261231.md`。
- 0.2.18 字幕延迟修复（SenseVoice 预览 + 定稿，2026-12-31）：`swift test --disable-sandbox` **342 tests / 1 skipped / 0 failures**；Python **73 tests OK**；`./scripts/check-imports.sh` **PASS（138 个 Swift 文件）**；真实 `afplay` 播放 friends-06，首条中文上屏 16816 ms → **1903 ms**、平均字错误率 0.2098 → **0.1230**；详见 `docs/字幕延迟交接-20261231/实施报告-字幕延迟-20261231.md`。
- 0.2.14 回归：`swift test --disable-sandbox`：**295 tests / 0 failures**；`python3 -m unittest discover -s Tests/Python`：**58 tests OK**；`./scripts/check-imports.sh`：**PASS（132 个 Swift 文件）**；`python3 scripts/verify-model-lock.py`：**PASS（13 条权重/5 个模型包）**；`./verify-dup.sh`：**5/5 PASS**；
- 0.2.14 音频中断重复 final 修复实测（LIBVIO《老友记》S01E03 真机 App 暂停/继续、视频暂停/恢复；护栏 3 次真机拦截；VouchLens 判定 **5/5 通过**，runId `f2f46a93184c650137e75c0ed1bbf333`，报告见 `docs/TestLens验证报告-0.2.14-中断重复定稿修复-20261230.md`）；
- 0.2.13 三门槛修复实测（App 内安装 Python 3.12 + llama.cpp 到 Application Support，真机使用新运行时完成《老友记》实时双语字幕；系统语音资产列表/删除确认/临时目录删除/打开系统设置；VouchLens 判定见 `docs/TestLens验证报告-0.2.13-三门槛修复-20261230.md`）；
- `.build/release/rtcap --help` 正常输出；`releases/实时翻译-0.2.14-arm64.dmg` 校验和与 `.sha256` 一致，`/Applications/实时翻译.app` 为 0.2.14 build 43；
- 真实《老友记》音频、LIBVIO 播放–暂停–恢复、4B 复核内存与验证页资源卡片、首次 TCC 弹窗等已在 0.2.10 阶段四验证，VouchLens（模型 `qwen3-vl-4b`）对 5 个检查点判定 5/5 通过；历史报告见 `docs/TestLens验证报告-0.2.10-阶段四-build39-20261230.md`。
- 0.2.11 根因修复验收：VouchLens 4 次判定 7/7 检查点通过（runId：fc168b93f8009255091500f53b76bfbf、fe9d22b7349f421841c0b78b97d5e4b4、6b00acd286de960b49cf7b3de5ce02da、8249f7099735beacda964ce61cdfcce3）；完整报告见 `docs/TestLens验证报告-0.2.11-根因修复-20261230.md`。
- 0.2.12 LIBVIO 多剧集实测（E01–E04、暂停/继续 33s + 会议模式、设置页验证/模型页、SIGTERM 清理）：VouchLens 3 次正式判定 **14/14 检查点通过**（runId：076155b2c946d7ff6d66ff63d53f8d71、b5b4241a2dcd720668901d5319f6c032、db95d828e31b21a2f4965691f602786f）；完整报告见 `docs/TestLens验证报告-0.2.12-LIBVIO多剧集-20261230.md`。
- **注意**：上述 VouchLens 5/5 通过只覆盖阶段四的 7 项收尾检查，不代表下面“已知限制”中的问题已消失。

## 目录结构

```
RealtimeCap/（本地交接包目录名：实时翻译-交接包）
├── README.md                       # 项目说明（本文件）
├── LICENSE                         # MITNC-1.0（MIT + NO CLAUDE，自定义 source-available）
├── Package.swift                   # SwiftPM 清单（macOS 27+，Swift 5 语言模式）
├── Sources/                        # 12 个 SwiftPM target（138 个 Swift 文件）
│   ├── RTCore/                     # 采集、系统识别/翻译、在线翻译、运行时路径、日志
│   ├── RTModel/                    # 共享值类型与端口协议
│   ├── RTModels/                   # 模型包清单/下载/安装/导出/离线检查
│   ├── RTASR/                      # 本机识别桥与流式策略
│   ├── RTTranslation/              # 翻译路由、llama-server 客户端、提示词与复核资源策略
│   ├── RTStyle/                    # 字幕样式与浮层渲染端口
│   ├── RTVerify/                   # 过程验证与 Transformer 复核
│   ├── RTPipeline/                 # 流水线对象、会议、设置唯一读写口
│   ├── RTUI/                       # 工作台/设置/浮层/验证页视图
│   ├── RTProbes/                   # 验收探针（仅验收）
│   ├── RTCapApp/                   # @main、AppDelegate、AppModel 装配根
│   └── rtcap/                      # 命令行延迟基准
├── Tests/
│   ├── RealtimeCapTests/           # 44 个测试文件（371 个 XCTest 测试方法）
│   └── Python/                     # 9 个 Python 测试文件（断句 / 识别桥 / 字幕预览与修订）
├── Resources/                      # Info.plist、AppIcon.icns、asr_bridge.py、asr_sentence_cutter.py、prompts/、models_link.json
├── eval/                           # 评测用例（8 个场景文件，共 59 条，含 30 条 6 场景基线）与结果存档
├── scripts/                        # check-imports.sh、build-model-packs.py、verify-model-lock.py
├── docs/                           # 文档、ADR、项目日志、预览图、专题报告与 README 截图
│   ├── 代码盘点与能力边界-20261230.md
│   ├── 许可证评估-MITNC-1.0-20261230.md
│   ├── 实施报告-识别延迟与翻译延迟-20261230.md
│   ├── 实施报告-本机模型推荐与自由版-20261230.md
│   ├── 复核测速口径修正-20261231.md
│   ├── 字幕延迟交接-20261231/        # 0.2.18 字幕延迟修复报告与证据
│   ├── 字幕体验重构-20270101/        # 0.2.22 字幕体验重构验收报告、VouchLens 原始判定与改前/改后证据
│   ├── TestLens验证报告-0.2.10-阶段四-build39-20261230.md
│   ├── TestLens验证报告-0.2.11-根因修复-20261230.md
│   ├── TestLens验证报告-0.2.12-LIBVIO多剧集-20261230.md
│   ├── TestLens验证报告-0.2.13-三门槛修复-20261230.md
│   ├── TestLens验证报告-0.2.14-中断重复定稿修复-20261230.md
│   ├── 产品实测改动交接-20261230.md
│   ├── 项目日志.md
│   ├── architecture-rules.md
│   ├── images/                     # README 截图
│   └── previews/                   # 预览图
├── build.sh / package.sh           # 编译组装 / 出轻量交付件（→ releases/）
├── preflight.sh / verify-*.sh      # 验收脚本（23 个 verify-*.sh）
└── releases/                       # 安装包目录（已随仓库提交，保留 0.2.18 / 0.2.20 / 0.2.21 / 0.2.22）
```

模块职责、能力边界与已知缺口的逐项盘点见 [docs/代码盘点与能力边界-20261230.md](docs/代码盘点与能力边界-20261230.md)。

本机模型路径：默认 `~/Library/Application Support/RealtimeCap/Models/<包ID>/<版本>/models/{asr,mt}/`，由 `Sources/RTCore/RuntimePaths.swift` 优先解析，同时兼容旧仓库 `models/`、旧目录名 `识别模型/`、`翻译模型/` 与 App 内嵌离线模型。模型下载配置文件：`Resources/models_link.json`（可被 `~/Library/Application Support/RealtimeCap/models_link.json` 覆盖）。

## 架构

`Package.swift` 定义 12 个 target（`RTModels` 于 2026-12-29 独立），依赖只能向下；`scripts/check-imports.sh` 固化依赖方向。红线规则见 [docs/architecture-rules.md](docs/architecture-rules.md)。

```
 系统正在播放的声音 / 麦克风
         │  Core Audio Process Tap / AVAudioEngine
         ▼
   SystemAudioTap / MicrophoneCapture ──PCM──▶ StreamTranscriber / LocalASR ──事件──▶ SessionController
   (RTCore)                                             (RTASR)                         (RTPipeline)
                                                                                               │
                                                                                   PipelineCoordinator.handle
                                                                                               │
               ┌─────────────────────────────────────────────────────────────────────────────┼─────────────────────┐
               ▼                                                                             ▼                     ▼
        EndpointSplitter                                                              TranslationDispatcher    SubtitleStage
        (断句)                                                                        (节流/缓存/路由)          (上屏/停留)
               │                                                                             │                     │
               └──────▶ commitCurrent ───────────────────────────────────────────── SentenceQueue + CueRecorder / SpeechController / SubtitleOverlay
                                                                                        (按句回填译文)     (落盘)        (朗读)          (RTUI 浮层)
```

| Target | 职责 | 主要文件 |
| --- | --- | --- |
| `RTCore` | 系统采集/识别/翻译/朗读底层适配、`Log`、`RuntimePaths` | `SystemAudioTap` `MicrophoneCapture` `CaptureMixer` `EchoGuard` `StreamTranscriber` `LanguageTranslator` `RemoteTranslator` `SpeechOutput` `RuntimePaths` |
| `RTModel` | 共享纯值类型 + 端口协议 | `Cue` `PendingSentence` `RoutingConfig` `SettingsEnums` `TranslationText` `VerifySnapshot` |
| `RTModels` | 模型清单/下载/校验/安装/导出/离线检查 | `ModelPackCatalog` `ModelPackStore` `ModelPackDownloader` `ModelPackInstaller` `ModelPackExporter` `ModelPackRegistry` `ModelManager` |
| `RTASR` | 本地识别后端与识别事件 | `LocalASR` `ASRSentenceFusion` `ASRStreamingPolicy` |
| `RTTranslation` | 翻译引擎 + 本地 Transformer 客户端 + 提示词/复核策略 | `TranslationEngine` `LocalLLMTranslator` `PromptLibrary` `ReviewResourcePolicy` `ReviewModelService` |
| `RTStyle` | 字幕样式值类型 + 持久化 + 浮层渲染端口 | `SubtitleStyle` `OverlayRendering` |
| `RTVerify` | 过程验证 / Transformer 复核 / 双译一致性 | `ProcessVerifier` `ProcessReviewer` `ShortUtteranceConsistency` `VerifyCenter` |
| `RTPipeline` | 流水线对象 + 编排（`SettingsStore` 是配置唯一读写口） | `SettingsStore` `PipelineCoordinator` `CaptureSession` `RecognitionLane` `MeetingRecorder` `EndpointSplitter` `SentenceQueue` `TranslationDispatcher` `SubtitleStage` |
| `RTUI` | 主界面 / 设置页 / 浮层 / 验证页；只通过 `AppFacade` 读状态 | `Views/WorkbenchRootView` `Views/LiveTranslationView` `Views/ModelManagementView` `VerifyPaneView` `SubtitleOverlay` `AppFacade` |
| `RTProbes` | 验收探针 + `ProbeRegistry` 表驱动（仅验收） | `ProbeRegistry` `ProbeHost` `*Probe.swift` |
| `RTCapApp` | `@main` + `AppDelegate` + `AppModel`（门面/装配根） | `RealtimeCapApp` `AppDelegate` `AppModel` `AppModel+PipelineForwarding` |
| `rtcap` | 命令行延迟基准 | `main.swift` |

关键设计决定：

- **开关只有一个生效点**：「显示译文 / 显示原文」统一收敛到 `SubtitleStyle.lines(target:source:)`，浮层、主窗口、设置页预览共享同一份结果。
- **字幕与语音独立**：两个开关四种组合都可点，不强制联动。
- **本地优先且不静默切换**：不做“自动在线”隐式降级；在线翻译必须用户同意；缺模型明确报错。
- **设置只在 `SettingsStore` 读写**；状态唯一归属；`AppModel` 只做门面与装配根；零第三方 Swift 包依赖。

## 验证

仓库脚本不是演示：改完应做到“修前能复现、修后能通过”，由外部证据验收。

```bash
swift test --disable-sandbox
python3 -m unittest discover -s Tests/Python -v
./scripts/check-imports.sh
```

| 脚本 | 覆盖 |
| --- | --- |
| `verify-switches.sh` / `verify-settings.sh` / `verify-display.sh` | 主界面与设置页共享开关、设置写入重启回读、显示译文/原文组合 |
| `verify-models.sh` / `verify-model-modes.sh` | 系统语音资产与本地模型文件管理、三种运行模式与自动兜底 |
| `verify-lines.sh` / `verify-hold.sh` / `verify-queue.sh` / `verify-dup.sh` / `verify-repeat.sh` / `verify-logfile.sh` | 行组合、停留清屏、保序队列、重复/区间判重、字幕流水落盘 |
| `verify-position.sh` / `verify-transition.sh` / `verify-switches.sh` | 九宫格定位、老句上移逐帧日志 + 截帧、浮层点击穿透/闪烁 |
| `verify-process.sh` / `verify-review.sh` | 过程验证（识别/断句/渐进/定稿/端点）与 Transformer 复核 |
| `verify-capture.sh` / `verify-meeting.sh` / `verify-pause.sh` / `verify-echo.sh` | 采集来源/双车道、会议录音与记录、暂停/继续、四层抗干扰 |
| `verify-latency.sh` / `verify-rates.sh` / `verify-utterance.sh` | 延迟指标、验证前后识别率/翻译率对照（输出到 `docs/rates-report/latest/`）、重复语音与话语实例验收 |
| `eval/run.sh [case…]` | L3 质量评测：识别率/译文可用率/漏句/重复/首字与定稿延迟/内存峰值/加载时长，结果存档 `eval/results/` |

全部 23 个 `verify-*.sh` 计入 `preflight.sh --full` 门禁。注意：脚本会临时改写 `UserDefaults` 并在结束时还原，运行前先退出 App；通过辅助功能接口（`AXUIElement`）而不是屏幕坐标点击；锁屏时脚本会明确 SKIP。

## 已知限制

- **仅 macOS 27.0+ / Apple Silicon arm64**：只支持 macOS 27 才稳定的 `SpeechTranscriber` 等接口；Intel 未验证；**没有 iOS 构建目标**；Windows 需重写平台层（采集、识别、翻译、朗读、悬浮窗均绑定 Apple 框架）。
- **DMG 不含模型和运行时（但 App 内可一键安装）**：0.2.22 DMG 约 5.4 MB、ZIP 约 4.9 MB，`package.sh` 硬校验拒绝模型/大载荷；「获取模型」只下载权重；「运行时」页可一键下载安装 Python 3.12（`mlx_qwen3_asr` / `sherpa_onnx`）与 `llama-server`（约 400 MB 下载、约 480 MB 落盘，需联网且当前只支持 arm64）。
- **签名与分发**：本地优先 `RealtimeCap Dev` 证书，否则 ad-hoc；未做 Apple 公证，拷贝到别的 Mac 首次打开可能被 Gatekeeper 拦截，需右键 → 打开或去 quarantine。
- **在线翻译依赖公共接口**：实测历史上下文中腾讯 TCP 不通、有道未登录、MyMemory 曾可用；没有 SLA、可能限流，且**识别文本会离开本机**。隐私敏感内容请使用本地翻译并保持 `translationMode = local`。
- **端侧系统语言包不稳定**：`prepareTranslation()` 在部分 macOS 版本上可能立即返回成功却不产生下载，因此保留在线通道；设置里二选一，不会悄悄切换。
- **0.2.10 真机实测仍未根治的问题**（详见 `docs/TestLens验证报告-0.2.10-阶段四-build39-20261230.md`；0.2.11 已针对其中 P0-1/P0-2/P1-1 做根因修复并通过单测与 VouchLens 证据验收，但尚未完成 5–10 分钟 LIBVIO 连续播放实测与真实双后端切换实测）：
  1. 16GB M2 上 **1.7B 流式 ASR 与 4B 复核并发持续播放时严重积压**（decode 延迟 P50 1252 ms / P90 2223 ms；ASR 延迟一度升到 60–84 秒；界面出现“识别 31175ms”）；
  2. 0.6B 长音频流式识别仍有碎片/幻觉，0.5s/1.0s/2.0s 块长对比未根治（识别率 71.1% / 73.3% / 68.9%）；
  3. 1.7B 长预览可能触发翻译 token 上限（172）而报错并静音 8 秒；
  4. SIGTERM 强杀 App 可能遗留 8088/8090 `llama-server` 孤儿进程（正常退出路径会清理；持久化 key 已避免复用 401）；
  5. 个别识别/翻译语义错误仍存在（例如 `Push her down the stairs` 识别偏差、`Minions at work.` 译为“小黄人在工作。”）；
  6. 自动降级日志每 5 秒重复；`auto_fallback` 尾音修复只有假桥单测，未做真实双后端切换端到端。
- **系统语音资产删除需要管理员授权**：Apple Speech SDK 没有提供删除 `AssetsV2` 资产的公开 API，目录属于 root；App 提供逐项「删除」入口，点击确认后通过管理员授权执行 `rm -rf`（需在系统弹窗输入管理员密码）；也可以一键打开系统设置「语言与地区」。测试/验证可通过 `RTCAP_SYSTEM_ASSETS_ROOT` 指向临时目录验证同一套白名单与删除流程。
- **质量基线只覆盖部分场景**：L3 30 条 6 场景基线（App 0.2.2、0.6B + 0.8B）识别率 92.9%、译文可用率 96.4%、漏句 0%、重复 0%、首字延迟 P50/P95 1000/1000 ms、定稿延迟 4200/6000 ms、内存峰值 981.7 MB；真实《老友记》盲测识别率 71.0%、译文可用率 100%。这些数值不能外推到所有语言、所有视频或所有硬件。
- **渲染与版本**：字幕流水不写 App 包（bundle 只读且会破坏签名），写 `~/Library/Application Support/RealtimeCap/subtitle-history.txt`；`docs/program.md` 正文停留在 0.1.2，仅作历史设计参考，最新行为以本 README、`docs/项目日志.md` 与专题报告为准。
- **未发布 GitHub Release**：仓库没有 tag / GitHub Release 资产；DMG/ZIP 直接提交在 `releases/` 目录中（当前保留 0.2.18、0.2.20、0.2.21、0.2.22，更早版本已从仓库移除，仍可从 git 历史取回）；仓库 Star 与社区采用仍为零，README 不假设存在外部用户或云服务。

## 许可与合规

- 代码、文档、提示词、评测数据：**[MITNC-1.0](LICENSE)**（MIT + NO CLAUDE License，SPDX：`LicenseRef-MITNC-1.0`）。它是**自定义 source-available 许可证，不是 OSI 认证的开源许可证**；保留 No Claude 条款，禁止 Anthropic 及其关联方/代理使用、抓取、训练、评测等。是否保留条款的评估见 [docs/许可证评估-MITNC-1.0-20261230.md](docs/许可证评估-MITNC-1.0-20261230.md)。
- 模型权重有各自许可证：Qwen3-ASR 为 Apache-2.0，Qwen3.5 为 Qwen License（以 `ModelPackCatalog` / 模型包清单为准）；使用/分发模型前请核对对应模型许可证。
- 本项目与 Apple 无隶属关系；系统框架版权归 Apple。在线翻译使用第三方公开接口，使用即表示接受对应服务方条款；商用请自行替换为自有服务。
# 改动前影响面检查表

每次动代码前先回答三个问题,再决定"继续 / 回退":

1. **这次改动碰了哪些模块?**(查下面的矩阵)
2. **对应哪些验收脚本?**(必须跑,不许只看"我这能跑")
3. **失败时是"预期语义变化"还是"回归"?**(判定规则在最后)

---

## 一、影响面矩阵

| 模块 | 涉及文件 | 对应验收 | 真机验证 |
|---|---|---|---|
| 音频采集 | `SystemAudioTap` `AudioProcesses` | —(无自动脚本) | **必须**:分析器启动 + 有识别结果 |
| 识别/定稿 | `StreamTranscriber` `AppModel.handle` | `queue` `loop` `dup` `repeat` `near` | 建议:播放 40s 看提交数与重复 |
| 句子队列 | `AppModel.enqueue/advance/complete` | `queue` `latency` | 建议:快语速 5 句连发 |
| 翻译通道 | `TranslationEngine` `RemoteTranslator` | `latency` | 建议:本地/在线各测一次译文 |
| 运行模式/模型路由 | `ModelRouting` `LocalASR` `LocalLLMTranslator` `asr_bridge.py` | `verify-model-modes.sh` | 建议:再跑一次 `RTCAP_FEEDWAV` 回放看 `fallback:` 日志 |
| 行选择 | `SubtitleStyle.lines` | `lines` `display` | — |
| 上屏布局 | `SubtitleOverlay.reconcile` `SubtitleBlockView` `SubtitleMetrics` | `position` `hold` `display` | **必须**:截图看版面与底边 |
| 浮层/过渡 | `SubtitleOverlay`（固定透明画布 + 块组件）`TransitionStyle` | `transition`（日志逐帧 + 截图逐帧 ≥10 帧/秒） | **必须**:真机看换句/清屏/预览无跳动、无裁切 |
| 样式 / 自动样式 / 背景三分支 | `SubtitleStyle` `SubtitleOverlay.SubtitleBlockView` `SubtitleMetrics`（`screenWidth` 自动字号） | `settings`（`bgKind` 期望 `liquidGlass`） `display` `lines` `position` `transition` | 截图看 毛玻璃/液态玻璃/无背景(黑描边) 三分支、圆角 |
| 记录落盘 | `SubtitleLog` `Cue`（`logRow` 行号回填 / `replaceRow` 整行替换） | `logfile` + `RTCAP_CUEPROBE` 探针（判重 / 合并 / 同步落盘） | — |
| 窗口/设置页 | `RealtimeCapApp` `Views` | `switches` `settings` | 读窗口 frame 比例 |
| 设置页「验证」= 过程验证（2026-12-27 第五版） | `ProcessVerifier.swift`（`ProcessVerdict` / `ProcessVerifier` 5 环节 / `ProcessVerificationLog`）`AppModel` 闸门（`applyProcessRecognition` / `processSegGate` / `processProgressiveGate` / `processVerifiedFinal` / `tickEndpoint`）`VerifyPaneView` | `verify-process.sh`（`RTCAP_PROCPROBE`，25 项）；旧探针带任何旧键启动时自动 `suspendedForProbe` | 设置页「验证」看 开关 + 已校验/自动修正 + 最近修正；总开关 UserDefaults `processVerificationEnabled` 默认 true |
| 设置窗口 4 页签（通用/字幕/模型/验证） | `Views.swift`（`settingsTabs` / `generalPane` / `subtitlesPane`）`AppModel.SettingsPane` | `settings` `switches` | 截图 4 页签纯文字（无玻璃胶囊）、字幕页无字号/颜色类控件 |
| 模型管理 | `ModelManager` `OfflineModels` | `models` | — |
| 字幕浮层开关 | `AppModel.overlayOn` | `switches` | — |

---

## 二、跑哪些脚本

```bash
./preflight.sh          # 快检:6 个核心脚本,约 1.5 分钟
./preflight.sh --full   # 全量:16 个脚本,约 5 分钟
```

**快检覆盖不了的**(采集、真机版面、翻译质量)必须人工补:

| 场景 | 判据 |
|---|---|
| 采集链路 | 日志出现「分析器已启动」;40 秒内至少 3 条识别结果 |
| 版面 | 换句/同句变长时:字幕块锚点边(默认底边)不动、块框与文字包围盒始终在画布内;`verify-transition.sh` 逐帧核对 |
| 译文 | 双语下不出现"两行相同文字";译文非空时不是英文原文 |
| 重复 | 连续播放 40 秒,`连续相同原文 = 0` |

---

## 二·补充:已停用/语义变更的脚本

| 脚本 | 原因 | 现状 |
|---|---|---|
| `verify-loop` | 依赖"跨句 8 秒近似合并",该合并会误杀相邻真句子,已停用 | 由 `verify-repeat`(同段音频)覆盖 |
| `verify-near` | 同上;近似合并只在 `rangeEnd` 未前进时生效 | 同上 |
| `verify-transition` | 2026-12-27 第二版重写为「老句上移」验收(日志逐帧 + screencapture 逐帧 ≥10 帧/秒;106 项),重新计入 `preflight --full` 门禁 | 已恢复门禁 |

`verify-loop` / `verify-near` 保留在仓库里,但不计入 `preflight` 门禁。

## 三、判定规则

| 情况 | 处理 |
|---|---|
| `queue` / `dup` / `lines` / `logfile` 任一失败 | **回退本次改动**,不讨论 |
| `position` / `hold` / `display` 失败 | 先判断是否语义变化(如基准从中心改到底边)。是 → 更新断言并在 PR 说明;否 → 回退 |
| `latency` 指标劣化超过 50% | 回退,或给出量化理由 |
| 真机版面出现宽/高/底边变化 | 回退 |
| 记录变少 / 出现英文原文 / 两行相同 | 回退 |

**只有一条铁律**:先跑验收,再改 bug。历史上三次返工(`finishSentence` 入队、跨句近似合并、partial 丢弃预览)都是"改完直接装、没跑验收"造成的。

---

## 四、回退方式

- 工作区:`git -C realtime-translation-macos checkout -- <file>`(需先同步过)
- 已装到 `/Applications`:`/tmp/rtcap-backup-*` 下有每次安装前的备份
- 配置:`~/Library/Application Support/RealtimeCap/style.json` 可整份回滚


## 五、2026-12-28（0.1.1）过程验证第二层 · Transformer 复核

- **新增** `verify-review.sh`（独立副本 `com.realtimecap.desktop.reviewtest`，`RTCAP_REVIEWPROBE=YES`，预置 en-US→zh-Hans、过程验证开、复核开、`runMode=transformer`）：**14 PASS / 0 FAIL**（探针 8 步 + 真模型冒烟 + 开关恢复）。
- **测试基建小修**（不改产品行为）：
  - `verify-hold.sh` 日志解析正则 `[\d\d:…]` → `[\d+:\d\d:\d\d]`（跨零点单数字小时 `[0:12:34]` 匹配不到，之前是脚本 bug）；
  - `verify-transition.sh` 动效探针 clear 阶段改为等当前块淡入到 ≥0.15 再清屏（`overlay.probeCurrentAlpha`，替代固定 sleep 100ms 的竞态）；像素「老块淡出持续 ≥0.15s」在只有 1 个中间采样帧时用「前帧→后帧」括号时长（≥0.15s）佐证，仍需至少 1 个中间帧。
- **回归门禁不变**：process 25 / settings 32 / display 13 / lines 9 / position 8 / hold 13 / model-modes 31 / transition 91 全过。
- **版本**：`Resources/Info.plist` → `CFBundleShortVersionString 0.1.1` / `CFBundleVersion 2`。

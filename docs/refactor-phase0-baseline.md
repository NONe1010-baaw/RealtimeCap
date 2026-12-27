# 解耦与模块化改造 · 阶段 0 基线冻结（2026-12-28）

依据《项目解耦-模块化改造方案.md》§5 阶段 0。本阶段**只冻结基线，不改业务代码**。

## 1. 版本控制与安全网

| 项 | 值 |
|---|---|
| 仓库目录 | `GitHub项目/实时翻译`（原无 `.git`，本阶段新建） |
| 基线分支 / 工作分支 | `main` → `refactor/modularize` |
| 基线提交 | `e400535cb08c900a1f3a032900f90354d67f4f86`（`baseline: 0.1.1 解耦前基线（阶段0冻结）`） |
| `.gitignore` | `.build/ build/ .swiftpm/ .DS_Store *.swp`（构建产物不入库） |
| 源码快照（方案外双保险） | `/tmp/refactor-baseline/src-before-git-074516.tgz`（不含 .build/build） |
| 基线二进制 SHA-256 | `7be527d6fcb121769103da479293a24ee8b495a97a4260e9bd5db90804a6f2c6`（与已装 `/Applications/实时翻译.app` 0.1.1 同一二进制） |
| 基线行数 | 全仓 Swift 14,724 行；AppModel.swift 5,140 / SubtitleOverlay.swift 1,352 / Views.swift 1,303 / LocalLLMTranslator.swift 777 / VerifyPane.swift 739 / SubtitleStyle.swift 726 / ProcessVerifier.swift 609 / ProcessReviewer.swift 545 / LocalASR.swift 543 / RTCore/RemoteTranslator.swift 502 / ModelRouting.swift 378 / rtcap/main.swift 357 / SpeechOutput.swift 261 |

注：方案按「建分支 + 提交」执行；仓库原无 git，本阶段 `git init` 并提交基线，之后每阶段/每对象单独提交，便于整段回退。
并行对话检查：工作区无其他人的未提交改动（`git status` 干净）；最近修改均为 0.1.1 本轮（ProcessReviewer / VerifyPane / AppModel / verify-*）。

## 2. 基线构建

`./build.sh` → **rc=0**（Version 0.1.1 / Build 2，ad-hoc 签名，`format=app bundle`）。
构建日志：`/tmp/refactor-baseline/build.log`。

## 3. 基线验证（18 个 `verify-*.sh`，全部逐个跑完）

日志与汇总：`/tmp/refactor-baseline/summary.tsv`、`/tmp/refactor-baseline/logs/*.log`。

| 脚本 | rc | PASS | FAIL | 耗时 | 归类 |
|---|---:|---:|---:|---:|---|
| verify-display.sh | 0 | 13 | 0 | 6s | ✅ 绿 |
| verify-dup.sh | 0 | 5 | 0 | 7s | ✅ 绿 |
| verify-hold.sh | 0 | 13 | 0 | 14s | ✅ 绿 |
| verify-latency.sh | 0 | 4 | 0 | 8s | ✅ 绿 |
| verify-lines.sh | 0 | 9 | 0 | 5s | ✅ 绿 |
| verify-logfile.sh | 0 | 8 | 0 | 20s | ✅ 绿 |
| verify-model-modes.sh | 0 | 31 | 0 | 44s | ✅ 绿 |
| verify-position.sh | 0 | 8 | 0 | 5s | ✅ 绿 |
| verify-process.sh | 0 | 25 | 0 | 3s | ✅ 绿 |
| verify-repeat.sh | 0 | 5 | 0 | 6s | ✅ 绿 |
| verify-review.sh | 0 | 14 | 0 | 4s | ✅ 绿 |
| verify-settings.sh | 0 | 32 | 0 | 10s | ✅ 绿 |
| verify-transition.sh | 0 | 91 | 0 | 30s | ✅ 绿 |
| verify-loop.sh | 1 | 2 | 1 | 18s | ⚠️ 基线红（旧跨句合并语义已删，checklist 已标明停用） |
| verify-near.sh | 1 | 4 | 2 | 6s | ⚠️ 基线红（同上，近似合并已停用） |
| verify-queue.sh | 1 | 5 | 1 | 9s | ⚠️ 基线红（旧「甲→甲译」断言，现状为乙句先返回译文；改造前即红） |
| verify-switches.sh | 1 | 17 | 2 | 23s | ⚠️ 基线红（A5/B6 浮层窗口 AX 检测；改造前即红） |
| verify-models.sh | 1 | 3 | 0 | 38s | ⚠️ 基线红（B 段 AX 找不到「自动安装模型」开关后中止；改造前即红） |

**基线口径**：
- 13 个脚本全绿（含 `verify-transition` 91 项、`verify-review` 14 项、`verify-process` 25 项）是后续每阶段必须对齐的硬基线；
- 5 个脚本（loop / near / queue / switches / models）在改造前就是红的，属于旧语义/旧 AX 断言遗留，不纳入本轮门禁，但记录在此，任何阶段不得让「绿→红」。
- 阶段 0 未改任何源码；只新增 `.gitignore` 与本记录文件。

## 4. 风险记录（给后续阶段）

- `verify-settings.sh` / `verify-switches.sh` / `verify-models.sh` 内部有 `killall RealtimeCap`：跑它们会连带关掉正在运行的 `/Applications/实时翻译.app`。本轮基线跑完已重新拉起已装 0.1.1（pid 49567）。后续阶段跑这些脚本前先确认用户 App 状态，跑完补拉起。
- 18 个脚本中 `verify-hold / lines / position / display / model-modes` 既有跑法仍可用仓库内脚本直接跑（本轮全部直接跑通）。
# ADR-0004：模型资产独立成 RTModels target

- 日期：2026-12-29 / 状态：采纳
- 背景：总纲 §3.6 指出 `RTPipeline` 混着模型清单/下载/校验/安装/导出等约 8 个文件，流水线本职是字幕数据流；继续增长会变成新上帝模块。同时模型资产需要独立测试、独立演进，并且 UI/探针/流水线只应依赖窄端口。
- 选项：
  - A：继续留在 RTPipeline——改动少，但职责混杂、依赖膨胀；
  - B：新建 `RTModels` target，只依赖 `RTModel` + `RTCore`——边界清晰，需迁移文件与补 public/import；
  - C：拆成多个细粒度 target（Download/Install/...）——过度设计，维护成本高。
- 决定：选 B。`Sources/RTModels/` 承接 ModelPackCatalog/Downloader/Exporter/Installer/Registry/Store/LocalModelFiles/OfflineModels/Manager 共 9 个纯资产文件；`ModelAssetService` 仍留在 RTPipeline 作为与 SettingsStore/TranslationEngine 协作的适配/协调层并 `import RTModels`；`TranslateTransformerModel.relativeModelFile` 下沉到 `RTModel/ModelFileMap.swift` 供 Installer/Registry/LocalModelFiles 共用。`Package.swift`/`scripts/check-imports.sh`/架构文档同步允许表，新增依赖违规由门禁拦截。
- 代价与风险：迁移期间 import/public 调整可能引入构建错误；`ModelAssetService` 尚未完全迁出，边界不是 100% 纯粹。已用 `check-imports.sh` 117 个文件 PASS 与 187+ 单测回归验证。
- 重新评估条件：若 `ModelAssetService` 与 RTPipeline 状态耦合进一步降低，可将其剩余资产职责并入 RTModels；若模型资产功能膨胀到需要独立版本节奏，再细分下载/安装边界。

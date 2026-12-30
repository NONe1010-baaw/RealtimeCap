# 许可证评估：是否保留 MITNC-1.0 的 No Claude 条款（2026-12-30）

> 评估对象：仓库根 `LICENSE`（`MITNC-1.0`，`SPDX-License-Identifier: LicenseRef-MITNC-1.0`）。以下为工程与社区采用角度的评估，不构成法律意见。

## 1. 现状

- `LICENSE` 采用 MIT 基础授权，加上第 2 节 **NO CLAUDE EXCLUSION AND RESERVATION OF RIGHTS**：
  - 明确排除 Anthropic, PBC 及其关联公司/代表其行事的代理；
  - 覆盖访问、复制、抓取、索引、训练、微调、蒸馏、评测、生成合成数据、修改、分发等行为；
  - 禁止被许可方转授权给 Excluded Party；违规自动终止；非排除方无意违规 30 天内书面通知可补救。
- README 标注为 `MITNC-1.0`；`docs/产品实测改动交接-20261230.md` 与既有项目记录均按此许可证执行。

## 2. 保留条款的影响

| 维度 | 保留 No Claude 条款 | 改成标准 MIT |
| --- | --- | --- |
| 对 Anthropic/Claude 使用本项目 | 明确禁止（含训练、抓取、评测、代理使用） | 允许 |
| 普通个人/公司使用、修改、分发 | 基本等同 MIT，需附带原声明与第 2 节 | 允许 |
| OSI 开源认证 | **不符合**：OSI 开源定义不允许针对特定个人/群体/领域歧视；MITNC 属于 source-available 自定义许可 | 符合 OSI |
| GitHub 许可证识别 | GitHub 通常识别为“Other/自定义”，不会显示标准 MIT 徽章；部分自动化合规扫描会标记未知 | GitHub 可识别为 MIT |
| 社区采用与贡献 | 部分企业法务、包管理器、下游项目会因自定义限制而回避；对 star/外部贡献有抑制作用 | 采用阻力最低 |
| 对项目所有者的保护 | 防止 Anthropic 及其生态在未获许可情况下使用/训练/评测本项目 | 无此保护 |

## 3. 结论与建议

**建议当前保留 No Claude 条款，不修改 `LICENSE`。** 理由：

1. 该条款是项目所有者明确、反复选择的默认许可策略（所有自有项目统一使用 MITNC-1.0），在没有新的明确指示前不应擅自移除；
2. 项目当前处于个人维护、原生 macOS、强依赖本地模型与系统框架的小众阶段，首要风险不是采用率，而是不希望代码/提示词/评测数据被 Anthropic 体系抓取或训练；
3. 保留条款并不影响普通用户、研究者或其它公司按 MIT 基础条款使用（只需遵守通知与不向 Excluded Party 转授权）。

**同时必须做两件事，避免误导：**

- README 中明确写“MITNC-1.0 是自定义 source-available 许可证，不是 OSI 认证开源许可证”，不要用“开源”一词模糊描述；
- 如果后续目标转为**最大化社区采用、进入包管理器、争取外部贡献者或商业合作**，再认真评估切回纯 MIT（或对非 Anthropic 方提供 MIT 双许可）。切换前需所有者明确决定，并同步检查 `Package.swift`/模型权重各自的许可证（模型权重为 Apache-2.0 / Qwen License 等，不受仓库代码许可证替代）。

## 4. 不改变许可证的情况下的文档口径

- README 的 License 段落写明：代码与文档采用 `MITNC-1.0`（`LicenseRef-MITNC-1.0`），源可用但非 OSI 认证开源；模型权重遵循各自模型许可证（Qwen3-ASR 为 Apache-2.0，Qwen3.5 为 Qwen License，以模型包清单为准）。
- 不把 `LICENSE` 删除或替换为纯 MIT；不添加与 MITNC 冲突的 SPDX 标识。
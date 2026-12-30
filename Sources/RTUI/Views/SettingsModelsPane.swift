import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation
import RTModels

extension SettingsView {
    // MARK: 模型

    public var modelsPane: some View {
        let p = model.routingPolicy
        return Form {
            Section("运行模式") {
                Picker("运行模式", selection: $model.settings.runMode) {
                    ForEach(RunMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.isRunning)
                Text(model.runMode.blurb)
                    .font(.callout).foregroundStyle(.secondary)

                // 按运行模式只显示生效的 Picker（2026-12-27 模型页改动：不生效的隐藏，不灰着占位）
                if model.runMode != .fallbackOnly {
                    Picker("Transformer 识别", selection: $model.settings.asrTransformerModel) {
                        ForEach(ASRTransformerModel.allCases) { m in
                            Text(m.label + (model.recommendation.isRecommended(stage: .recognition, modelID: m.rawValue) ? " · 推荐" : "")).tag(m)
                        }
                    }
                    .disabled(model.isRunning)
                    recommendationRows(for: .recognition, currentModelID: model.settings.asrTransformerModel.rawValue)
                }
                if model.runMode != .transformer {
                    Picker("兜底识别", selection: $model.settings.asrFallbackModel) {
                        ForEach(ASRFallbackModel.allCases) { m in Text(m.label).tag(m) }
                    }
                    .disabled(model.isRunning)
                    if model.asrFallbackModel == .system {
                        systemAssetRows
                    }
                }
                if model.runMode != .fallbackOnly {
                    Picker("Transformer 翻译", selection: $model.settings.mtTransformerModel) {
                        ForEach(TranslateTransformerModel.allCases) { m in
                            let base = LocalLLMTranslator.modelInstalled(m) ? m.label : "\(m.label) · 缺失"
                            let badge = model.recommendation.isRecommended(stage: .translation, modelID: m.rawValue) ? " · 推荐" : ""
                            Text(base + badge).tag(m)
                        }
                    }
                    .disabled(model.isRunning)
                    recommendationRows(for: .translation, currentModelID: model.settings.mtTransformerModel.rawValue)
                    Text("翻译模型可选官方 / 自由版，默认官方；识别仅使用官方原版。复核模型在设置 › 验证页独立选择，互不绑定。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("本机按实测 P90 ≤300ms、参数量从大到小、同参数量官方优先自动标「· 推荐」；推荐只贴标签，不自动改当前选择。4B 官方是高质量手选档，是否推荐以本机测速为准；标准包默认 0.8B、高精度包默认 4B 官方，可随时手选切换。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !LocalLLMTranslator.modelInstalled(model.settings.mtTransformerModel) {
                        Text("所选翻译模型未安装：翻译时会明确报错，不会静默换模型。请到「模型与运行时」安装或改选。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }

                if model.runMode == .autoFallback {
                    sliderRow("延迟阈值", valueText: "\(Int(model.fallbackThresholdMs)) ms", valueWidth: 64) {
                        Slider(value: $model.settings.fallbackThresholdMs, in: 300...3000, step: 100)
                    }
                    .disabled(model.isRunning)
                    Text("连续 \(p.failStreak) 次超过阈值切到兜底；兜底后每 \(Int(p.trialIntervalSec)) 秒试切一次，连续 \(p.recoverStreak) 次正常切回。")
                        .font(.callout).foregroundStyle(.secondary)
                }

                // 原「当前识别 / 当前翻译」两行合并为一行：未启动显示配置，运行中显示实际后端
                LabeledContent("当前", value: model.routingStatusText)
                if model.isRunning {
                    Text("运行中不能改模型，先停止再切换。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            // 2026-12-27：从「通用页 › 高级」移来的两行（翻译方式 + 兜底机翻语言包状态）
            Section("兜底机翻（从通用页移来）") {
                Picker("翻译方式", selection: $model.settings.translationMode) {
                    ForEach(TranslationMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                Text(model.translationMode.blurb)
                    .font(.callout).foregroundStyle(.secondary)
                // B-5：首次使用在线兜底前明示数据出口并让用户选择（未同意前 RemoteTranslator 不发任何请求）
                if model.translationMode == .online {
                    onlineConsentRows
                }

                HStack(spacing: 8) {
                    Text("兜底机翻语言包")
                    Spacer(minLength: 8)
                    Text("\(asrLocaleName(model.sourceLocale)) → \(mtLocaleName(model.targetLocale)) · \(model.translationMode == .local ? (models.mt == .ready ? "已就绪" : models.mt.label) : "在线接口")")
                        .foregroundStyle(.secondary)
                }
                if model.translationMode == .local {
                    languagePackRow
                }
                if let err = model.engine.lastError {
                    Text(err).font(.callout).foregroundStyle(.red)
                }
            }

            Section {
                localModelFilesRows
            } header: {
                HStack {
                    Text("模型文件")
                    Spacer()
                    Text("本机 · 只读")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Section {
                HStack(spacing: 10) {
                    Button("管理模型包…") { openModelManagement() }
                        .buttonStyle(.borderedProminent)
                    Text("打开主工作台 › 模型管理：安装 / 导入 / 导出 / 回滚 / 卸载模型包与运行时")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 本机模型推荐（2026-12-30）

    @ViewBuilder
    func recommendationRows(for stage: ModelStage, currentModelID: String?) -> some View {
        let center = model.recommendation
        let rec = center.recommendation(for: stage)
        VStack(alignment: .leading, spacing: 4) {
            if rec.hasQualified, let name = rec.recommendedDisplayName, let p90 = rec.basisP90Ms {
                Text("本机推荐：\(name)（P90 \(Int(p90.rounded())) ms）")
                    .font(.caption).foregroundStyle(.blue)
            } else if let fastest = rec.fastestDisplayName, let p90 = rec.fastestP90Ms {
                Text("本机暂无稳定 ≤300ms 的模型，最快：\(fastest)（P90 \(Int(p90.rounded())) ms）")
                    .font(.caption).foregroundStyle(.secondary)
            } else if center.hasAnyMeasurement(for: stage) {
                Text("本机暂无稳定 ≤300ms 的模型")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("尚未测速，完成后显示推荐")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if center.currentSelectionDiffersFromRecommendation(stage: stage, currentModelID: currentModelID) {
                Text("当前选择延迟可能高于推荐")
                    .font(.caption).foregroundStyle(.orange)
            }
            if stage == .translation {
                HStack(spacing: 10) {
                    Button(center.isBenchmarking ? "测速中…" : "重新测速") {
                        center.startBenchmark(force: true)
                    }
                    .disabled(!center.canStartBenchmark)
                    if center.isBenchmarking {
                        Text(center.progressText).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(center.lastBenchmarkAt.map { "上次测速：" + Self.benchmarkDateFormatter.string(from: $0) } ?? "尚未测速")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let err = center.lastError, !center.isBenchmarking {
                    Text("测速异常：\(err)").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    static var benchmarkDateFormatter: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }

    /// 整行作为点击区域,比系统 DisclosureGroup 的窄箭头更容易操作。
    public func settingsDisclosure<Content: View>(
        _ title: String,
        expanded: Binding<Bool>,
        summary: String = "",
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                    Spacer(minLength: 12)
                    if !summary.isEmpty {
                        Text(summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded.wrappedValue ? "已展开" : "已收起")
            .accessibilityHint("点按整行展开或收起")

            if expanded.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                    .padding(.leading, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            }
        }
    }

    /// B-5 在线翻译首次同意：明示「识别文本将发送到第三方服务」，由用户选择；同意后立即重新应用路由。
    @ViewBuilder
    public var onlineConsentRows: some View {
        switch OnlineTranslationConsent.status {
        case .granted:
            Text("已同意：识别文本将发送到第三方翻译服务（腾讯 / 有道 / MyMemory）")
                .font(.callout).foregroundStyle(.secondary)
                .accessibilityLabel("已同意在线翻译数据出口")
            Button("撤回在线翻译同意") {
                OnlineTranslationConsent.deny()
                model.settings.translationMode = .local
                model.applyTranslationMode()
            }
            .buttonStyle(.borderless)
        case .undecided, .denied:
            VStack(alignment: .leading, spacing: 6) {
                Text("首次使用在线翻译前需确认：识别文本将发送到第三方翻译服务（腾讯 / 有道 / MyMemory）。")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("在线翻译数据出口提示")
                HStack(spacing: 12) {
                    Button("同意并启用在线翻译") {
                        OnlineTranslationConsent.grant()
                        model.applyTranslationMode()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("不同意，改用本地") {
                        OnlineTranslationConsent.deny()
                        model.settings.translationMode = .local
                        model.applyTranslationMode()
                    }
                }
            }
        }
    }

    /// 所有滑块共用同一组标签列、滑轨列和值列,展开后对齐且可比较。
    public func sliderRow<Control: View>(
        _ title: String,
        valueText: String,
        valueWidth: CGFloat = 48,
        disabled: Bool = false,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)
            control()
                .frame(maxWidth: .infinity)
            Text(valueText)
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: valueWidth, alignment: .trailing)
        }
        .frame(minHeight: 24)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: 模型页：系统语音资产 / 模型文件 / 兜底机翻语言包

    /// 系统语音资产（Apple SpeechTranscriber 的语音资产）：只在「兜底识别 = 系统 SpeechTranscriber」时出现。
    /// 下载/检测沿用现有 LocalModelManager（models.asr）+ OfflineModels 统计，不另写下载逻辑。
    @ViewBuilder
    public var systemAssetRows: some View {
        let token = OfflineModels.token(for: model.sourceLocale)
        let asrBytes = model.offlineSummary?.speechBytes(sourceToken: token) ?? 0

        modelRow(
            symbol: "waveform",
            title: "系统语音资产 · \(asrName(model.sourceLocale))",
            bytes: asrBytes,
            phase: models.asr,
            downloadLabel: "下载系统语音资产",
            download: {
                Task {
                    await models.downloadASR(source: model.sourceLocale)
                    model.refreshOfflineInfo()
                }
            })

        Toggle("自动安装系统语音资产", isOn: $model.settings.autoInstallModels)
    }

    /// 「模型文件」区（本机 · 只读）：当前模式会用到的本地模型 + 合计 + 全部模型文件（折叠）+ 重新检查。
    /// 读的是 models/asr 与 models/mt 两个目录（LocalModelFiles），不是 Apple 系统资产。
    @ViewBuilder
    public var localModelFilesRows: some View {
        let all = model.localModelFiles
        let relevant = LocalModelFiles.relevant(
            all,
            runMode: model.runMode,
            asrTransformer: model.asrTransformerModel,
            asrFallback: model.asrFallbackModel,
            mtTransformer: model.mtTransformerModel,
            reviewModelChoice: model.processVerification.reviewModelChoice,
            reviewPreference: model.processVerification.reviewPreference)

        if all.isEmpty {
            Text("正在扫描模型文件…")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if relevant.isEmpty {
            Text("当前模式不使用本地模型文件（识别用系统语音资产，翻译用下方兜底机翻语言包）。")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            ForEach(relevant) { f in localModelFileRow(f) }
            LabeledContent("当前模式合计",
                           value: OfflineAssetSummary.mbText(relevant.reduce(0) { $0 + $1.bytes }))
        }

        if !all.isEmpty {
            let total = all.reduce(0) { $0 + $1.bytes }
            settingsDisclosure("全部模型文件 · \(all.count) 项 · \(OfflineAssetSummary.mbText(total))",
                               expanded: $ui.installedPacksExpanded) {
                ForEach(all) { f in localModelFileRow(f) }
            }
        }

        HStack(spacing: 10) {
            Button("重新检查") {
                model.refreshLocalModelFiles()
                Task {
                    await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                    model.refreshOfflineInfo()
                    await model.checkOfflineModels()
                }
            }
            .disabled(models.asr.isBusy || models.mt.isBusy)
            Spacer()
        }
    }

    /// 只读的模型文件行：标题（模型名）／副标题「角色 · 体积」／右侧 ✓ 已就绪（绿）或 缺失（橙）。
    /// 没有下载按钮——模型文件是手工放进文件夹的，页面上只确认在不在、多大。
    @ViewBuilder
    public func localModelFileRow(_ f: LocalModelFile) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isMTModel(f) ? "character.bubble" : "waveform")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(f.name).font(.body)
                Text(f.exists ? "\(f.role) · \(OfflineAssetSummary.mbText(f.bytes))" : f.role)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if f.exists {
                Label("已就绪", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Text("缺失")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    public func isMTModel(_ f: LocalModelFile) -> Bool {
        if case .mtTransformer = f.kind { return true }
        return false
    }

    /// 兜底机翻语言包（Translation.framework 的端侧翻译语言包）——只在「通用 › 翻译方式 = 本地」时出现。
    @ViewBuilder
    public var languagePackRow: some View {
        let mtBytes = model.offlineSummary?.translationBytes ?? 0

        modelRow(
            symbol: "character.bubble",
            title: "翻译 · \(asrLocaleName(model.sourceLocale)) → \(mtLocaleName(model.targetLocale))",
            bytes: mtBytes,
            phase: models.mt,
            downloadLabel: "下载翻译语言包",
            download: {
                Task {
                    await models.downloadTranslation(
                        source: model.sourceLocale, target: model.targetLocale)
                    model.refreshOfflineInfo()
                }
            })

        if !models.note.isEmpty {
            Text(models.note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    public func modelRow(
        symbol: String,
        title: String,
        bytes: Int64,
        phase: LocalModelManager.Phase,
        downloadLabel: String,
        download: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body)
                HStack(spacing: 6) {
                    Text(phase.label)
                        .font(.callout)
                        .foregroundStyle(phaseColor(phase))
                    if bytes > 0 {
                        Text("· \(OfflineAssetSummary.mbText(bytes))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            switch phase {
            case .downloading:
                Text(models.waited > 0 ? "已等待 \(models.waited)s" : "准备中…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .checking:
                Text("…").font(.callout).foregroundStyle(.secondary)
            case .ready:
                Label("已就绪", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            case .missing:
                // 手动管理下的主入口:得一眼看得见。原先只给 .small 描边按钮,
                // 跟右侧「已就绪」的绿字比起来像是不可点。
                Button(action: download) {
                    Label("下载", systemImage: "arrow.down.circle.fill")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(downloadLabel)
            case .unavailable:
                // 系统不支持这个语言对/版本过低:给按钮也没用,原因已经写在状态里
                EmptyView()
            }
        }
    }

    public func phaseColor(_ p: LocalModelManager.Phase) -> Color {
        switch p {
        case .ready: return .secondary
        case .missing: return .orange
        case .downloading, .checking: return .secondary
        case .unavailable: return .red
        }
    }

    public func asrName(_ id: String) -> String {
        asrLocales.first { $0.id == id }?.name ?? id
    }

    public func mtName(_ id: String) -> String {
        mtLanguages.first { $0.id == id }?.name ?? id
    }

}

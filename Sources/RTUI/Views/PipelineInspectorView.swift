import SwiftUI
import Foundation
import RTModel
import RTVerify
import RTPipeline
import RTTranslation

/// 右侧只读管线检查器：显示当前识别/翻译/复核模型、会话时长、延迟、识别句数；不放任何调参控件。
public struct PipelineInspectorView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    public init(model: Model) { self._model = ObservedObject(wrappedValue: model) }

    private var recognitionText: String {
        let s = model.settings
        if s.runMode == .fallbackOnly {
            return "兜底：\(s.asrFallbackModel.label)"
        }
        if s.runMode == .autoFallback {
            return "\(s.asrTransformerModel.label)（兜底：\(s.asrFallbackModel.label)）"
        }
        return s.asrTransformerModel.label
    }

    private var translationText: String {
        let s = model.settings
        if s.runMode == .fallbackOnly { return "本机机翻语言包（兜底）" }
        return s.mtTransformerModel.label
    }

    private var reviewText: String {
        let proc = model.processVerification
        if !proc.enabled { return "过程验证已关闭" }
        if !proc.reviewEnabled { return "复核已关闭" }
        let missing = proc.reviewPreferenceMissing(translationModel: model.settings.mtTransformerModel)
        return "\(proc.reviewPreference.shortLabel)\(missing ? " · 未安装" : "")"
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("管线检查器")
                        .font(.headline)
                    Text("只读 · 当前翻译流程")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    infoRow("识别模型", recognitionText)
                    Divider()
                    infoRow("翻译模型", translationText)
                    Divider()
                    infoRow("复核状态", reviewText)
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        Text("会话时长").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if model.isRunning {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                Text(durationText(ctx.date.timeIntervalSince(model.sessionStartedAt)))
                                    .font(.system(.callout, design: .monospaced))
                                    .monospacedDigit()
                            }
                        } else {
                            Text("00:00")
                                .font(.system(.callout, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    infoRow("延迟", model.isRunning ? model.latencySummary : "—")
                    Divider()
                    infoRow("识别句数", "\(model.cues.count)")
                }
                .padding(12)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text("只读信息。切换模型请到「模型管理」页，验证开关请到设置 › 验证。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("管线检查器")
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

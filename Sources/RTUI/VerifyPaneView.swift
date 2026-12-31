import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 设置「验证」页 = 过程验证（2026-12-28 去记录版）
//
// 只保留：标题 + 总开关；Transformer 复核二级开关卡片；复核模型内存/系统资源状态。
// 页面不显示任何统计数字、记录列表（已校验 / 自动修正 / 复核 / 采纳 / 最近修正全部移除）；
// 后台统计与 procverify 日志仍保留，供探针与排查使用。
// **没有**开始检查按钮 / 未测·正常·注意·异常检测列表 / 勾选步骤 / 复制报告 / 模拟延迟 / 「体验正常可以放心用」结论。
// 旧 VerifyCenter（体验验证 5 步）与 RTCAP_VERIFYPROBE 保留给探针用、界面不再显示。

public struct VerifyPaneView: View {
    @ObservedObject public var proc: ProcessVerificationLog
    /// 运行中禁用复核模型 Picker（与模型页一致：运行中不能改模型，先停止再切换）
    public var isRunning: Bool
    /// 当前翻译模型：只用于判断所选复核模型是否已安装并给出明确提示（不自动换模型）。
    public var translationModel: TranslateTransformerModel
    /// 本机模型自动推荐中心（可选，nil 时不显示推荐标签）。
    public var recommendation: ModelRecommendationCenter?

    public init(proc: ProcessVerificationLog, isRunning: Bool = false,
                translationModel: TranslateTransformerModel = .qwen3_0_8b,
                recommendation: ModelRecommendationCenter? = nil) {
        self.proc = proc
        self.isRunning = isRunning
        self.translationModel = translationModel
        self.recommendation = recommendation
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("过程验证")
                        .font(.system(size: 17, weight: .semibold))
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(proc.enabled ? "开启" : "关闭")
                        .font(.callout)
                        .foregroundStyle(proc.enabled ? Color.primary : Color.secondary)
                    Toggle("", isOn: $proc.enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("过程验证")
                }
            }

            // 二级开关：Transformer 复核（2026-12-28，过程验证第二层）+ 独立选复核模型 Picker
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Transformer 复核")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 8)
                    HStack(spacing: 8) {
                        Text(proc.reviewEnabled ? "开启" : "关闭")
                            .font(.callout)
                            .foregroundStyle(proc.reviewEnabled ? Color.primary : Color.secondary)
                        Toggle("", isOn: $proc.reviewEnabled)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.small)
                            .accessibilityLabel("Transformer 复核")
                    }
                }

                Divider().opacity(0.5)

                HStack(spacing: 12) {
                    Text("复核档位")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 8)
                    Picker("复核档位", selection: $proc.reviewLevel) {
                        ForEach(ProcessReviewLevel.allCases, id: \.self) { level in
                            Text(level.label).tag(level)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                    .disabled(!proc.enabled || !proc.reviewEnabled)
                    .help(proc.reviewLevel.help)
                    .accessibilityLabel("复核档位")
                    .accessibilityValue(proc.reviewLevel.label)
                }
                .opacity(proc.reviewEnabled ? 1 : 0.45)

                HStack(alignment: .center, spacing: 12) {
                    Text("复核模型")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 8)
                    Picker("复核模型", selection: $proc.reviewPreference) {
                        ForEach(ReviewModelPreference.allCases) { choice in
                            let badge: String = {
                                guard let fixed = choice.fixedModel,
                                      let center = recommendation,
                                      center.isRecommended(stage: .review, modelID: fixed.rawValue) else { return "" }
                                return " · 推荐"
                            }()
                            Text(choice.label + badge).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280, alignment: .trailing)
                    .disabled(!proc.enabled || !proc.reviewEnabled || isRunning)
                    .accessibilityLabel("复核模型")
                    .accessibilityValue(proc.reviewPreference.label)
                }
                .opacity(proc.reviewEnabled ? 1 : 0.45)

                if proc.enabled && proc.reviewEnabled && proc.reviewPreferenceMissing(translationModel: translationModel) {
                    Text("所选复核模型未安装：复核时会明确提示，不会静默换成其他模型。请到「模型」页安装或改选。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("所选复核模型未安装，不会静默更换模型")
                }
                if let center = recommendation {
                    let rec = center.recommendation(for: .review)
                    if rec.hasQualified, let name = rec.recommendedDisplayName, let p90 = rec.basisP90Ms {
                        Text("本机推荐：\(name)（P90 \(Int(p90.rounded())) ms）")
                            .font(.caption).foregroundStyle(.blue)
                    } else if let fastest = rec.fastestDisplayName, let p90 = rec.fastestP90Ms {
                        Text("本机暂无稳定 ≤300ms 的模型，最快：\(fastest)（P90 \(Int(p90.rounded())) ms）")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if center.hasAnyMeasurement(for: .review) {
                        Text("本机暂无稳定 ≤300ms 的模型")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("尚未测速，完成后显示推荐")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let fixed = proc.reviewPreference.fixedModel,
                       center.currentSelectionDiffersFromRecommendation(stage: .review, currentModelID: fixed.rawValue) {
                        Text("当前选择延迟可能高于推荐")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                if !proc.enabled || !proc.reviewEnabled {
                    Text(proc.enabled ? "开启「Transformer 复核」后可选择复核模型" : "开启「过程验证」后可选择复核模型")
                        .font(.caption).foregroundStyle(.secondary)
                } else if isRunning {
                    Text("运行中不能改复核模型，先停止再切换。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
            .opacity(proc.enabled ? 1 : 0.45)

            // 复核模型内存占用 + 系统资源状态 + 低内存/低电量自动降 0.8B 提示（2026-12-30 阶段四）
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "memorychip").foregroundStyle(.secondary)
                    Text(proc.reviewMemoryText)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("复核模型内存占用")
                }
                Text(proc.systemResourceText.isEmpty ? "系统资源：读取中…" : "系统资源：\(proc.systemResourceText)")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("系统资源状态")
                if let note = proc.reviewResourceNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("资源保护自动降级 0.8B")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.035)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { proc.startResourceMonitoring(translationModel: translationModel) }
        .onDisappear { proc.stopResourceMonitoring() }
        .onChange(of: translationModel) { _, m in
            proc.startResourceMonitoring(translationModel: m)
        }
    }
}

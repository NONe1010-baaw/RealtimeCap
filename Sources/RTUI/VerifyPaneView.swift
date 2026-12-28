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

// MARK: - 设置「验证」页 = 过程验证（2026-12-27 第四版，按设计截图）
//
// 顶部：过程验证 + 副标题 + 总开关（默认开）；统计：已校验 N 句 / 自动修正 N 处；
// 最近修正（最近 10 条，人话）：阶段徽标 + 内容 + 时间；空时显示「还没有需要修正的地方 —— 过程验证正在后台盯着」。
// **没有**开始检查按钮 / 未测·正常·注意·异常检测列表 / 勾选步骤 / 复制报告 / 模拟延迟 / 「体验正常可以放心用」结论。
// 旧 VerifyCenter（体验验证 5 步）与 RTCAP_VERIFYPROBE 保留在本文件下方，只给探针用、界面不再显示。

public struct VerifyPaneView: View {
    @ObservedObject public var proc: ProcessVerificationLog

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("过程验证")
                        .font(.system(size: 17, weight: .semibold))
                    Text("翻译全程逐环节校验，发现小瑕疵当场修正，保证定稿是最完美的状态")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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

            // 二级开关：Transformer 复核（2026-12-28，过程验证第二层）
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transformer 复核")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("复用当前 Transformer 翻译模型，翻译空闲时对疑点句旁路复核；有修正且通过校验才原位换字")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
            .opacity(proc.enabled ? 1 : 0.45)

            // 统计
            VStack(spacing: 0) {
                statRow(title: "已校验", value: "\(proc.checkedCount)", unit: "句",
                        tint: .primary)
                Divider().opacity(0.45)
                statRow(title: "自动修正", value: "\(proc.fixedCount)", unit: "处",
                        tint: proc.fixedCount > 0 ? .green : .primary)
                Divider().opacity(0.45)
                statRow(title: "复核", value: "\(proc.reviewedCount)", unit: "句",
                        tint: .primary)
                Divider().opacity(0.45)
                statRow(title: "采纳", value: "\(proc.adoptedCount)", unit: "处",
                        tint: proc.adoptedCount > 0 ? .green : .primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))

            // 最近修正
            Text("最近修正")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                if proc.recent.isEmpty {
                    Text("还没有需要修正的地方 —— 过程验证正在后台盯着")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(proc.recent.enumerated()), id: \.element.id) { idx, rec in
                        recentRow(rec)
                        if idx < proc.recent.count - 1 {
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))

            VStack(alignment: .leading, spacing: 4) {
                Text("关掉开关 = 完全按原流程直出，不做任何拦截修正。")
                Text("复核 / 采纳 = 复用当前 Transformer 翻译模型对疑点句做旁路复核（只在翻译空闲时发，不影响翻译延迟）。")
                Text("没有「开始检查 / 检测列表 / 复制报告」—— 验证是翻译过程的一部分，不是工具。")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func statRow(title: String, value: String, unit: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
                .font(.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
            Text(unit)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
    }

    private func badgeColor(_ stage: String) -> Color {
        switch stage {
        case "定稿翻译": return .blue
        case "断句": return .teal
        case "递进翻译": return .indigo
        case "端点": return .orange
        case "识别": return .teal
        case "Transformer 复核": return .purple
        default: return .gray
        }
    }

    private func recentRow(_ rec: CorrectionRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(rec.stage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(badgeColor(rec.stage).opacity(0.85)))
            Text(rec.text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(Self.timeFormatter.string(from: rec.time))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
    }
}

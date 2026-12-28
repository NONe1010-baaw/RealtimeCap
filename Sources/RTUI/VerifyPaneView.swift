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
// 只保留：标题 + 副标题 + 总开关；Transformer 复核二级开关卡片；底部 3 行说明。
// 页面不显示任何统计数字、记录列表（已校验 / 自动修正 / 复核 / 采纳 / 最近修正全部移除）；
// 后台统计与 procverify 日志仍保留，供探针与排查使用。
// **没有**开始检查按钮 / 未测·正常·注意·异常检测列表 / 勾选步骤 / 复制报告 / 模拟延迟 / 「体验正常可以放心用」结论。
// 旧 VerifyCenter（体验验证 5 步）与 RTCAP_VERIFYPROBE 保留给探针用、界面不再显示。

public struct VerifyPaneView: View {
    @ObservedObject public var proc: ProcessVerificationLog
    /// 运行中禁用复核模型 Picker（与模型页一致：运行中不能改模型，先停止再切换）
    public var isRunning: Bool

    public init(proc: ProcessVerificationLog, isRunning: Bool = false) {
        self.proc = proc
        self.isRunning = isRunning
    }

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

            // 二级开关：Transformer 复核（2026-12-28，过程验证第二层）+ 独立选复核模型 Picker
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Transformer 复核")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("对疑点句旁路复核；有修正且通过校验才原位换字")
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

                Divider().opacity(0.5)

                HStack(alignment: .center, spacing: 12) {
                    Text("复核模型")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 8)
                    Picker("复核模型", selection: $proc.reviewModelChoice) {
                        ForEach(ProcessReviewModelChoice.allCases) { choice in
                            Text(choice.label).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280, alignment: .trailing)
                    .disabled(!proc.enabled || !proc.reviewEnabled || isRunning)
                    .accessibilityLabel("复核模型")
                    .accessibilityValue(proc.reviewModelChoice.label)
                }
                .opacity(proc.reviewEnabled ? 1 : 0.45)

                if proc.reviewModelFallbackWarning {
                    Text("模型文件缺失，将退回当前翻译模型")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("模型文件缺失，将退回当前翻译模型")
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

            VStack(alignment: .leading, spacing: 4) {
                Text("关掉开关 = 完全按原流程直出，不做任何拦截修正。")
                Text("复核模型可单独选择；选 Qwen3.5 4B 时使用独立服务（8089），不与翻译抢槽；选与当前翻译模型相同则翻译优先，复核只在空档进行。")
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
}
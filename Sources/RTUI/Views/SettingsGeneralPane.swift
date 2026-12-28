import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

extension SettingsView {
    // MARK: 通用

    public var generalPane: some View {
        Form {
            Section("状态") {
                HStack(spacing: 18) {
                    statusDot("系统音频", ok: !model.permissionHint && model.asrIssue == nil)
                    statusDot("语音识别", ok: model.asrIssue == nil)
                    statusDot("翻译", ok: model.engine.lastError == nil)
                    Spacer(minLength: 8)
                    // 仅缺权限 / 识别有问题时出现
                    if model.permissionHint || model.asrIssue != nil {
                        Button("打开系统设置") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                        .help(model.asrIssue ?? "需要在 系统设置 › 隐私与安全性 › 系统音频录制 中授权本 App")
                    }
                }
            }

            Section("快速开关") {
                Toggle(isOn: $model.settings.overlayOn) {
                    Label("字幕", systemImage: model.overlayOn ? "text.bubble.fill" : "text.bubble")
                }
                .accessibilityLabel("字幕")
                Toggle(isOn: $speech.enabled) {
                    Label("语音", systemImage: speech.enabled
                          ? (speech.speaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                          : "speaker.slash")
                }
                .accessibilityLabel("语音")
            }

            Section {
                Toggle("抗干扰（回声门 + 文本去重 + 朗读窗口保护）", isOn: $model.settings.echoGuardOn)
                Toggle("macOS 语音处理（AEC/降噪，默认关）", isOn: $model.settings.voiceProcessingOn)
                if let note = model.captureSnapshot.voiceProcessingNote {
                    Text("语音处理不可用，已降级为软件防回声：\(note)")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("采集与抗干扰")
            } footer: {
                Text("采集来源（电脑内部 / 外部）、双源识别方式与会议模式在主窗口「采集」栏设置；监听中先点「暂停」才能改。")
            }

            Section {
                Picker("音色", selection: $speech.voiceID) {
                    Text("自动（推荐）").tag("")
                    ForEach(SpeechOutput.voices(for: model.targetLocale)) { v in
                        Text("\(v.name) · \(v.qualityLabel)").tag(v.id)
                    }
                }
                sliderRow("语速", valueText: String(format: "%.2f", speech.rate)) {
                    Slider(value: $speech.rate, in: 0.35...0.65)
                }
                sliderRow("音量", valueText: String(format: "%.0f%%", speech.volume * 100)) {
                    Slider(value: $speech.volume, in: 0...1)
                }
                HStack(spacing: 12) {
                    if speech.speaking {
                        Label("朗读中", systemImage: "speaker.wave.2.fill")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if speech.spokenCount > 0 {
                        Text("已朗读 \(speech.spokenCount) 段 · 首字延迟 \(Int(speech.startLatencyMs)) ms")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("试听") { speech.preview(targetLocale: model.targetLocale) }
                }
            } header: {
                Text("语音")
            } footer: {
                Text("兜底机翻（本地 / 在线）与语言包设置已移到「模型」页。外部采集开着时，朗读期间会暂时压低麦克风，防重复收声。")
            }
        }
        .formStyle(.grouped)
    }

    /// 状态一行的小圆点：绿 = 正常，红 = 需要处理。
    public func statusDot(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ok ? Color.green : Color.red)
                .frame(width: 7, height: 7)
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
    }

}

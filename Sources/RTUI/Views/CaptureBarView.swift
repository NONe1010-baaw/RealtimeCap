import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 采集条（电脑内部 / 外部 / 双源识别方式 / 会议模式）

public struct CaptureBarView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    public init(model: Model) { self._model = ObservedObject(wrappedValue: model) }

    // MARK: 采集条（电脑内部 / 外部 / 双源识别方式 / 会议模式）

    public var body: some View { captureBar }

    private var captureLocked: Bool { model.isRunning && !model.isPaused }
    private var captureNoneOn: Bool { !model.settings.captureSystemOn && !model.settings.captureMicOn }

    private var captureBar: some View {
        let locked = captureLocked
        let bothOn = model.settings.captureSystemOn && model.settings.captureMicOn
        let noneOn = captureNoneOn
        // R2-5：两行响应式布局。第一行只放不可截断的核心控件（采集来源 / 双源方式 / 会议模式），
        // 第二行放提示与会议保留状态；任何宽度下按钮标题不会退化成只有勾号。
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("采集")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                captureToggle("电脑内部", icon: "display",
                              isOn: Binding(get: { model.settings.captureSystemOn },
                                            set: { model.settings.captureSystemOn = $0 }),
                              disabled: locked,
                              help: "采集电脑正在播放的声音（需要系统音频录制权限）")
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("电脑内部采集")
                captureToggle("外部", icon: "mic",
                              isOn: Binding(get: { model.settings.captureMicOn },
                                            set: { model.settings.captureMicOn = $0 }),
                              disabled: locked,
                              help: "采集麦克风和现场的声音（需要麦克风权限）")
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("外部采集")
                if bothOn {
                    dualModePill(disabled: locked)
                }
                Spacer(minLength: 12)
                Divider().frame(height: 18).fixedSize()
                Text("会议模式")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(locked ? Color.secondary.opacity(0.55) : Color.primary)
                    .fixedSize()
                Toggle("", isOn: Binding(get: { model.settings.meetingModeOn },
                                         set: { model.settings.meetingModeOn = $0 }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(locked || noneOn)
                    .opacity(locked || noneOn ? 0.55 : 1)
                    .help(locked ? "监听中不能修改，先点「暂停」" : "会议模式：保留一份录音.wav 与会议记录.txt")
                    .accessibilityLabel("会议模式")
                    .fixedSize()
            }
            HStack(spacing: 10) {
                if model.settings.captureMicOn {
                    Text("外部采集会收到扬声器里的声音，建议戴耳机")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("外部采集会收到扬声器里的声音，建议戴耳机；朗读期间会暂时压低麦克风")
                }
                if noneOn {
                    Text("先打开「电脑内部」或「外部」")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(model.settings.meetingModeOn ? "会议记录与录音保存到 文稿 › 实时翻译 › 会议" : "会议模式：保留录音与记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func captureToggle(_ title: String, icon: String, isOn: Binding<Bool>,
                               disabled: Bool, help: String) -> some View {
        let on = isOn.wrappedValue
        return Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: on ? "checkmark" : icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(disabled ? Color.primary.opacity(0.45) : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(Capsule(style: .continuous)
                .fill(on ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07)))
            .overlay(Capsule(style: .continuous)
                .strokeBorder(on ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.12), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .help(disabled && model.isRunning && !model.isPaused ? "监听中不能修改，先点「暂停」" : help)
    }

    private func dualModePill(disabled: Bool) -> some View {
        Menu {
            ForEach(DualCaptureMode.allCases) { mode in
                Button {
                    model.settings.dualCaptureMode = mode
                } label: {
                    if mode == model.settings.dualCaptureMode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 11, weight: .semibold))
                Text(model.settings.dualCaptureMode.label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(disabled ? Color.primary.opacity(0.45) : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.07)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .help(disabled && model.isRunning && !model.isPaused ? "监听中不能修改，先点「暂停」"
              : "合并成一路：一套识别、省内存、字幕不标来源；分开识别并标来源：两路各自识别，字幕每句标「电脑」或「现场」")
        .accessibilityLabel("双源识别方式")
    }
    private var captureSummary: String {
        let s = model.settings
        if s.captureSystemOn && s.captureMicOn { return "电脑内部 + 外部" }
        if s.captureSystemOn { return "电脑内部" }
        if s.captureMicOn { return "外部" }
        return "未选择采集源"
    }
}

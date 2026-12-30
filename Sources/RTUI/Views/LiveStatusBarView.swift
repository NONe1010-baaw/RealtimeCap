import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 底部状态栏（只放状态文字，不放操作控件）

public struct LiveStatusBarView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var engine: TranslationEngine
    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._engine = ObservedObject(wrappedValue: model.engine)
    }
    private var captureNoneOn: Bool { !model.settings.captureSystemOn && !model.settings.captureMicOn }

    public var body: some View { statusBar }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if model.isRunning {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isPaused ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(model.isPaused ? "已暂停 · 可在上方修改采集来源与会议模式"
                                        : (captureNoneOn ? "监听中" : "监听中 · \(captureSummary)"))
                        .font(.subheadline)
                        .lineLimit(1)
                }
            } else if let folder = model.lastMeetingFolder {
                Label("会议已保存：文稿 › 实时翻译 › 会议 › \(folder.lastPathComponent)",
                      systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("在访达中显示") { model.openMeetingFolder() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            } else {
                Text(model.status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if model.isRunning && model.echoSuppressed {
                Label("回声已抑制", systemImage: "waveform.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("麦克风暂时被压低：正在抑制扬声器回声或朗读声")
            }

            if model.isRunning, let folder = model.lastMeetingFolder, model.settings.meetingModeOn {
                Button("在访达中显示") { model.openMeetingFolder() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help(folder.path)
            }

            if let err = model.errorText {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(err)
            }

            Spacer(minLength: 12)

            if model.isRunning && !model.isPaused {
                InputLevelMeter(level: model.inputLevel)
            }

            if model.isRunning {
                Text(model.latencySummary)
                    .font(.system(.subheadline, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(model.lastFinalAsrMs + model.lastFinalMtMs > 2000 ? .orange : .secondary)
            }

            Text("翻译：\(engine.activeBackend)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }


    private var captureSummary: String {
        let s = model.settings
        if s.captureSystemOn && s.captureMicOn { return "电脑内部 + 外部" }
        if s.captureSystemOn { return "电脑内部" }
        if s.captureMicOn { return "外部" }
        return "未选择采集源"
    }
}


/// P2-6：底部输入电平条（可选），用于一眼确认采集到声音。
private struct InputLevelMeter: View {
    let level: Float
    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(barColor(index: i))
                    .frame(width: 4, height: CGFloat(5 + i * 2))
            }
        }
        .frame(height: 14, alignment: .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("输入电平")
        .accessibilityValue("\(Int((max(0, min(1, level)) * 100).rounded()))%")
        .help("输入电平")
    }

    private func barColor(index: Int) -> Color {
        let threshold = Float(index + 1) / 5.0
        if level >= threshold {
            return index >= 4 ? .orange : .green
        }
        return Color.secondary.opacity(0.22)
    }
}

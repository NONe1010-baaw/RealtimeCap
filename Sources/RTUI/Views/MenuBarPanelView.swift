import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTVerify
import RTPipeline
import RTTranslation

/// 菜单栏 Popover（.menuBarExtraStyle(.window)）：
/// 状态、采集与语言摘要、三条只读管线信息、暂停/继续、打开工作台、字幕浮层/语音/预览/设置开关、退出。
public struct MenuBarPanelView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) { self._model = ObservedObject(wrappedValue: model) }

    private var stateText: String {
        if model.isRunning { return model.isPaused ? "已暂停" : "运行中" }
        return "未启动"
    }

    private var detailText: String? {
        if let err = model.errorText { return "错误：\(err)" }
        if model.isRunning && !model.isPaused {
            let status = model.status
            if !status.isEmpty { return status }
        }
        return nil
    }

    private var captureText: String {
        let s = model.settings
        if s.captureSystemOn && s.captureMicOn { return "电脑内部 + 外部" }
        if s.captureSystemOn { return "电脑内部" }
        if s.captureMicOn { return "外部" }
        return "未选择采集源"
    }

    private var languageText: String {
        "\(asrLocaleName(model.sourceLocale)) → \(mtLocaleName(model.targetLocale))"
    }

    private var recognitionText: String {
        let s = model.settings
        if s.runMode == .fallbackOnly { return "兜底：\(s.asrFallbackModel.label)" }
        return s.asrTransformerModel.label
    }

    private var translationText: String {
        let s = model.settings
        if s.runMode == .fallbackOnly { return "本机机翻语言包" }
        return s.mtTransformerModel.label
    }

    private var reviewText: String {
        let proc = model.processVerification
        if !proc.enabled || !proc.reviewEnabled { return "关闭" }
        return proc.reviewPreference.shortLabel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: model.menuBarStatusSymbol)
                    .foregroundStyle(model.errorText != nil ? .orange : (model.isRunning ? .green : .secondary))
                Text("实时翻译")
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(stateText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let detail = detailText {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(model.errorText != nil ? .orange : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("采集：\(captureText)")
                Text("语言：\(languageText)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                pipelineRow("识别", recognitionText)
                pipelineRow("翻译", translationText)
                pipelineRow("复核", reviewText)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("管线信息")

            Divider()

            HStack(spacing: 8) {
                if model.isRunning {
                    Button(model.isPaused ? "继续" : "暂停") {
                        if model.isPaused { model.resume() } else { model.pause() }
                    }
                    .disabled(model.isPaused && !model.settings.captureSystemOn && !model.settings.captureMicOn)
                } else {
                    Button("开始翻译") { model.start() }
                        .disabled(!model.settings.captureSystemOn && !model.settings.captureMicOn)
                }
                Button("打开工作台") {
                    model.workbenchUI.destination = .live
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "live")
                }
            }

            Divider()

            Toggle("字幕浮层", isOn: $model.settings.overlayOn)
            SpeechToggle(speech: model.speech)
            Button("预览字幕样式") { model.previewOverlay() }
            Button("设置…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
            }

            Divider()
            Button("退出") { NSApplication.shared.terminate(nil) }
        }
        .padding(12)
        .frame(width: 300)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("实时翻译状态")
    }

    private func pipelineRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            Text(value).font(.caption).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

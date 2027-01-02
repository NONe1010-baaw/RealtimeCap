import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 当前句 / 空状态 / 双车道字幕舞台

public struct LiveSubtitleStageView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var styleStore: StyleStore
    @Environment(\.openWindow) private var openWindow
    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._styleStore = ObservedObject(wrappedValue: model.styleStore)
    }

    // MARK: 当前句

    public var body: some View { stage }
    private var captureNoneOn: Bool { !model.settings.captureSystemOn && !model.settings.captureMicOn }
    private func originTag(_ origin: CaptureSourceTag) -> some View {
        Text(origin.displayName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
            .fixedSize()
    }

    private var separateStageActive: Bool {
        model.settings.captureSystemOn && model.settings.captureMicOn
            && model.settings.dualCaptureMode == .separate
            && (model.isRunning || model.isPaused || !model.laneCaptions.isEmpty)
    }

    private var hasContent: Bool {
        // R2-6：舞台是否有内容只看实时舞台自身，不再把历史列表 cues 混进来。
        !model.liveCaption.source.isEmpty || !model.liveCaption.target.isEmpty || !model.laneCaptions.isEmpty
    }

    private var isLiveStage: Bool {
        // R2-6：只认显式舞台生命周期；paused/stopped 不再显示“翻译中…”或“…”占位。
        model.displayState == .live
    }

    @ViewBuilder
    private var stage: some View {
        Group {
            if separateStageActive && hasContent { separateCaption }
            else if hasContent { currentCaption }
            else { emptyState }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
    }

    /// 与浮层同一套解析:哪个开关关掉,这里就不画哪一行。
    private var currentCaption: some View {
        let lines = styleStore.style.lines(target: model.liveCaption.target,
                                           source: model.liveCaption.source)
        return VStack(spacing: 8) {
            if model.liveCaption.previousReadingID != nil && styleStore.style.hold.keepPrevious {
                let previous = styleStore.style.lines(target: model.liveCaption.previousTarget,
                                                       source: model.liveCaption.previousSource)
                if !previous.target.isEmpty { Text(previous.target).font(.title2).foregroundStyle(.secondary) }
                if !previous.source.isEmpty { Text(previous.source).font(.body).foregroundStyle(.secondary) }
            }
            if let origin = model.liveCaption.origin {
                originTag(origin)
            }
            if !lines.target.isEmpty {
                Text(lines.target)
                    .font(.system(.largeTitle, weight: .medium))
                    .foregroundStyle(.primary)
            } else if styleStore.style.showTarget && isLiveStage {
                // Keep the source baseline stable until its translation arrives.
                Text(" ").font(.system(.largeTitle, weight: .medium)).accessibilityHidden(true)
            }
            if !lines.source.isEmpty {
                Text(lines.source)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            pendingSources(for: nil)
            if !styleStore.style.showTarget && !styleStore.style.showSource {
                Text("译文与原文均已关闭（设置 › 字幕）")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
    }

    /// 分开识别并标来源：舞台分两栏（上「电脑」下「现场」），各自带来源标签；只有一条在说时另一栏空着。
    private var separateCaption: some View {
        VStack(spacing: 14) {
            laneRow(.system)
            Divider().opacity(0.35)
            laneRow(.mic)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.vertical, 20)
    }

    @ViewBuilder
    private func pendingSources(for origin: CaptureSourceTag?) -> some View {
        if styleStore.style.showSource {
            ForEach(model.liveCaption.pendingSources.filter { $0.origin == origin }) { item in
                Text("› " + item.source).font(.body).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func laneRow(_ origin: CaptureSourceTag) -> some View {
        let cap = model.laneCaptions[origin]
        VStack(spacing: 4) {
            originTag(origin)
            if let cap, !cap.source.isEmpty {
                let lines = styleStore.style.lines(target: cap.target, source: cap.source)
                if !lines.target.isEmpty {
                    Text(lines.target)
                        .font(.system(.title2, weight: .medium))
                        .foregroundStyle(.primary)
                } else if styleStore.style.showTarget && isLiveStage {
                    Text(" ").font(.system(.title2, weight: .medium)).accessibilityHidden(true)
                }
                if !lines.source.isEmpty {
                    Text(lines.source)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            } else if isLiveStage {
                Text("…")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
            }
            pendingSources(for: origin)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var emptyHintText: String {
        let sys = model.settings.captureSystemOn
        let mic = model.settings.captureMicOn
        var text: String
        if sys && mic {
            text = model.settings.dualCaptureMode == .separate
                ? "电脑里播放的声音和现场麦克风的声音会分开识别，每句前面标出「电脑」或「现场」。"
                : "电脑里播放的声音和现场麦克风的声音都会出现在这里。"
        } else if mic {
            text = "对着麦克风说话后开始，当前这句的字幕和译文会显示在这里。"
        } else {
            text = "播放视频或会议的声音后开始，当前这句的字幕和译文会显示在这里。"
        }
        if model.settings.meetingModeOn {
            text += "会议模式：停止后录音和记录会保存到「文稿 › 实时翻译 › 会议」。"
        }
        return text
    }

    /// 监听中/暂停时舞台空态不再显示“开始播放后点按「开始」”，而是跟随真实运行状态。
    private var stageEmptyCopy: StageEmptyCopy {
        StageEmptyCopy.make(displayState: model.displayState,
                            asrIssue: model.asrIssue,
                            asrDNSBroken: model.asrDNSBroken,
                            permissionHint: model.permissionHint,
                            errorText: model.errorText,
                            captureNoneOn: captureNoneOn,
                            stoppedHint: emptyHintText,
                            listeningHint: listeningHintText,
                            awaitingAuthorization: model.awaitingAuthorization)
    }

    private var listeningHintText: String {
        let sys = model.settings.captureSystemOn
        let mic = model.settings.captureMicOn
        var text: String
        if sys && mic {
            text = model.settings.dualCaptureMode == .separate
                ? "电脑和现场的声音会分开识别，下一句会显示在这里。"
                : "电脑和现场的声音都会出现在这里。"
        } else if mic {
            text = "对着麦克风说话，当前这句的字幕和译文会显示在这里。"
        } else {
            text = "播放中的声音会在这里显示字幕和译文。"
        }
        if model.settings.meetingModeOn {
            text += "会议模式：停止后录音和记录会保存到「文稿 › 实时翻译 › 会议」。"
        }
        return text
    }

    /// 空状态用系统 ContentUnavailableView:大图标 + 标题 + 说明 + 操作按钮,和系统 App 一致。
    private var emptyState: some View {
        let copy = stageEmptyCopy
        return ContentUnavailableView {
            Label(copy.title, systemImage: "captions.bubble")
        } description: {
            Text(copy.description)
        } actions: {
            emptyActions
        }
    }

    @ViewBuilder
    private var emptyActions: some View {
        if model.asrIssue != nil {
            HStack(spacing: 8) {
                if model.asrDNSBroken {
                    Button("打开网络设置") { model.openNetworkSettings() }
                }
                // 缺模型时直接送到主工作台 › 模型管理；保留原设置入口与重试按钮。
                Button("管理模型包") {
                    model.workbenchUI.destination = .models
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "live")
                }
                .buttonStyle(.borderedProminent)
                Button("去设置下载") {
                    NSApp.activate(ignoringOtherApps: true)
                    model.settingsUI.modelsExpanded = true
                    model.settingsUI.settingsPane = .models
                    openWindow(id: "settings")
                }
                Button("重试") { model.retryASR() }
            }
        } else if model.errorText != nil && !captureNoneOn {
            Button("重试") { model.start() }
        }
    }
}

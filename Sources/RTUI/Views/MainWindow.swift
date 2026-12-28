import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 菜单项

/// 菜单栏和 ⌘, 都打开独立的设置窗口(Window id: "settings")。
/// HIG: 设置入口放 App 菜单(⌘,),不要占窗口工具栏的位置。
public struct SettingsMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    public init() {}

    public var body: some View {
        Button("设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// 主窗口根视图:实时翻译。翻译会话挂在最外层,窗口在就不断。
public struct AppWindowView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
    }

    public var body: some View {
        LiveTranslationView(model: model)
            .translationTask(model.translationConfig) { session in
                model.engine.attach(session)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                model.engine.detach()
            }
            .onAppear {
                model.refreshTranslationConfig()
                Task { await model.checkPairStatus() }
                if UserDefaults.standard.bool(forKey: "RTCAP_OPENSETTINGS") {
                    openWindow(id: "settings")
                }
            }
    }
}

/// 菜单内容不会随 AppModel 里嵌套的 ObservableObject 刷新,
/// 单独包一层观察 speech,否则菜单里的勾选状态永远是旧的。
///
/// 用 Toggle 而不是「开启朗读 / 关闭朗读」按钮:按钮的标题会随状态变,
/// 用户关掉之后看到的是另一句话,很容易以为菜单里多出了一个新开关。
/// 固定叫「语音」、只改勾选状态,和主界面工具栏的叫法保持一致。
public struct SpeechToggle: View {
    @ObservedObject public var speech: SpeechOutput
    public init(speech: SpeechOutput) { _speech = ObservedObject(wrappedValue: speech) }

    public var body: some View {
        Toggle("语音", isOn: $speech.enabled)
    }
}

// MARK: - 实时翻译窗口

public struct LiveTranslationView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    // 语言包下载状态挂在 engine 上,必须单独观察,否则界面不会随下载进度刷新
    @ObservedObject private var engine: TranslationEngine
    @ObservedObject private var speech: SpeechOutput
    // 「显示译文 / 显示原文」也在样式仓库里:主窗口这块实时文本必须跟着一起变,
    // 否则设置里关掉原文,主窗口还照样显示 —— 用户会判定开关没生效。
    @ObservedObject private var styleStore: StyleStore
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._engine = ObservedObject(wrappedValue: model.engine)
        self._speech = ObservedObject(wrappedValue: model.speech)
        self._styleStore = ObservedObject(wrappedValue: model.styleStore)
    }

    public var body: some View {
        VStack(spacing: 0) {
            languageBar
            Divider().opacity(0.6)
            captureBar
            Divider().opacity(0.6)
            stage
            Divider()
            history
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
        .toolbar { toolbarItems }
    }

    // MARK: 语言对条（识别语言 ⇄ 翻译语言）
    //
    // 自绘的胶囊下拉 + 中间可点击的互换箭头（循环双向箭头），不用系统工具栏的 Liquid Glass 胶囊：
    // 两个下拉直接改识别语言（sourceLocale）与翻译语言（targetLocale），箭头一键对调方向。

    private var languageBar: some View {
        HStack(spacing: 8) {
            languagePill(
                label: "识别语言",
                title: asrLocaleName(model.sourceLocale),
                options: asrLocales.map { ($0.id, $0.name) },
                selection: Binding(get: { model.sourceLocale },
                                   set: { v in model.sourceLocale = v; model.refreshTranslationConfig() })
            )
            swapButton
            languagePill(
                label: "翻译为",
                title: mtLocaleName(model.targetLocale),
                options: mtLanguages.map { ($0.id, $0.name) },
                selection: Binding(get: { model.targetLocale },
                                   set: { v in model.targetLocale = v; model.refreshTranslationConfig() })
            )
            Text("实时翻译")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.primary)
                .padding(.leading, 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func languagePill(label: String, title: String,
                              options: [(id: String, name: String)],
                              selection: Binding<String>) -> some View {
        Menu {
            ForEach(options, id: \.id) { opt in
                Button {
                    selection.wrappedValue = opt.id
                } label: {
                    if opt.id == selection.wrappedValue {
                        Label(opt.name, systemImage: "checkmark")
                    } else {
                        Text(opt.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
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
        .disabled(model.isRunning)
        .accessibilityLabel(label)
        .help(label)
    }

    // MARK: 采集条（电脑内部 / 外部 / 双源识别方式 / 会议模式）

    private var captureLocked: Bool { model.isRunning && !model.isPaused }
    private var captureNoneOn: Bool { !model.settings.captureSystemOn && !model.settings.captureMicOn }

    private var captureBar: some View {
        let locked = captureLocked
        let bothOn = model.settings.captureSystemOn && model.settings.captureMicOn
        let noneOn = captureNoneOn
        return HStack(spacing: 8) {
            Text("采集")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            captureToggle("电脑内部", icon: "display",
                          isOn: Binding(get: { model.settings.captureSystemOn },
                                        set: { model.settings.captureSystemOn = $0 }),
                          disabled: locked,
                          help: "采集电脑正在播放的声音（需要系统音频录制权限）")
                .accessibilityLabel("电脑内部采集")

            captureToggle("外部", icon: "mic",
                          isOn: Binding(get: { model.settings.captureMicOn },
                                        set: { model.settings.captureMicOn = $0 }),
                          disabled: locked,
                          help: "采集麦克风和现场的声音（需要麦克风权限）")
                .accessibilityLabel("外部采集")

            if bothOn {
                dualModePill(disabled: locked)
            }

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
            }

            Spacer(minLength: 8)

            Divider().frame(height: 18)

            Text("会议模式")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(locked ? Color.secondary.opacity(0.55) : Color.primary)
            Text(model.settings.meetingModeOn ? "保存到 文稿 › 实时翻译 › 会议" : "保留录音与记录")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Toggle("", isOn: Binding(get: { model.settings.meetingModeOn },
                                     set: { model.settings.meetingModeOn = $0 }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(locked || noneOn)
                .opacity(locked || noneOn ? 0.55 : 1)
                .help(locked ? "监听中不能修改，先点「暂停」" : "会议模式：保留一份录音.wav 与会议记录.txt")
                .accessibilityLabel("会议模式")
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

    /// 中间这个可点的「循环双向箭头」：对调识别语言与翻译语言。
    private var swapButton: some View {
        let enabled = !model.isRunning && model.canSwapLanguages
        return Button {
            model.swapLanguages()
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? Color.primary.opacity(0.85) : Color.primary.opacity(0.28))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(model.isRunning ? "监听中不能切换语言"
              : (model.canSwapLanguages ? "交换识别语言与翻译语言" : "当前语言对不支持互换"))
        .accessibilityLabel("交换识别语言与翻译语言")
    }

    // MARK: 工具栏(HIG:窗口的功能操作放 toolbar,不放窗口底部)

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            // 字幕 / 朗读是两个独立维度,四种组合都必须点得出来:
            //   字幕开 + 朗读开 = 视听同步
            //   字幕开 + 朗读关 = 纯视觉(安静环境)
            //   字幕关 + 朗读开 = 纯听觉(不看屏幕只听)
            //   字幕关 + 朗读关 = 全关
            // 所以两个开关常驻并排,谁都不许替对方做决定。
            Toggle(isOn: $model.settings.overlayOn) {
                Label("字幕", systemImage: model.overlayOn ? "text.bubble.fill" : "text.bubble")
            }
            .toggleStyle(.button)
            .labelStyle(.titleAndIcon)
            .help(model.overlayOn
                  ? "字幕：显示中（⌘⇧S 切换）"
                  : "字幕：已隐藏（⌘⇧S 切换）")
            .accessibilityLabel("字幕")

            Toggle(isOn: $speech.enabled) {
                Label("语音", systemImage: speech.enabled
                      ? (speech.speaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                      : "speaker.slash")
            }
            .toggleStyle(.button)
            .labelStyle(.titleAndIcon)
            .help(speech.enabled
                  ? "语音：朗读译文（⌘⇧V 切换）"
                  : "语音：不朗读（⌘⇧V 切换）")
            .accessibilityLabel("语音")

            if model.isRunning {
                Button(model.isPaused ? "继续" : "暂停") {
                    if model.isPaused { model.resume() } else { model.pause() }
                }
                .disabled(model.isPaused && captureNoneOn)
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .help(model.isPaused
                      ? (captureNoneOn ? "先打开「电脑内部」或「外部」才能继续" : "继续监听（⌘⇧P）")
                      : "暂停采集（⌘⇧P）：可在暂停期间修改采集来源与会议模式")
                Button("停止") {
                    model.stop(reason: "主窗口按钮")
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .buttonStyle(.borderedProminent)
            } else {
                Button("开始") {
                    model.start()
                }
                .disabled(captureNoneOn)
                .keyboardShortcut(.return, modifiers: [.command])
                .buttonStyle(.borderedProminent)
                .help(captureNoneOn ? "先打开「电脑内部」或「外部」" : "开始监听（⌘↩）")
            }
        }
    }

    // MARK: 当前句

    private var separateStageActive: Bool {
        model.settings.captureSystemOn && model.settings.captureMicOn
            && model.settings.dualCaptureMode == .separate
            && (model.isRunning || model.isPaused || !model.laneCaptions.isEmpty)
    }

    private var hasContent: Bool {
        !(model.currentSource.isEmpty && model.cues.isEmpty) || !model.laneCaptions.isEmpty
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
        let lines = styleStore.style.lines(target: model.currentTarget,
                                           source: model.currentSource)
        return VStack(spacing: 8) {
            if let origin = model.currentOrigin {
                originTag(origin)
            }
            if !lines.target.isEmpty {
                Text(lines.target)
                    .font(.system(.largeTitle, weight: .medium))
                    .foregroundStyle(.primary)
            } else if styleStore.style.showTarget {
                // 译文还没出来,但这一行是开的 —— 给个占位,别让主窗口空着
                Text("…")
                    .font(.system(.largeTitle, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            if !lines.source.isEmpty {
                Text(lines.source)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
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
                }
                if !lines.source.isEmpty {
                    Text(lines.source)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("…")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
            }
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

    /// 空状态用系统 ContentUnavailableView:大图标 + 标题 + 说明 + 操作按钮,和系统 App 一致。
    private var emptyState: some View {
        ContentUnavailableView {
            Label(model.asrIssue == nil ? "开始播放后点按「开始」" : "尚未就绪",
                  systemImage: "captions.bubble")
        } description: {
            if let issue = model.asrIssue {
                Text(issue)
                if model.asrDNSBroken {
                    Text("可将 DNS 设置为 223.5.5.5 或 119.29.29.29，然后点按「重试」。")
                }
            } else if model.permissionHint {
                Text(model.errorText ?? "需要在 系统设置 › 隐私与安全性 › 系统音频录制 中授权本 App")
            } else if captureNoneOn {
                Text("先打开「电脑内部」或「外部」")
            } else {
                Text(emptyHintText)
            }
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
                // 缺模型时,用户想的是"去哪装",不是"再试一次"——
                // 把他直接送到有下载按钮的那一页(设置 › 模型),比让他自己翻菜单快。
                Button("去设置下载") {
                    NSApp.activate(ignoringOtherApps: true)
                    model.settingsUI.modelsExpanded = true
                    model.settingsUI.settingsPane = .models
                    openWindow(id: "settings")
                }
                Button("重试") { model.retryASR() }
                    .buttonStyle(.borderedProminent)
            }
        } else if model.errorText != nil && !captureNoneOn {
            Button("重试") { model.start() }
        }
    }

    // MARK: 历史

    private var history: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史记录")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.clearHistory()
                } label: {
                    Label("清空历史", systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(model.cues.isEmpty)
                .help("清空历史")
                .accessibilityLabel("清空历史")
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.cues) { cue in
                            VStack(alignment: .leading, spacing: 2) {
                                // 译文缺失或与原文相同(引擎没翻)时只画一行。
                                // 以前会画两行一模一样的字,看起来像"翻译成了英文"。
                                if !cue.target.isEmpty,
                                   !styleStore.style.sameSubtitleText(cue.target, cue.source) {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        if let origin = cue.origin { originTag(origin) }
                                        if cue.degraded { degradedTag() }
                                        Text(cue.target)
                                            .font(.body)
                                    }
                                    Text(cue.source)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        if let origin = cue.origin { originTag(origin) }
                                        if cue.degraded { degradedTag() }
                                        Text(cue.source)
                                            .font(.body)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(cue.id)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                }
                .onChange(of: model.cues.count) { _, _ in
                    if let last = model.cues.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func originTag(_ origin: CaptureSourceTag) -> some View {
        Text(origin.displayName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
            .fixedSize()
    }

    /// F6：过程验证定稿失败、保留原文/未修正结果时，历史行头加一个很小的「降级」标签
    private func degradedTag() -> some View {
        Text("降级")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule(style: .continuous).fill(Color.orange.opacity(0.14)))
            .fixedSize()
    }

    // MARK: 底部状态栏(只放状态文字,不放操作控件)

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

            if model.isRunning {
                Text(model.latencySummary)
                    .font(.system(.subheadline, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(model.currentAsrMs + model.currentMtMs > 2000 ? .orange : .secondary)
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

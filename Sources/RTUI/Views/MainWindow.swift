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

            Button(model.isRunning ? "停止" : "开始") {
                model.isRunning ? model.stop(reason: "主窗口按钮") : model.start()
            }
            .keyboardShortcut(.return, modifiers: [.command])
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: 当前句

    private var hasContent: Bool {
        !(model.currentSource.isEmpty && model.cues.isEmpty)
    }

    @ViewBuilder
    private var stage: some View {
        Group {
            if hasContent { currentCaption } else { emptyState }
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
    }

    /// 与浮层同一套解析:哪个开关关掉,这里就不画哪一行。
    private var currentCaption: some View {
        let lines = styleStore.style.lines(target: model.currentTarget,
                                           source: model.currentSource)
        return VStack(spacing: 8) {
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
                Text("需要在 系统设置 › 隐私与安全性 › 系统音频录制 中授权本 App")
            } else {
                Text("播放视频或会议的声音后开始，当前这句的字幕和译文会显示在这里。")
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
        } else if model.errorText != nil {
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
                                    Text(cue.target)
                                        .font(.body)
                                    Text(cue.source)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(cue.source)
                                        .font(.body)
                                        .foregroundStyle(.secondary)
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

    // MARK: 底部状态栏(只放状态文字,不放操作控件)

    private var statusBar: some View {
        HStack(spacing: 10) {
            if model.isRunning {
                HStack(spacing: 5) {
                    Circle()
                        .fill(.green)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("监听中")
                        .font(.subheadline)
                }
            } else {
                Text(model.status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
}


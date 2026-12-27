import AppKit
import SwiftUI

// 识别侧实际支持的 locale(macOS 27 SpeechTranscriber 上限,共 45 个)
private let asrLocales: [(id: String, name: String)] = [
    ("en-US", "英语(美国)"), ("en-GB", "英语(英国)"), ("en-AU", "英语(澳洲)"),
    ("ja-JP", "日语"), ("ko-KR", "韩语"),
    ("zh-CN", "中文(简体)"), ("zh-TW", "中文(繁体)"), ("yue-CN", "粤语"),
    ("es-ES", "西班牙语"), ("fr-FR", "法语"), ("de-DE", "德语"), ("it-IT", "意大利语"),
    ("pt-BR", "葡萄牙语"), ("hi-IN", "印地语")
]

// 翻译侧支持的 21 种语言,比识别侧更宽
private let mtLanguages: [(id: String, name: String)] = [
    ("zh-Hans", "中文(简体)"), ("zh-Hant", "中文(繁体)"),
    ("en", "英语"), ("ja", "日语"), ("ko", "韩语"),
    ("es", "西班牙语"), ("fr", "法语"), ("de", "德语"), ("it", "意大利语"),
    ("pt", "葡萄牙语"), ("ru", "俄语"), ("nl", "荷兰语"), ("pl", "波兰语"),
    ("tr", "土耳其语"), ("uk", "乌克兰语"), ("vi", "越南语"), ("th", "泰语"),
    ("id", "印尼语"), ("hi", "印地语"), ("ar", "阿拉伯语")
]

private func asrLocaleName(_ id: String) -> String {
    asrLocales.first { $0.id == id }?.name ?? id
}

private func mtLocaleName(_ id: String) -> String {
    mtLanguages.first { $0.id == id }?.name ?? id
}

// MARK: - 菜单项

/// 菜单栏和 ⌘, 都打开独立的设置窗口(Window id: "settings")。
/// HIG: 设置入口放 App 菜单(⌘,),不要占窗口工具栏的位置。
struct SettingsMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// 主窗口根视图:实时翻译。翻译会话挂在最外层,窗口在就不断。
struct AppWindowView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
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
struct SpeechToggle: View {
    @ObservedObject var speech: SpeechOutput

    var body: some View {
        Toggle("语音", isOn: $speech.enabled)
    }
}

// MARK: - 实时翻译窗口

struct LiveTranslationView: View {
    @ObservedObject var model: AppModel
    // 语言包下载状态挂在 engine 上,必须单独观察,否则界面不会随下载进度刷新
    @ObservedObject private var engine: TranslationEngine
    @ObservedObject private var speech: SpeechOutput
    // 「显示译文 / 显示原文」也在样式仓库里:主窗口这块实时文本必须跟着一起变,
    // 否则设置里关掉原文,主窗口还照样显示 —— 用户会判定开关没生效。
    @ObservedObject private var styleStore: StyleStore
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel) {
        self._model = ObservedObject(wrappedValue: model)
        self._engine = ObservedObject(wrappedValue: model.engine)
        self._speech = ObservedObject(wrappedValue: model.speech)
        self._styleStore = ObservedObject(wrappedValue: model.styleStore)
    }

    var body: some View {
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
            Toggle(isOn: $model.overlayOn) {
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

// MARK: - 设置窗口

/// 设置窗口:独立 Window(id: "settings")。顶部 4 个自绘纯文字页签（通用 / 字幕 / 模型 / 验证）,
/// 不用系统分段控件（系统那套是 Liquid Glass 玻璃胶囊）。窗口标题固定为「设置」。
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var store: StyleStore
    @ObservedObject private var ui: SettingsUIState
    @ObservedObject private var speech: SpeechOutput
    /// 嵌套的 ObservableObject 不会随 model 一起刷新,必须单独观察,
    /// 否则点了「下载」界面一直停在「未安装」。
    @ObservedObject private var models: LocalModelManager
    /// 翻译路由（当前翻译通道文案）也单独观察
    @ObservedObject private var engine: TranslationEngine
    /// 「验证」页的状态中心（体验验证）
    @ObservedObject private var verify: VerifyCenter

    init(model: AppModel) {
        self.model = model
        self._store = ObservedObject(wrappedValue: model.styleStore)
        self._ui = ObservedObject(wrappedValue: model.settingsUI)
        self._speech = ObservedObject(wrappedValue: model.speech)
        self._models = ObservedObject(wrappedValue: model.models)
        self._engine = ObservedObject(wrappedValue: model.engine)
        self._verify = ObservedObject(wrappedValue: model.verify)
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsTabs
            Divider().opacity(0.5)
            Group {
                switch ui.settingsPane {
                case .general: generalPane
                case .subtitles: subtitlesPane
                case .models: modelsPane
                case .verify: verifyPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 设置窗口可见时把字幕浮层压到主窗口下面,别挡住预览。
        .onAppear { model.overlay.setSettingsVisible(true) }
        .onDisappear { model.overlay.setSettingsVisible(false) }
        .task {
            model.refreshLocalModelFiles()
            await models.refresh(source: model.sourceLocale, target: model.targetLocale)
            await model.checkOfflineModels()
        }
        .onChange(of: model.sourceLocale) { _, _ in
            Task {
                await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                await model.checkOfflineModels()
            }
        }
        .onChange(of: model.targetLocale) { _, _ in
            Task {
                await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                await model.checkOfflineModels()
            }
        }
    }

    /// 顶部 4 个页签：自绘纯文字（圆角底 + 描边；选中填深一点 + 加粗），不用系统玻璃材质。
    private var settingsTabs: some View {
        HStack(spacing: 6) {
            ForEach(SettingsPane.allCases) { p in
                let selected = ui.settingsPane == p
                Button {
                    ui.settingsPane = p
                } label: {
                    Text(p.label)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(selected ? 0.14 : 0.07)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置页：\(p.label)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 通用

    private var generalPane: some View {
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
                Toggle(isOn: $model.overlayOn) {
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
                Text("兜底机翻（本地 / 在线）与语言包设置已移到「模型」页。")
            }
        }
        .formStyle(.grouped)
    }

    /// 状态一行的小圆点：绿 = 正常，红 = 需要处理。
    private func statusDot(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ok ? Color.green : Color.red)
                .frame(width: 7, height: 7)
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: 字幕

    private var subtitlesPane: some View {
        Form {
            Section("预览") { previewCard }

            Section {
                Toggle("显示译文", isOn: $store.style.showTarget)
                Toggle("显示原文", isOn: $store.style.showSource)
            }

            Section("外观") {
                backgroundRows
                Text("字号、行距、字重、字体、文字颜色随屏幕与背景自动决定（不可调）。「模糊强度」仅毛玻璃可用；选无背景时文字自动加黑色描边。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("停留与切换") {
                Picker("消失时间", selection: $store.style.hold.mode) {
                    ForEach(HoldMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)

                if store.style.hold.mode == .fixed {
                    sliderRow("停留", valueText: String(format: "%.1f s", store.style.hold.seconds)) {
                        Slider(value: $store.style.hold.seconds,
                               in: SubtitleStyle.minHold...SubtitleStyle.maxHold, step: 0.5)
                    }
                }

                Picker("切换方式", selection: $store.style.transition.mode) {
                    ForEach(TransitionStyle.Mode.allCases, id: \.self) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)

                sliderRow("过渡时长",
                          valueText: String(format: "%.2f s", store.style.transition.clampedDuration),
                          disabled: store.style.transition.mode == .cut) {
                    Slider(value: $store.style.transition.duration,
                           in: TransitionStyle.minDuration...TransitionStyle.maxDuration, step: 0.02)
                }
                Text("交叉淡化：换句时新块原地淡入、老块原地淡出，只变透明度，块不移动。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("浮层位置与行为") {
                anchorGrid
                Toggle("自动字幕宽度", isOn: $store.style.position.autoWidth)
                    .accessibilityLabel("自动字幕宽度")
                sliderRow("最大宽度", valueText: String(format: "%.0f%%", store.style.position.maxWidthRatio * 100)) {
                    Slider(value: $store.style.position.maxWidthRatio, in: 0.3...1.0)
                }
                // 自动宽度时不看这个比例,把它置灰,避免"调了没反应"
                .disabled(store.style.position.autoWidth)
                .opacity(store.style.position.autoWidth ? 0.45 : 1)
                Toggle("鼠标穿透", isOn: $model.clickThrough)
                Toggle("始终置于最前", isOn: $model.alwaysOnTop)
                Toggle("覆盖菜单栏与 Dock", isOn: $store.style.position.includeSystemBars)
                settingsDisclosure("位置微调", expanded: $ui.offsetsExpanded,
                                   summary: String(format: "格内水平 %.0f%% · 垂直 %.0f%%",
                                                   store.style.position.offsetX * 100,
                                                   store.style.position.offsetY * 100)) {
                    offsetRow(title: "格内水平位置", value: $store.style.position.offsetX)
                    offsetRow(title: "格内垂直位置", value: $store.style.position.offsetY)
                }
                HStack {
                    Spacer(minLength: 8)
                    Button("预览浮层") { model.previewOverlay() }
                }
            }

            Section {
                settingsDisclosure("样式预设", expanded: $ui.presetsExpanded) {
                    presetRows
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 验证（2026-12-27 新增，视图在 VerifyPane.swift）

    private var verifyPane: some View {
        VerifyPaneView(model: model, proc: model.processVerification)
    }

    // MARK: 模型

    private var modelsPane: some View {
        let p = model.routingPolicy
        return Form {
            Section("运行模式") {
                Picker("运行模式", selection: $model.runMode) {
                    ForEach(RunMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.isRunning)
                Text(model.runMode.blurb)
                    .font(.callout).foregroundStyle(.secondary)

                // 按运行模式只显示生效的 Picker（2026-12-27 模型页改动：不生效的隐藏，不灰着占位）
                if model.runMode != .fallbackOnly {
                    Picker("Transformer 识别", selection: $model.asrTransformerModel) {
                        ForEach(ASRTransformerModel.allCases) { m in Text(m.label).tag(m) }
                    }
                    .disabled(model.isRunning)
                }
                if model.runMode != .transformer {
                    Picker("兜底识别", selection: $model.asrFallbackModel) {
                        ForEach(ASRFallbackModel.allCases) { m in Text(m.label).tag(m) }
                    }
                    .disabled(model.isRunning)
                    if model.asrFallbackModel == .system {
                        systemAssetRows
                    }
                }
                if model.runMode != .fallbackOnly {
                    Picker("Transformer 翻译", selection: $model.mtTransformerModel) {
                        ForEach(TranslateTransformerModel.allCases) { m in Text(m.label).tag(m) }
                    }
                    .disabled(model.isRunning)
                }

                if model.runMode == .autoFallback {
                    sliderRow("延迟阈值", valueText: "\(Int(model.fallbackThresholdMs)) ms", valueWidth: 64) {
                        Slider(value: $model.fallbackThresholdMs, in: 300...3000, step: 100)
                    }
                    .disabled(model.isRunning)
                    Text("连续 \(p.failStreak) 次超过阈值切到兜底；兜底后每 \(Int(p.trialIntervalSec)) 秒试切一次，连续 \(p.recoverStreak) 次正常切回。")
                        .font(.callout).foregroundStyle(.secondary)
                }

                // 原「当前识别 / 当前翻译」两行合并为一行：未启动显示配置，运行中显示实际后端
                LabeledContent("当前", value: model.routingStatusText)
                if model.isRunning {
                    Text("运行中不能改模型，先停止再切换。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            // 2026-12-27：从「通用页 › 高级」移来的两行（翻译方式 + 兜底机翻语言包状态）
            Section("兜底机翻（从通用页移来）") {
                Picker("翻译方式", selection: $model.translationMode) {
                    ForEach(TranslationMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                Text(model.translationMode.blurb)
                    .font(.callout).foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Text("兜底机翻语言包")
                    Spacer(minLength: 8)
                    Text("\(asrLocaleName(model.sourceLocale)) → \(mtLocaleName(model.targetLocale)) · \(model.translationMode == .local ? (models.mt == .ready ? "已就绪" : models.mt.label) : "在线接口")")
                        .foregroundStyle(.secondary)
                }
                if model.translationMode == .local {
                    languagePackRow
                }
                if let err = model.engine.lastError {
                    Text(err).font(.callout).foregroundStyle(.red)
                }
            }

            Section {
                localModelFilesRows
            } header: {
                HStack {
                    Text("模型文件")
                    Spacer()
                    Text("本机 · 只读")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// 整行作为点击区域,比系统 DisclosureGroup 的窄箭头更容易操作。
    private func settingsDisclosure<Content: View>(
        _ title: String,
        expanded: Binding<Bool>,
        summary: String = "",
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                    Spacer(minLength: 12)
                    if !summary.isEmpty {
                        Text(summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded.wrappedValue ? "已展开" : "已收起")
            .accessibilityHint("点按整行展开或收起")

            if expanded.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                    .padding(.leading, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            }
        }
    }

    /// 所有滑块共用同一组标签列、滑轨列和值列,展开后对齐且可比较。
    private func sliderRow<Control: View>(
        _ title: String,
        valueText: String,
        valueWidth: CGFloat = 48,
        disabled: Bool = false,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)
            control()
                .frame(maxWidth: .infinity)
            Text(valueText)
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: valueWidth, alignment: .trailing)
        }
        .frame(minHeight: 24)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: 模型页：系统语音资产 / 模型文件 / 兜底机翻语言包

    /// 系统语音资产（Apple SpeechTranscriber 的语音资产）：只在「兜底识别 = 系统 SpeechTranscriber」时出现。
    /// 下载/检测沿用现有 LocalModelManager（models.asr）+ OfflineModels 统计，不另写下载逻辑。
    @ViewBuilder
    private var systemAssetRows: some View {
        let token = OfflineModels.token(for: model.sourceLocale)
        let asrBytes = model.offlineSummary?.speechBytes(sourceToken: token) ?? 0

        modelRow(
            symbol: "waveform",
            title: "系统语音资产 · \(asrName(model.sourceLocale))",
            bytes: asrBytes,
            phase: models.asr,
            downloadLabel: "下载系统语音资产",
            download: {
                Task {
                    await models.downloadASR(source: model.sourceLocale)
                    model.refreshOfflineInfo()
                }
            })

        Toggle("自动安装系统语音资产", isOn: $model.autoInstallModels)
    }

    /// 「模型文件」区（本机 · 只读）：当前模式会用到的本地模型 + 合计 + 全部模型文件（折叠）+ 重新检查。
    /// 读的是 识别模型/ 与 翻译模型/ 两个目录（LocalModelFiles），不是 Apple 系统资产。
    @ViewBuilder
    private var localModelFilesRows: some View {
        let all = model.localModelFiles
        let relevant = LocalModelFiles.relevant(
            all,
            runMode: model.runMode,
            asrTransformer: model.asrTransformerModel,
            asrFallback: model.asrFallbackModel,
            mtTransformer: model.mtTransformerModel)

        if all.isEmpty {
            Text("正在扫描模型文件…")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if relevant.isEmpty {
            Text("当前模式不使用本地模型文件（识别用系统语音资产，翻译用下方兜底机翻语言包）。")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            ForEach(relevant) { f in localModelFileRow(f) }
            LabeledContent("当前模式合计",
                           value: OfflineAssetSummary.mbText(relevant.reduce(0) { $0 + $1.bytes }))
        }

        if !all.isEmpty {
            let total = all.reduce(0) { $0 + $1.bytes }
            settingsDisclosure("全部模型文件 · \(all.count) 项 · \(OfflineAssetSummary.mbText(total))",
                               expanded: $ui.installedPacksExpanded) {
                ForEach(all) { f in localModelFileRow(f) }
            }
        }

        HStack(spacing: 10) {
            Button("重新检查") {
                model.refreshLocalModelFiles()
                Task {
                    await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                    model.refreshOfflineInfo()
                    await model.checkOfflineModels()
                }
            }
            .disabled(models.asr.isBusy || models.mt.isBusy)
            Spacer()
        }
    }

    /// 只读的模型文件行：标题（模型名）／副标题「角色 · 体积」／右侧 ✓ 已就绪（绿）或 缺失（橙）。
    /// 没有下载按钮——模型文件是手工放进文件夹的，页面上只确认在不在、多大。
    @ViewBuilder
    private func localModelFileRow(_ f: LocalModelFile) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isMTModel(f) ? "character.bubble" : "waveform")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(f.name).font(.body)
                Text(f.exists ? "\(f.role) · \(OfflineAssetSummary.mbText(f.bytes))" : f.role)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if f.exists {
                Label("已就绪", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Text("缺失")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func isMTModel(_ f: LocalModelFile) -> Bool {
        if case .mtTransformer = f.kind { return true }
        return false
    }

    /// 兜底机翻语言包（Translation.framework 的端侧翻译语言包）——只在「通用 › 翻译方式 = 本地」时出现。
    @ViewBuilder
    private var languagePackRow: some View {
        let mtBytes = model.offlineSummary?.translationBytes ?? 0

        modelRow(
            symbol: "character.bubble",
            title: "翻译 · \(asrLocaleName(model.sourceLocale)) → \(mtLocaleName(model.targetLocale))",
            bytes: mtBytes,
            phase: models.mt,
            downloadLabel: "下载翻译语言包",
            download: {
                Task {
                    await models.downloadTranslation(
                        source: model.sourceLocale, target: model.targetLocale)
                    model.refreshOfflineInfo()
                }
            })

        if !models.note.isEmpty {
            Text(models.note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func modelRow(
        symbol: String,
        title: String,
        bytes: Int64,
        phase: LocalModelManager.Phase,
        downloadLabel: String,
        download: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body)
                HStack(spacing: 6) {
                    Text(phase.label)
                        .font(.callout)
                        .foregroundStyle(phaseColor(phase))
                    if bytes > 0 {
                        Text("· \(OfflineAssetSummary.mbText(bytes))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            switch phase {
            case .downloading:
                Text(models.waited > 0 ? "已等待 \(models.waited)s" : "准备中…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .checking:
                Text("…").font(.callout).foregroundStyle(.secondary)
            case .ready:
                Label("已就绪", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            case .missing:
                // 手动管理下的主入口:得一眼看得见。原先只给 .small 描边按钮,
                // 跟右侧「已就绪」的绿字比起来像是不可点。
                Button(action: download) {
                    Label("下载", systemImage: "arrow.down.circle.fill")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(downloadLabel)
            case .unavailable:
                // 系统不支持这个语言对/版本过低:给按钮也没用,原因已经写在状态里
                EmptyView()
            }
        }
    }

    private func phaseColor(_ p: LocalModelManager.Phase) -> Color {
        switch p {
        case .ready: return .secondary
        case .missing: return .orange
        case .downloading, .checking: return .secondary
        case .unavailable: return .red
        }
    }

    private func asrName(_ id: String) -> String {
        asrLocales.first { $0.id == id }?.name ?? id
    }

    private func mtName(_ id: String) -> String {
        mtLanguages.first { $0.id == id }?.name ?? id
    }

    // MARK: 预览

    /// 预览示例固定一句当前字幕（2026-12-27 起不再叠放上一句）。
    ///
    /// 文案按语言选择:目标语言为中文时用中文,否则用英文;
    /// 原文行跟随识别语言。这样「显示译文 / 显示原文」的组合
    /// 都能在这块预览里如实呈现,而不是永远显示同一段与语言无关的假文本。
    private var previewTarget: String {
        model.targetLocale.hasPrefix("zh") ? "这是第二句。" : "This is the second sentence."
    }
    private var previewSource: String {
        model.sourceLocale.hasPrefix("zh") ? "这是第二句。" : "This is the second sentence."
    }
    /// 自动时长的即时读数:让「自动」不是一个黑盒。
    private var autoHoldText: String {
        let s = store.style
        let live = s.showTarget ? model.displayTarget : model.displaySource
        let main = live.isEmpty ? previewTarget : live
        return String(format: "%.1f s(%d 字)", SubtitleStyle.autoHoldSeconds(chars: main.count), main.count)
    }

    private var previewAlignment: Alignment {
        let h: HorizontalAlignment
        switch store.style.position.anchor.alignX {
        case .leading: h = .leading
        case .trailing: h = .trailing
        default: h = .center
        }
        let v: VerticalAlignment
        switch store.style.position.anchor.verticalFraction {
        case 0: v = .top
        case 1: v = .bottom
        default: v = .center
        }
        return Alignment(horizontal: h, vertical: v)
    }

    /// 预览卡用的屏宽（自动字号口径：与浮层一致用屏宽，不对应设置窗口宽度）。
    private var previewScreenWidth: CGFloat {
        NSScreen.main?.frame.width ?? 1470
    }

    /// 预览卡的高度（两行：译文 + 原文，按自动字号估）。
    private var previewHeight: CGFloat {
        let fs = SubtitleStyle.autoFontSize(screenWidth: previewScreenWidth)
        let lineH = ceil(fs * 1.3)
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)
        let content = lineH * 2 + spacing + 3
        return max(170, content + CGFloat(store.style.background.paddingV) * 2 + 10)
    }

    private var previewCard: some View {
        GeometryReader { geo in
            let style = store.style
            let lines = style.lines(target: previewTarget, source: previewSource)
            let maxWidth = style.position.maxWidth(forAreaWidth: geo.size.width, minimum: 160)
            // 预览与真实浮层用同一套块测量（SubtitleMetrics.fixedBox）和同一个块视图（SubtitleBlockView）。
            let size = SubtitleMetrics.fixedBox(style: style, lines: lines, maxWidth: maxWidth,
                                                screenWidth: previewScreenWidth)
            let previewHeight = max(170, size.height)

            ZStack(alignment: previewAlignment) {
                previewLandscape
                    .frame(width: geo.size.width, height: previewHeight)
                    .clipped()

                SubtitleBlockView(spec: OverlayBlockSpec(lines: lines,
                                                          provisional: false,
                                                          backgroundOpacityMultiplier: 1,
                                                          style: style,
                                                          screenWidth: previewScreenWidth),
                                  size: size)
            }
                .frame(width: geo.size.width, height: previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.25)))
        }
        .frame(height: previewHeight)
    }

    /// 使用随 App 打包的风景照片,让毛玻璃与纯色字幕背景都能在真实画面上预览。
    @ViewBuilder
    private var previewLandscape: some View {
        let url = Bundle.main.resourceURL?.appendingPathComponent("preview-landscape.jpeg")
        if let url, let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        } else {
            // 照片素材补入构建包之前保留清晰可辨的占位底图。
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.12, blue: 0.17),
                         Color(red: 0.27, green: 0.30, blue: 0.37),
                         Color(red: 0.07, green: 0.08, blue: 0.11)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private var opacityRow: some View {
        // 只调底色。文字恒定不透明 —— 把字也一起淡下去,淡到一半就开始"看不清",
        // 而用户真正要的是"底色淡到不挡画面,字依然清楚"。
        sliderRow("背景不透明度", valueText: String(format: "%.0f%%", store.style.opacity * 100)) {
            Slider(value: $store.style.opacity, in: 0.2...1.0)
        }
    }

    /// 外观（2026-12-27 设置精简）：背景类型三选一 + 背景不透明度（非无背景）+ 模糊强度（仅毛玻璃）+ 圆角。
    /// 字号 / 行距 / 字重 / 字体 / 原文比例 / 各种颜色已删，由 `SubtitleStyle` 的自动值决定。
    private var backgroundRows: some View {
        Group {
            Picker("背景类型", selection: $store.style.background.kind) {
                ForEach(BackgroundKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if store.style.background.kind != .none {
                opacityRow
            }
            if store.style.background.kind == .blur {
                sliderRow("模糊强度", valueText: String(format: "%.0f%%", store.style.background.blurAmount * 100)) {
                    Slider(value: $store.style.background.blurAmount, in: 0...1)
                        .accessibilityLabel("模糊强度")
                }
            }
            sliderRow("圆角", valueText: "\(Int(store.style.background.cornerRadius))") {
                Slider(value: $store.style.background.cornerRadius, in: 0...28)
            }
        }
    }

    private var anchorGrid: some View {
        HStack(spacing: 12) {
            Text("锚点")
                .frame(width: 104, alignment: .leading)
            Spacer()
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 4), count: 3), spacing: 4) {
                ForEach(PositionStyle.Anchor.allCases, id: \.self) { a in
                    Button {
                        store.style.position.anchor = a
                    } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(store.style.position.anchor == a
                                  ? Color.accentColor
                                  : Color.secondary.opacity(0.18))
                            .frame(width: 30, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(a.label)
                }
            }
            .frame(width: 110)
        }
    }

    private var offsetRows: some View {
        Group {
            offsetRow(title: "格内水平位置", value: $store.style.position.offsetX)
            offsetRow(title: "格内垂直位置", value: $store.style.position.offsetY)
        }
    }

    /// 字幕中心在锚点格内的相对位置。
    ///
    /// 范围固定为 0–100%:0 贴格的左/下边界,50% 居中,100% 贴右/上边界。
    /// 不像旧的 ±45% 屏宽偏移 —— 那种偏移量足以把字幕带到相邻格,
    /// 于是「锚点选了下中、字幕却出现在左上」,锚点等于白设。
    private func offsetRow(title: String, value: Binding<Double>) -> some View {
        sliderRow(title, valueText: String(format: "%.0f%%", value.wrappedValue * 100)) {
            Slider(value: value, in: 0...1)
        }
    }

    private var presetRows: some View {
        Group {
            HStack {
                TextField("预设名称", text: $ui.presetName)
                    .textFieldStyle(.roundedBorder)
                Button("保存当前样式") {
                    let name = ui.presetName.isEmpty ? "预设 \(store.presets.count + 1)" : ui.presetName
                    store.addPreset(named: name)
                    ui.presetName = ""
                }
            }
            ForEach(store.presets) { p in
                HStack {
                    Text(p.name)
                    Spacer()
                    Button("应用") { store.apply(p) }
                        .buttonStyle(.borderless)
                    Button {
                        store.delete(p)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("恢复默认样式") { store.resetToDefault() }
                    .controlSize(.small)
                Spacer()
                Text("改动自动保存")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

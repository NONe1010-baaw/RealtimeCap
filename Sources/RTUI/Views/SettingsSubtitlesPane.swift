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
    // MARK: 字幕

    public var subtitlesPane: some View {
        Form {
            Section("预览") { previewCard }

            Section {
                Toggle("显示译文", isOn: $store.style.showTarget)
                Toggle("原文字幕", isOn: $store.style.showSource)
                Toggle("渐进式翻译", isOn: $model.settings.progressiveTranslationOn)
                Text("渐进式翻译：识别到半句就先出预览译文，定稿后再替换；关闭后只在整句定稿后翻译。原文字幕：字幕中同时显示识别原文，与译文各自独立显示。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("外观") {
                backgroundRows
                Text("字号、行距、字重、字体、文字颜色随屏幕与背景自动决定（不可调）。「模糊强度」仅毛玻璃可用；液态玻璃的「背景不透明度」调节玻璃底色浓度（0.2 完全清透 / 1.0 微烟色）；选无背景时文字自动加黑色描边。")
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
                Text("老句上移：换句时新句原地淡入，老句一帧移到新句上方保持清晰，读完所需时间后再淡出。")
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
                Toggle("鼠标穿透", isOn: $model.settings.clickThrough)
                Toggle("始终置于最前", isOn: $model.settings.alwaysOnTop)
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


    // MARK: 预览

    /// 预览示例固定一句当前字幕（2026-12-27 起不再叠放上一句）。
    ///
    /// 文案按语言选择:目标语言为中文时用中文,否则用英文;
    /// 原文行跟随识别语言。这样「显示译文 / 显示原文」的组合
    /// 都能在这块预览里如实呈现,而不是永远显示同一段与语言无关的假文本。
    public var previewTarget: String {
        model.targetLocale.hasPrefix("zh") ? "这是第二句。" : "This is the second sentence."
    }
    public var previewSource: String {
        model.sourceLocale.hasPrefix("zh") ? "这是第二句。" : "This is the second sentence."
    }
    /// 自动时长的即时读数:让「自动」不是一个黑盒。
    public var autoHoldText: String {
        let s = store.style
        let live = s.showTarget ? model.displayTarget : model.displaySource
        let main = live.isEmpty ? previewTarget : live
        return String(format: "%.1f s(%d 字)", SubtitleStyle.autoHoldSeconds(chars: main.count), main.count)
    }

    public var previewAlignment: Alignment {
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
    public var previewScreenWidth: CGFloat {
        NSScreen.main?.frame.width ?? 1470
    }

    /// 预览卡的高度（两行：译文 + 原文，按自动字号估）。
    public var previewHeight: CGFloat {
        let fs = SubtitleStyle.autoFontSize(screenWidth: previewScreenWidth)
        let lineH = ceil(fs * 1.3)
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)
        let content = lineH * 2 + spacing + 3
        return max(170, content + CGFloat(store.style.background.paddingV) * 2 + 10)
    }

    public var previewCard: some View {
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
    public var previewLandscape: some View {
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

    public var opacityRow: some View {
        // 只调底色。文字恒定不透明 —— 把字也一起淡下去,淡到一半就开始"看不清",
        // 而用户真正要的是"底色淡到不挡画面,字依然清楚"。
        sliderRow("背景不透明度", valueText: String(format: "%.0f%%", store.style.opacity * 100)) {
            Slider(value: $store.style.opacity, in: 0.2...1.0)
        }
    }

    /// 外观（2026-12-27 设置精简）：背景类型三选一 + 背景不透明度（非无背景）+ 模糊强度（仅毛玻璃）+ 圆角。
    /// 字号 / 行距 / 字重 / 字体 / 原文比例 / 各种颜色已删，由 `SubtitleStyle` 的自动值决定。
    public var backgroundRows: some View {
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

    public var anchorGrid: some View {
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

    public var offsetRows: some View {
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
    public func offsetRow(title: String, value: Binding<Double>) -> some View {
        sliderRow(title, valueText: String(format: "%.0f%%", value.wrappedValue * 100)) {
            Slider(value: value, in: 0...1)
        }
    }

    public var presetRows: some View {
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

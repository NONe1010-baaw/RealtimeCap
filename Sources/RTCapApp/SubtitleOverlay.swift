import AppKit
import QuartzCore
import SwiftUI

// MARK: - 字幕块
//
// 2026-12-27 第一版：字幕从「一块会随内容长高/变宽的窗口」改成「块组件 + 固定画布」。
// 2026-12-27 第三版（设置精简 + 按设计截图改回「原地交叉淡化」）：
//
//   · 每条字幕是一个独立的块：自己的文字（译文行 + 原文行）+ 自己的圆角背景框；
//   · 底层 NSPanel 是一块固定透明画布（覆盖字幕可用区域），窗口 frame 永不随内容变化，
//     也不做 NSAnimationContext / animator 的 frame 动画；
//   · 换句（transition.mode == fade，界面叫「交叉淡化」）：
//       新块按最终位置与大小直接出现、不透明度 0→1；
//       老块（切换前屏幕上那一整块的冻结快照）保持原位置原大小、不透明度 1→0；
//       两者同时进行、同一时长 transition.duration（默认 0.30s，ease-in-out），淡出结束后移除老块；
//       两块各自对齐到同一个字幕定位点（九宫格锚点），过渡时两块都不移动；
//   · 过渡还没结束又来新句：立即丢弃正在淡出的老块，用此刻的当前块作新老块重新开始（始终最多两块）；
//   · 同句内文字更新（变长 / 灰色译文变白 / 补全）直接原地换字，不做任何淡入淡出 / 位移 / 尺寸过渡；
//   · 清屏 / 停留到期：当前块与正在淡出的老块一起按 transition.duration 淡出；
//   · 直接切换（cut）：一帧换掉，没有任何淡入淡出、不保留老块；
//   · 首次显示 / 预览浮层：直接出现在最终位置，只做淡入；结束只淡出。
//
// 为什么几何一律瞬时：旧实现里 relayout 用 NSAnimationContext 动窗口 frame、
// SubtitleTextView 又挂 `.animation(..., value: lines)` 做 SwiftUI 布局动画，两层互相打架，
// 加上 GeometryReader 左上对齐 / 自动宽度动画期间按中间宽度重算换行，
// 表现为字幕上下跳、被框裁、飞出框、两行叠字。这里只让「不透明度」动，几何一律瞬时。

/// 一条字幕块的渲染规格（内容 + 冻结的样式快照）。
/// 老块用它冻结「切换前屏幕上正在显示的那一整块」；当前块每次 reconcile 用最新样式重建。
struct OverlayBlockSpec: Equatable {
    /// 只含 target / source 两行（previous 不再渲染，恒为空）。
    var lines: SubtitleStyle.Lines
    /// 译文是否还是投机结果（灰色）。
    var provisional: Bool
    /// 积压时只降低底色透明度用的系数（= 旧 backlogAlpha）。
    var backgroundOpacityMultiplier: Double
    /// 样式快照。老块冻结在切换那一刻，不随后续设置/新句变化。
    var style: SubtitleStyle
    /// 自动字号用的屏宽（pt）：浮层 = 当前画布宽；设置页预览卡 = 主屏宽。
    /// 老块冻结在切换那一刻的值（换屏后老块仍按切换时的字号，新块按新屏宽）。
    var screenWidth: CGFloat = 1470

    var isEmpty: Bool { lines.target.isEmpty && lines.source.isEmpty }
}

/// 浮层舞台状态：当前块 + 正在淡出的老块（切换前那一整块的冻结快照），以及各自的不透明度。只在主线程改。
@MainActor
final class OverlayStageModel: ObservableObject {
    @Published var current: OverlayBlockSpec?
    @Published var currentAlpha: Double = 1
    /// 老块（切换前屏幕上那一整块的冻结快照）：原地保持原位置原大小，不透明度 1→0 淡出，结束后移除。
    @Published var outgoing: OverlayBlockSpec?
    @Published var outgoingAlpha: Double = 0
    /// 老块阶段（只给探针日志看）：none / fade
    @Published var outgoingPhase: String = "none"
}

/// 单个字幕块：自己的文字（译文行 + 原文行）+ 自己的圆角背景框。
///
/// 纯渲染：给定「内容 + 样式 + 块尺寸」就画出这一块，不读模型、不做动画。
/// 浮层与设置页预览共用它，预览和真实字幕才不会长得不一样。
/// 入参是 `SubtitleStyle.Lines`（已收口「显示译文 / 显示原文」开关），渲染层不认开关。
struct SubtitleBlockView: View {
    let spec: OverlayBlockSpec
    /// 块的外框尺寸（已含内边距；SubtitleMetrics.fixedBox 算出来的整数尺寸）。
    let size: CGSize

    private var style: SubtitleStyle { spec.style }
    private var lines: SubtitleStyle.Lines { spec.lines }

    /// 自动字号（屏宽 / 56，夹 20–36）；行距 0.15×字号；字重 Medium（见 SubtitleStyle 自动值）。
    private var fontSize: CGFloat { SubtitleStyle.autoFontSize(screenWidth: spec.screenWidth) }
    private var lineSpacing: CGFloat { SubtitleStyle.autoLineSpacing(fontSize: fontSize) }
    /// 无背景 → 文字加黑描边；毛玻璃 / 液态玻璃不加。
    private var isBorderless: Bool { style.background.kind == .none }
    private var strokeWidth: CGFloat { SubtitleStyle.autoStrokeWidth(fontSize: fontSize) }

    /// 多行时让画面多透出来一些，文字本身仍保持清晰。
    private var backgroundAlphaForLineCount: Double {
        let count = SubtitleMetrics.visibleLineCount(
            style: style, lines: lines, maxWidth: size.width, screenWidth: spec.screenWidth)
        // 双语通常已有 2 行；超出后逐行降低底色 alpha。长段落最多降到原底色 alpha 的 35%，文字仍清晰。
        return max(0.35, 1 - Double(max(0, count - 3)) * 0.12)
    }

    private var textAlignment: TextAlignment {
        switch style.position.anchor.alignX {
        case .leading: return .leading
        case .trailing: return .trailing
        default: return .center
        }
    }

    private var backgroundOpacity: Double {
        style.opacity * backgroundAlphaForLineCount * spec.backgroundOpacityMultiplier
    }

    /// 无背景时的黑色描边：SwiftUI `Text` 没有真 stroke → 8 个方向、radius 0 的黑色 shadow 叠出来
    /// （宽 = max(1.2, 字号 × 0.06)，26 号 → 1.56pt）。描边不改变排版尺寸，行高不变。
    @ViewBuilder
    private func outlined(_ text: Text) -> some View {
        if isBorderless {
            let w = strokeWidth
            text
                .shadow(color: .black, radius: 0, x: w, y: 0)
                .shadow(color: .black, radius: 0, x: -w, y: 0)
                .shadow(color: .black, radius: 0, x: 0, y: w)
                .shadow(color: .black, radius: 0, x: 0, y: -w)
                .shadow(color: .black, radius: 0, x: w * 0.7, y: w * 0.7)
                .shadow(color: .black, radius: 0, x: -w * 0.7, y: w * 0.7)
                .shadow(color: .black, radius: 0, x: w * 0.7, y: -w * 0.7)
                .shadow(color: .black, radius: 0, x: -w * 0.7, y: -w * 0.7)
        } else {
            text
        }
    }

    var body: some View {
        VStack(alignment: style.position.anchor.alignX, spacing: 3) {
            if !lines.target.isEmpty {
                outlined(Text(lines.target))
                    .font(style.font(size: fontSize, relative: 1.0))
                    .foregroundColor((spec.provisional ? SubtitleStyle.autoSourceColor
                                                        : SubtitleStyle.autoTargetColor).color)
                    .lineSpacing(lineSpacing)
                    .lineLimit(nil)
                    .truncationMode(.tail)
            }
            if !lines.source.isEmpty {
                outlined(Text(lines.source))
                    .font(style.font(size: fontSize, relative: 1.0))
                    .foregroundColor(SubtitleStyle.autoSourceColor.color)
                    .lineSpacing(lineSpacing)
                    .lineLimit(nil)
                    .truncationMode(.tail)
            }
        }
        .multilineTextAlignment(textAlignment)
        // 文字容器撑满块宽：否则 VStack 只有内容宽，长句会被裁成半截。
        .frame(maxWidth: .infinity)
        .padding(.horizontal, style.background.paddingH)
        .padding(.vertical, style.background.paddingV)
        // 固定块框：高度写死（测量值），内容贴底。短句时留白落在文字上方，不会把文字推向中间。
        .frame(width: size.width, height: size.height, alignment: .bottom)
        // 背景只作用在底色上：文字始终保持清晰。
        .background(background.opacity(backgroundOpacity))
        // 裁到圆角：每块内容裁剪在自己的圆角框内，不能画到框外。
        .clipShape(RoundedRectangle(cornerRadius: style.background.cornerRadius, style: .continuous))
    }

    private func materialFor(_ level: MaterialLevel) -> Material {
        switch level {
        case .ultraThin: return .ultraThinMaterial
        case .thin:      return .thinMaterial
        case .regular:   return .regularMaterial
        case .thick:     return .thickMaterial
        }
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: style.background.cornerRadius, style: .continuous)
        switch style.background.kind {
        case .blur:
            shape
                .fill(materialFor(style.background.effectiveMaterial))
                .overlay(shape.fill(Color.black
                    .opacity(style.background.effectiveOverlayAlpha / max(RGBA.black.a, 0.001))))
        case .liquidGlass:
            // 系统 Liquid Glass（macOS 26+）：只调系统材质，不写任何自绘高光 / 渐变。
            shape
                .fill(Color.clear)
                .glassEffect(.regular.tint(Color.black.opacity(0.55 * backgroundOpacity)), in: shape)
        case .none:
            Color.clear
        }
    }
}

/// 浮层舞台：固定画布上最多两块 —— 当前块 + 正在淡出的老块，各自对齐到同一个字幕定位点（九宫格锚点）。
/// 几何每帧现算（纯函数），过渡只改 `.opacity()`，没有任何滑动/尺寸动画（两块都不移动）。
struct SubtitleStageView: View {
    @ObservedObject var stage: OverlayStageModel

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.clear
                let curFrame = stage.current.flatMap { frame($0, canvas: geo.size) }
                if let old = stage.outgoing, !old.isEmpty, stage.outgoingAlpha > 0.001,
                   let of = frame(old, canvas: geo.size) {
                    block(old, rect: of, canvasHeight: geo.size.height, alpha: stage.outgoingAlpha)
                }
                if let cur = stage.current, !cur.isEmpty, let cf = curFrame {
                    block(cur, rect: cf, canvasHeight: geo.size.height, alpha: stage.currentAlpha)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }

    /// 块在其字幕定位点（九宫格锚点）上的矩形（AppKit 坐标，画布内）——当前块与老块用同一套算法，
    /// 各自按自身内容排版，所以换句过渡时两块都不移动。
    private func frame(_ spec: OverlayBlockSpec, canvas: CGSize) -> CGRect? {
        let area = CGRect(origin: .zero, size: canvas)
        let maxWidth = spec.style.position.maxWidth(forAreaWidth: canvas.width)
        let size = SubtitleMetrics.fixedBox(style: spec.style, lines: spec.lines,
                                            maxWidth: maxWidth, screenWidth: spec.screenWidth)
        return SubtitleMetrics.blockFrame(style: spec.style, size: size, in: area)
    }

    @ViewBuilder
    private func block(_ spec: OverlayBlockSpec, rect r: CGRect, canvasHeight: CGFloat, alpha: Double) -> some View {
        // AppKit 坐标（原点左下）→ SwiftUI（原点左上）：y 翻一下。
        SubtitleBlockView(spec: spec, size: r.size)
            .offset(x: r.minX, y: canvasHeight - r.maxY)
            .opacity(alpha)
    }
}

// MARK: - 尺寸测量

/// 为什么要自己量:块尺寸必须由外层算出来（SwiftUI 的 fittingSize 拿不到「在给定宽度下换行后的高度」）。
/// 浮层、设置页预览、验收探针都用同一套测量，避免三处口径不一致。
enum SubtitleMetrics {

    /// 字幕字体（2026-12-27 自动：系统字体 + Medium；字号 = 屏宽 / 56，夹 20–36）。
    /// 旧字段 `font.family / font.weight / size.fontSize / size.lineSpacing` 不再参与渲染。
    static func nsFont(_ style: SubtitleStyle, relative: Double, screenWidth: CGFloat = 1470) -> NSFont {
        let pt = SubtitleStyle.autoFontSize(screenWidth: screenWidth) * relative
        return NSFont.systemFont(ofSize: pt, weight: nsWeight(SubtitleStyle.autoWeightInt))
    }

    static func nsWeight(_ v: Int) -> NSFont.Weight {
        switch v {
        case 1: return .ultraLight
        case 2: return .thin
        case 3: return .light
        case 4: return .regular
        case 5: return .medium
        case 6: return .semibold
        case 7: return .bold
        case 8: return .heavy
        default: return .black
        }
    }

    private struct Block {
        var width: CGFloat
        var height: CGFloat
        var lineCount: Int
    }

    private static func measure(
        _ text: String,
        font: NSFont,
        maxWidth: CGFloat,
        lineSpacing: CGFloat,
        maxLines: Int
    ) -> Block {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = lineSpacing
        p.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: p]
        let storage = NSTextStorage(attributedString: NSAttributedString(string: text, attributes: attrs))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: maxWidth, height: 10_000_000))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)

        var rows = 0
        var width: CGFloat = 0
        let glyphs = layout.glyphRange(for: container)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, _ in
            rows += 1
            width = max(width, usedRect.width)
        }
        let lineH = ceil(font.ascender - font.descender + font.leading)
        let measuredRows = max(1, rows)
        let displayedRows = maxLines > 0 ? min(measuredRows, maxLines) : measuredRows
        let h = lineH * CGFloat(displayedRows)
            + lineSpacing * CGFloat(max(0, displayedRows - 1))
        return Block(width: min(max(ceil(width) + 1, 1), maxWidth),
                     height: max(h + 2, lineH), lineCount: measuredRows)
    }

    /// 块尺寸（已含内边距）。
    ///
    /// 要量两遍：第一遍在「最大宽度」下折行得到宽度；真正渲染时文字可用宽度是
    /// 「块宽 - 左右内边距」，比第一遍窄，边界情况会多折一行 —— 只量一遍第二行/第三行会被裁掉。
    /// 自动宽度按当前字幕所需宽度收缩；手动宽度铺满 maxWidth。
    static func fixedBox(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                         maxWidth: CGFloat, screenWidth: CGFloat = 1470) -> CGSize {
        let width = style.position.autoWidth
            ? min(size(style: style, lines: lines, maxWidth: maxWidth, screenWidth: screenWidth).width, maxWidth)
            : maxWidth
        let height = contentHeight(style: style, lines: lines, maxWidth: width, screenWidth: screenWidth)
            + CGFloat(style.background.paddingV) * 2
        return CGSize(width: ceil(width), height: ceil(height) + 2)
    }

    /// 旧「固定行数槽位」高度（2026-12-27 起字幕固定动态行数，仅保留接口，旧调用不报错）。
    static func fixedContentHeight(style: SubtitleStyle, screenWidth: CGFloat = 1470) -> CGFloat {
        let lineH = lineHeight(style: style, screenWidth: screenWidth)
        var lines = style.size.maxLines
        if style.showTarget && style.showSource { lines += 1 }
        let gaps = CGFloat(max(0, lines - 1)) * 3
        return CGFloat(lines) * lineH + gaps
    }

    /// 单行行高(含行距)。
    static func lineHeight(style: SubtitleStyle, screenWidth: CGFloat = 1470) -> CGFloat {
        let font = nsFont(style, relative: 1.0, screenWidth: screenWidth)
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        return ceil(font.ascender - font.descender + font.leading)
            + SubtitleStyle.autoLineSpacing(fontSize: fs)
    }

    /// 字幕块内容高度：固定动态行数（`size.dynamicLines` 旧字段忽略）。
    static func contentHeight(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                              maxWidth: CGFloat, screenWidth: CGFloat = 1470) -> CGFloat {
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        let textWidth = max(80, maxWidth - CGFloat(style.background.paddingH * 2))
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)
        var height: CGFloat = 0
        var blocks = 0

        func add(_ text: String) {
            guard !text.isEmpty else { return }
            let font = nsFont(style, relative: 1.0, screenWidth: screenWidth)
            let block = measure(text, font: font, maxWidth: textWidth,
                                lineSpacing: spacing, maxLines: 0)
            if blocks > 0 { height += 3 }
            height += block.height
            blocks += 1
        }

        add(lines.target)
        add(lines.source)
        return blocks == 0 ? lineHeight(style: style, screenWidth: screenWidth) : height
    }

    /// 当前实际会显示的行数（固定动态：不再受 `dynamicLines/maxLines` 旧设置限制）。
    static func visibleLineCount(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                                 maxWidth: CGFloat, screenWidth: CGFloat = 1470) -> Int {
        let padH = CGFloat(style.background.paddingH)
        let textWidth = max(80, maxWidth - padH * 2)
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)
        var count = 0

        func add(_ text: String) {
            guard !text.isEmpty else { return }
            let font = nsFont(style, relative: 1.0, screenWidth: screenWidth)
            let block = measure(text, font: font, maxWidth: textWidth,
                                lineSpacing: spacing, maxLines: 0)
            count += block.lineCount
        }

        add(lines.target)
        add(lines.source)
        return count
    }

    static func size(style: SubtitleStyle, lines: SubtitleStyle.Lines, maxWidth: CGFloat,
                     screenWidth: CGFloat = 1470) -> CGSize {
        let first = measureOnce(style: style, lines: lines, maxWidth: maxWidth, screenWidth: screenWidth)
        let second = measureOnce(style: style, lines: lines,
                                 maxWidth: first.width, screenWidth: screenWidth)
        // +2:给两种排版引擎的舍入差留一点余量,避免刚好卡在折行边界上
        return CGSize(width: max(first.width, second.width) + 2,
                      height: max(first.height, second.height) + 2)
    }

    private static func measureOnce(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                                    maxWidth: CGFloat, screenWidth: CGFloat = 1470) -> CGSize {
        let padH = CGFloat(style.background.paddingH)
        let padV = CGFloat(style.background.paddingV)
        let gap: CGFloat = 3
        let cap = max(80, maxWidth - padH * 2)
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)

        var width: CGFloat = 0
        var height: CGFloat = 0

        if !lines.target.isEmpty {
            let b = measure(lines.target,
                            font: nsFont(style, relative: 1.0, screenWidth: screenWidth),
                            maxWidth: cap,
                            lineSpacing: spacing,
                            maxLines: 0)
            width = max(width, b.width)
            height += b.height
        }
        if !lines.source.isEmpty {
            let b = measure(lines.source,
                            font: nsFont(style, relative: 1.0, screenWidth: screenWidth),
                            maxWidth: cap,
                            lineSpacing: spacing,
                            maxLines: 0)
            width = max(width, b.width)
            height += b.height
            if !lines.target.isEmpty { height += gap }
        }
        if width == 0 { width = 200; height = 40 }

        // +3:SwiftUI 与 TextKit 的行高算法差在一两个点上,留一点余量避免裁字。
        return CGSize(width: min(width + padH * 2, maxWidth), height: height + padV * 2 + 3)
    }

    // MARK: 块定位（九宫格锚点）

    /// 块在「字幕可用区域」里的矩形（AppKit 坐标，原点左下）。
    ///
    /// 2026-12-27 起块的定位点是「锚点边」上的那一点：九宫格 + offset 算出的 (tx, ty)
    /// 是锚点边所在的位置 —— 底排 → 块底边、顶排 → 块顶边、中排 → 块中线；左列/右列/中列同理。
    /// 所以同句内文字变长把块撑大时锚点边不动（底部定位时底边不动，向上长），
    /// 换句交叉淡化时新旧两块各自对齐到同一个 (tx, ty)。
    static func blockFrame(style: SubtitleStyle, size: CGSize, in area: CGRect) -> CGRect {
        let pos = style.position
        let cell = pos.cell(in: area)
        let margin = PositionStyle.edgeMargin
        let w = min(size.width, max(1, area.width - margin * 2))
        let h = min(size.height, max(1, area.height - margin * 2))
        let tx = cell.minX + CGFloat(pos.offsetX) * cell.width
        let ty = cell.minY + CGFloat(pos.offsetY) * cell.height

        var x: CGFloat
        switch pos.anchor {
        case .topLeft, .midLeft, .bottomLeft:
            // 左列：块的左边贴在 tx
            x = min(max(tx, area.minX + margin), max(area.minX + margin, area.maxX - margin - w))
        case .topRight, .midRight, .bottomRight:
            // 右列：块的右边贴在 tx
            let hi = area.maxX - margin
            let lo = min(hi, area.minX + margin + w)
            x = min(max(tx, lo), hi) - w
        default:
            // 中列：块的水平中线在 tx
            let lo = area.minX + margin + w / 2
            let hi = max(lo, area.maxX - margin - w / 2)
            x = min(max(tx, lo), hi) - w / 2
        }

        var y: CGFloat
        switch pos.anchor {
        case .bottomLeft, .bottomCenter, .bottomRight:
            // 底排：块的底边贴在 ty（向上长）
            y = min(max(ty, area.minY + margin), max(area.minY + margin, area.maxY - margin - h))
        case .topLeft, .topCenter, .topRight:
            // 顶排：块的顶边贴在 ty（向下长）
            let hi = area.maxY - margin
            let lo = min(hi, area.minY + margin + h)
            y = min(max(ty, lo), hi) - h
        default:
            // 中排：块的垂直中线在 ty
            let lo = area.minY + margin + h / 2
            let hi = max(lo, area.maxY - margin - h / 2)
            y = min(max(ty, lo), hi) - h / 2
        }

        return CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
    }

    /// 老句（上移的那一块）与当前块顶边的固定间距（pt）。
    static let oldBlockGap: CGFloat = 8

    /// 老句上移后的矩形（与 blockFrame 同一个 area 坐标系）：
    /// 底边贴住当前块顶边 + gap（默认 8pt），水平沿用同一锚点对齐（与 blockFrame 同一套列规则）。
    /// 顶到可用区域上边放不下 → 返回 nil（调用方据此不保留老句 / 提前移除）。
    static func oldBlockFrame(oldStyle: SubtitleStyle, oldSize: CGSize, currentFrame: CGRect,
                              in area: CGRect, gap: CGFloat = oldBlockGap) -> CGRect? {
        let margin = PositionStyle.edgeMargin
        let base = blockFrame(style: oldStyle, size: oldSize, in: area)
        let y = currentFrame.maxY + gap
        guard y + base.height <= area.maxY - margin + 0.5 else { return nil }
        return CGRect(x: base.minX, y: y.rounded(), width: base.width, height: base.height)
    }

    // MARK: 验收探针用的文字几何

    /// 块内文字（所有文本行）在「块坐标（原点左上）」里的包围盒，以及行与行是否重叠。
    ///
    /// 口径与块视图一致：内容贴底（底部 paddingV），target / source 两块间距 3，
    /// 块内按 lineSpacing 折行。只给验收探针用（RTCAP_ANIMPROBE 逐帧日志），不参与渲染。
    static func textLayout(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                           blockSize: CGSize, screenWidth: CGFloat = 1470) -> (box: CGRect, overlap: Bool, count: Int) {
        let padH = CGFloat(style.background.paddingH)
        let padV = CGFloat(style.background.paddingV)
        let textWidth = max(80, blockSize.width - padH * 2)
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        let spacing = SubtitleStyle.autoLineSpacing(fontSize: fs)

        struct Group { var rows: [(y: CGFloat, h: CGFloat)] = []; var height: CGFloat = 0 }
        var groups: [Group] = []

        func group(_ text: String) -> Group? {
            guard !text.isEmpty else { return nil }
            let font = nsFont(style, relative: 1.0, screenWidth: screenWidth)
            let lineH = ceil(font.ascender - font.descender + font.leading)
            let b = measure(text, font: font, maxWidth: textWidth, lineSpacing: spacing, maxLines: 0)
            let shown = max(1, b.lineCount)
            var g = Group()
            g.height = b.height
            for i in 0..<shown { g.rows.append((CGFloat(i) * (lineH + spacing), lineH)) }
            return g
        }

        if let g = group(lines.target) { groups.append(g) }
        if let g = group(lines.source) { groups.append(g) }
        guard !groups.isEmpty else { return (.zero, false, 0) }

        let gap: CGFloat = 3
        let contentH = groups.reduce(0) { $0 + $1.height } + gap * CGFloat(max(0, groups.count - 1))
        var y = max(padV, blockSize.height - padV - contentH)
        var boxes: [CGRect] = []
        for (gi, g) in groups.enumerated() {
            for r in g.rows {
                boxes.append(CGRect(x: padH, y: y + r.y, width: textWidth, height: r.h))
            }
            y += g.height + (gi < groups.count - 1 ? gap : 0)
        }

        var box = boxes[0]
        for r in boxes.dropFirst() { box = box.union(r) }
        // 行重叠：按 y 排序，后一行顶 < 前一行底 - 0.5 即重叠
        let sorted = boxes.sorted { $0.minY < $1.minY }
        var overlap = false
        for i in 1..<sorted.count where sorted[i].minY < sorted[i - 1].maxY - 0.5 {
            overlap = true
        }
        return (box, overlap, boxes.count)
    }
}

// MARK: - 宿主视图

/// 只有「鼠标穿透」关闭时才会收到事件；此时按住字幕块即可把它拖到任意位置。
///
/// 画布是整块固定窗口，不能再靠 `performDrag` 拖窗口（窗口不动），所以改成自己跟鼠标位移。
final class OverlayHostingView: NSHostingView<AnyView> {
    /// 传屏幕坐标（AppKit，原点左下）。返回 true 表示这次按下落在字幕块上、开始拖动。
    var onDragBegan: ((NSPoint) -> Bool)?
    /// 屏幕坐标位移（相对按下时）。
    var onDragMoved: ((CGSize) -> Void)?
    var onDragEnded: (() -> Void)?

    private var dragOrigin: NSPoint?

    override func mouseDown(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        guard onDragBegan?(p) == true else { return }
        dragOrigin = p
    }

    override func mouseDragged(with event: NSEvent) {
        guard let o = dragOrigin else { return }
        let p = NSEvent.mouseLocation
        onDragMoved?(CGSize(width: p.x - o.x, height: p.y - o.y))
    }

    override func mouseUp(with event: NSEvent) {
        if dragOrigin != nil {
            dragOrigin = nil
            onDragEnded?()
        }
    }
}

// MARK: - 浮层内容快照 / 渲染端口（阶段 2：去反向依赖）

/// 浮层要显示的全部内容（文本 / 临时态 / 积压透明度）。
/// 样式由 `applyStyle(_:)` 单独下发；浮层只吃这份只读值，不再持有/读取主模型。
struct OverlayContent: Equatable {
    var target: String = ""
    var source: String = ""
    var targetIsProvisional: Bool = false
    var backlogAlpha: Double = 1
}

/// 浮层渲染端口：只吃快照，不认识主模型（阶段 2 先定义在本文件，阶段 4 迁到 RTModel/Ports.swift）。
@MainActor
protocol OverlayRendering: AnyObject {
    var isVisible: Bool { get }
    func show()
    func hide()
    func setSettingsVisible(_ visible: Bool)
    func apply(_ content: OverlayContent)          // 文本 / 临时态 / 积压透明度
    func applyStyle(_ style: SubtitleStyle)        // 样式变化
    func beginReplaceBlock(shownFor: Double)       // 换块动画开始
    var onPositionEdited: ((Double, Double) -> Void)? { get set }    // 拖拽写回坐标（格内 0…1）
    var onPositionEditEnded: (() -> Void)? { get set }               // 拖拽结束 → 立即落盘
}

// MARK: - 浮层控制器

/// 字幕浮层是独立于主窗口的覆盖层,不是「窗口」意义上的第三个页面。
/// 关键约束:绝不抢焦点,否则会打断全屏播放和用户输入。
@MainActor
final class SubtitleOverlayController: NSObject, OverlayRendering {

    private var panel: NSPanel?
    private var host: OverlayHostingView?

    /// 最近一次由宿主推来的内容快照（阶段 2：浮层只吃快照，不再反向持有/读取主模型）。
    private var content = OverlayContent()
    /// 最近一次由宿主推来的样式快照（样式改了由宿主调 `applyStyle(_:)`）。
    private var style: SubtitleStyle = .default
    /// 拖拽写回偏移量（格内 0…1）：宿主注入「写 styleStore」的实现（旧实现里浮层直接改样式存储）。
    var onPositionEdited: ((Double, Double) -> Void)?
    /// 拖拽结束（鼠标松开）：宿主立即落盘（等价旧实现里的 `styleStore.flush()`）。
    var onPositionEditEnded: (() -> Void)?

    /// 舞台状态（块 + 不透明度）。SwiftUI 只观察它。
    let stage = OverlayStageModel()

    /// 字幕画布：一块固定透明窗口，覆盖字幕可用区域（屏幕坐标，AppKit）。
    /// 只在创建 / 切屏 / 修改定位设置时一次性定位；内容变化时窗口 frame 永远不动。
    private var canvasFrame: NSRect = .zero
    private var canvasScreenID: UInt32?

    /// 换句：宿主 pushCurrentUp 开头经 `beginReplaceBlock(shownFor:)` 置位；下一次 reconcile 时把「此刻的当前块」冻结成老块快照，
    /// 与即将出现的新句同时做原地交叉淡化（新块 0→1，老块 1→0）。
    private var awaitingReplacement = false
    /// 这一句「已完整显示多久」（秒）—— 宿主在 `beginReplaceBlock(shownFor:)` 里给（交叉淡化只用它记日志）。
    private var pendingShownFor: Double = 0

    // 计时（60Hz 推进；只动不透明度，几何一律瞬时，不做任何位移/尺寸动画）
    // 当前块淡入
    private var curFadeStart: Date?
    private var curFadeDur: Double = 0.3
    private var curFadeFrom: Double = 1
    // 老块淡出（与当前块淡入同时进行、同一时长 transition.duration）
    private var oldFadeStart: Date?
    private var oldFadeDur: Double = 0.3
    private var oldFadeFrom: Double = 1
    // 清屏：当前块 + 正在淡出的老块一起淡出
    private var clearStart: Date?
    private var clearDur: Double = 0.3
    private var clearFromCur: Double = 1
    private var clearFromOld: Double = 1

    private var animTimer: Timer?

    private var pendingReconcile = false
    /// 验收探针帧号（RTCAP_ANIMPROBE）
    private var tickSeq = 0

    /// 用户拖动：记住按下那一刻的偏移与格尺寸，位移换算成格内相对位置。
    private var dragBase: (ox: Double, oy: Double, cell: CGRect)?
    /// 拖动进行中（按下到松开）。拖动期间鼠标命中判定恒为「在块上」，不因手滑出块而穿透。
    private var dragActive = false

    /// 鼠标命中轮询（clickThrough=false 时要拖字幕；但画布是一整扇透明大窗口，只有鼠标落在
    /// 可见字幕块上才接收事件，其余透明区一律穿透给下面的 app）。30Hz，只在可见且穿透关闭时存在。
    private var hitTimer: Timer?

    var isVisible: Bool { panel?.isVisible ?? false }

    /// 验收探针用：字幕窗口号（`screencapture -l <窗口号>` 用）。
    var windowNumber: Int { panel?.windowNumber ?? 0 }

    /// 验收探针用（RTCAP_MOUSEPROBE）
    var ignoresMouseEventsForProbe: Bool { panel?.ignoresMouseEvents ?? false }
    var canvasRectForProbe: CGRect { canvasFrame }
    var currentBlockRectForProbe: CGRect? { stage.current.map { blockRectInScreen($0) } }

    /// 采样快照,只给验收探针用（长句探针 / 调试）。
    /// frame 现在是「当前字幕块在屏幕坐标里的矩形」（画布固定后窗口 frame 不再代表内容）。
    var debugSnapshot: (frame: CGRect, curChars: Int, prevChars: Int)? {
        guard let _ = panel else { return nil }
        let cur = stage.current
        let chars = (cur?.lines.target.count ?? 0) + (cur?.lines.source.count ?? 0)
        let oldChars = (stage.outgoing.map { $0.lines.target.count + $0.lines.source.count }) ?? 0
        let frame = cur.map { blockRectInScreen($0) } ?? canvasFrame
        return (frame, chars, oldChars)
    }

    /// 鼠标穿透。默认开:看剧时字幕不能挡住播放器的进度条和按钮。
    /// 关掉时（要拖字幕）不再整块画布吃事件：30Hz 轮询鼠标位置，只有落在字幕块上才接收事件。
    var clickThrough = true {
        didSet {
            if clickThrough {
                stopHitTimer()
                panel?.ignoresMouseEvents = true
            } else {
                syncHitTimer()
            }
        }
    }

    /// 强制置顶。全屏播放器(尤其浏览器)的窗口层级更高,需要抬高才能压住。
    var alwaysOnTop = true {
        didSet { applyLevel() }
    }

    /// 用户在设置标签里调样式时,浮层必须让位,避免盖住同一窗口里的预览。
    private var loweredForSettings = false
    private var settingsVisible = false

    private var desiredLevel: NSWindow.Level { alwaysOnTop ? .screenSaver : .floating }

    private func applyLevel() {
        panel?.level = loweredForSettings ? .normal : desiredLevel
    }

    private var mainWindow: NSWindow? {
        NSApp.windows.first { $0.title == "实时翻译" && $0 !== panel }
    }

    private func watchMainWindow() {
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(mainWindowBecameKey(_:)),
                      name: NSWindow.didBecomeKeyNotification, object: nil)
        c.addObserver(self, selector: #selector(mainWindowResignedKey(_:)),
                      name: NSWindow.didResignKeyNotification, object: nil)
        c.addObserver(self, selector: #selector(screensChanged),
                      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func mainWindowBecameKey(_ n: Notification) {
        guard let w = n.object as? NSWindow, w === mainWindow, settingsVisible else { return }
        lowerBelowSettings()
    }

    @objc private func mainWindowResignedKey(_ n: Notification) {
        guard let w = n.object as? NSWindow, w === mainWindow, settingsVisible else { return }
        restoreLevel()
    }

    @objc private func screensChanged() {
        guard isVisible else { return }
        updateCanvas(force: true)
        scheduleReconcile()
    }

    /// 与窗口内页面选择同步;设置页面可见时把浮层压在主窗口下方。
    func setSettingsVisible(_ visible: Bool) {
        settingsVisible = visible
        if visible { lowerBelowSettings() } else { restoreLevel() }
    }

    private func lowerBelowSettings() {
        guard let panel, let w = mainWindow, panel.isVisible else { return }
        guard !loweredForSettings else { return }
        loweredForSettings = true
        applyLevel()
        panel.order(.below, relativeTo: w.windowNumber)
    }

    private func restoreLevel() {
        guard loweredForSettings else { return }
        loweredForSettings = false
        applyLevel()
        panel?.orderFrontRegardless()
    }

    // MARK: 生命周期

    override init() {
        super.init()
        watchMainWindow()
    }

    func show() {
        let panel = ensurePanel()
        if host == nil { buildHost() }
        applyLevel()
        updateCanvas(force: true)
        panel.orderFrontRegardless()
        // 从设置页点「预览」时,字幕浮层仍需给当前窗口让位。
        if settingsVisible { lowerBelowSettings() }
        syncHitTimer()
        scheduleReconcile()
    }

    func hide() {
        stopHitTimer()
        panel?.orderOut(nil)
        panel?.ignoresMouseEvents = clickThrough
        resetStage()
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    /// 内容快照（文本 / 临时态 / 积压透明度）。相等就跳过，避免多余重排。
    func apply(_ content: OverlayContent) {
        guard self.content != content else { return }
        self.content = content
        contentDidChange()
    }

    /// 样式快照。样式变化：重算画布（只有定位设置/屏幕变了才会真正动窗口）+ 重建当前块规格。
    func applyStyle(_ style: SubtitleStyle) {
        self.style = style
        styleDidChange()
    }

    /// 样式改了:重算画布（只有定位设置/屏幕变了才会真正动窗口）+ 重建当前块规格。
    func styleDidChange() {
        guard isVisible else { return }
        updateCanvas()
        scheduleReconcile()
    }

    /// 文本 / 状态变了:不重排窗口、不动几何,只在下一个 runloop 合并一次 reconcile。
    func contentDidChange() {
        guard isVisible else { return }
        scheduleReconcile()
    }

    /// 兼容旧调用名：等价于 styleDidChange / reconcile。
    func relayout(force: Bool) {
        guard isVisible else { return }
        if force { updateCanvas(force: true) }
        scheduleReconcile()
    }

    // MARK: 换块事件

    /// 新句将要替换屏上这一块（宿主 pushCurrentUp 开头调用；协议名 `beginReplaceBlock`）。
    ///
    /// - shownFor：这一句「已完整显示多久」（秒；只用于探针日志）。
    /// 浮层在这一刻之后的下一次 reconcile 里冻结「此刻屏幕上显示的那一整块」（含它此刻的灰色状态）；
    /// 出现新句内容时：新块在原位 0→1 淡入，老块原地保持原位置原大小 1→0 淡出，同时进行同一时长。
    func beginReplaceBlock(shownFor: Double = 0) {
        guard isVisible else { return }
        awaitingReplacement = true
        pendingShownFor = max(0, shownFor)
        if animDebug {
            Log.write(String(format: "animprobe: ev blockWillBeReplaced cur=%d a=%.3f shownFor=%.2f",
                                             stage.current == nil ? 0 : 1, stage.currentAlpha, pendingShownFor))
        }
        scheduleReconcile()
    }

    // MARK: reconcile（状态机）

    private func scheduleReconcile() {
        guard !pendingReconcile else { return }
        pendingReconcile = true
        // 放到下一个 runloop：一次换句里 currentSource/currentTarget 会连着改好几次，
        // 合并到最后一口气处理；也顺便避开 withAnimation 事务（不能把块更新卷进布局动画）。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingReconcile = false
            self.reconcile()
            self.logScreenUpdate()
        }
    }

    private func liveSpec() -> OverlayBlockSpec? {
        let style = self.style
        // 只画当前句；上一句由老块快照（outgoing）负责，不用 previous* 直接画。
        let lines = style.lines(target: content.target, source: content.source)
        guard !(lines.target.isEmpty && lines.source.isEmpty) else { return nil }
        return OverlayBlockSpec(lines: lines,
                                provisional: content.targetIsProvisional,
                                backgroundOpacityMultiplier: content.backlogAlpha,
                                style: style,
                                screenWidth: canvasWidth())
    }

    /// 自动字号用的屏宽 = 当前画布宽（画布覆盖字幕可用区域；未创建时退回主屏宽）。
    private func canvasWidth() -> CGFloat {
        canvasFrame.width > 0 ? canvasFrame.width : (NSScreen.main?.frame.width ?? 1470)
    }

    private func reconcile() {
        guard isVisible, let panel else { return }
        // 切屏 / 改定位设置：一次性把画布挪到字幕可用区域（瞬时，不做动画）
        if displayID(targetScreen()) != canvasScreenID {
            updateCanvas(force: true)
        } else {
            updateCanvas()
        }
        _ = panel

        let style = self.style
        let cut = style.transition.mode == .cut
        let desired = liveSpec()

        if animDebug {
            Log.write(String(format: "animprobe: ev reconcile awaiting=%d cut=%d desired=%d stageCur=%d a=%.3f",
                                             awaitingReplacement ? 1 : 0, cut ? 1 : 0, desired == nil ? 0 : 1,
                                             stage.current == nil ? 0 : 1, stage.currentAlpha))
        }

        if awaitingReplacement {
            awaitingReplacement = false
            pendingShownFor = 0
            if cut {
                // 直接切换：没有任何淡入淡出，也不保留老块
                stopAllAnimations()
                stage.outgoing = nil
                stage.outgoingAlpha = 0
                stage.outgoingPhase = "none"
                stage.current = desired
                stage.currentAlpha = desired == nil ? 0 : 1
                logTick("cut")
                return
            }
            guard let d = desired else {
                // 换句之后没有新内容（清屏）：当前块 + 正在淡出的老块一起淡出
                startClear(style: style)
                return
            }
            // ---- 原地交叉淡化：新块按最终位置与大小 0→1；老块（切换前那一整块快照）原地保持原大小 1→0 ----
            // 两者同时进行、同一时长 transition.duration（只动不透明度，块不移动）。
            stopAllAnimations()
            let oldSpec = stage.current
            stage.current = d
            stage.currentAlpha = 0
            curFadeStart = Date()
            curFadeDur = style.transition.clampedDuration
            curFadeFrom = 0
            if let old = oldSpec, !old.isEmpty {
                stage.outgoing = old
                stage.outgoingAlpha = 1
                stage.outgoingPhase = "fade"
                oldFadeStart = Date()
                oldFadeDur = style.transition.clampedDuration
                oldFadeFrom = 1
            } else {
                stage.outgoing = nil
                stage.outgoingAlpha = 0
                stage.outgoingPhase = "none"
            }
            ensureAnimTimer()
            logTick("switch")
            return
        }

        if cut {
            let changed = stage.current != desired || stage.outgoing != nil || clearStart != nil
            stopAllAnimations()
            stage.outgoing = nil
            stage.outgoingAlpha = 0
            stage.outgoingPhase = "none"
            stage.current = desired
            stage.currentAlpha = desired == nil ? 0 : 1
            if changed { logTick("cut") }
            return
        }

        if let d = desired {
            if clearStart != nil {
                // 清屏途中又来了新内容：直接按「空屏 → 新块出现」处理（只淡入）
                stopAllAnimations()
                stage.outgoing = nil
                stage.outgoingAlpha = 0
                stage.outgoingPhase = "none"
                stage.current = d
                stage.currentAlpha = 0
                curFadeStart = Date()
                curFadeDur = style.transition.clampedDuration
                curFadeFrom = 0
                ensureAnimTimer()
                logTick("fade")
                return
            }
            if stage.current == nil {
                // 空屏 → 新块出现（首次显示 / 预览）：只淡入；正在淡出/保持的老块立即移除（同屏最多两块，新句优先）
                stopAllAnimations()
                stage.outgoing = nil
                stage.outgoingAlpha = 0
                stage.outgoingPhase = "none"
                stage.current = d
                stage.currentAlpha = 0
                curFadeStart = Date()
                curFadeDur = style.transition.clampedDuration
                curFadeFrom = 0
                ensureAnimTimer()
                logTick("fade")
                return
            }
            if stage.current != d {
                // 同句内更新（文字变长 / 译文变白 / 补全）：原地换字，不碰透明度、不启动任何过渡。
                // 老块是切换前那一整块的冻结快照，不随新句内容更新（它只按自己的淡出计时走）。
                stage.current = d
                logTick("update")
            }
            return
        }

        // desired == nil：清屏（当前块 + 上方老块一起淡出，不再等阅读时间）
        if clearStart == nil, stage.current != nil || stage.outgoing != nil {
            startClear(style: style)
        }
    }

    /// 移除正在淡出的老块（淡出结束 / 被新过渡顶掉）。
    private func clearOutgoing(reason: String) {
        guard stage.outgoing != nil else { return }
        stage.outgoing = nil
        stage.outgoingAlpha = 0
        stage.outgoingPhase = "none"
        oldFadeStart = nil
        if animDebug {
            Log.write("animprobe: old-remove reason=\(reason) t=\(Int(Date().timeIntervalSince1970 * 1000))")
        }
    }

    /// 清屏：当前块与正在淡出的老块一起按 transition.duration 淡出。
    private func startClear(style: SubtitleStyle) {
        guard stage.current != nil || stage.outgoing != nil else { return }
        stopAnimTimerOnly()
        curFadeStart = nil
        oldFadeStart = nil
        clearStart = Date()
        clearDur = style.transition.clampedDuration
        clearFromCur = stage.current == nil ? 0 : stage.currentAlpha
        clearFromOld = stage.outgoing == nil ? 0 : stage.outgoingAlpha
        if stage.outgoing != nil { stage.outgoingPhase = "fade" }
        ensureAnimTimer()
        logTick("clear")
    }

    // MARK: 过渡计时（只改 opacity；老块位置是瞬时上移，不做滑动动画）

    /// 标准 ease-in-out（正弦）：0→1 平滑，导数两端为 0。
    static func easeInOut(_ t: Double) -> Double {
        0.5 - 0.5 * cos(Double.pi * min(max(t, 0), 1))
    }

    private func ensureAnimTimer() {
        guard animTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60.0, target: self,
                      selector: #selector(animTickSelector), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        animTimer = t
    }

    @objc private func animTickSelector() { tick() }

    private func stopAnimTimerOnly() {
        animTimer?.invalidate()
        animTimer = nil
    }

    private func stopAllAnimations() {
        stopAnimTimerOnly()
        curFadeStart = nil
        oldFadeStart = nil
        clearStart = nil
    }

    private func tick() {
        let now = Date()
        var active = false

        // 清屏：当前块 + 老块一起淡出，结束即清空
        if let cs = clearStart {
            let p = min(1, max(0, now.timeIntervalSince(cs) / clearDur))
            let e = Self.easeInOut(p)
            if stage.current != nil { stage.currentAlpha = clearFromCur * (1 - e) }
            if stage.outgoing != nil { stage.outgoingAlpha = clearFromOld * (1 - e) }
            if p >= 1 {
                stage.current = nil
                stage.currentAlpha = 0
                stage.outgoing = nil
                stage.outgoingAlpha = 0
                stage.outgoingPhase = "none"
                clearStart = nil
                logTick("done")
                stopAnimTimerOnly()
            } else {
                logTick("tick")
            }
            return
        }

        // 当前块淡入
        if let cs = curFadeStart {
            let p = min(1, max(0, now.timeIntervalSince(cs) / curFadeDur))
            let e = Self.easeInOut(p)
            if stage.current != nil {
                stage.currentAlpha = curFadeFrom + (1 - curFadeFrom) * e
            }
            if p >= 1 {
                if stage.current != nil { stage.currentAlpha = 1 }
                curFadeStart = nil
            } else {
                active = true
            }
        }

        // 老块淡出（原地、只动不透明度；与当前块淡入同时进行同一时长）
        if let fs = oldFadeStart, stage.outgoing != nil {
            let p = min(1, max(0, now.timeIntervalSince(fs) / oldFadeDur))
            let e = Self.easeInOut(p)
            stage.outgoingAlpha = oldFadeFrom * (1 - e)
            if p >= 1 {
                clearOutgoing(reason: "faded")
            } else {
                active = true
            }
        }

        logTick(active ? "tick" : "done")
        if !active { stopAnimTimerOnly() }
    }

    private func resetStage() {
        stopAllAnimations()
        pendingReconcile = false
        awaitingReplacement = false
        pendingShownFor = 0
        stage.current = nil
        stage.currentAlpha = 0
        stage.outgoing = nil
        stage.outgoingAlpha = 0
        stage.outgoingPhase = "none"
    }

    // MARK: 面板（固定透明画布）

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 90),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.level = desiredLevel
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = clickThrough
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        self.panel = panel
        return panel
    }

    private func buildHost() {
        guard let panel else { return }
        let root = AnyView(
            SubtitleStageView(stage: stage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        let host = OverlayHostingView(rootView: root)
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        host.onDragBegan = { [weak self] p in self?.dragBegan(at: p) ?? false }
        host.onDragMoved = { [weak self] d in self?.dragMoved(by: d) }
        host.onDragEnded = { [weak self] in self?.dragEnded() }
        self.host = host
        panel.contentView = host
    }

    // MARK: 位置（画布）

    /// 字幕的可用范围 = 画布 = 窗口 frame。只在三个时机变：创建、切屏、改定位设置。
    func updateCanvas(force: Bool = false) {
        guard let panel else { return }
        let style = self.style
        let screen = targetScreen()
        let area = placementArea(for: style)
        let sid = displayID(screen)
        if !force, area == canvasFrame, sid == canvasScreenID { return }
        canvasFrame = area
        canvasScreenID = sid
        panel.setFrame(area, display: false)
        host?.frame = NSRect(origin: .zero, size: area.size)
        if animDebug {
            Log.write(String(format: "animprobe: canvas x=%.0f y=%.0f w=%.0f h=%.0f",
                                             area.minX, area.minY, area.width, area.height))
        }
    }

    /// 字幕的可用范围。
    ///
    /// 默认用 `visibleFrame`:它已经排除菜单栏与 Dock,字幕不会被它们盖住。
    /// 打开「允许覆盖菜单栏与 Dock」后改用整块 `frame` —— 可以贴到物理边缘,
    /// 但 Dock 一旦弹出就会压在字幕上面。
    private func placementArea(for style: SubtitleStyle) -> CGRect {
        let screen = targetScreen()
        return style.position.includeSystemBars ? screen.frame : screen.visibleFrame
    }

    private func targetScreen() -> NSScreen {
        // 多屏时,鼠标所在的那块屏最可能是用户正在看视频的屏;
        // 没有再退到系统主屏,最后才是上次记住的屏。
        let mouse = NSEvent.mouseLocation
        if let hit = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return hit
        }
        if let main = NSScreen.main { return main }
        if let saved = UserDefaults.standard.object(forKey: "subtitleDisplayID") as? NSNumber,
           let match = NSScreen.screens.first(where: { displayID($0) == saved.uint32Value }) {
            return match
        }
        return NSScreen.screens.first!
    }

    private func displayID(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// 当前块在主位置（屏幕坐标，AppKit，原点左下）的矩形。
    private func blockRectInScreen(_ spec: OverlayBlockSpec, canvas: NSRect? = nil) -> CGRect {
        let area = canvas ?? canvasFrame
        let maxW = spec.style.position.maxWidth(forAreaWidth: area.width)
        let size = SubtitleMetrics.fixedBox(style: spec.style, lines: spec.lines,
                                            maxWidth: maxW, screenWidth: spec.screenWidth)
        return SubtitleMetrics.blockFrame(style: spec.style, size: size, in: area)
    }

    /// 老块在屏幕坐标里的矩形：与当前块同一套定位（同一个九宫格锚点），按老块自身的冻结样式与内容算。
    private func oldFrameInScreen(_ old: OverlayBlockSpec) -> CGRect {
        blockRectInScreen(old)
    }

    // MARK: 鼠标命中区（clickThrough=false 时只有字幕块吃鼠标，画布空白处始终穿透）
    //
    // 画布是一整块覆盖字幕可用区域的透明大窗口。「鼠标穿透」关闭（用户要拖字幕）时，
    // 如果直接 ignoresMouseEvents=false，整块画布都会把下面 app 的点击吞掉（2026-12-27 用户反馈）。
    // 这里按 30Hz 看全局鼠标位置：落在任一可见块（当前块 / 上方老块，四周外扩 2pt）上才接收事件。

    private func syncHitTimer() {
        guard isVisible, !clickThrough, panel != nil else {
            stopHitTimer()
            panel?.ignoresMouseEvents = clickThrough
            return
        }
        if hitTimer == nil {
            let t = Timer(timeInterval: 1.0 / 30.0, target: self,
                          selector: #selector(hitTickSelector), userInfo: nil, repeats: true)
            RunLoop.main.add(t, forMode: .common)
            hitTimer = t
        }
        hitTick()
    }

    private func stopHitTimer() {
        hitTimer?.invalidate()
        hitTimer = nil
    }

    @objc private func hitTickSelector() { hitTick() }

    /// 鼠标是否落在某一可见块上（含 2pt 外扩）。拖动进行中恒为 true。
    private func mouseHitsBlock(_ p: NSPoint) -> Bool {
        if dragActive { return true }
        return hitRects().contains { $0.contains(p) }
    }

    /// 可见块（当前块 / 上方老块）在屏幕坐标里的矩形，四周外扩 2pt。
    private func hitRects() -> [CGRect] {
        var out: [CGRect] = []
        if let cur = stage.current, !cur.isEmpty, stage.currentAlpha > 0.01 {
            out.append(blockRectInScreen(cur).insetBy(dx: -2, dy: -2))
        }
        if let old = stage.outgoing, !old.isEmpty, stage.outgoingAlpha > 0.01 {
            out.append(oldFrameInScreen(old).insetBy(dx: -2, dy: -2))
        }
        return out
    }

    private func hitTick() {
        guard let panel, isVisible, !clickThrough else {
            stopHitTimer()
            return
        }
        let inside = mouseHitsBlock(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
    }

    /// 验收探针用（RTCAP_MOUSEPROBE）：给一个点，回答「此刻它算不算落在字幕块上」。
    func probeMouseHits(_ p: NSPoint) -> Bool { mouseHitsBlock(p) }

    /// 探针用：当前块不透明度（只读；给动效探针决定「淡入到一半再清屏」的时机，避免固定 sleep 的竞态）。
    var probeCurrentAlpha: Double { Double(stage.currentAlpha) }

    // MARK: 拖动调整位置（窗口不动，改的是 9 宫格里的相对位置）

    private func dragBegan(at p: NSPoint) -> Bool {
        guard hitRects().contains(where: { $0.contains(p) }) else { return false }
        let style = self.style
        let area = placementArea(for: style)
        let cell = style.position.cell(in: area)
        guard cell.width > 0, cell.height > 0 else { return false }
        dragActive = true
        dragBase = (style.position.offsetX, style.position.offsetY, cell)
        return true
    }

    private func dragMoved(by delta: CGSize) {
        guard let base = dragBase else { return }
        let ox = base.ox + Double(delta.width / base.cell.width)
        let oy = base.oy + Double(delta.height / base.cell.height)
        let x = (min(max(ox, 0), 1) * 1000).rounded() / 1000
        let y = (min(max(oy, 0), 1) * 1000).rounded() / 1000
        // 旧实现直接改样式存储；现在经回调交给宿主（写 styleStore.setOffset）。
        onPositionEdited?(x, y)
    }

    private func dragEnded() {
        dragActive = false
        dragBase = nil
        onPositionEditEnded?()
    }

    // MARK: 验收探针逐帧日志（RTCAP_ANIMPROBE）

    private var animDebug: Bool { UserDefaults.standard.bool(forKey: "RTCAP_ANIMPROBE") }

    private func rectText(_ r: CGRect) -> String {
        String(format: "%.1f,%.1f,%.1f,%.1f", r.minX, r.minY, r.width, r.height)
    }

    /// 每帧（每次状态变化 / 每次计时 tick）记一行：两块各自的不透明度、窗口内矩形、文字包围盒、行重叠，
    /// 外加老块阶段（oldphase）与剩余可读时间（rem，毫秒）。
    /// 坐标是「窗口内左上角为原点」的像素（pt）坐标，和 `screencapture -l <窗口号>` 的截图对齐。
    private func logTick(_ kind: String) {
        guard animDebug else { return }
        tickSeq += 1
        let t = Int(Date().timeIntervalSince1970 * 1000)
        let canvasOriginX = canvasFrame.minX
        let canvasOriginY = canvasFrame.maxY

        let curFrame: CGRect? = stage.current.map { blockRectInScreen($0) }
        let oldFrame: CGRect? = stage.outgoing.map { oldFrameInScreen($0) }

        func info(_ spec: OverlayBlockSpec?, _ alpha: Double, frame r: CGRect?) -> String {
            guard let spec, !spec.isEmpty, let r else {
                return "a=0 r=- tb=- ov=0 n=0"
            }
            let local = CGRect(x: r.minX - canvasOriginX, y: canvasOriginY - r.maxY,
                               width: r.width, height: r.height)
            let tl = SubtitleMetrics.textLayout(style: spec.style, lines: spec.lines,
                                                blockSize: r.size, screenWidth: spec.screenWidth)
            return String(format: "a=%.3f r=%@ tb=%@ ov=%d n=%d",
                          alpha, rectText(local), rectText(tl.box), tl.overlap ? 1 : 0, tl.count)
        }

        let rem: Double
        if let fs = oldFadeStart {
            rem = max(0, oldFadeDur - Date().timeIntervalSince(fs))
        } else {
            rem = 0
        }
        let blocks = (stage.current == nil ? 0 : 1) + (stage.outgoing == nil ? 0 : 1)
        let line = "animprobe: f=\(tickSeq) t=\(t) kind=\(kind) blocks=\(blocks) "
            + "cur{\(info(stage.current, stage.currentAlpha, frame: curFrame))} "
            + "old{\(info(stage.outgoing, stage.outgoingAlpha, frame: oldFrame))} "
            + "oldphase=\(stage.outgoingPhase) rem=\(String(format: "%.0f", rem * 1000))"
        Log.write(line)
    }

    // MARK: 逐次字幕更新日志（RTCAP_SCREENPROBE：验收「字更新不闪烁」用）

    private var screenDebug: Bool { UserDefaults.standard.bool(forKey: "RTCAP_SCREENPROBE") }
    private var lastScreenSig = ""

    /// 每次 reconcile 之后，若屏上这块的（译文字数 / 原文字数 / 是否灰色 / 块尺寸）变了就记一行：
    /// `screenupd: t=<ms> tgt=<n> src=<n> prov=<0|1> box=<W>x<H>`
    private func logScreenUpdate() {
        guard screenDebug else { return }
        let t = Int(Date().timeIntervalSince1970 * 1000)
        let cur = stage.current
        let tgt = cur?.lines.target.count ?? 0
        let src = cur?.lines.source.count ?? 0
        var box = "0x0"
        if let cur {
            let size = SubtitleMetrics.fixedBox(
                style: cur.style, lines: cur.lines,
                maxWidth: cur.style.position.maxWidth(forAreaWidth: canvasFrame.width),
                screenWidth: cur.screenWidth)
            box = "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))"
        }
        let prov = (cur?.provisional ?? false) ? 1 : 0
        let sig = "\(tgt)/\(src)/\(prov)/\(box)"
        guard sig != lastScreenSig else { return }
        lastScreenSig = sig
        // 注意：不能用 String(format: "%d") 传 Swift Int（64 位被 %d 截成 Int32 → 时间戳变成负数）→ 直接插值
        Log.write("screenupd: t=\(t) tgt=\(tgt) src=\(src) prov=\(prov) box=\(box)")
    }
}
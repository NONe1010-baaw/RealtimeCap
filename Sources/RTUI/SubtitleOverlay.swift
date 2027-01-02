import AppKit
import QuartzCore
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 字幕块
//
// 2026-12-27 第一版：字幕从「一块会随内容长高/变宽的窗口」改成「块组件 + 固定画布」。
// 最新版（老句上移，读够再慢慢消失）：
//
//   · 每条字幕是一个独立的块：自己的文字（译文行 + 原文行）+ 自己的圆角背景框；
//   · 底层 NSPanel 是一块固定透明画布（覆盖字幕可用区域），窗口 frame 永不随内容变化，
//     也不做 NSAnimationContext / animator 的 frame 动画；
//   · 换句（transition.mode == fade，界面叫「老句上移」）：
//       新块在主位置按最终大小直接出现、不透明度 0→1（时长 transition.duration，默认 0.30s）；
//       老块（切换前屏幕上那一整块的冻结快照）一帧上移到新块正上方（底边贴新块顶边 + 8pt，不滑动）；
//       老块先保持完全清晰，直到「读完所需时间 − 已完整显示的时间」满足，再按 oldFadeDuration 淡出并移除；
//       两块水平对齐同一定位点，最多两块、不重叠；顶到可用区域上边放不下时老块不保留；
//   · 过渡中途又来新句：只保留两块——当前块立刻成为新老块并一帧补到完全清晰，更早的老块直接移除；
//   · 同句内文字更新（变长 / 灰色译文变白 / 补全）直接原地换字，不做任何淡入淡出 / 位移 / 尺寸过渡；
//       当前块变高时，上方老块跟着瞬时上让，始终保持 8pt 间距；老块自己的补翻回填原地改字并重新计读时；
//   · 清屏 / 停留到期：当前块与上方老块一起按 transition.duration 淡出（不再等阅读时间）；
//   · 直接切换（cut）：舞台按句长控制换句时刻，浮层始终只画一块；
//   · 首次显示 / 预览浮层：直接出现在最终位置，只做淡入；结束只淡出。
//
// 为什么几何一律瞬时：旧实现里 relayout 用 NSAnimationContext 动窗口 frame、
// SubtitleTextView 又挂 `.animation(..., value: lines)` 做 SwiftUI 布局动画，两层互相打架，
// 加上 GeometryReader 左上对齐 / 自动宽度动画期间按中间宽度重算换行，
// 表现为字幕上下跳、被框裁、飞出框、两行叠字。这里只让「不透明度」动，几何一律瞬时。

/// 一条字幕块的渲染规格（内容 + 冻结的样式快照）。
/// 老块用它冻结「切换前屏幕上正在显示的那一整块」；当前块每次 reconcile 用最新样式重建。
public struct OverlayBlockSpec: Equatable {
    /// 老块在换句时接收完整的上一句，之后只接受该句的补译。
    public var lines: SubtitleStyle.Lines
    /// 分开识别模式的来源标签（电脑/现场）；合并/单源为 nil，不画标签。
    public var origin: CaptureSourceTag? = nil
    /// 译文是否还是投机结果（灰色）。
    public var provisional: Bool
    /// 过程验证定稿降级（F6：块内徽标行显示很小的「降级」标签；已纳入 SubtitleMetrics 尺寸计算）
    public var degraded: Bool = false
    /// 积压时只降低底色透明度用的系数（= 旧 backlogAlpha）。
    public var backgroundOpacityMultiplier: Double
    /// 老块冻结切换时的样式，原文和译文开关仍随用户选择同步。
    public var style: SubtitleStyle
    /// 自动字号用的屏宽（pt）：浮层 = 当前画布宽；设置页预览卡 = 主屏宽。
    /// 老块冻结在切换那一刻的值（换屏后老块仍按切换时的字号，新块按新屏宽）。
    public var screenWidth: CGFloat = 1470

    public var isEmpty: Bool { lines.target.isEmpty && lines.source.isEmpty }
}

/// 浮层舞台状态：当前块 + 上方老块（切换前那一整块的冻结快照），以及各自的不透明度。只在主线程改。
@MainActor
public final class OverlayStageModel: ObservableObject {
    @Published public var current: OverlayBlockSpec?
    @Published public var currentAlpha: Double = 1
    /// 老块（切换前屏幕上那一整块的冻结快照）：一帧上移到当前块正上方，读够后淡出，结束后移除。
    @Published public var outgoing: OverlayBlockSpec?
    @Published public var outgoingAlpha: Double = 0
    /// 老块阶段：none / hold（保持清晰等读完）/ fade（淡出中）/ clear（清屏一起淡出也记 fade）
    @Published public var outgoingPhase: String = "none"
}

/// 单个字幕块：自己的文字（译文行 + 原文行）+ 自己的圆角背景框。
///
/// 纯渲染：给定「内容 + 样式 + 块尺寸」就画出这一块，不读模型、不做动画。
/// 浮层与设置页预览共用它，预览和真实字幕才不会长得不一样。
/// 入参是 `SubtitleStyle.Lines`（已收口「显示译文 / 显示原文」开关），渲染层不认开关。
public struct SubtitleBlockView: View {
    public let spec: OverlayBlockSpec
    /// 块的外框尺寸（已含内边距；SubtitleMetrics.fixedBox 算出来的整数尺寸）。
    public let size: CGSize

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

    private var badgeAlignment: Alignment {
        switch style.position.anchor.alignX {
        case .leading: return .topLeading
        case .trailing: return .topTrailing
        default: return .top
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
            // 液态玻璃 / 毛玻璃：极轻的深色文字阴影保证亮背景可读（方案 4.3；半径 2、y 1）
            text.shadow(color: .black.opacity(0.32), radius: 2, x: 0, y: 1)
        }
    }

    private var badgeRowAlignment: Alignment {
        switch style.position.anchor.alignX {
        case .leading: return .leading
        case .trailing: return .trailing
        default: return .center
        }
    }

    public var body: some View {
        VStack(alignment: style.position.anchor.alignX, spacing: SubtitleMetrics.badgeSpacing) {
            // 根因修复：来源/降级徽标进入正常布局流并计入 SubtitleMetrics.fixedBox，不再用 .overlay 压在首行文字上。
            if spec.origin != nil || spec.degraded {
                HStack(spacing: 4) {
                    if let origin = spec.origin {
                        Text(origin.displayName)
                            .font(.system(size: max(11, fontSize * 0.42), weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.58)))
                    }
                    if spec.degraded {
                        Text("降级")
                            .font(.system(size: max(10, fontSize * 0.38), weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(Color.orange.opacity(0.82)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: badgeRowAlignment)
                .allowsHitTesting(false)
            }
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
        // 背景只作用在底色上：文字始终保持清晰（毛玻璃/液态玻璃内部各自按语义处理透明度，
        // 液态玻璃不整体 attenuation 系统玻璃视图，只让染色层随滑块变化）。
        .background(background)
        // 不再在最外层 clipShape 整块：背景自己画圆角形状，外圈高光/系统玻璃/投影不能被裁掉。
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
                .opacity(backgroundOpacity)
        case .liquidGlass:
            // 路线 A：AppKit 系统玻璃（NSGlassEffectView）做底，能采窗口后面的桌面/视频；
            // 背景不透明度改语义为底色浓度（0.2→黑 5%，1.0→黑 25%），不再乘 0.55 黑、不整体衰减玻璃。
            LiquidGlassBackground(
                cornerRadius: CGFloat(style.background.cornerRadius),
                tintAlpha: LiquidGlassMetrics.tintAlpha(forOpacity: backgroundOpacity))
        case .none:
            Color.clear
        }
    }
}

/// 浮层舞台：固定画布上最多两块 —— 当前块 + 新块正上方的老块（底边贴新块顶边 + 8pt，不重叠）。
/// 新块在主位置淡入；老块一帧上移、保持清晰读完后再淡出。几何每帧现算（纯函数），
/// 过渡只改 `.opacity()`，没有任何滑动/尺寸动画；当前块长高时老块跟着瞬时上让。
public struct SubtitleStageView: View {
    @ObservedObject public var stage: OverlayStageModel

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.clear
                let curFrame = stage.current.flatMap { frame($0, canvas: geo.size) }
                let oldFrame = oldLayoutFrame(stage.outgoing, currentFrame: curFrame, canvas: geo.size)
                if let old = stage.outgoing, !old.isEmpty, stage.outgoingAlpha > 0.001,
                   let of = oldFrame {
                    block(old, rect: of, canvasHeight: geo.size.height, alpha: stage.outgoingAlpha)
                }
                if let cur = stage.current, !cur.isEmpty, let cf = curFrame {
                    block(cur, rect: cf, canvasHeight: geo.size.height, alpha: stage.currentAlpha)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }

    /// 当前块在其字幕定位点（九宫格锚点）上的矩形（AppKit 坐标，画布内）。
    private func frame(_ spec: OverlayBlockSpec, canvas: CGSize) -> CGRect? {
        let area = CGRect(origin: .zero, size: canvas)
        let maxWidth = spec.style.position.maxWidth(forAreaWidth: canvas.width)
        let size = SubtitleMetrics.fixedBox(style: spec.style, lines: spec.lines,
                                            maxWidth: maxWidth, screenWidth: spec.screenWidth,
                                            origin: spec.origin, degraded: spec.degraded)
        return SubtitleMetrics.blockFrame(style: spec.style, size: size, in: area)
    }

    /// 老块矩形：底边贴当前块顶边 + 8pt；顶到可用区域上边放不下返回 nil（不画老块）。
    private func oldLayoutFrame(_ spec: OverlayBlockSpec?, currentFrame: CGRect?, canvas: CGSize) -> CGRect? {
        guard let spec, !spec.isEmpty, let currentFrame else { return nil }
        let area = CGRect(origin: .zero, size: canvas)
        let maxWidth = spec.style.position.maxWidth(forAreaWidth: canvas.width)
        let size = SubtitleMetrics.fixedBox(style: spec.style, lines: spec.lines,
                                            maxWidth: maxWidth, screenWidth: spec.screenWidth,
                                            origin: spec.origin, degraded: spec.degraded)
        return SubtitleMetrics.oldBlockFrame(oldStyle: spec.style, oldSize: size,
                                             currentFrame: currentFrame, in: area)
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
public enum SubtitleMetrics {

    /// 字幕字体（2026-12-27 自动：系统字体 + Medium；字号 = 屏宽 / 56，夹 20–36）。
    /// 旧字段 `font.family / font.weight / size.fontSize / size.lineSpacing` 不再参与渲染。
    public static func nsFont(_ style: SubtitleStyle, relative: Double, screenWidth: CGFloat = 1470) -> NSFont {
        let pt = SubtitleStyle.autoFontSize(screenWidth: screenWidth) * relative
        return NSFont.systemFont(ofSize: pt, weight: nsWeight(SubtitleStyle.autoWeightInt))
    }

    public static func nsWeight(_ v: Int) -> NSFont.Weight {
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
    /// 徽标行与文字之间的垂直间距（SubtitleBlockView 的 VStack spacing 与 fixedBox 必须一致）。
    public static let badgeSpacing: CGFloat = 3

    /// 来源/降级徽标的尺寸（与 SubtitleBlockView 的字体、内边距、间距同一口径）。
    /// 徽标现在是字幕块布局的一部分：fixedBox 预留这段高度/宽度，渲染不再覆盖文字。
    public static func badgeSize(style: SubtitleStyle, origin: CaptureSourceTag?, degraded: Bool,
                                 screenWidth: CGFloat = 1470) -> CGSize {
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        let originSize = max(11, fs * 0.42)
        let degradedSize = max(10, fs * 0.38)
        func lineHeight(_ sz: CGFloat) -> CGFloat {
            let font = NSFont.systemFont(ofSize: sz, weight: .semibold)
            return ceil(font.ascender - font.descender + font.leading)
        }
        func textWidth(_ text: String, _ sz: CGFloat) -> CGFloat {
            let font = NSFont.systemFont(ofSize: sz, weight: .semibold)
            return ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var width: CGFloat = 0
        var height: CGFloat = 0
        var count = 0
        if let origin {
            width += textWidth(origin.displayName, originSize) + 16
            height = max(height, lineHeight(originSize) + 4)
            count += 1
        }
        if degraded {
            width += textWidth("降级", degradedSize) + 12
            height = max(height, lineHeight(degradedSize) + 4)
            count += 1
        }
        guard count > 0 else { return .zero }
        if count > 1 { width += CGFloat(count - 1) * 4 }
        // +2 宽度、+3 高度给 SwiftUI 文本绘制与测量舍入差留余量，确保实际徽标不溢出预留行。
        return CGSize(width: ceil(width) + 2, height: ceil(height) + 3)
    }

    public static func fixedBox(style: SubtitleStyle, lines: SubtitleStyle.Lines,
                         maxWidth: CGFloat, screenWidth: CGFloat = 1470,
                         origin: CaptureSourceTag? = nil, degraded: Bool = false) -> CGSize {
        let badge = badgeSize(style: style, origin: origin, degraded: degraded, screenWidth: screenWidth)
        let textWidth = size(style: style, lines: lines, maxWidth: maxWidth, screenWidth: screenWidth).width
        let padH = CGFloat(style.background.paddingH)
        let autoWidth = style.position.autoWidth
            ? min(max(textWidth, badge.width > 0 ? badge.width + padH * 2 : 0), maxWidth)
            : maxWidth
        let width = autoWidth
        var height = contentHeight(style: style, lines: lines, maxWidth: width, screenWidth: screenWidth)
            + CGFloat(style.background.paddingV) * 2
        if badge.height > 0 {
            height += badge.height + badgeSpacing
        }
        return CGSize(width: ceil(width), height: ceil(height) + 2)
    }

    /// 旧「固定行数槽位」高度（2026-12-27 起字幕固定动态行数，仅保留接口，旧调用不报错）。
    public static func fixedContentHeight(style: SubtitleStyle, screenWidth: CGFloat = 1470) -> CGFloat {
        let lineH = lineHeight(style: style, screenWidth: screenWidth)
        var lines = style.size.maxLines
        if style.showTarget && style.showSource { lines += 1 }
        let gaps = CGFloat(max(0, lines - 1)) * 3
        return CGFloat(lines) * lineH + gaps
    }

    /// 单行行高(含行距)。
    public static func lineHeight(style: SubtitleStyle, screenWidth: CGFloat = 1470) -> CGFloat {
        let font = nsFont(style, relative: 1.0, screenWidth: screenWidth)
        let fs = SubtitleStyle.autoFontSize(screenWidth: screenWidth)
        return ceil(font.ascender - font.descender + font.leading)
            + SubtitleStyle.autoLineSpacing(fontSize: fs)
    }

    /// 字幕块内容高度：固定动态行数（`size.dynamicLines` 旧字段忽略）。
    public static func contentHeight(style: SubtitleStyle, lines: SubtitleStyle.Lines,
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
    public static func visibleLineCount(style: SubtitleStyle, lines: SubtitleStyle.Lines,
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

    public static func size(style: SubtitleStyle, lines: SubtitleStyle.Lines, maxWidth: CGFloat,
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
    public static func blockFrame(style: SubtitleStyle, size: CGSize, in area: CGRect) -> CGRect {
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
    public static let oldBlockGap: CGFloat = 8

    /// 老句上移后的矩形（与 blockFrame 同一个 area 坐标系）：
    /// 底边贴住当前块顶边 + gap（默认 8pt），水平沿用同一锚点对齐（与 blockFrame 同一套列规则）。
    /// 顶到可用区域上边放不下 → 返回 nil（调用方据此不保留老句 / 提前移除）。
    public static func oldBlockFrame(oldStyle: SubtitleStyle, oldSize: CGSize, currentFrame: CGRect,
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
    public static func textLayout(style: SubtitleStyle, lines: SubtitleStyle.Lines,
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
public final class OverlayHostingView: NSHostingView<AnyView> {
    /// 传屏幕坐标（AppKit，原点左下）。返回 true 表示这次按下落在字幕块上、开始拖动。
    public var onDragBegan: ((NSPoint) -> Bool)?
    /// 屏幕坐标位移（相对按下时）。
    public var onDragMoved: ((CGSize) -> Void)?
    public var onDragEnded: (() -> Void)?

    private var dragOrigin: NSPoint?

    public override func mouseDown(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        guard onDragBegan?(p) == true else { return }
        dragOrigin = p
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let o = dragOrigin else { return }
        let p = NSEvent.mouseLocation
        onDragMoved?(CGSize(width: p.x - o.x, height: p.y - o.y))
    }

    public override func mouseUp(with event: NSEvent) {
        if dragOrigin != nil {
            dragOrigin = nil
            onDragEnded?()
        }
    }
}

/// 独立命中窗口的拖动视图：只有字幕块矩形内的透明窗口接收鼠标事件，画布空白处永远透传。
/// 不再用 30Hz 轮询翻转整窗 ignoresMouseEvents（≤33ms 竞态、且轮询本身耗主线程）。
public final class OverlayHitView: NSView {
    public var onDragBegan: ((NSPoint) -> Bool)?
    public var onDragMoved: ((CGSize) -> Void)?
    public var onDragEnded: (() -> Void)?
    private var dragOrigin: NSPoint?

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func mouseDown(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        guard onDragBegan?(p) == true else { return }
        dragOrigin = p
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let o = dragOrigin else { return }
        let p = NSEvent.mouseLocation
        onDragMoved?(CGSize(width: p.x - o.x, height: p.y - o.y))
    }

    public override func mouseUp(with event: NSEvent) {
        if dragOrigin != nil {
            dragOrigin = nil
            onDragEnded?()
        }
    }
}

// MARK: - 浮层控制器

/// 字幕浮层是独立于主窗口的覆盖层,不是「窗口」意义上的第三个页面。
/// 关键约束:绝不抢焦点,否则会打断全屏播放和用户输入。
@MainActor
public final class SubtitleOverlayController: NSObject, OverlayRendering {

    private var panel: NSPanel?
    private var host: OverlayHostingView?

    /// 最近一次由宿主推来的内容快照（阶段 2：浮层只吃快照，不再反向持有/读取主模型）。
    private var content = OverlayContent()
    /// 最近一次由宿主推来的样式快照（样式改了由宿主调 `applyStyle(_:)`）。
    private var style: SubtitleStyle = .default
    /// 拖拽写回偏移量（格内 0…1）：宿主注入「写 styleStore」的实现（旧实现里浮层直接改样式存储）。
    public var onPositionEdited: ((Double, Double) -> Void)?
    /// 拖拽结束（鼠标松开）：宿主立即落盘（等价旧实现里的 `styleStore.flush()`）。
    public var onPositionEditEnded: (() -> Void)?

    /// 舞台状态（块 + 不透明度）。SwiftUI 只观察它。
    public let stage = OverlayStageModel()

    /// 字幕画布：一块固定透明窗口，覆盖字幕可用区域（屏幕坐标，AppKit）。
    /// 只在创建 / 切屏 / 修改定位设置时一次性定位；内容变化时窗口 frame 永远不动。
    private var canvasFrame: NSRect = .zero
    private var canvasScreenID: UInt32?
    /// 显式绑定屏：创建/首次定位后固定住，鼠标移走不换屏；只有该屏被拔掉才按策略迁移。
    private var boundScreenID: UInt32?
    private var lastSavedDisplayID: UInt32?

    /// 换句：宿主 pushCurrentUp 开头经 `beginReplaceBlock(shownFor:)` 置位；下一次 reconcile 时把「此刻的当前块」冻结成老块快照，
    /// 一帧移到新句正上方，按「读完所需时间 − 已完整显示多久」保持清晰后再用 oldFadeDuration 淡出。
    private var awaitingReplacement = false
    /// 这一句「已完整显示多久」（秒）—— 宿主在 `beginReplaceBlock(shownFor:)` 里给。
    private var pendingShownFor: Double = 0
    /// 仅译文时，已经上移的句子也可能还在等首份译文。
    private var waitingForPreviousTarget = false

    // 计时（60Hz 推进；只动不透明度，几何一律瞬时，不做任何位移/尺寸动画）
    // 当前块淡入
    private var curFadeStart: Date?
    private var curFadeDur: Double = 0.3
    private var curFadeFrom: Double = 1
    // 老块：先 hold（保持清晰等读完），到点后 fade（按 oldFadeDuration 淡出）
    private var oldHoldUntil: Date?
    private var oldHoldNeed: Double = 0
    private var oldHoldShownFor: Double = 0
    private var oldFadeStart: Date?
    private var oldFadeDur: Double = 0.8
    private var oldFadeFrom: Double = 1
    // 清屏：当前块 + 上方老块一起淡出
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

    /// 根因修复（RC-7）：命中区改为独立透明命中窗口，只覆盖当前字幕块矩形（事件驱动，无 30Hz 轮询）。
    /// 主画布面板始终 ignoresMouseEvents=true（空白区域永远透传）；关闭鼠标穿透时仅命中窗口接收事件。
    private var hitPanel: NSPanel?

    public var isVisible: Bool { panel?.isVisible ?? false }

    /// 验收探针用：字幕窗口号（`screencapture -l <窗口号>` 用）。
    public var windowNumber: Int { panel?.windowNumber ?? 0 }

    /// 验收探针用（RTCAP_MOUSEPROBE）
    public var ignoresMouseEventsForProbe: Bool { hitPanel?.ignoresMouseEvents ?? true }
    public var hitRegionRectForProbe: CGRect? { (hitPanel?.isVisible ?? false) ? hitPanel?.frame : nil }
    public var canvasRectForProbe: CGRect { canvasFrame }
    public var currentBlockRectForProbe: CGRect? { stage.current.map { blockRectInScreen($0) } }

    /// 采样快照,只给验收探针用（长句探针 / 调试）。
    /// frame 现在是「当前字幕块在屏幕坐标里的矩形」（画布固定后窗口 frame 不再代表内容）。
    public var debugSnapshot: (frame: CGRect, curChars: Int, prevChars: Int)? {
        guard let _ = panel else { return nil }
        let cur = stage.current
        let chars = (cur?.lines.target.count ?? 0) + (cur?.lines.source.count ?? 0)
        let oldChars = (stage.outgoing.map { $0.lines.target.count + $0.lines.source.count }) ?? 0
        let frame = cur.map { blockRectInScreen($0) } ?? canvasFrame
        return (frame, chars, oldChars)
    }

    /// 鼠标穿透。默认开:看剧时字幕不能挡住播放器的进度条和按钮。
    /// 关掉时（要拖字幕）不再整块画布吃事件：30Hz 轮询鼠标位置，只有落在字幕块上才接收事件。
    public var clickThrough = true {
        didSet {
            syncHitRegion()
        }
    }

    /// 强制置顶。全屏播放器(尤其浏览器)的窗口层级更高,需要抬高才能压住。
    public var alwaysOnTop = true {
        didSet { applyLevel() }
    }

    /// 设置窗口聚焦时浮层要让位（不被设置窗口/预览卡挡住）；显式点「预览」时例外，预览结束再恢复让位。
    private var loweredForSettings = false
    private var settingsVisible = false
    private var previewing = false

    private var desiredLevel: NSWindow.Level { alwaysOnTop ? .screenSaver : .floating }

    private func applyLevel() {
        let lvl = loweredForSettings ? NSWindow.Level.normal : desiredLevel
        panel?.level = lvl
        hitPanel?.level = lvl
    }

    /// 独立设置窗口（Window id: "settings"）。只认可见的那个，已关闭的窗口 Object 不算。
    private var settingsWindow: NSWindow? {
        NSApp.windows.first { $0.title == "设置" && $0 !== panel }
    }
    private var visibleSettingsWindow: NSWindow? {
        guard let w = settingsWindow, w.isVisible else { return nil }
        return w
    }
    private func isSettingsWindow(_ w: NSWindow) -> Bool { w.title == "设置" && w !== panel }

    /// 浮层上有没有实际字幕（实时识别/翻译、演示或预览）。有字幕时即使设置窗口在前台也必须压在最上面；
    /// 只有空浮层才给设置窗口让位（避免挡住设置界面里的预览卡）。
    private var hasDisplayableContent: Bool {
        let c = content
        return !(c.target.isEmpty && c.source.isEmpty && c.previousTarget.isEmpty && c.previousSource.isEmpty)
    }

    private func watchSettingsWindow() {
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(windowBecameKey(_:)),
                      name: NSWindow.didBecomeKeyNotification, object: nil)
        c.addObserver(self, selector: #selector(windowResignedKey(_:)),
                      name: NSWindow.didResignKeyNotification, object: nil)
        c.addObserver(self, selector: #selector(windowWillClose(_:)),
                      name: NSWindow.willCloseNotification, object: nil)
        c.addObserver(self, selector: #selector(screensChanged),
                      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func windowBecameKey(_ n: Notification) {
        guard let w = n.object as? NSWindow, isSettingsWindow(w), !previewing else { return }
        settingsVisible = true
        lowerBelowSettings()
    }

    @objc private func windowResignedKey(_ n: Notification) {
        guard let w = n.object as? NSWindow, isSettingsWindow(w) else { return }
        // 设置窗口失焦（用户切回视频/浏览器）：立刻恢复浮层置顶，别让字幕消失在设置窗口后面。
        restoreLevel()
    }

    @objc private func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, isSettingsWindow(w) else { return }
        settingsVisible = false
        restoreLevel()
    }

    @objc private func screensChanged() {
        guard isVisible else { return }
        updateCanvas(force: true)
        scheduleReconcile()
    }

    /// 设置窗口可见/聚焦状态同步。设置窗口在前台时把浮层压到设置窗口下方；失焦或关闭恢复置顶。
    public func setSettingsVisible(_ visible: Bool) {
        settingsVisible = visible
        if visible {
            if !previewing && !hasDisplayableContent { lowerBelowSettings() }
        } else {
            restoreLevel()
        }
    }

    /// 显式预览（预览浮层 / 菜单「预览字幕样式」）：压到最上层并显示；结束恢复设置让位规则。
    public func setPreviewing(_ active: Bool) {
        previewing = active
        if active {
            awaitingReplacement = false
            clearOutgoing(reason: "preview")
            raiseAboveSettings()
        } else if settingsVisible, let w = visibleSettingsWindow, w.isKeyWindow {
            lowerBelowSettings()
        }
    }

    private func lowerBelowSettings() {
        // 正在显示字幕（翻译中、演示、预览）时不让位：用户要求翻译过程中的字幕要能压在设置窗口之上。
        guard !previewing, !hasDisplayableContent,
              let panel, panel.isVisible,
              let w = visibleSettingsWindow, w.isKeyWindow else { return }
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

    private func raiseAboveSettings() {
        guard isVisible, let panel else { return }
        loweredForSettings = false
        applyLevel()
        panel.orderFrontRegardless()
    }

    // MARK: 生命周期

    public override init() {
        super.init()
        watchSettingsWindow()
    }

    public func show() {
        let panel = ensurePanel()
        if host == nil { buildHost() }
        applyLevel()
        updateCanvas(force: true)
        panel.orderFrontRegardless()
        // 设置窗口聚焦且不是显式预览时，只有空浮层才让位；有字幕（翻译中）始终压在最上层。
        if settingsVisible && !previewing && !hasDisplayableContent { lowerBelowSettings() }
        syncHitRegion()
        scheduleReconcile()
    }

    public func hide() {
        hideHitPanel()
        panel?.orderOut(nil)
        panel?.ignoresMouseEvents = true
        resetStage()
    }

    public func toggle() {
        if isVisible { hide() } else { show() }
    }

    /// 内容快照（文本 / 临时态 / 积压透明度）。相等就跳过，避免多余重排。
    /// 上一句（老块）的补翻/复核回填也走这里：文字变了原地换字并重新计可读时间。
    public func apply(_ content: OverlayContent) {
        guard self.content != content else { return }
        let hadContent = hasDisplayableContent
        if content.readingID != self.content.readingID {
            promotingVisibleSource = self.content.pendingSources.contains { $0.id == content.readingID }
        }
        self.content = content
        // 翻译中从「空屏」变成有新字幕：仅在浮层本来就显示时从设置窗口后面抬回来置顶。
        // 根因修复：浮层隐藏（字幕开关关）时绝不能因新字幕到达 orderFrontRegardless 把浮层复活。
        if isVisible && !hadContent && hasDisplayableContent && settingsVisible && !previewing {
            raiseAboveSettings()
        }
        contentDidChange()
    }

    private var promotingVisibleSource = false

    private var previousIsCurrent: Bool {
        if let id = content.readingID { return id == content.previousReadingID }
        if let key = content.utteranceKey { return key == content.previousUtteranceKey }
        // 无身份的兼容输入只能比较同来源的完整原文。
        return content.previousUtteranceKey == nil && !content.source.isEmpty
            && content.origin == content.previousOrigin && content.source == content.previousSource
    }

    /// 老块补翻/复核回填：原地改字、改灰/白；文字变了就从此刻起重新补足可读时间再淡出。
    private func syncOldWithContent() {
        guard !awaitingReplacement, clearStart == nil, style.hold.keepPrevious else { return }
        let c = content
        // 清屏瞬间宿主会分几步清空 current/previous；只接受「当前句仍在屏上」的正常回填。
        guard !(c.target.isEmpty && c.source.isEmpty) else { return }
        guard !previousIsCurrent, !(c.previousTarget.isEmpty && c.previousSource.isEmpty) else {
            clearOutgoing(reason: "laneReturn")
            return
        }
        if waitingForPreviousTarget, let previous = blockSpec(previous: true), !previous.isEmpty {
            waitingForPreviousTarget = false
            guard oldFrameInScreen(previous) != nil else { clearOutgoing(reason: "nofit"); return }
            stage.outgoing = previous
            armOldTiming(shownFor: 0, need: style.holdSeconds(target: previous.lines.target,
                                                               source: previous.lines.source),
                         at: Date(), reason: "old-update")
            return
        }
        guard let old = stage.outgoing else { return }
        var updated = old
        // 保留旧块的几何和背景，但显示开关必须同时作用到新旧两块。
        updated.style.showTarget = style.showTarget
        updated.style.showSource = style.showSource
        updated.lines = updated.style.lines(target: c.previousTarget, source: c.previousSource)
        updated.origin = c.previousOrigin
        updated.provisional = c.previousProvisional
        updated.degraded = c.previousDegraded
        guard !updated.isEmpty else {
            if !old.lines.source.isEmpty && !style.showSource {
                clearOutgoing(reason: "sourceHidden")
                waitingForPreviousTarget = style.showTarget && !c.previousSource.isEmpty
            }
            return
        }
        let linesChanged = updated.lines != old.lines || updated.origin != old.origin
        let colorChanged = updated.provisional != old.provisional || updated.degraded != old.degraded
        if linesChanged {
            let now = Date()
            let need = updated.style.holdSeconds(target: updated.lines.target,
                                                 source: updated.lines.source)
            stage.outgoing = updated
            stage.outgoingAlpha = 1
            if animDebug {
                Log.write(String(format: "animprobe: old-update text=1 need=%.2f", need)
                          + " t=\(Int(now.timeIntervalSince1970 * 1000))")
            }
            armOldTiming(shownFor: 0, need: need, at: now, reason: "old-update")
            if oldFrameInScreen(updated) == nil {
                clearOutgoing(reason: "nofit")
            }
        } else if colorChanged {
            stage.outgoing = updated
            if animDebug {
                Log.write("animprobe: old-update text=0 color=1")
            }
        }
    }

    /// 样式快照。样式变化：重算画布（只有定位设置/屏幕变了才会真正动窗口）+ 重建当前块规格。
    public func applyStyle(_ style: SubtitleStyle) {
        self.style = style
        styleDidChange()
    }

    /// 样式改了:重算画布（只有定位设置/屏幕变了才会真正动窗口）+ 重建当前块规格。
    public func styleDidChange() {
        guard isVisible else { return }
        updateCanvas()
        scheduleReconcile()
    }

    /// 文本 / 状态变了:不重排窗口、不动几何,只在下一个 runloop 合并一次 reconcile。
    public func contentDidChange() {
        guard isVisible else { return }
        scheduleReconcile()
    }

    /// 兼容旧调用名：等价于 styleDidChange / reconcile。
    public func relayout(force: Bool) {
        guard isVisible else { return }
        if force { updateCanvas(force: true) }
        scheduleReconcile()
    }

    // MARK: 换块事件

    /// 新句将要替换屏上这一块（宿主 pushCurrentUp 开头调用；协议名 `beginReplaceBlock`）。
    ///
    /// - shownFor：这一句「已完整显示多久」（秒），用来算老块上移后还要保持清晰多久。
    /// 浮层在这一刻之后的下一次 reconcile 里冻结「此刻屏幕上显示的那一整块」（含它此刻的灰色状态）；
    /// 出现新句内容时：新块在主位置 0→1 淡入，老块一帧上移到新块正上方（底边 +8pt），
    /// 保持清晰到「读完所需时间 − 已完整显示多久」满足，再按 oldFadeDuration 淡出并移除。
    public func beginReplaceBlock(shownFor: Double = 0) {
        guard isVisible, !previewing else { return }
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
            self.syncHitRegion()
            self.logScreenUpdate()
        }
    }

    private func blockSpec(previous: Bool = false) -> OverlayBlockSpec? {
        let source = previous ? content.previousSource : content.source
        let target = previous ? content.previousTarget : content.target
        let frozen = previous ? stage.current : nil
        var style = frozen?.style ?? self.style
        style.showTarget = self.style.showTarget
        style.showSource = self.style.showSource
        var lines = style.lines(target: target, source: source)
        // The queued sources are rendered with the source font and included in
        // normal TextKit layout. They never become part of the outgoing pair.
        if !previous, style.showSource, !content.pendingSources.isEmpty {
            lines.source = ([lines.source] + content.pendingSources.map(\.label))
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        // 只看译文时，原文先到仍表示新句。空块只为上方老句预留一行高度，
        // 不画背景、不接收鼠标；首份译文回来后原位填入。真正清屏时 source 也为空。
        let waitingForTarget = !previous && style.showTarget && !style.showSource && !source.isEmpty
            && style.transition.mode == .fade && style.hold.keepPrevious
        guard !lines.isEmpty || waitingForTarget else { return nil }
        return OverlayBlockSpec(lines: lines,
                                origin: previous ? content.previousOrigin : content.origin,
                                provisional: previous ? content.previousProvisional : content.targetIsProvisional,
                                degraded: previous ? content.previousDegraded : content.degraded,
                                backgroundOpacityMultiplier: frozen?.backgroundOpacityMultiplier ?? content.backlogAlpha,
                                style: style,
                                screenWidth: frozen?.screenWidth ?? canvasWidth())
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
        let desired = blockSpec()
        // 过渡可以比翻译本身更慢。灰字首稿到达时，从当前透明度迅速完成剩余淡入。
        defer {
            if let d = desired, d.provisional, !d.lines.target.isEmpty, let start = curFadeStart {
                let now = Date()
                if curFadeDur - now.timeIntervalSince(start) > 0.12 {
                    curFadeFrom = stage.currentAlpha
                    curFadeStart = now
                    curFadeDur = 0.12
                }
            }
        }

        if animDebug {
            Log.write(String(format: "animprobe: ev reconcile awaiting=%d cut=%d desired=%d stageCur=%d a=%.3f",
                                             awaitingReplacement ? 1 : 0, cut ? 1 : 0, desired == nil ? 0 : 1,
                                             stage.current == nil ? 0 : 1, stage.currentAlpha))
        }

        if !style.hold.keepPrevious || previousIsCurrent {
            clearOutgoing(reason: "keepPrevOff")
        }
        if previousIsCurrent { awaitingReplacement = false }

        if awaitingReplacement {
            awaitingReplacement = false
            let shownFor = pendingShownFor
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
                // 换句之后没有新内容（清屏）：当前块 + 上方老块一起淡出
                startClear(style: style)
                return
            }
            // ---- 老句上移 + 读够再慢慢消失 ----
            // 新块在主位置按最终大小 0→1 淡入；老块（切换前那一整块冻结快照）一帧移到新块正上方
            // （底边贴新块顶边 + 8pt），先保持清晰到剩余可读时间满足，再按 oldFadeDuration 淡出。
            // 定稿、补翻与下一句可能合并到同一帧。优先使用刚交接的文本，
            // 沿用老块样式，避免把上一帧的残句甚至空块冻结到上方。
            var oldSpec = blockSpec(previous: true)
            waitingForPreviousTarget = style.hold.keepPrevious && style.showTarget && !style.showSource
                && oldSpec == nil && !content.previousSource.isEmpty
            // 连续两句都在等译文时，不能用空的上一句挤掉仍可读的上方字幕。
            if waitingForPreviousTarget, stage.current?.isEmpty == true, d.isEmpty,
               let readable = stage.outgoing, readable.lines.source.isEmpty {
                oldSpec = readable
            }
            stopAllAnimations()
            let now = Date()
            stage.current = d
            // A source already visible in the queue must not blink on promotion.
            stage.currentAlpha = promotingVisibleSource ? 1 : 0
            curFadeStart = promotingVisibleSource ? nil : now
            curFadeDur = style.transition.clampedDuration
            curFadeFrom = stage.currentAlpha
            promotingVisibleSource = false
            if style.hold.keepPrevious, let old = oldSpec {
                let need = old.style.holdSeconds(target: old.lines.target, source: old.lines.source)
                let hold = max(0, need - shownFor)
                stage.outgoing = old
                stage.outgoingAlpha = 1
                if oldFrameInScreen(old) == nil {
                    // 顶到可用区域上边放不下：老块不保留，避免叠字/跑出屏幕。
                    clearOutgoing(reason: "nofit")
                } else {
                    if animDebug {
                        Log.write(String(format: "animprobe: old-shift shownFor=%.2f need=%.2f hold=%.2f gap=%.0f",
                                         shownFor, need, hold, Double(SubtitleMetrics.oldBlockGap))
                                  + " t=\(Int(now.timeIntervalSince1970 * 1000))")
                    }
                    armOldTiming(shownFor: shownFor, need: need, at: now, reason: "shift")
                }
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
            // 与当前块同帧合并回填，避免读取上一句逐字段更新的中间状态。
            syncOldWithContent()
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
                // 空屏 → 新块出现（首次显示 / 预览）：只淡入；老块立即移除（同屏最多两块，新句优先）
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
                // 上方老块保持冻结内容与计时；它随当前块变高瞬时上让（几何每帧重算）。
                stage.current = d
                if !d.isEmpty, stage.outgoingPhase == "hold" { ensureAnimTimer() }
                if stage.outgoing != nil, let old = stage.outgoing, oldFrameInScreen(old) == nil {
                    // 当前块变高后上方放不下老块：提前移除，避免叠字/出界。
                    clearOutgoing(reason: "nofit")
                }
                logTick("update")
            }
            return
        }

        // desired == nil：清屏（当前块 + 上方老块一起淡出，不再等阅读时间）
        if clearStart == nil, stage.current != nil || stage.outgoing != nil {
            startClear(style: style)
        }
    }

    /// 安排老块「保持清晰 → 淡出」计时；hold <= 0 时立即开始淡出。
    private func armOldTiming(shownFor: Double, need: Double, at now: Date, reason: String) {
        let hold = max(0, need - shownFor)
        oldHoldNeed = need
        oldHoldShownFor = shownFor
        oldFadeStart = nil
        oldFadeFrom = 1
        stage.outgoingAlpha = 1
        if hold > 0 || stage.current?.isEmpty == true {
            oldHoldUntil = now.addingTimeInterval(hold)
            stage.outgoingPhase = "hold"
            if animDebug {
                Log.write(String(format: "animprobe: old-hold rem=%.0f shownFor=%.2f need=%.2f reason=%@",
                                 hold * 1000, shownFor, need, reason))
            }
        } else {
            oldHoldUntil = nil
            beginOldFade(at: now)
        }
        ensureAnimTimer()
    }

    /// 老块保持到点（或已经读够）后开始按 oldFadeDuration 淡出。
    private func beginOldFade(at now: Date) {
        guard stage.outgoing != nil else { return }
        let dur = style.transition.clampedOldFadeDuration
        oldHoldUntil = nil
        oldFadeStart = now
        oldFadeDur = dur
        oldFadeFrom = stage.outgoingAlpha
        stage.outgoingPhase = "fade"
        if animDebug {
            Log.write(String(format: "animprobe: old-fade begin dur=%.2f rem=%.0f", dur, dur * 1000)
                      + " t=\(Int(now.timeIntervalSince1970 * 1000))")
        }
        ensureAnimTimer()
    }

    /// 移除正在保持/淡出的老块（淡出结束 / 被新过渡顶掉 / 上方放不下）。
    private func clearOutgoing(reason: String) {
        waitingForPreviousTarget = false
        guard stage.outgoing != nil else { return }
        stage.outgoing = nil
        stage.outgoingAlpha = 0
        stage.outgoingPhase = "none"
        oldHoldUntil = nil
        oldFadeStart = nil
        oldFadeFrom = 1
        if animDebug {
            Log.write("animprobe: old-remove reason=\(reason) t=\(Int(Date().timeIntervalSince1970 * 1000))")
        }
    }

    /// 清屏：当前块与上方老块一起按 transition.duration 淡出（不等老块阅读时间）。
    private func startClear(style: SubtitleStyle) {
        waitingForPreviousTarget = false
        guard stage.current != nil || stage.outgoing != nil else { return }
        stopAnimTimerOnly()
        curFadeStart = nil
        oldHoldUntil = nil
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
    public static func easeInOut(_ t: Double) -> Double {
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
        clearStart = nil
        oldHoldUntil = nil
        oldFadeStart = nil
        oldFadeFrom = 1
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
                oldHoldUntil = nil
                oldFadeStart = nil
                clearStart = nil
                logTick("done")
                stopAnimTimerOnly()
                syncHitRegion()
            } else {
                logTick("tick")
                syncHitRegion()
            }
            return
        }

        // 当前块淡入（只动不透明度）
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

        // 老块：hold 保持 a=1 等读完；到点后 fade 按 oldFadeDuration 淡出
        if stage.outgoing != nil {
            if stage.outgoingPhase == "hold" {
                if stage.current?.isEmpty == true {
                    // 等待新译文期间没有动画，停止空转。新句可见时由 reconcile 恢复计时。
                    stage.outgoingAlpha = 1
                } else if oldHoldUntil.map({ now < $0 }) ?? false {
                    stage.outgoingAlpha = 1
                    active = true
                } else {
                    stage.outgoingAlpha = 1
                    beginOldFade(at: now)
                    active = true
                }
            } else if stage.outgoingPhase == "fade" {
                if let fs = oldFadeStart {
                    let p = min(1, max(0, now.timeIntervalSince(fs) / oldFadeDur))
                    let e = Self.easeInOut(p)
                    stage.outgoingAlpha = oldFadeFrom * (1 - e)
                    if p >= 1 {
                        clearOutgoing(reason: "faded")
                    } else {
                        active = true
                    }
                } else {
                    // 兜底：清屏以外的 fade 阶段一定需要淡出起点
                    beginOldFade(at: now)
                    active = true
                }
            }
        }

        logTick(active ? "tick" : "done")
        // 命中窗口跟手：当前块淡入越过可见阈值后补一次同步（reconcile 当下 alpha=0 会被 guard 跳过）；
        // 只在“该显/该隐”与现状不一致时才动窗口，不做每帧窗口操作。
        syncHitRegionIfNeeded()
        if !active { stopAnimTimerOnly() }
    }

    private func syncHitRegionIfNeeded() {
        let hasVisibleCurrent = (stage.current.map { !$0.isEmpty } ?? false) && stage.currentAlpha > 0.01
        let shouldShow = isVisible && !clickThrough && hasVisibleCurrent
        let isShown = hitPanel?.isVisible ?? false
        if shouldShow != isShown { syncHitRegion() }
    }

    private func resetStage() {
        hideHitPanel()
        stopAllAnimations()
        pendingReconcile = false
        awaitingReplacement = false
        waitingForPreviousTarget = false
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
        // 主画布永远不接收鼠标；命中区由独立 hitPanel 按块矩形承担（空白处自然穿透）。
        panel.ignoresMouseEvents = true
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
    public func updateCanvas(force: Bool = false) {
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
        let screens = NSScreen.screens
        let available = screens.compactMap(displayID)
        let mainID = NSScreen.main.flatMap(displayID)
        let saved = (UserDefaults.standard.object(forKey: "subtitleDisplayID") as? NSNumber)?.uint32Value
        if saved != lastSavedDisplayID {
            lastSavedDisplayID = saved
            boundScreenID = saved
        }
        let chosen = ScreenBindingPolicy.resolve(boundID: boundScreenID,
                                                 savedID: saved,
                                                 availableIDs: available,
                                                 mainID: mainID)
        let screen = screens.first(where: { displayID($0) == chosen })
            ?? NSScreen.main
            ?? screens.first
            ?? NSScreen()
        if let id = displayID(screen) {
            boundScreenID = id
        }
        return screen
    }

    private func displayID(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// 当前块在主位置（屏幕坐标，AppKit，原点左下）的矩形。
    private func blockRectInScreen(_ spec: OverlayBlockSpec, canvas: NSRect? = nil) -> CGRect {
        let area = canvas ?? canvasFrame
        let maxW = spec.style.position.maxWidth(forAreaWidth: area.width)
        let size = SubtitleMetrics.fixedBox(style: spec.style, lines: spec.lines,
                                            maxWidth: maxW, screenWidth: spec.screenWidth,
                                            origin: spec.origin, degraded: spec.degraded)
        return SubtitleMetrics.blockFrame(style: spec.style, size: size, in: area)
    }

    /// 老块在屏幕坐标里的矩形：贴当前块顶边 + 8pt（当前块变高时瞬时上让）；
    /// 顶到可用区域上边放不下返回 nil（调用方据此不保留老块）。
    private func oldFrameInScreen(_ old: OverlayBlockSpec) -> CGRect? {
        guard let cur = stage.current else { return nil }
        let area = canvasFrame
        let maxW = old.style.position.maxWidth(forAreaWidth: area.width)
        let size = SubtitleMetrics.fixedBox(style: old.style, lines: old.lines,
                                            maxWidth: maxW, screenWidth: old.screenWidth,
                                            origin: old.origin, degraded: old.degraded)
        let curFrame = blockRectInScreen(cur, canvas: area)
        return SubtitleMetrics.oldBlockFrame(oldStyle: old.style, oldSize: size,
                                             currentFrame: curFrame, in: area)
    }

    // MARK: 鼠标命中区（事件驱动：独立命中窗口只覆盖当前字幕块，空白处永远穿透）
    //
    // 根因修复（RC-7）：原实现 30Hz 轮询 NSEvent.mouseLocation 翻转整窗 ignoresMouseEvents，
    // 进入/离开块边界存在 ≤33ms 竞态且轮询耗主线程。现在主画布永远 ignoresMouseEvents=true，
    // 另建无内容、透明、非激活的 hitPanel，frame 精确等于当前块（外扩 2pt）：
    //   · clickThrough=true 或空屏/淡出结束 → hitPanel 隐藏/穿透；
    //   · clickThrough=false 且有可见块 → hitPanel 显示并接收该矩形内的鼠标/拖动事件；
    //   · 空白区域没有窗口拦截，点击自然落到下面的播放器/应用。

    private func ensureHitPanel() -> NSPanel? {
        if let hitPanel { return hitPanel }
        guard let panel else { return nil }
        let hp = NSPanel(contentRect: .zero,
                         styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        hp.level = panel.level
        hp.collectionBehavior = panel.collectionBehavior
        hp.isOpaque = false
        hp.backgroundColor = .clear
        hp.hasShadow = false
        hp.ignoresMouseEvents = true
        hp.becomesKeyOnlyIfNeeded = true
        hp.hidesOnDeactivate = false
        hp.isMovable = false
        hp.isMovableByWindowBackground = false
        hp.isReleasedWhenClosed = false
        hp.animationBehavior = .none
        let v = OverlayHitView(frame: .zero)
        v.onDragBegan = { [weak self] p in self?.dragBegan(at: p) ?? false }
        v.onDragMoved = { [weak self] d in self?.dragMoved(by: d) }
        v.onDragEnded = { [weak self] in self?.dragEnded() }
        hp.contentView = v
        hitPanel = hp
        return hp
    }

    private func hideHitPanel() {
        hitPanel?.orderOut(nil)
        hitPanel?.ignoresMouseEvents = true
    }

    /// 事件/布局变化时同步命中窗口（不是定时轮询）。
    private func syncHitRegion() {
        guard isVisible, !clickThrough, let panel,
              let cur = stage.current, !cur.isEmpty, stage.currentAlpha > 0.01 else {
            hideHitPanel()
            return
        }
        guard let hp = ensureHitPanel() else { return }
        let frame = blockRectInScreen(cur).insetBy(dx: -2, dy: -2)
        let clipped = frame.intersection(canvasFrame.isEmpty ? frame : canvasFrame)
        guard clipped.width > 1, clipped.height > 1 else {
            hideHitPanel()
            return
        }
        if hp.frame != clipped { hp.setFrame(clipped, display: false) }
        hp.level = panel.level
        hp.ignoresMouseEvents = false
        if panel.isVisible {
            hp.order(.above, relativeTo: panel.windowNumber)
        } else {
            hp.orderFrontRegardless()
        }
    }

    /// 鼠标是否落在某一可见块上（含 2pt 外扩）。拖动进行中恒为 true。
    private func mouseHitsBlock(_ p: NSPoint) -> Bool {
        if dragActive { return true }
        return hitRects().contains { $0.contains(p) }
    }

    /// 可见块（当前块 / 上方老块）在屏幕坐标里的矩形，四周外扩 2pt（供探针/拖动命中判定）。
    private func hitRects() -> [CGRect] {
        var out: [CGRect] = []
        if let cur = stage.current, !cur.isEmpty, stage.currentAlpha > 0.01 {
            out.append(blockRectInScreen(cur).insetBy(dx: -2, dy: -2))
        }
        if let old = stage.outgoing, !old.isEmpty, stage.outgoingAlpha > 0.01,
           let of = oldFrameInScreen(old) {
            out.append(of.insetBy(dx: -2, dy: -2))
        }
        return out
    }

    /// 验收探针用（RTCAP_MOUSEPROBE）：给一个点，回答「此刻它算不算落在字幕块上」。
    public func probeMouseHits(_ p: NSPoint) -> Bool { mouseHitsBlock(p) }

    /// 探针用：当前块不透明度（只读；给动效探针决定「淡入到一半再清屏」的时机，避免固定 sleep 的竞态）。
    public var probeCurrentAlpha: Double { Double(stage.currentAlpha) }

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
        let oldFrame: CGRect? = stage.outgoing.flatMap { oldFrameInScreen($0) }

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

        let now = Date()
        let rem: Double
        if stage.outgoing != nil, stage.outgoingPhase == "hold", let until = oldHoldUntil {
            rem = max(0, until.timeIntervalSince(now))
        } else if stage.outgoing != nil, let fs = oldFadeStart {
            rem = max(0, oldFadeDur - now.timeIntervalSince(fs))
        } else {
            rem = 0
        }
        // 空的译文占位只参与布局，不计为屏幕上可见的块。
        let blocks = (stage.current?.isEmpty == false ? 1 : 0)
            + (stage.outgoing?.isEmpty == false && oldFrame != nil ? 1 : 0)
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
                screenWidth: cur.screenWidth, origin: cur.origin, degraded: cur.degraded)
            box = "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))"
        }
        let prov = (cur?.provisional ?? false) ? 1 : 0
        let queued = content.pendingSources.map { String($0.id) }.joined(separator: ",")
        let reading = "id=\(content.readingID ?? 0) prev=\(content.previousReadingID ?? 0) prevTgt=\(stage.outgoing?.lines.target.count ?? 0) prevSrc=\(stage.outgoing?.lines.source.count ?? 0) queued=\(queued)"
        let sig = "\(tgt)/\(src)/\(prov)/\(box)/\(reading)"
        guard sig != lastScreenSig else { return }
        lastScreenSig = sig
        // 注意：不能用 String(format: "%d") 传 Swift Int（64 位被 %d 截成 Int32 → 时间戳变成负数）→ 直接插值
        Log.write("screenupd: t=\(t) tgt=\(tgt) src=\(src) prov=\(prov) box=\(box) \(reading)")
    }
}

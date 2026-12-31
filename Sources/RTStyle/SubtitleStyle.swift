import AppKit
import SwiftUI
import Foundation
import RTModel

// MARK: - 颜色

public struct RGBA: Codable, Equatable, Hashable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    public static let black = RGBA(r: 0, g: 0, b: 0, a: 0.62)
    public static let white = RGBA(r: 1, g: 1, b: 1, a: 1)

    public var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    public var color: Color {
        Color(nsColor: nsColor)
    }
}

// MARK: - 液态玻璃底色浓度（《液态玻璃-程序坞效果修复方案》2026-12-28）
//
// 背景不透明度在液态玻璃下语义为「底色浓度」：0.2 → 黑 0%，1.0 → 黑 12%（线性 (opacity-0.2)/0.8 × 0.12）。
// 2026-12-28 用户反馈「背景灰蒙蒙」后下调上限并让 0.2 档完全清透；只影响系统玻璃的 tint 层，不衰减玻璃本体。
public enum LiquidGlassMetrics {
    public static let maxTintAlpha: Double = 0.12
    public static func tintAlpha(forOpacity opacity: Double) -> Double {
        let clamped = min(max(opacity, 0.2), 1.0)
        return (clamped - 0.2) / 0.8 * maxTintAlpha
    }
}

// MARK: - 样式

/// 字幕块背景类型（2026-12-27 设置精简：毛玻璃 / 液态玻璃 / 无背景）。
///
/// 旧配置里的 `solid`（纯色）在 `BackgroundStyle.init(from:)` 里迁移成 `liquidGlass`；
/// 配置枚举的原值不再有 solid，其它旧字段照常解码但不参与渲染。
public enum BackgroundKind: String, Codable, CaseIterable, Sendable {
    case blur, liquidGlass, none

    public var label: String {
        switch self {
        case .blur: return "毛玻璃"
        case .liquidGlass: return "液态玻璃"
        case .none: return "无背景"
        }
    }
}

/// 毛玻璃的厚度档位。
///
/// SwiftUI 的 `Material` 没有可调的模糊半径,只有四档系统材质;
/// 与其自绘(会失去系统对壁纸/暗色的自适应),不如把四档暴露出来,
/// 再配合背景色不透明度控制浓淡。
public enum MaterialLevel: String, Codable, CaseIterable, Sendable {
    case ultraThin, thin, regular, thick

    public var label: String {
        switch self {
        case .ultraThin: return "很薄"
        case .thin:      return "薄"
        case .regular:   return "标准"
        case .thick:     return "厚"
        }
    }
}

public struct BackgroundStyle: Codable, Equatable, Sendable {
    public var kind: BackgroundKind = .blur
    public var color: RGBA = .black
    /// 2026-12-28《液态玻璃-程序坞效果修复方案》：新用户默认圆角 22（接近胶囊/Dock 玻璃条）；
    /// 旧配置里已存的 cornerRadius 照常解码，不强制改，可在设置里调 / 恢复默认。
    public var cornerRadius: Double = 22
    public var paddingH: Double = 14
    public var paddingV: Double = 8
    /// 「模糊与透光」:越高越模糊、越不透光。映射到系统材质档位,
    /// 再用底色透明度做连续微调,避免四档跳变。
    public var blurAmount: Double = 0.25
    /// 「颜色深浅」:只调底色浓淡,不影响模糊与厚度。
    public var colorDepth: Double = 0.6
    /// 「厚度」:在同样颜色下显得更实、更沉。与"深浅"分开,便于单独微调。
    public var thickness: Double = 0.4
    /// 「自动设置」:开启后三条滑块置灰,由「外观」一条统一驱动。
    public var autoAppearance: Bool = false
    /// 自动模式下的「外观」总控(0…1)。
    public var appearance: Double = 0.5

    /// 兼容旧配置的字段(不再参与渲染)
    public var blurStrength: Double = 0.25

    /// 实际参与渲染的三个值（2026-12-27 设置精简：`autoAppearance` / 「外观」/「颜色深浅」/「厚度」
    /// 这些控件已删，旧字段照常解码但不生效 —— 固定用 blurAmount / colorDepth / thickness 的现值）。
    private var resolved: (blur: Double, depth: Double, thickness: Double) {
        (blurAmount, colorDepth, thickness)
    }

    /// 参与渲染的模糊强度(供视图读取)
    public var resolvedBlur: Double { resolved.blur }
    public var resolvedDepth: Double { resolved.depth }
    public var resolvedThickness: Double { resolved.thickness }
    /// 旧配置里的档位(仅用于解码迁移,不再参与渲染)
    public var material: MaterialLevel = .ultraThin

    /// 按强度取系统材质档位。
    public var effectiveMaterial: MaterialLevel {
        switch resolvedBlur {
        case ..<0.25: return .ultraThin
        case ..<0.5:  return .thin
        case ..<0.75: return .regular
        default:      return .thick
        }
    }

    /// 叠加色的实际透明度:强度越高越实。底色固定黑（`RGBA.black`，a = 0.62；「背景颜色」控件已删）,
    /// 与「颜色深浅 / 厚度」相乘 —— 强度 0 时几乎只剩材质,强度 1 时接近纯色。
    public var effectiveOverlayAlpha: Double {
        let depth = 0.35 + 0.65 * min(max(resolvedDepth, 0), 1)
        let thick = 0.55 + 0.45 * min(max(resolvedThickness, 0), 1)
        return RGBA.black.a * depth * thick
    }

    public init() {}

    /// 手写解码:旧配置里没有 material,合成实现会 keyNotFound 把整份样式丢掉。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BackgroundStyle()
        // 2026-12-27：kind 读原始字符串 —— 旧值 "solid"（纯色）→ 液态玻璃；未知值 → 毛玻璃（不报错）
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "blur"
        switch rawKind {
        case "liquidGlass": kind = .liquidGlass
        case "none":        kind = .none
        case "solid":       kind = .liquidGlass
        default:            kind = .blur
        }
        color = try c.decodeIfPresent(RGBA.self, forKey: .color) ?? d.color
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? d.cornerRadius
        paddingH = try c.decodeIfPresent(Double.self, forKey: .paddingH) ?? d.paddingH
        paddingV = try c.decodeIfPresent(Double.self, forKey: .paddingV) ?? d.paddingV
        material = try c.decodeIfPresent(MaterialLevel.self, forKey: .material) ?? d.material
        blurAmount = try c.decodeIfPresent(Double.self, forKey: .blurAmount) ?? blurStrength
        colorDepth = try c.decodeIfPresent(Double.self, forKey: .colorDepth) ?? colorDepth
        thickness = try c.decodeIfPresent(Double.self, forKey: .thickness) ?? thickness
        autoAppearance = try c.decodeIfPresent(Bool.self, forKey: .autoAppearance) ?? autoAppearance
        appearance = try c.decodeIfPresent(Double.self, forKey: .appearance) ?? appearance
        if let strength = try c.decodeIfPresent(Double.self, forKey: .blurStrength) {
            blurStrength = min(max(strength, 0), 1)
            if c.contains(.blurAmount) == false { blurAmount = blurStrength }
        } else {
            // 旧配置只有四档:映射成强度中位值,用户再拖滑块就是连续的
            switch material {
            case .ultraThin: blurStrength = 0.15
            case .thin:      blurStrength = 0.4
            case .regular:   blurStrength = 0.65
            case .thick:     blurStrength = 0.9
            }
        }
    }
}

public struct FontStyle: Codable, Equatable, Sendable {
    public var family: String = ""          // 空 = 系统字体
    public var weight: Int = 5              // 1…9
    public var targetScale: Double = 1.0    // 译文相对字号
    public var sourceScale: Double = 1.0    // 原文相对字号(与译文统一;要小一号可在设置里调)
}

public struct PositionStyle: Codable, Equatable, Sendable {
    public enum Anchor: String, Codable, CaseIterable, Sendable {
        case topLeft, topCenter, topRight
        case midLeft, center, midRight
        case bottomLeft, bottomCenter, bottomRight

        public var label: String {
            switch self {
            case .topLeft: return "左上"; case .topCenter: return "上中"; case .topRight: return "右上"
            case .midLeft: return "左中"; case .center: return "居中"; case .midRight: return "右中"
            case .bottomLeft: return "左下"; case .bottomCenter: return "下中"; case .bottomRight: return "右下"
            }
        }

        public var alignX: HorizontalAlignment {
            switch self {
            case .topLeft, .midLeft, .bottomLeft: return .leading
            case .center, .topCenter, .bottomCenter: return .center
            case .topRight, .midRight, .bottomRight: return .trailing
            }
        }

        /// 0 = 顶, 0.5 = 中, 1 = 底
        public var verticalFraction: Double {
            switch self {
            case .topLeft, .topCenter, .topRight: return 0
            case .midLeft, .center, .midRight: return 0.5
            case .bottomLeft, .bottomCenter, .bottomRight: return 1
            }
        }

        public var horizontalFraction: Double {
            switch self {
            case .topLeft, .midLeft, .bottomLeft: return 0
            case .center, .topCenter, .bottomCenter: return 0.5
            case .topRight, .midRight, .bottomRight: return 1
            }
        }
    }

    /// 字幕所在的位置。
    ///
    /// 屏幕(或可用区域)按 3×3 等分成九格,`anchor` 选出其中一格;
    /// `offsetX` / `offsetY` 是**字幕中心在这一格内的相对位置**:
    /// 0 = 格的左/下边界,0.5 = 格中心,1 = 格的右/上边界。
    ///
    /// 这样偏移永远不会把字幕带到别的格里 —— 选「下中」就始终在下方中间那一格,
    /// 选「左下」就能贴到屏幕左下角。旧版本是「相对整屏 ±45% 微调」,
    /// 偏移大到可以直接跨过相邻格,和锚点表达的意思相互矛盾。
    public var anchor: Anchor = .bottomCenter
    /// 格内位置(0…1),不是相对整块屏幕
    public var offsetX: Double = 0.5
    public var offsetY: Double = 0.5
    public var maxWidthRatio: Double = 0.78
    /// 宽度随内容自适应。
    ///
    /// 打开时不使用「最大宽度」这条限制:面板宽度按文字实际宽度算,最多到可用区域
    /// (留 8pt 边距)。上一句只占一行,宽度被压窄就会截断 —— 自适应是最直接的解法。
    /// 关闭后回到按比例限宽,滑块可调。
    public var autoWidth: Bool = true
    /// 是否以整块屏幕为范围(允许压到菜单栏与 Dock 区域)
    public var includeSystemBars: Bool = false
    /// 位置模型版本:2 = 九宫格内定位。用于把旧配置迁移过来。
    public var layoutVersion: Int = 2

    /// 一格占屏幕宽/高的比例
    public static let columns = 3
    public static let rows = 3
    /// 距屏幕边缘的最小留白
    public static let edgeMargin: CGFloat = 8

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PositionStyle()
        anchor = try c.decodeIfPresent(Anchor.self, forKey: .anchor) ?? d.anchor
        offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX) ?? d.offsetX
        offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY) ?? d.offsetY
        maxWidthRatio = try c.decodeIfPresent(Double.self, forKey: .maxWidthRatio) ?? d.maxWidthRatio
        autoWidth = try c.decodeIfPresent(Bool.self, forKey: .autoWidth) ?? d.autoWidth
        includeSystemBars = try c.decodeIfPresent(Bool.self, forKey: .includeSystemBars) ?? false
        let version = try c.decodeIfPresent(Int.self, forKey: .layoutVersion) ?? 1

        if version < 2 {
            // 旧语义:相对整块区域的比例,基准是「按锚点对齐后的位置」。
            // 换算到新语义:基准换成格,一屏 = 三格,所以乘 3。
            // 例:下中锚点 offsetY = -0.45(贴底) → 0 + 3×(-0.45) = -1.35 → 夹到 0(格底)。
            offsetX = anchor.horizontalFraction + offsetX * Double(PositionStyle.columns)
            offsetY = (1 - anchor.verticalFraction) + offsetY * Double(PositionStyle.rows)
        }
        offsetX = min(max(offsetX, 0), 1)
        offsetY = min(max(offsetY, 0), 1)
        layoutVersion = 2
    }

    // MARK: 九宫格几何

    /// 面板可用的最大宽度。
    ///
    /// 自动:内容宽度为限,最多到可用区域(两侧各留 8pt);
    /// 手动:按 `maxWidthRatio` 取比例。
    public func maxWidth(forAreaWidth w: CGFloat, minimum: CGFloat = 200) -> CGFloat {
        let cap = w - PositionStyle.edgeMargin * 2
        let value = autoWidth ? cap : w * CGFloat(maxWidthRatio)
        return max(minimum, value)
    }

    /// 锚点对应的那一格。
    public func cell(in area: CGRect) -> CGRect {
        let w = area.width / CGFloat(PositionStyle.columns)
        let h = area.height / CGFloat(PositionStyle.rows)
        let col = Int((anchor.horizontalFraction * 2).rounded())      // 0 / 1 / 2
        let rowFromTop = Int((anchor.verticalFraction * 2).rounded()) // 0 顶 / 2 底
        // AppKit 原点在左下,所以「顶排」要从上往下数
        let minX = area.minX + w * CGFloat(col)
        let minY = area.maxY - h * CGFloat(rowFromTop + 1)
        return CGRect(x: minX, y: minY, width: w, height: h)
    }

    /// 字幕整块的中心点。
    ///
    /// 先按「格内相对位置」算中心,再把整块字幕夹回范围内 ——
    /// 字幕宽度常常大于一格,不夹的话选边角锚点会有一半跑到屏幕外。
    public func center(for size: CGSize, in area: CGRect) -> CGPoint {
        let cell = cell(in: area)
        let margin = PositionStyle.edgeMargin
        var cx = cell.minX + CGFloat(offsetX) * cell.width
        var cy = cell.minY + CGFloat(offsetY) * cell.height

        let minX = area.minX + margin + size.width / 2
        let maxX = area.maxX - margin - size.width / 2
        let minY = area.minY + margin + size.height / 2
        let maxY = area.maxY - margin - size.height / 2

        cx = minX <= maxX ? min(max(cx, minX), maxX) : area.midX
        cy = minY <= maxY ? min(max(cy, minY), maxY) : area.midY
        return CGPoint(x: cx, y: cy)
    }
}

public struct SizeStyle: Codable, Equatable, Sendable {
    public var fontSize: Double = 26
    public var lineSpacing: Double = 4
    public var maxLines: Int = 2
    /// 自动按当前字幕实际需要的行数扩展,关闭后使用 maxLines 固定上限。
    public var dynamicLines: Bool = true

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case fontSize, lineSpacing, maxLines, dynamicLines
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 26
        lineSpacing = try c.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? 4
        maxLines = try c.decodeIfPresent(Int.self, forKey: .maxLines) ?? 2
        // 老配置没有此项,升级后默认使用用户要求的动态行数。
        dynamicLines = try c.decodeIfPresent(Bool.self, forKey: .dynamicLines) ?? true
    }
}

// MARK: - 停留

/// 一条字幕在屏幕上待多久。
///
/// 做成「自动 / 固定」二选一,而不是只有一根滑块:自动要能表达
/// 「短句别赖着、长句别一闪而过」,固定要能表达「我就想每句都停 5 秒」。
/// 两者是两种意图,用一根滑块只能二选一地牺牲。
public enum HoldMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto, fixed

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动"
        case .fixed: return "固定"
        }
    }
}

public struct HoldStyle: Codable, Equatable, Sendable {
    /// 兼容旧样式文件与探针。用户设置由「切换方式」统一决定是否保留上一句。
    public var keepPrevious: Bool = true
    public var mode: HoldMode = .auto
    /// 固定模式下的停留时长(秒)。自动模式下不使用。
    public var seconds: Double = 4.0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(HoldMode.self, forKey: .mode) ?? .auto
        seconds = try c.decodeIfPresent(Double.self, forKey: .seconds) ?? 4.0
        keepPrevious = try c.decodeIfPresent(Bool.self, forKey: .keepPrevious) ?? true
    }
}

/// 新句替换旧句时的过渡方式（2026-12-27 第二版：老句上移、读够再慢慢消失）。
///
/// 过渡只作用于「字幕块」：新句在主位置淡入（只动不透明度），老句整块一帧移到新句正上方（不做滑动动画），
/// 窗口 frame 永不变，也不做 SwiftUI 布局动画。
///   cut  → 直接切换：按可见主行长度保留阅读时间，再一次换掉当前块
///   fade → 新句在主位置淡入（时长 = duration）；老句整块一帧上移到新句正上方 8pt、保持清晰到
///          「读完所需时间 − 已完整显示的时间」满足，再按 oldFadeDuration（默认 0.8s）淡出并移除。
///          配置枚举的原值仍是 fade（旧 style.json 兼容）；界面上的叫法改为「老句上移」。
public struct TransitionStyle: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// 单块直接切换，不叠放上一句。
        case cut
        /// 老句上移：换句时新句在原位淡入，老句整块一帧移到新句正上方，
        /// 保持清晰到读完所需时间满足后再淡出（配置原值仍叫 fade，旧配置兼容）。
        case fade

        public var label: String {
            switch self {
            case .cut: return "直接切换"
            case .fade: return "老句上移"
            }
        }
    }

    public var mode: Mode = .fade
    /// 配置版本:2 = 默认时长由 0.18 抬到 0.30。旧配置加载时一次性抬升。
    public var schemaVersion: Int = 2
    /// 过渡时长（界面「过渡时长」）：换句时新句在主位置淡入的时长（ease-in-out，只动不透明度）。
    public var duration: Double = 0.30
    /// 老句淡出时长（秒）：老句上移并读够后，按这个时长淡出并移除（默认 0.8，夹 0.3–2.0）。
    public var oldFadeDuration: Double = 0.8
    public static let minDuration = 0.08
    public static let maxDuration = 1.00
    public static let minOldFadeDuration = 0.3
    public static let maxOldFadeDuration = 2.0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TransitionStyle()
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? d.mode
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? d.duration
        oldFadeDuration = try c.decodeIfPresent(Double.self, forKey: .oldFadeDuration) ?? d.oldFadeDuration
        let schema = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        if schema < 2 {
            // 用户反馈"自动淡出淡入时间需要宽裕一些":旧配置里是 0.18,抬到 0.30。
            // 只做一次,之后用户自己拖到多少就保留多少。
            duration = max(duration, 0.30)
        }
        duration = min(max(duration, Self.minDuration), Self.maxDuration)
        oldFadeDuration = min(max(oldFadeDuration, Self.minOldFadeDuration), Self.maxOldFadeDuration)
        schemaVersion = 2
    }

    /// 夹到允许区间,越界值写进配置会让滑块顶到轨道外
    public var clampedDuration: Double { min(max(duration, Self.minDuration), Self.maxDuration) }
    public var clampedOldFadeDuration: Double {
        min(max(oldFadeDuration, Self.minOldFadeDuration), Self.maxOldFadeDuration)
    }
}

/// 字幕样式（2026-12-27 设置精简）。
///
/// 界面只保留：显示开关 / 背景类型（毛玻璃·液态玻璃·无背景）/ 背景不透明度 / 模糊强度 / 圆角 /
/// 停留与切换 / 位置行为 / 预设。**字号、行距、字重、字体、原文比例、三种颜色全部由代码自动决定**
///（见文件末尾 `extension SubtitleStyle` 的 auto 常量），这些旧字段照常解码、不再参与渲染，
/// 旧 style.json 加载不报错。
public struct SubtitleStyle: Codable, Equatable, Sendable {
    /// 底色(背景)的不透明度。只影响背景,不影响文字。
    /// 2026-12-28：新用户默认 0.35（液态玻璃下语义为底色浓度：0.2→黑 5%，1.0→黑 25%）。
    /// 旧配置里已存的值照常解码，不强制改。
    public var opacity: Double = 0.35
    public var background = BackgroundStyle()
    public var font = FontStyle()
    public var position = PositionStyle()
    public var size = SizeStyle()
    public var textColor: RGBA = .white
    public var sourceColor: RGBA = RGBA(r: 0.82, g: 0.85, b: 0.9, a: 0.75)
    /// 是否显示译文行。
    ///
    /// 和 `showSource` **各自独立**,四种组合都要能取到:
    /// 译文+原文(默认)、只看译文、只看原文(练听力/对照字幕组)、两行都不要。
    /// 不能做成"三选一"的单选,否则用户拿不到"只看原文"这种真实需求。
    public var showTarget: Bool = true
    /// 是否在译文下面再显示一行原文
    public var showSource: Bool = true
    /// 停留时长与「上一句是否留在上面」
    public var hold = HoldStyle()
    /// 新句替换旧句时的过渡方式与时长
    public var transition = TransitionStyle() {
        didSet {
            if transition.mode != oldValue.mode {
                hold.keepPrevious = transition.mode == .fade
            }
        }
    }
    /// 配置结构版本。3 = 所有行字号统一(原文比例也抬到 100%)。
    public var schemaVersion: Int = 3

    public static let `default` = SubtitleStyle()

    public init() {}

    /// 手写解码:旧版本的 style.json 里没有 showSource,
    /// 用合成的 `init(from:)` 会直接抛 keyNotFound,把用户存好的样式整份丢掉。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SubtitleStyle()
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? d.opacity
        // 旧文件里可能存过 0.15 之类低于下限的值,夹到范围内,
        // 否则滑块会把一个越界值画到轨道外面
        opacity = min(max(opacity, 0.2), 1.0)
        background = try c.decodeIfPresent(BackgroundStyle.self, forKey: .background) ?? d.background
        font = try c.decodeIfPresent(FontStyle.self, forKey: .font) ?? d.font
        position = try c.decodeIfPresent(PositionStyle.self, forKey: .position) ?? d.position
        size = try c.decodeIfPresent(SizeStyle.self, forKey: .size) ?? d.size
        textColor = try c.decodeIfPresent(RGBA.self, forKey: .textColor) ?? d.textColor
        sourceColor = try c.decodeIfPresent(RGBA.self, forKey: .sourceColor) ?? d.sourceColor
        showTarget = try c.decodeIfPresent(Bool.self, forKey: .showTarget) ?? true
        showSource = try c.decodeIfPresent(Bool.self, forKey: .showSource) ?? true
        hold = try c.decodeIfPresent(HoldStyle.self, forKey: .hold) ?? d.hold
        transition = try c.decodeIfPresent(TransitionStyle.self, forKey: .transition) ?? d.transition
        // 老版本把已移除的独立开关也写进了当前样式和预设。初始化时不会调用 didSet。
        hold.keepPrevious = transition.mode == .fade
        let schema = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        schemaVersion = 3
        if schema < 3 {
            // 用户要求"字幕字号不许跳动、所有行一致":原文行不再用 0.5/0.7 倍。
            // 一次性抬到 100%;之后仍可在设置里手动调小(那属于用户选择,不是跳动)。
            font.sourceScale = 1.0
            font.targetScale = 1.0
        }
    }

    // MARK: 停留时长

    /// 自动模式:按「读完这一行需要多久」估算。
    ///
    /// 基准 1.6 秒(眼睛落上去、认出这是一句新话)+ 每字 0.125 秒
    /// (约每秒 8 个汉字,低于均值 6–7 字/秒,给听不懂原文的人留余量)。
    /// 夹在 2.2–9 秒:太短等于没停留,太长会和下一句叠一大片。
    public static func autoHoldSeconds(chars: Int) -> Double {
        min(max(1.6 + Double(max(0, chars)) * 0.125, 2.2), 9.0)
    }

    /// 这一句该停多久。自动用主行(用户真正在看的那一行)的字数,固定直接取设定值。
    public func holdSeconds(target: String, source: String) -> Double {
        switch hold.mode {
        case .fixed:
            return min(max(hold.seconds, Self.minHold), Self.maxHold)
        case .auto:
            let main = showTarget && !target.isEmpty ? target : (showSource ? source : "")
            return Self.autoHoldSeconds(chars: main.count)
        }
    }

    /// 直接换句的最短阅读时间。只计可见主行，按实际已显示时间抵扣。
    /// 与静音后的消失时间分开，连续对白限制在 0.8–2.4 秒，避免积累延迟。
    public func minimumCutSeconds(target: String, source: String) -> Double {
        let main = showTarget && !target.isEmpty ? target : (showSource ? source : "")
        guard !main.isEmpty else { return 0 }
        return min(2.4, max(0.8, 0.6 + 0.055 * Double(main.count)))
    }

    /// 旧版「上一句停留」时长（已不用于过渡：2026-12-27 第二版里老句在正上方保持「读完所需时间」，
    /// 再按 TransitionStyle.oldFadeDuration 淡出）。保留函数是为了不删对外接口，旧代码/旧测试引用不报错。
    public func previousHoldSeconds(target: String, source: String) -> Double {
        min(max(holdSeconds(target: target, source: source) * 0.7, 1.8), 4.5)
    }

    public static let minHold = 1.5
    public static let maxHold = 12.0

    // MARK: 显示哪两行

    /// 一条字幕实际要画的内容。
    ///
    /// 存在的意义是「开关只在一个地方生效」:浮层、设置页预览、尺寸测量三处
    /// 都从这里取文本,否则迟早有一处忘了认开关 —— 出现「设置里关了、字幕还在显示」。
    public struct Lines: Equatable {
        public var target: String
        public var source: String
        /// 原文行的行数上限。原文独占字幕时不能再按"副行一行"限制,
        /// 否则单独看原文只能看到半句(那时它才是主角)。
        public var sourceMaxLines: Int
        /// 被顶上去的上一句。
        public var previous: String = ""
        /// 上一句的行数上限。
        ///
        /// 从固定 1 行放开到 2 行:一行装不下的长句会被截成"…",
        /// 而「没看清才需要回看」恰恰发生在长句上 —— 截断等于把功能做废了一半。
        /// 不写满两行时不会多占高度(测量按实际文本行数算)。
        public var previousMaxLines: Int = 2

        public var isEmpty: Bool { target.isEmpty && source.isEmpty && previous.isEmpty }
    }

    public func lines(target: String, source: String,
               previousTarget: String = "", previousSource: String = "") -> Lines {
        let t = showTarget ? target : ""
        var s = showSource ? source : ""
        // 译文还没回来时,commit 会拿原文顶上(shown = source),于是 target 与 source
        // 是同一句话 —— 双语下会画出两行一模一样的字。这种情况只保留一行。
        if !t.isEmpty, !s.isEmpty, sameSubtitleText(t, s) { s = "" }
        // 上一句只画「主行」:当前句显示译文就留译文,只显示原文就留原文。
        // 浮层老块已改为独立冻结快照渲染（SubtitleOverlay 的 outgoing + oldBlockFrame），
        // 这里的 previous 仍只作为旧接口 / 单测的兼容字段。
        let p = showTarget ? previousTarget : (showSource ? previousSource : "")
        return Lines(target: t, source: s,
                     sourceMaxLines: t.isEmpty ? max(1, size.maxLines) : 1,
                     previous: hold.keepPrevious ? p : "")
    }

    public func sameSubtitleText(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.unicodeScalars
                .filter { !CharacterSet.punctuationCharacters.contains($0)
                    && !CharacterSet.whitespacesAndNewlines.contains($0) }
                .map(String.init).joined()
        }
        let a = normalized(lhs)
        let b = normalized(rhs)
        return !a.isEmpty && a == b
    }

    /// 字幕字体（2026-12-27 起固定：系统字体 + 字重 Medium；`font.family` / `font.weight` 忽略）。
    public func font(size: CGFloat, relative: Double) -> Font {
        .system(size: size * relative, weight: Font.Weight.from(int: Self.autoWeightInt))
    }
}

// MARK: - 自动值（写死，无 UI；浮层、预览、探针共用同一口径）

extension SubtitleStyle {
    /// 字号 = clamp(round(屏宽 / 56), 20, 36)：1470 → 26，1920 → 34，2560 → 36（封顶）。
    public static let autoFontDivisor: Double = 56
    public static let autoFontMin: Double = 20
    public static let autoFontMax: Double = 36
    /// 字重固定 Medium（5）。
    public static let autoWeightInt: Int = 5
    /// 译文纯白；原文白 75%（未定稿译文用原文色）。
    public static let autoTargetColor: RGBA = .white
    public static let autoSourceColor: RGBA = RGBA(r: 1, g: 1, b: 1, a: 0.75)

    public static func autoFontSize(screenWidth: CGFloat) -> CGFloat {
        let w = screenWidth > 0 ? screenWidth : 1470
        let v = (Double(w) / autoFontDivisor).rounded()
        return CGFloat(min(autoFontMax, max(autoFontMin, v)))
    }
    public static func autoLineSpacing(fontSize: CGFloat) -> CGFloat { fontSize * 0.15 }
    /// 无背景时文字的黑描边宽度：max(1.2, 字号 × 0.06)。
    public static func autoStrokeWidth(fontSize: CGFloat) -> CGFloat { max(1.2, fontSize * 0.06) }
}

extension Font.Weight {
    public static func from(int v: Int) -> Font.Weight {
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
}

// MARK: - 持久化

public struct StylePreset: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var style: SubtitleStyle
}

@MainActor
public final class StyleStore: ObservableObject {
    /// AppModel 用它通知字幕浮层即时重排,不依赖设置页面是否正在显示。
    public var onStyleChange: (() -> Void)?

    /// 改动即落盘并通知浮层。**写盘必须挂在数据上,不能挂在视图上。**
    ///
    /// 曾经把 `saveDebounced()` 放在 `SettingsView` 的 `.onChange(of: style)` 里,
    /// 结果是「只有设置窗口活着的时候才保存」—— 设置窗口一关,样式改了也静默丢弃。
    /// 实测证据:探针在无设置窗口的情况下把字号改成 38,退出后 style.json 里仍是 26。
    @Published public var style: SubtitleStyle = .default {
        didSet {
            guard !isLoading else { return }
            saveDebounced()
            onStyleChange?()
        }
    }
    @Published public var presets: [StylePreset] = []

    /// 解码期间不算"用户改动",否则刚读出来的数据会立刻被写回一遍。
    private var isLoading = false

    private struct Payload: Codable {
        var style: SubtitleStyle
        var presets: [StylePreset]
    }

    /// 内部可见,供验收探针回读落盘结果。
    ///
    /// 默认 `~/Library/Application Support/RealtimeCap/style.json`。
    /// 验收（独立副本）可用环境变量 `RTCAP_STYLE_PATH` 指到临时文件 —— 这样测试不会读写用户正在用的样式。
    public var fileURL: URL {
        if let p = ProcessInfo.processInfo.environment["RTCAP_STYLE_PATH"], !p.isEmpty {
            let url = URL(fileURLWithPath: p)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            return url
        }
        // P3-4：极端环境取不到 Application Support 目录时不崩溃
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("RealtimeCap", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("style.json")
    }

    public init() {
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let p = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        isLoading = true
        style = p.style
        presets = p.presets
        isLoading = false
    }

    public func save() {
        let payload = Payload(style: style, presets: presets)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        // 原子写入,避免崩溃时留下半截文件
        let tmp = fileURL.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        } catch {
            try? data.write(to: fileURL)
        }
    }

    private var saveTask: Task<Void, Never>?

    /// 拖滑块时一次拖动会触发几十次 onChange,逐次写盘没必要。
    /// 把 400ms 内的连续改动合并成一次;退出前 `flush()` 会强制落盘。
    public func saveDebounced() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// 立即落盘,不排队。
    public func flush() {
        saveTask?.cancel()
        saveTask = nil
        save()
    }

    public func resetToDefault() {
        style = .default
        save()
    }

    /// 浮层拖拽改位置：只改偏移，走正常 didSet 链路（落盘防抖 + 通知浮层重排）。
    /// 阶段 2：浮层不再反向持有 styleStore，拖拽经宿主回调走到这里。
    public func setOffset(x: Double, y: Double) {
        var s = style
        s.position.offsetX = x
        s.position.offsetY = y
        style = s
    }

    public func addPreset(named name: String) {
        presets.append(StylePreset(name: name, style: style))
        save()
    }

    public func apply(_ preset: StylePreset) {
        style = preset.style
        save()
    }

    public func delete(_ preset: StylePreset) {
        presets.removeAll { $0.id == preset.id }
        save()
    }
}

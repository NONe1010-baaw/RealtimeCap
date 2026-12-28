import AppKit
import SwiftUI
import RTStyle

// MARK: - 液态玻璃背景（路线 A：系统 NSGlassEffectView）
//
// 2026-12-28 依据《液态玻璃-程序坞效果修复方案》：
//  · `SwiftUI .glassEffect` 在透明无边框 NSPanel 的块里只采窗口内部，退化成灰板；
//  · 改用 AppKit `NSGlassEffectView`（macOS 26+ 公开接口）作为玻璃底，能采样窗口后面的桌面/视频；
//  · 底色浓度由 SubtitleStyle 的「背景不透明度」映射到 tint alpha（0.2→0.05，1.0→0.25），
//    不再乘 0.55 的黑；整体不再被 SwiftUI opacity 二次衰减；
//  · 2026-12-28 用户反馈「白色描边太强、背景灰蒙蒙」：移除自绘 1pt 白色亮边（边缘完全交给系统玻璃），
//    同时把黑色 tint 上限从 25% 降到 12%、0.2 浓度时 tint 为 0，让默认更通透、不再泛灰。
//  · 2026-12-28 再反馈「通透度要像程序坞一样，太模糊了」：玻璃样式由 `.regular` 改为 `.clear`
//    （Apple 的 Clear Glass Effect 档，透明度更高、乳白雾感更低，即程序坞那类通透玻璃）。
//  · 不改私有 API、不整体裁剪玻璃。
//  · 浮层与设置页预览共用同一个 `SubtitleBlockView`，因此共用本组件，预览 = 实际效果。

/// 系统玻璃底 + 极轻亮边/外投影。用于字幕块背景；不包含文字。
public struct LiquidGlassBackground: View {
    public let cornerRadius: CGFloat
    /// 染色层 alpha（0…0.25；由 `LiquidGlassMetrics.tintAlpha(forOpacity:)` 乘以行数/积压系数得到）
    public let tintAlpha: Double

    public init(cornerRadius: CGFloat, tintAlpha: Double) {
        self.cornerRadius = max(0, cornerRadius)
        self.tintAlpha = min(max(tintAlpha, 0), LiquidGlassMetrics.maxTintAlpha)
    }

    public var body: some View {
        ZStack {
            GlassEffectRepresentable(cornerRadius: cornerRadius, tintAlpha: tintAlpha)
        }
        // 柔和外投影（之前被最外层 clipShape 裁掉；现在由背景自身在不裁剪的视图层上投影）
        .shadow(color: Color.black.opacity(0.30), radius: 12, x: 0, y: 4)
        .allowsHitTesting(false)
    }
}

/// AppKit 系统玻璃（macOS 26+ 公开 API `NSGlassEffectView`）。只负责玻璃底本身。
private struct GlassEffectRepresentable: NSViewRepresentable {
    let cornerRadius: CGFloat
    let tintAlpha: Double

    func makeNSView(context: Context) -> NSGlassEffectView {
        let v = NSGlassEffectView()
        v.style = .clear
        apply(to: v)
        return v
    }

    func updateNSView(_ nsView: NSGlassEffectView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to v: NSGlassEffectView) {
        v.cornerRadius = cornerRadius
        v.tintColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: CGFloat(tintAlpha))
    }
}

// 实时翻译 图标渲染器
//
// 设计取舍:
// - 字标只用「译」一个字符。试过两行字幕条、对话气泡、A/文对照、双层卡片,
//   缩到 32px 全糊成一块或变成加载指示器;一个笔画粗的字反而是小尺寸下
//   唯一还认得出来的东西。
// - 深底 + 冷色渐变字:看剧时字幕本身是亮的,图标跟着亮一点,深色 Dock 上不沉。
//
// 关键:必须是**满幅、不透明**的方形,不要自己画圆角、留白、投影。
// macOS 26 起系统会自己套圆角遮罩和投影;自带留白的图会被当成"内容居中",
// 系统再垫一块底板,结果是图标外面多出一圈黑框(实测踩过)。
//
// 用法: swift icon.swift <输出目录>
//   输出目录里是一套 icon_*.png,给 iconutil 用:
//     iconutil -c icns <目录>.iconset -o Resources/AppIcon.icns
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func render(_ size: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(size), height: Int(size),
                        bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: size / 1024, y: size / 1024)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    // 满幅铺底色,四角留给系统遮罩去裁
    let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    ctx.saveGState()
    ctx.addPath(CGPath(rect: full, transform: nil))
    ctx.clip()
    let base = CGGradient(colorsSpace: space, colors: [
        rgb(0x3C4358), rgb(0x22273A), rgb(0x101218),
    ] as CFArray, locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(base,
                           start: CGPoint(x: full.midX, y: full.maxY),
                           end: CGPoint(x: full.midX, y: full.minY), options: [])

    // 左上一抹冷光,避免整块是死板的线性渐变
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0x6FE7D2, 0.16), rgb(0x6FE7D2, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: 200, y: full.maxY - 160), startRadius: 0,
                           endCenter: CGPoint(x: 200, y: full.maxY - 160), endRadius: 780,
                           options: [])

    // 底部压影:把重心压下去,不然图标会"飘"
    let vignette = CGGradient(colorsSpace: space, colors: [rgb(0x000000, 0), rgb(0x000000, 0.30)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(vignette,
                           start: CGPoint(x: full.midX, y: 320),
                           end: CGPoint(x: full.midX, y: 0), options: [])
    ctx.restoreGState()

    // 字标「译」
    let ct = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 700, nil)
    var glyph: CGGlyph = 0
    let units = Array("译".utf16)
    guard CTFontGetGlyphsForCharacters(ct, units, &glyph, 1), glyph != 0,
          let path = CTFontCreatePathForGlyph(ct, glyph, nil) else { return ctx.makeImage()! }

    let box = path.boundingBox
    // 585/1024:字形约 57%,既撑得住细节,四周也还留得住气
    let scale = 585 / box.height
    ctx.saveGState()
    ctx.translateBy(x: full.midX, y: full.midY + 4)
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -box.midX, y: -box.midY)
    ctx.addPath(path)
    ctx.clip()
    ctx.setShadow(offset: .zero, blur: 62 / scale, color: rgb(0x5CE1F0, 0.26))
    let ink = CGGradient(colorsSpace: space, colors: [
        rgb(0x8CF7E2), rgb(0x4FD2F0), rgb(0x489BFF),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(ink,
                           start: CGPoint(x: box.minX, y: box.maxY),
                           end: CGPoint(x: box.maxX, y: box.minY), options: [])
    ctx.restoreGState()

    return ctx.makeImage()!
}

// iconutil 的命名规则是固定的
let entries: [(String, CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for (name, px) in entries {
    let rep = NSBitmapImageRep(cgImage: render(px))
    rep.size = NSSize(width: px, height: px)
    try! rep.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
}

let big = NSBitmapImageRep(cgImage: render(1024))
big.size = NSSize(width: 1024, height: 1024)
try! big.representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: "\(outDir)/preview-1024.png"))
print("done: \(outDir)")

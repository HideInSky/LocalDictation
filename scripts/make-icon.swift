// 生成 App 图标：深色圆角方块，左边白色麦克风，右边三行橙色文字线；
// 第一行从声波慢慢变成直线——“说的话变成字”。
// 用法：swift scripts/make-icon.swift Resources/AppIcon.icns

import AppKit

let coral = NSColor(srgbRed: 0.878, green: 0.478, blue: 0.353, alpha: 1)   // #E07A5A
let ink = NSColor(srgbRed: 0.965, green: 0.949, blue: 0.929, alpha: 1)     // 暖白

func drawIcon(size px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s, y: s)
    // 小尺寸时线条加粗，免得糊掉
    let w: CGFloat = px <= 32 ? 56 : (px <= 64 ? 44 : 34)

    // 底：苹果图标网格里的圆角方块（824 × 824）
    let shape = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [NSColor(srgbRed: 0.22, green: 0.22, blue: 0.25, alpha: 1),
                        NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1)])!
        .draw(in: shape, angle: -90)

    func stroke(_ p: NSBezierPath, _ c: NSColor) {
        p.lineWidth = w
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        c.setStroke()
        p.stroke()
    }

    // 麦克风
    let mx: CGFloat = 345
    ink.setFill()
    NSBezierPath(roundedRect: NSRect(x: mx - 78, y: 478, width: 156, height: 272), xRadius: 78, yRadius: 78).fill()
    let holder = NSBezierPath()
    holder.appendArc(withCenter: NSPoint(x: mx, y: 590), radius: 130, startAngle: 180, endAngle: 0, clockwise: false)
    stroke(holder, ink)
    let stem = NSBezierPath()
    stem.move(to: NSPoint(x: mx, y: 460)); stem.line(to: NSPoint(x: mx, y: 360))
    stroke(stem, ink)
    let base = NSBezierPath()
    base.move(to: NSPoint(x: mx - 72, y: 350)); base.line(to: NSPoint(x: mx + 72, y: 350))
    stroke(base, ink)

    // 三行“文字”：第一行从声波变直线
    let x0: CGFloat = 520
    let line1 = NSBezierPath()
    var x = x0
    line1.move(to: NSPoint(x: x, y: 650))
    while x <= 780 {
        let t = (x - x0) / 130                       // 0…1 是声波段，之后是直线
        let amp = max(0, 1 - t) * 30
        let y = 650 + amp * sin((x - x0) / 130 * .pi * 3)
        line1.line(to: NSPoint(x: x, y: y))
        x += 2
    }
    stroke(line1, coral)
    for (y, end) in [(550.0, 750.0), (450.0, 680.0)] as [(CGFloat, CGFloat)] {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: x0, y: y)); p.line(to: NSPoint(x: end, y: y))
        stroke(p, coral.withAlphaComponent(y == 550 ? 0.85 : 0.6))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! drawIcon(size: px).representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
// 顺手存一张大图，方便预览
try! drawIcon(size: 1024).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: out).deletingPathExtension().appendingPathExtension("png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out]
try! p.run()
p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote \(out)" : "iconutil failed")

// 浮窗：听写时是一块深色毛玻璃，上面一个麦克风，下面一条会随声音起伏的线；
// 结束后变成一枚小胶囊，提示“已输入”“已复制”。

import AppKit

private enum Style {
    static let coral = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1) // #D97757
    static let ink = NSColor(white: 1, alpha: 0.94)
    static let listenSize = NSSize(width: 176, height: 92)
    static let listenRadius: CGFloat = 30
    static let pillHeight: CGFloat = 44
    static let margin: CGFloat = 0
}

// MARK: - 声波

/// 三条叠在一起的正弦线，两端收拢到中线。没声音时三条线重合成一条横线；
/// 声音越大，起伏越大、流动越快。
final class WaveView: NSView {
    enum Mode { case loading, live, processing }

    var mode = Mode.loading
    private var amp: CGFloat = 0
    private var target: CGFloat = 0
    private var phase: CGFloat = 0
    private var breath: CGFloat = 0

    /// 麦克风音量 0…1（每 30 ms 一次）
    func feed(_ v: CGFloat) {
        target = max(target, min(1, pow(v, 0.7) * 1.1))
    }

    func reset() {
        amp = 0
        target = 0
    }

    /// 每帧调用一次（60 fps）
    func step() {
        let goal: CGFloat
        switch mode {
        case .live: goal = target
        case .processing:
            breath += 0.05
            goal = 0.1 + 0.06 * sin(breath)
        case .loading: goal = 0
        }
        amp += (goal - amp) * (goal > amp ? 0.35 : 0.09) // 起得快、落得慢
        target *= 0.86
        phase += 0.10 + 0.28 * amp
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = mode == .loading ? 0.32 : 1
        let lines: [(freq: CGFloat, speed: CGFloat, scale: CGFloat, color: NSColor, width: CGFloat)] = [
            (1.15, -0.8, 0.85, NSColor(white: 1, alpha: 0.22), 1.3),
            (2.2, 1.35, 0.6, Style.coral.withAlphaComponent(0.75), 1.5),
            (1.6, 1.0, 1.0, Style.ink, 2.2),
        ]
        let w = bounds.width, mid = bounds.midY, half = bounds.height / 2 - 2
        for l in lines {
            let path = NSBezierPath()
            path.lineWidth = l.width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            var x: CGFloat = 0
            while x <= w {
                let t = x / w
                let envelope = pow(sin(.pi * t), 2)
                let y = mid + amp * l.scale * half * envelope * sin(2 * .pi * l.freq * t + phase * l.speed)
                if x == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
                x += 1.5
            }
            l.color.withAlphaComponent(l.color.alphaComponent * alpha).setStroke()
            path.stroke()
        }
    }
}

// MARK: - 浮窗

@MainActor
final class Overlay: NSObject {
    private let panel: NSPanel
    private let shadowHost = NSView()
    private let glass = NSVisualEffectView()
    private let tint = NSView()
    private let mic = NSImageView()
    private let wave = WaveView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private var timer: Timer?
    private var listening = false
    private var visible = false

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false // 系统阴影会描出一圈边
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        super.init()

        let root = NSView()
        root.wantsLayer = true
        panel.contentView = root

        shadowHost.wantsLayer = true // 不加阴影：边缘干干净净，就是一块圆角毛玻璃
        root.addSubview(shadowHost)

        // 深色毛玻璃：后面的内容被虚化、压暗，线条在任何背景上都清楚
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        shadowHost.addSubview(glass)

        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(white: 0.04, alpha: 0.38).cgColor
        glass.addSubview(tint)

        mic.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "正在听")?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
        mic.contentTintColor = Style.ink
        glass.addSubview(mic)
        glass.addSubview(wave)

        icon.imageScaling = .scaleProportionallyUpOrDown
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = Style.ink
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = NSColor(white: 1, alpha: 0.62)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        for v in [icon, title, detail] { glass.addSubview(v) }
    }

    // MARK: 听写中

    enum Listen { case loading, live, processing }

    /// loading：在加载模型（线是暗的）；live：在听；processing：说完了在识别（线轻轻呼吸）
    func listen(_ state: Listen) {
        switch state {
        case .loading: wave.mode = .loading
        case .live: wave.mode = .live
        case .processing: wave.mode = .processing
        }
        mic.contentTintColor = state == .live ? Style.ink : NSColor(white: 1, alpha: 0.4)
        guard !listening else { return }
        listening = true
        wave.reset()
        for v in [icon, title, detail] { v.isHidden = true }
        mic.isHidden = false
        wave.isHidden = false

        let s = Style.listenSize
        layout(glassSize: s, radius: Style.listenRadius)
        mic.frame = NSRect(x: 0, y: s.height - 18 - 22, width: s.width, height: 22)
        wave.frame = NSRect(x: 22, y: 12, width: s.width - 44, height: 38)
        present()

        timer?.invalidate()
        // 用 target/selector 的定时器：每秒 60 次，不走 Swift 并发的主线程检查（那个检查在高频下会崩）
        let t = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func tick() { wave.step() }

    func level(_ v: Float) {
        guard listening else { return }
        wave.feed(CGFloat(v))
    }

    // MARK: 提示

    enum Kind {
        case done, copied, cancelled, info, warning

        var symbol: String {
            switch self {
            case .done: return "checkmark.circle.fill"
            case .copied: return "doc.on.clipboard.fill"
            case .cancelled: return "xmark.circle.fill"
            case .info: return "info.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            }
        }

        var color: NSColor {
            switch self {
            case .done: return NSColor(srgbRed: 0.42, green: 0.84, blue: 0.55, alpha: 1)
            case .copied: return Style.coral
            case .cancelled: return NSColor(white: 1, alpha: 0.55)
            case .info: return NSColor(white: 1, alpha: 0.8)
            case .warning: return NSColor(srgbRed: 1, green: 0.74, blue: 0.3, alpha: 1)
            }
        }
    }

    func notify(_ kind: Kind, _ text: String, detail more: String = "") {
        stopListening()
        mic.isHidden = true
        wave.isHidden = true
        for v in [icon, title] { v.isHidden = false }
        icon.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        icon.contentTintColor = kind.color
        title.stringValue = text
        detail.stringValue = more
        detail.isHidden = more.isEmpty

        let padX: CGFloat = 18, iconW: CGFloat = 18, gap: CGFloat = 9
        let maxText: CGFloat = 400
        let titleW = min(maxText, ceil(title.intrinsicContentSize.width))
        var textW = titleW
        var detailH: CGFloat = 0
        if !more.isEmpty {
            let r = (more as NSString).boundingRect(with: NSSize(width: maxText, height: 60),
                                                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                    attributes: [.font: detail.font!])
            textW = max(textW, min(maxText, ceil(r.width)))
            detailH = min(34, ceil(r.height))
        }
        let size = NSSize(width: padX * 2 + iconW + gap + textW,
                          height: more.isEmpty ? Style.pillHeight : 18 + 17 + 4 + detailH + 14)
        layout(glassSize: size, radius: more.isEmpty ? Style.pillHeight / 2 : 20)

        let textX = padX + iconW + gap
        if more.isEmpty {
            icon.frame = NSRect(x: padX, y: (size.height - iconW) / 2, width: iconW, height: iconW)
            title.frame = NSRect(x: textX, y: (size.height - 17) / 2, width: textW, height: 17)
        } else {
            let top = size.height - 16
            icon.frame = NSRect(x: padX, y: top - 17, width: iconW, height: 17)
            title.frame = NSRect(x: textX, y: top - 17, width: textW, height: 17)
            detail.frame = NSRect(x: textX, y: 14, width: textW, height: detailH)
        }
        present()
    }

    func hide() {
        stopListening()
        guard visible else { return }
        visible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.visible else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    // MARK: 布局

    private func stopListening() {
        listening = false
        timer?.invalidate()
        timer = nil
    }

    private func layout(glassSize s: NSSize, radius: CGFloat) {
        let m = Style.margin
        let frameSize = NSSize(width: s.width + m * 2, height: s.height + m * 2)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        var origin = panel.frame.origin
        if let vf = screen?.visibleFrame {
            origin = NSPoint(x: round(vf.midX - frameSize.width / 2), y: vf.minY + 56 - m)
        }
        panel.setFrame(NSRect(origin: origin, size: frameSize), display: false)

        let rect = NSRect(x: m, y: m, width: s.width, height: s.height)
        shadowHost.frame = rect
        shadowHost.layer?.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: s),
                                              cornerWidth: radius, cornerHeight: radius, transform: nil)
        glass.frame = shadowHost.bounds
        glass.maskImage = Self.mask(radius: radius)
        tint.frame = glass.bounds
        tint.layer?.cornerRadius = radius // 压暗层也裁成圆角，四个角外面什么都没有
        tint.layer?.masksToBounds = true
    }

    private func present() {
        panel.displayIfNeeded()
        if !visible {
            visible = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.orderFrontRegardless()
        }
    }

    private static func mask(radius r: CGFloat) -> NSImage {
        let edge = r * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    /// 测试用：把浮窗当前的样子画成 PNG（毛玻璃截不到，用深灰底代替）
    func snapshot(to path: String) {
        let v = glass
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        let scale: CGFloat = 2
        let size = NSSize(width: v.bounds.width * scale, height: v.bounds.height * scale)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor(white: 0.93, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        let r = NSRect(origin: .zero, size: size)
        NSColor(white: 0.13, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: r, xRadius: Style.listenRadius * scale, yRadius: Style.listenRadius * scale).fill()
        rep.draw(in: r)
        img.unlockFocus()
        let out = NSBitmapImageRep(data: img.tiffRepresentation!)!
        try? out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}

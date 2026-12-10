// 浮窗：听写时是一块深色圆角毛玻璃，上面一个麦克风，下面一条随声音起伏的线；
// 结束后变成一枚小胶囊，提示“已输入”“已复制”。

import AppKit

private let coral = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1) // #D97757
private let ink = NSColor(white: 1, alpha: 0.94)

/// 三条叠在一起的正弦线，两端收拢到中线。没声音时重合成一条横线；声音越大，起伏越大、流动越快。
final class WaveView: NSView {
    enum Mode { case loading, live, processing } // 加载模型（线是暗的）/ 在听 / 说完了在识别（线轻轻呼吸）

    var mode = Mode.loading
    private var amp: CGFloat = 0, target: CGFloat = 0, phase: CGFloat = 0, breath: CGFloat = 0

    func feed(_ v: CGFloat) { target = max(target, min(1, pow(v, 0.7) * 1.1)) } // 麦克风音量 0…1
    func reset() { amp = 0; target = 0 }

    /// 每帧调用一次（60 fps）
    func step() {
        if mode == .processing { breath += 0.05 }
        let goal = mode == .live ? target : (mode == .processing ? 0.1 + 0.06 * sin(breath) : 0)
        amp += (goal - amp) * (goal > amp ? 0.35 : 0.09) // 起得快、落得慢
        target *= 0.86
        phase += 0.10 + 0.28 * amp
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dim: CGFloat = mode == .loading ? 0.32 : 1
        let w = bounds.width, mid = bounds.midY, half = bounds.height / 2 - 2
        for (freq, speed, scale, color, width) in [(1.15, -0.8, 0.85, NSColor(white: 1, alpha: 0.22), 1.3),
                                                   (2.2, 1.35, 0.6, coral.withAlphaComponent(0.75), 1.5),
                                                   (1.6, 1.0, 1.0, ink, 2.2)] as [(CGFloat, CGFloat, CGFloat, NSColor, CGFloat)] {
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for x in stride(from: 0, through: w, by: 1.5) {
                let t = x / w
                let y = mid + amp * scale * half * pow(sin(.pi * t), 2) * sin(2 * .pi * freq * t + phase * speed)
                x == 0 ? path.move(to: NSPoint(x: x, y: y)) : path.line(to: NSPoint(x: x, y: y))
            }
            color.withAlphaComponent(color.alphaComponent * dim).setStroke()
            path.stroke()
        }
    }
}

@MainActor
final class Overlay: NSObject {
    enum Kind { case done, copied, cancelled, info, warning }

    private let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
    private let glass = NSVisualEffectView()
    private let tint = NSView()
    private let mic = NSImageView()
    private let wave = WaveView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private var timer: Timer?
    private var visible = false
    private var size = NSSize.zero // 现在的大小（切换空间时按它重新摆位置）

    override init() {
        super.init()
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false // 系统阴影会描出一圈边
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        // 别的 App 全屏时也要浮在最上面：canJoinAllApplications（macOS 13 起）让它能进别的 App 的全屏空间。
        // 不能带 .stationary：带了它，全屏的 Chrome 上就看不到（实测日志 onActiveSpace=false）
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = glass

        // 深色毛玻璃：后面的内容被虚化、压暗，线条在任何背景上都清楚
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(white: 0.04, alpha: 0.38).cgColor
        tint.layer?.masksToBounds = true
        mic.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "正在听")?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = ink
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = NSColor(white: 1, alpha: 0.62)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        for v in [tint, mic, wave, icon, title, detail] { glass.addSubview(v) }

        // 显示期间切换 App、切换桌面或全屏空间：跟过去，放回鼠标所在屏幕的下方正中
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.follow() }
            }
        }
    }

    private func follow() {
        guard visible else { return }
        place()
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [panel] in
            log("overlay follow: onActiveSpace=\(panel.isOnActiveSpace) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
        }
    }

    /// 听写中：显示麦克风和声波
    func listen(_ mode: WaveView.Mode) {
        wave.mode = mode
        mic.contentTintColor = mode == .live ? ink : NSColor(white: 1, alpha: 0.4)
        guard timer == nil else { return }
        wave.reset()
        show(listening: true)
        let s = NSSize(width: 176, height: 92)
        layout(s, radius: 30)
        mic.frame = NSRect(x: 0, y: s.height - 40, width: s.width, height: 22)
        wave.frame = NSRect(x: 22, y: 12, width: s.width - 44, height: 38)
        present()
        // 用 target/selector 的定时器：不走 Swift 并发的主线程检查（那个检查在每秒 60 次下会崩）
        let t = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func tick() { wave.step() }
    func level(_ v: Float) { if timer != nil { wave.feed(CGFloat(v)) } }

    /// 结束后的提示胶囊
    func notify(_ kind: Kind, _ text: String, detail more: String = "") {
        stopTimer()
        show(listening: false)
        let (symbol, color): (String, NSColor) = switch kind {
        case .done: ("checkmark.circle.fill", NSColor(srgbRed: 0.42, green: 0.84, blue: 0.55, alpha: 1))
        case .copied: ("doc.on.clipboard.fill", coral)
        case .cancelled: ("xmark.circle.fill", NSColor(white: 1, alpha: 0.55))
        case .info: ("info.circle.fill", NSColor(white: 1, alpha: 0.8))
        case .warning: ("exclamationmark.triangle.fill", NSColor(srgbRed: 1, green: 0.74, blue: 0.3, alpha: 1))
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        icon.contentTintColor = color
        title.stringValue = text
        detail.stringValue = more
        detail.isHidden = more.isEmpty

        let textX: CGFloat = 18 + 18 + 9 // 左边距 + 图标 + 间距
        var textW = min(400, ceil(title.intrinsicContentSize.width)), detailH: CGFloat = 0
        if !more.isEmpty {
            let r = (more as NSString).boundingRect(with: NSSize(width: 400, height: 60), options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                    attributes: [.font: detail.font!])
            textW = max(textW, min(400, ceil(r.width)))
            detailH = min(34, ceil(r.height))
        }
        let size = NSSize(width: textX + textW + 18, height: more.isEmpty ? 44 : 53 + detailH)
        layout(size, radius: more.isEmpty ? 22 : 20)
        let y = more.isEmpty ? (size.height - 17) / 2 : size.height - 33
        icon.frame = NSRect(x: 18, y: y, width: 18, height: 17)
        title.frame = NSRect(x: textX, y: y, width: textW, height: 17)
        detail.frame = NSRect(x: textX, y: 14, width: textW, height: detailH)
        present()
    }

    func hide() {
        stopTimer()
        guard visible else { return }
        visible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in if let self, !self.visible { self.panel.orderOut(nil) } }
        })
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    private func show(listening: Bool) {
        for v in [mic, wave] as [NSView] { v.isHidden = !listening }
        for v in [icon, title] as [NSView] { v.isHidden = listening }
        if listening { detail.isHidden = true }
    }

    /// 放在鼠标所在屏幕的下方正中；毛玻璃和压暗层都裁成同样的圆角，四个角外面什么都没有
    private func layout(_ s: NSSize, radius: CGFloat) {
        size = s
        place()
        let edge = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        glass.maskImage = mask
        tint.frame = NSRect(origin: .zero, size: s)
        tint.layer?.cornerRadius = radius
    }

    /// 鼠标所在屏幕的下方正中（全屏 App 没有程序坞，visibleFrame 会变，所以每次重新算）
    private func place() {
        let mouse = NSEvent.mouseLocation
        if let vf = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrame(NSRect(x: round(vf.midX - size.width / 2), y: vf.minY + 56, width: size.width, height: size.height), display: true)
        }
    }

    private func present() {
        panel.orderFrontRegardless()
        guard !visible else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [panel] in // 记一下是否真的显示出来了（全屏 App 上排查用）
            log("overlay shown: onActiveSpace=\(panel.isOnActiveSpace) visible=\(panel.occlusionState.contains(.visible)) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
        }
        visible = true
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            panel.animator().alphaValue = 1
        }
    }
}

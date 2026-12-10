// “模型参数”窗口：每个识别引擎、纠错模型的实测准确率、速度、内存、下载大小，以及有没有下载

import AppKit

@MainActor
final class ModelInfoWindow: NSObject, NSWindowDelegate {
    static let shared = ModelInfoWindow()
    private var window: NSWindow?
    private var sortColumn = 4 // 识别引擎表按哪一列从小到大排；默认按“每说 15 秒要等”

    func show() {
        let w = window ?? NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "模型参数"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = content() // 每次打开都重建：下载、删除模型后状态是新的
        w.setContentSize(w.contentView!.fittingSize)
        if window == nil { w.center() }
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { // 从下载窗口回来时刷新“已下载”
        guard let w = window else { return }
        w.contentView = content()
    }

    private func content() -> NSView {
        let root = NSVisualEffectView()
        root.material = .sidebar

        let engineRows = EngineKind.allCases.map { k in
            let s = k.stats
            return [k.title, s.zh, s.en, s.mixed, s.wait, Self.gb(k.memoryMB), s.download, Self.installed(k.isInstalled)]
        }
        let col = sortColumn
        let engines = table(
            ["识别引擎", "中文错字率", "英文错词率", "中英混说", "每说 15 秒要等", "运行内存", "下载大小", ""],
            engineRows.enumerated().sorted { a, b in // 数字一样时保持原来的顺序
                (Self.number(a.element[col]), a.offset) < (Self.number(b.element[col]), b.offset)
            }.map(\.element),
            best: [1, 2, 3, 4, 5], sortable: 1...6) // 这几列数字越小越好，最好的加粗；点表头按这一列排
        // 纠错模型放在同一张表里，和上面的列对齐：“做什么”占三列，后面依次是要等多久、内存、下载大小。排序只排识别引擎
        let first = engines.numberOfRows
        engines.row(at: first - 1).bottomPadding = 14
        let correctorRows: [[String]] = [["纠错模型", "做什么", "", "", "每句多等", "运行内存", "下载大小", ""]] + Corrector.allCases.map { c in
            let s = c.stats
            return [c.title, s.role, "", "", s.wait, Self.gb(c.memoryMB), s.download, Self.installed(c.isInstalled)]
        }
        for (r, row) in correctorRows.enumerated() {
            engines.addRow(with: row.enumerated().map { i, text in
                r == 0 ? cell(text, color: .secondaryLabelColor, size: 11.5)
                    : cell(text, color: Self.color(text), size: 13, bold: i == 0)
            })
            engines.mergeCells(inHorizontalRange: NSRange(location: 1, length: 3), verticalRange: NSRange(location: first + r, length: 1))
        }
        engines.row(at: first).bottomPadding = 2

        let intro = note("在 M4 MacBook（16 GB）上实测。错字率 = 和人工校对稿比，错、漏、多的字（英文按词）占多少，越低越准。每列最好的加粗。点识别引擎的表头，可以按那一列从好到差排。")
        let tests = note("测试音频：中文是 5 分钟真人口播；英文是 40 句真人朗读；中英混说是 20 句“提一个 pull request”这样的话，用电脑语音朗读，只适合横向比较。")
        let advice = note("""
        怎么选：日常说中文用 SenseVoice，几乎不用等；常说英文或中英夹杂用 Qwen3-ASR；只要中文最准、不在乎多等几秒用 FireRed。
        识别引擎和纠错模型加起来不超过 3 GB 才能一起用（听写时）；超过的话纠错会暂停。转写音频文件时两个是先后用的，不受影响。
        """)
        advice.textColor = .labelColor
        let setup = NSButton(title: "下载/卸载模型…", target: self, action: #selector(openSetup))
        setup.bezelStyle = .push

        let stack = NSStackView(views: [intro, engines, tests, advice, setup])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.setCustomSpacing(8, after: tests)
        stack.edgeInsets = NSEdgeInsets(top: 36, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        let width = engines.fittingSize.width
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ] + [intro, tests, advice].map { $0.widthAnchor.constraint(equalToConstant: width) })
        return root
    }

    /// 一张表：表头灰色，第一列加粗，best 里的列数字最小的那格加粗
    private static func number(_ s: String) -> Double { Double(s.prefix { $0.isNumber || $0 == "." }) ?? .infinity } // “4–7 秒”按 4 算

    private func table(_ header: [String], _ rows: [[String]], best: [Int], sortable: ClosedRange<Int>? = nil) -> NSGridView {
        let number = Self.number
        let heads: [NSView] = header.enumerated().map { i, title in
            guard sortable?.contains(i) == true else { return cell(title, color: .secondaryLabelColor, size: 11.5) }
            let on = i == sortColumn
            let b = NSButton(title: title + (on ? " ↑" : ""), target: self, action: #selector(sortBy(_:)))
            b.tag = i
            b.isBordered = false
            b.font = .systemFont(ofSize: 11.5, weight: on ? .semibold : .regular)
            b.contentTintColor = on ? .controlAccentColor : .secondaryLabelColor
            b.toolTip = "按\(title)从好到差排"
            b.alignment = .left
            // 宽度按带“ ↑”的算，换排序列时表格不会左右挪动
            let widest = NSButton(title: title + " ↑", target: nil, action: nil)
            widest.isBordered = false
            widest.font = .systemFont(ofSize: 11.5, weight: .semibold)
            b.widthAnchor.constraint(equalToConstant: widest.fittingSize.width).isActive = true
            return b
        }
        let grid = NSGridView(views: [heads] + rows.map { row in
            row.enumerated().map { i, text in
                let isBest = best.contains(i) && number(text) == rows.map { number($0[i]) }.min()
                return cell(text, color: Self.color(text), size: 13, bold: i == 0 || isBest)
            }
        })
        grid.rowSpacing = 8
        grid.columnSpacing = 18
        grid.row(at: 0).bottomPadding = 2
        return grid
    }

    private static func gb(_ mb: Int) -> String { String(format: "%.2g GB", Double(mb) / 1000) }
    private static func installed(_ yes: Bool) -> String { yes ? "✓ 已下载" : "未下载" }
    /// “已下载”绿色，“未下载”淡灰，其余正常颜色
    private static func color(_ text: String) -> NSColor { text == "未下载" ? .tertiaryLabelColor : text.hasPrefix("✓") ? .systemGreen : .labelColor }

    private func cell(_ s: String, color: NSColor, size: CGFloat, bold: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = bold ? .systemFont(ofSize: size, weight: .semibold) : .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        l.textColor = color
        return l
    }

    private func note(_ s: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .secondaryLabelColor
        return l
    }

    @objc private func openSetup() { ModelsWindow.shared.show() }

    @objc private func sortBy(_ sender: NSButton) {
        sortColumn = sender.tag
        window?.contentView = content()
    }
}

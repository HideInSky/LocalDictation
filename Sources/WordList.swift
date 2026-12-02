// 词表窗口：上面一个输入框，打字、按 Enter 就加进去，输入框留在原地接着打；
// 下面是全部词，可以滚动，点行尾的 × 或按 Delete 删除。

import AppKit

extension Vocabulary {
    /// 词表里所有生效的行（去掉说明和空行），按文件里的顺序
    static func entries() -> [String] {
        _ = load()
        let text = (try? String(contentsOf: Config.vocabURL, encoding: .utf8)) ?? ""
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// 删掉一行（说明文字保留）
    static func remove(_ entry: String) {
        let url = Config.vocabURL
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == entry }) {
            lines.remove(at: i)
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// 按 Delete / Backspace 删除选中的行
private final class WordTable: NSTableView {
    var onDelete: (Int) -> Void = { _ in }

    override func keyDown(with event: NSEvent) {
        if [51, 117].contains(event.keyCode), selectedRow >= 0 { onDelete(selectedRow) } else { super.keyDown(with: event) }
    }
}

@MainActor
final class WordListWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = WordListWindow()

    private var window: NSWindow?
    private let field = NSTextField()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let table = WordTable()
    private let empty = NSTextField(wrappingLabelWithString: "还没有词\n在上面输入人名、术语、英文名，按 Enter 添加")
    private let count = NSTextField(labelWithString: "")
    private var words: [String] = [] // 新加的在最上面
    private var hintReset: DispatchWorkItem?

    private static let defaultHint = "读音相同或相近的词会自动换成这里的写法。读音差得远的，写成「错的 => 对的」。"

    func show() {
        if window == nil { build() }
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(field)
    }

    // MARK: 界面

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "词表"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 320, height: 320)
        w.delegate = self
        w.center()

        let root = NSVisualEffectView()
        root.material = .sidebar
        root.blendingMode = .behindWindow
        root.state = .followsWindowActiveState
        w.contentView = root

        field.placeholderString = "输入新词，按 Enter 添加"
        field.font = .systemFont(ofSize: 15)
        field.bezelStyle = .roundedBezel
        field.controlSize = .large
        field.target = self
        field.action = #selector(addFromField)
        field.cell?.sendsActionOnEndEditing = false

        hint.stringValue = Self.defaultHint
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: .init("word"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 34
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .inset
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.onDelete = { [weak self] row in self?.delete(row: row) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        empty.alignment = .center
        empty.font = .systemFont(ofSize: 13)
        empty.textColor = .tertiaryLabelColor

        count.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        count.textColor = .secondaryLabelColor

        let openFile = NSButton(title: "用文本编辑打开", target: self, action: #selector(openFile))
        openFile.bezelStyle = .accessoryBarAction
        openFile.controlSize = .small
        openFile.font = .systemFont(ofSize: 11.5)

        let divider = NSBox()
        divider.boxType = .separator

        for v in [field, hint, scroll, empty, divider, count, openFile] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            hint.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
            hint.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 2),
            hint.trailingAnchor.constraint(equalTo: field.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),

            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -16),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -36),

            count.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            count.centerYAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            openFile.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            openFile.centerYAnchor.constraint(equalTo: count.centerYAnchor),
        ])
        window = w
    }

    /// 测试用：把窗口内容画成 PNG
    func snapshot(to path: String) {
        if window == nil { build() }
        reload()
        guard let v = window?.contentView else { return }
        v.layoutSubtreeIfNeeded()
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        let img = NSImage(size: v.bounds.size)
        img.lockFocus()
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: v.bounds.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: v.bounds.size))
        img.unlockFocus()
        try? NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: path))
    }

    // MARK: 数据

    private func reload() {
        words = Vocabulary.entries().reversed()
        table.reloadData()
        empty.isHidden = !words.isEmpty
        count.stringValue = words.isEmpty ? "" : "共 \(words.count) 个"
    }

    @objc private func addFromField() {
        let raw = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return }
        let before = Set(Vocabulary.entries())
        guard let line = Vocabulary.add(raw) else {
            flash("「错的 => 对的」两边都要写")
            return
        }
        field.stringValue = ""
        reload()
        if before.contains(line) {
            flash("「\(display(line))」已经在词表里了")
        } else {
            flash("已添加「\(display(line))」")
        }
        if let i = words.firstIndex(of: line) {
            table.scrollRowToVisible(i)
            table.selectRowIndexes([i], byExtendingSelection: false)
        }
        window?.makeFirstResponder(field) // 接着打下一个
    }

    private func delete(row: Int) {
        guard words.indices.contains(row) else { return }
        Vocabulary.remove(words[row])
        reload()
        if !words.isEmpty { table.selectRowIndexes([min(row, words.count - 1)], byExtendingSelection: false) }
    }

    @objc private func deleteClicked(_ sender: NSButton) {
        let row = table.row(for: sender)
        if row >= 0 { delete(row: row) }
    }

    @objc private func openFile() {
        NSWorkspace.shared.open([Config.vocabURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    private func flash(_ text: String) {
        hint.stringValue = text
        hint.textColor = .labelColor
        hintReset?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hint.stringValue = Self.defaultHint
            self?.hint.textColor = .secondaryLabelColor
        }
        hintReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func display(_ entry: String) -> String {
        entry.replacingOccurrences(of: "=>", with: "→")
    }

    // 在文本编辑里改过文件，回到窗口时刷新
    func windowDidBecomeKey(_ notification: Notification) { reload() }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { words.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? makeCell(id)
        let entry = words[row]
        let label = cell.textField!
        if let r = entry.range(of: "=>") {
            let from = entry[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let to = entry[r.upperBound...].trimmingCharacters(in: .whitespaces)
            let s = NSMutableAttributedString(string: from, attributes: [
                .foregroundColor: NSColor.secondaryLabelColor, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: NSColor.tertiaryLabelColor,
            ])
            s.append(NSAttributedString(string: "  →  ", attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
            s.append(NSAttributedString(string: to, attributes: [.foregroundColor: NSColor.labelColor]))
            s.addAttribute(.font, value: NSFont.systemFont(ofSize: 14), range: NSRange(location: 0, length: s.length))
            label.attributedStringValue = s
        } else {
            label.attributedStringValue = NSAttributedString(string: entry, attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor,
            ])
        }
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        let del = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "删除")!,
                           target: self, action: #selector(deleteClicked(_:)))
        del.isBordered = false
        del.contentTintColor = .tertiaryLabelColor
        del.toolTip = "删除"
        for v in [label, del] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: del.leadingAnchor, constant: -8),
            del.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            del.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = label
        return cell
    }
}

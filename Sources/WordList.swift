// 词表窗口：上面一个输入框，打字、按 Enter 就加进去，输入框留在原地接着打；
// 下面是全部词（新加的在最上面），可以滚动，点行尾的 × 或按 Delete 删除。

import AppKit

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
    private static let defaultHint = "读音相同或相近的词会自动换成这里的写法。读音差得远的，写成「错的 => 对的」。"

    private var window: NSWindow?
    private let field = NSTextField()
    private let hint = NSTextField(wrappingLabelWithString: defaultHint)
    private let table = WordTable()
    private let empty = NSTextField(wrappingLabelWithString: "还没有词\n在上面输入人名、术语、英文名，按 Enter 添加")
    private let count = NSTextField(labelWithString: "")
    private var words: [String] = []
    private var hintReset: DispatchWorkItem?

    func show() {
        if window == nil { build() }
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(field)
    }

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
        w.contentView = root

        field.placeholderString = "输入新词，按 Enter 添加"
        field.font = .systemFont(ofSize: 15)
        field.controlSize = .large
        field.target = self
        field.action = #selector(addFromField)
        field.cell?.sendsActionOnEndEditing = false
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        empty.alignment = .center
        empty.textColor = .tertiaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        count.textColor = .secondaryLabelColor

        table.addTableColumn(NSTableColumn(identifier: .init("word")))
        table.headerView = nil
        table.rowHeight = 34
        table.style = .inset
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.onDelete = { [weak self] in self?.delete(row: $0) }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let openFile = NSButton(title: "用文本编辑打开", target: self, action: #selector(openFile))
        openFile.bezelStyle = .accessoryBarAction
        openFile.controlSize = .small
        let divider = NSBox()
        divider.boxType = .separator
        let footer = NSStackView(views: [count, NSView(), openFile])
        let stack = NSStackView(views: [field, hint, scroll, divider, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 8, right: 0)
        for v in [stack, empty] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -16),
        ] + [field, hint, scroll, divider, footer].map { $0.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -20) })
        window = w
    }

    private func reload() {
        words = Vocabulary.entries().reversed()
        table.reloadData()
        empty.isHidden = !words.isEmpty
        count.stringValue = words.isEmpty ? "" : "共 \(words.count) 个"
    }

    @objc private func addFromField() {
        let raw = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return }
        let before = Vocabulary.entries()
        guard let line = Vocabulary.add(raw) else { return flash("「错的 => 对的」两边都要写") }
        field.stringValue = ""
        reload()
        let shown = line.replacingOccurrences(of: "=>", with: "→")
        flash(before.contains(line) ? "「\(shown)」已经在词表里了" : "已添加「\(shown)」")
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

    @objc private func deleteClicked(_ sender: NSButton) { delete(row: table.row(for: sender)) }
    @objc private func openFile() { open(Config.vocabURL, with: "/System/Applications/TextEdit.app") }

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

    func windowDidBecomeKey(_ notification: Notification) { reload() } // 在文本编辑里改过文件，回来时刷新

    func numberOfRows(in tableView: NSTableView) -> Int { words.count }

    /// 一行：词（“错的 → 对的”时错的划掉、变灰）+ 行尾的 ×
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: .init("cell"), owner: self) as? NSTableCellView ?? makeCell()
        let font = NSFont.systemFont(ofSize: 14)
        if let (from, to) = Vocabulary.split(words[row]) {
            let s = NSMutableAttributedString(string: from, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor,
                                                                         .strikethroughStyle: NSUnderlineStyle.single.rawValue])
            s.append(NSAttributedString(string: "  →  ", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]))
            s.append(NSAttributedString(string: to, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            cell.textField?.attributedStringValue = s
        } else {
            cell.textField?.attributedStringValue = NSAttributedString(string: words[row], attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        return cell
    }

    private func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = .init("cell")
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        let del = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "删除")!, target: self, action: #selector(deleteClicked(_:)))
        del.isBordered = false
        del.contentTintColor = .tertiaryLabelColor
        del.toolTip = "删除"
        let row = NSStackView(views: [label, NSView(), del])
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: cell.leadingAnchor), row.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                                     row.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        cell.textField = label
        return cell
    }
}

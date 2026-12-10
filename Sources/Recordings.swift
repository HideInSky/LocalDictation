// 测试版：听写时同时存一份录音和识别结果，方便找出认错的词。
// “听写记录”窗口：左边是录音列表，右边上面播放录音，下面是识别出的文字。
// 选中认错的字词，写上应该是什么，就记在这条录音里（marks），以后拿来测试引擎、词表和纠错。
// 文件在 ~/Library/Application Support/LocalDictation/录音/：每次一个 .wav 和一个 .json。
// 录音加起来超过 500 MB 就从最旧的删起。

import AppKit
import AVFoundation

struct Recording: Codable {
    struct Mark: Codable {
        var location: Int // 在 text 里的位置（UTF-16，和 NSRange 一样）
        var length: Int
        var wrong: String // 识别出来的
        var right: String // 应该是
        var range: NSRange { NSRange(location: location, length: length) }
    }
    var id: String
    var date: Date
    var seconds: Double
    var engine: String
    var corrector: String?
    var raw: [String] // 每段的原始识别结果（去口头禅、词表、AI 纠错之前）
    var text: String  // 最后输入的文字
    var marks: [Mark] = []
    /// 在“听写记录”里用别的引擎重新识别的结果（老记录没有这一项）
    struct Retry: Codable {
        var engine: String
        var date: Date
        var text: String
    }
    var retries: [Retry]?
}

enum Recordings {
    static let dir = Config.supportDir.appendingPathComponent("录音")
    static let limitBytes: Int64 = 500_000_000
    static let changed = Notification.Name("LocalDictationRecordingsChanged")

    static func audioURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".wav") }
    static func infoURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".json") }

    /// 听写结束时调用：写文件放到后台，不耽误输入
    static func save(samples: [Float], engine: String, corrector: String?, raw: [String], text: String) {
        guard samples.count >= 8000 else { return } // 不到半秒，多半是误按
        let date = Date()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let rec = Recording(id: f.string(from: date), date: date, seconds: Double(samples.count) / 16000,
                            engine: engine, corrector: corrector, raw: raw, text: text)
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? Wav.encode(samples).write(to: audioURL(rec.id))
            write(rec)
            prune()
            log("saved recording \(rec.id) (\(Int(rec.seconds))s)")
            DispatchQueue.main.async { NotificationCenter.default.post(name: changed, object: nil) }
        }
    }

    static func write(_ r: Recording) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        try? e.encode(r).write(to: infoURL(r.id), options: .atomic)
    }

    /// 全部记录，新的在前
    static func all() -> [Recording] {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? d.decode(Recording.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date > $1.date }
    }

    /// 删一条：放进废纸篓，后悔了还能拿回来
    static func remove(_ id: String) {
        for u in [audioURL(id), infoURL(id)] { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
    }

    /// 录音加起来超过 500 MB，从最旧的删起（文件名就是时间，按名字排就是按时间排）
    static func prune() {
        let fm = FileManager.default
        let wavs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let sizes = wavs.map(bytes)
        var total = sizes.reduce(0, +), i = 0
        while total > limitBytes, i < wavs.count - 1 {
            let id = wavs[i].deletingPathExtension().lastPathComponent
            try? fm.removeItem(at: audioURL(id))
            try? fm.removeItem(at: infoURL(id))
            total -= sizes[i]
            log("pruned recording \(id)")
            i += 1
        }
    }

    /// 录音一共占多少：“3.2 MB”“120 MB”
    static var totalSize: String {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let mb = Double(files.map(bytes).reduce(0, +)) / 1_000_000
        return mb < 10 ? String(format: "%.1f MB", mb) : "\(Int(mb)) MB"
    }

    private static func bytes(_ file: URL) -> Int64 { Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
}

// MARK: - 听写记录窗口

/// 右键菜单里也能标记
private final class MarkTextView: NSTextView {
    var extraMenu: (NSMenu, Int) -> Void = { _, _ in }
    override func menu(for event: NSEvent) -> NSMenu? {
        let m = super.menu(for: event) ?? NSMenu()
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        extraMenu(m, index)
        return m
    }
}

@MainActor
final class RecordingsWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    static let shared = RecordingsWindow()

    private var window: NSWindow?
    private var records: [Recording] = []
    private let table = NSTableView()
    private let info = NSTextField(labelWithString: "")
    private let playButton = NSButton()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let time = NSTextField(labelWithString: "0:00 / 0:00")
    private let textView = MarkTextView()
    private let versionPopup = NSPopUpButton()   // 看哪一份：听写时的结果，或者某次重新识别的结果
    private let enginePopup = NSPopUpButton()    // 用哪个引擎重新识别
    private let retryButton = NSButton(title: "重新识别", target: nil, action: nil)
    private let retryStatus = NSTextField(labelWithString: "")
    private var retrying: String?                // 正在重新识别的那条录音
    /// 和菜单栏共用的听写对象：重新识别时用的引擎和听写是同一个就不用再加载一份
    var dictation: Dictation?
    private let markButton = NSButton(title: "标记认错的词…", target: nil, action: nil)
    private let markList = NSTextField(wrappingLabelWithString: "")
    private let raw = NSTextField(wrappingLabelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let usage = NSTextField(labelWithString: "")
    private var player: AVAudioPlayer?
    private var ticker: Timer?

    private var current: Recording? { table.selectedRow >= 0 && table.selectedRow < records.count ? records[table.selectedRow] : nil }

    func show() {
        if window == nil { build() }
        reload(keep: current?.id)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "听写记录（测试版）"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 640, height: 420)
        w.delegate = self
        w.center()

        // 左边：录音列表
        table.addTableColumn(NSTableColumn(identifier: .init("rec")))
        table.headerView = nil
        table.rowHeight = 46
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        usage.font = .systemFont(ofSize: 11)
        usage.textColor = .secondaryLabelColor
        let reveal = NSButton(title: "在访达中显示", target: self, action: #selector(revealFolder))
        reveal.controlSize = .small
        reveal.bezelStyle = .accessoryBarAction
        let delete = NSButton(title: "删除", target: self, action: #selector(deleteCurrent))
        delete.controlSize = .small
        delete.bezelStyle = .accessoryBarAction
        let leftBar = NSStackView(views: [usage, NSView(), reveal, delete])
        leftBar.spacing = 4
        let left = NSStackView(views: [listScroll, leftBar])
        left.orientation = .vertical
        left.spacing = 6
        left.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 8)
        let leftBox = NSVisualEffectView()
        leftBox.material = .sidebar
        add(left, to: leftBox)

        // 右边：信息、播放、文字、标记
        info.font = .systemFont(ofSize: 12)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        playButton.bezelStyle = .circular
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放")
        playButton.target = self
        playButton.action = #selector(togglePlay)
        slider.target = self
        slider.action = #selector(seek)
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        time.textColor = .secondaryLabelColor
        let playerRow = NSStackView(views: [playButton, slider, time])
        playerRow.spacing = 8

        versionPopup.target = self
        versionPopup.action = #selector(versionChanged)
        enginePopup.autoenablesItems = false
        retryButton.target = self
        retryButton.action = #selector(retry)
        retryButton.bezelStyle = .push
        retryStatus.font = .systemFont(ofSize: 11.5)
        retryStatus.textColor = .secondaryLabelColor
        retryStatus.lineBreakMode = .byTruncatingTail
        let retryLabel = NSTextField(labelWithString: "用")
        let versionRow = NSStackView(views: [versionPopup, NSView(), retryLabel, enginePopup, retryButton])
        versionRow.spacing = 6

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.delegate = self
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.extraMenu = { [weak self] menu, index in self?.addMenuItems(menu, at: index) }
        let textScroll = NSScrollView()
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .lineBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = .textBackgroundColor

        markButton.target = self
        markButton.action = #selector(markSelection)
        markButton.keyEquivalent = "e"
        markButton.keyEquivalentModifierMask = .command
        markButton.isEnabled = false
        let markHint = NSTextField(labelWithString: "在上面选中认错的字词，点这里（⌘E）写上应该是什么；也可以右键")
        markHint.font = .systemFont(ofSize: 11.5)
        markHint.textColor = .secondaryLabelColor
        let markRow = NSStackView(views: [markButton, markHint])
        markRow.spacing = 10
        markList.font = .systemFont(ofSize: 12.5)
        raw.font = .systemFont(ofSize: 12)
        raw.textColor = .secondaryLabelColor
        raw.isSelectable = true
        empty.alignment = .center
        empty.textColor = .tertiaryLabelColor
        empty.stringValue = "还没有录音。\n在 设置 → 关于 里勾选“保存每次听写的录音”，再听写一次就会出现在这里。"

        let right = NSStackView(views: [info, playerRow, versionRow, retryStatus, textScroll, markRow, markList, raw, empty])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 10
        right.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        right.setCustomSpacing(2, after: versionRow)
        for v in [info, playerRow, versionRow, retryStatus, textScroll, markList, raw, empty] { v.widthAnchor.constraint(equalTo: right.widthAnchor, constant: -32).isActive = true }
        textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        textScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        let rightBox = NSVisualEffectView()
        rightBox.material = .windowBackground
        add(right, to: rightBox)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(leftBox)
        split.addArrangedSubview(rightBox)
        leftBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        leftBox.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        w.contentView = split
        split.setPosition(240, ofDividerAt: 0)
        window = w

        NotificationCenter.default.addObserver(forName: Recordings.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload(keep: self?.current?.id) }
        }
    }

    private func add(_ v: NSView, to box: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: box.topAnchor), v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: box.leadingAnchor), v.trailingAnchor.constraint(equalTo: box.trailingAnchor)])
    }

    private func reload(keep id: String?) {
        records = Recordings.all()
        table.reloadData()
        usage.stringValue = "\(records.count) 条 · \(Recordings.totalSize) / 500 MB"
        let row = id.flatMap { id in records.firstIndex { $0.id == id } } ?? (records.isEmpty ? -1 : 0)
        if row >= 0 { table.selectRowIndexes([row], byExtendingSelection: false) }
        showCurrent()
    }

    // MARK: 列表

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = records[row]
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(r.date) ? "今天 HH:mm" : "M月d日 HH:mm"
        var top = "\(f.string(from: r.date)) · \(Self.clock(r.seconds))"
        if !r.marks.isEmpty { top += " · 标了 \(r.marks.count) 处" }
        let a = NSTextField(labelWithString: top)
        a.font = .systemFont(ofSize: 12.5, weight: .medium)
        let b = NSTextField(labelWithString: r.text.isEmpty ? "（没识别出文字）" : r.text.replacingOccurrences(of: "\n", with: " "))
        b.font = .systemFont(ofSize: 11.5)
        b.textColor = .secondaryLabelColor
        b.lineBreakMode = .byTruncatingTail
        let s = NSStackView(views: [a, b])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 2
        s.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        b.widthAnchor.constraint(lessThanOrEqualTo: s.widthAnchor, constant: -8).isActive = true
        return s
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showCurrent() }

    // MARK: 右边

    private func showCurrent() {
        stopPlayer()
        player = nil
        let r = current
        for v: NSView in [info, playButton, slider, time, textView.enclosingScrollView!, markButton, markList, raw, retryStatus] { v.isHidden = r == nil }
        markButton.superview?.isHidden = r == nil
        versionPopup.superview?.isHidden = r == nil
        empty.isHidden = r != nil
        guard let r else { return }
        info.stringValue = "\(r.engine)" + (r.corrector.map { " + \($0) 纠错" } ?? "（没开 AI 纠错）") + " · 录音 \(Self.clock(r.seconds))"
        player = try? AVAudioPlayer(contentsOf: Recordings.audioURL(r.id))
        player?.prepareToPlay()
        slider.maxValue = max(player?.duration ?? r.seconds, 0.1)
        slider.doubleValue = 0
        updateTime()
        fillVersions(r, select: 0)
        fillEngines(r)
        if retrying == nil { retryStatus.stringValue = "听写时用的是 \(r.engine)，可以换一个引擎把这段录音再识别一遍，对比哪个准" }
        showVersion(r)
    }

    // MARK: 用别的引擎重新识别

    private var showingOriginal: Bool { versionPopup.indexOfSelectedItem <= 0 }

    private func fillVersions(_ r: Recording, select: Int) {
        versionPopup.removeAllItems()
        versionPopup.addItem(withTitle: "听写时的结果（\(r.engine)）")
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        for x in r.retries ?? [] { versionPopup.addItem(withTitle: "\(x.engine) 重新识别（\(f.string(from: x.date))）") }
        versionPopup.selectItem(at: min(select, versionPopup.numberOfItems - 1))
    }

    /// 装好的引擎能选；默认选一个和听写时不一样的（Whisper 装了就先选它，说英文时最准）
    private func fillEngines(_ r: Recording) {
        let keep = enginePopup.titleOfSelectedItem
        enginePopup.removeAllItems()
        for k in EngineKind.allCases {
            enginePopup.addItem(withTitle: k.isInstalled ? k.title : "\(k.title)（未下载）")
            enginePopup.lastItem?.representedObject = k.rawValue
            enginePopup.lastItem?.isEnabled = k.isInstalled
        }
        let installed = EngineKind.allCases.filter(\.isInstalled)
        let pick = installed.first { $0.title == keep } ?? installed.first { $0 == .whisper && $0.title != r.engine } ?? installed.first { $0.title != r.engine } ?? installed.first
        if let pick, let i = EngineKind.allCases.firstIndex(of: pick) { enginePopup.selectItem(at: i) }
        retryButton.isEnabled = pick != nil && retrying == nil
    }

    /// 右边的文字：听写时的结果可以标记；重新识别的结果只用来对比
    private func showVersion(_ r: Recording) {
        if showingOriginal {
            renderText(r)
            let rawText = r.raw.joined(separator: " / ")
            raw.stringValue = rawText.isEmpty ? "" : "纠错前的原始识别（每段用 / 隔开）：\n\(rawText)"
        } else {
            let x = (r.retries ?? [])[versionPopup.indexOfSelectedItem - 1]
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 5
            para.paragraphSpacing = 10
            textView.textStorage?.setAttributedString(NSAttributedString(string: x.text, attributes: [
                .font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.labelColor, .paragraphStyle: para]))
            markList.stringValue = "这是 \(x.engine) 重新识别的结果，只用来对比；要标记认错的词，请切回“听写时的结果”"
            raw.stringValue = ""
        }
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        markButton.isEnabled = false
    }

    @objc private func versionChanged() { if let r = current { showVersion(r) } }

    @objc private func retry() {
        guard let r = current, let dictation, retrying == nil,
              let kind = (enginePopup.selectedItem?.representedObject as? String).flatMap(EngineKind.init), kind.isInstalled else { return }
        guard dictation.state == .idle else { retryStatus.stringValue = "正在听写，说完再重新识别"; return }
        retrying = r.id
        retryButton.isEnabled = false
        let t0 = Date()
        let t = FileTranscriber(dictation: dictation)
        t.onProgress = { [weak self] _, message, _ in
            if self?.current?.id == r.id { self?.retryStatus.stringValue = message }
        }
        Task {
            var note: String, ok = false
            do {
                let text = try await t.run(Recordings.audioURL(r.id), kind, nil) // 不用 AI 纠错：看引擎本身认得准不准
                // 重新读一次：识别的这段时间里可能又标记过
                if var fresh = Recordings.all().first(where: { $0.id == r.id }) {
                    fresh.retries = (fresh.retries ?? []) + [Recording.Retry(engine: kind.title, date: Date(), text: text)]
                    Recordings.write(fresh)
                }
                note = "\(kind.title) 识别完了，用时 \(Int(Date().timeIntervalSince(t0))) 秒"
                ok = true
                log("retried recording \(r.id) with \(kind.rawValue) in \(Int(Date().timeIntervalSince(t0)))s")
            } catch {
                note = "\(kind.title) 识别出错：\(error.localizedDescription)"
                log("retry failed: \(error.localizedDescription)")
            }
            retrying = nil
            reload(keep: current?.id)
            if let cur = current, cur.id == r.id {
                if ok { fillVersions(cur, select: cur.retries?.count ?? 0); showVersion(cur) } // 直接显示新结果
                retryStatus.stringValue = note
            }
        }
    }

    private func renderText(_ r: Recording) {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 5
        para.paragraphSpacing = 10
        let s = NSMutableAttributedString(string: r.text, attributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.labelColor, .paragraphStyle: para])
        let ns = r.text as NSString
        for m in r.marks where NSMaxRange(m.range) <= ns.length {
            s.addAttributes([.backgroundColor: NSColor.systemYellow.withAlphaComponent(0.35),
                             .underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: NSColor.systemRed,
                             .toolTip: "应该是：\(m.right)"], range: m.range)
        }
        textView.textStorage?.setAttributedString(s)
        markList.stringValue = r.marks.isEmpty ? "还没有标记" :
            "已标记 \(r.marks.count) 处：" + r.marks.sorted { $0.location < $1.location }.map { "\($0.wrong) → \($0.right)" }.joined(separator: "　")
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        markButton.isEnabled = current != nil && showingOriginal && textView.selectedRange().length > 0
    }

    private func addMenuItems(_ menu: NSMenu, at index: Int) {
        guard let r = current, showingOriginal else { return }
        menu.insertItem(.separator(), at: 0)
        if let i = r.marks.firstIndex(where: { NSLocationInRange(index, $0.range) }) {
            let item = NSMenuItem(title: "删除这处标记（\(r.marks[i].wrong) → \(r.marks[i].right)）", action: #selector(removeMark(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            menu.insertItem(item, at: 0)
        }
        if textView.selectedRange().length > 0 {
            let item = NSMenuItem(title: "标记认错的词…", action: #selector(markSelection), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
        }
    }

    @objc private func markSelection() {
        guard var r = current, showingOriginal, let w = window else { return }
        let range = textView.selectedRange()
        guard range.length > 0, range.location + range.length <= (r.text as NSString).length else { return }
        let wrong = (r.text as NSString).substring(with: range)

        let a = NSAlert()
        a.messageText = "「\(wrong)」应该是？"
        a.informativeText = "写上正确的字词。标记会记在这条录音里，以后用来测试识别和纠错。"
        let field = NSTextField(string: wrong)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        let alsoVocab = NSButton(checkboxWithTitle: "同时加到词表", target: nil, action: nil)
        let box = NSStackView(views: [field, alsoVocab])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        box.frame = NSRect(x: 0, y: 0, width: 280, height: 54)
        a.accessoryView = box
        a.addButton(withTitle: "标记")
        a.addButton(withTitle: "取消")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .alertFirstButtonReturn, let self else { return }
                let right = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !right.isEmpty, right != wrong else { return }
                r.marks.removeAll { NSIntersectionRange($0.range, range).length > 0 }
                r.marks.append(.init(location: range.location, length: range.length, wrong: wrong, right: right))
                Recordings.write(r)
                if alsoVocab.state == .on {
                    // 读音相近的（同音字、英文拼错一两个字母）只要写正确的词；差得远的写成“错的 => 对的”
                    Vocabulary.add(Self.soundsAlike(wrong, right) ? right : "\(wrong) => \(right)")
                }
                log("marked \(r.id): \(wrong) -> \(right)")
                self.reload(keep: r.id)
            }
        }
    }

    /// 读音（拼音）一样，或者英文只差一两个字母：词表里写正确的词就能自动换
    private static func soundsAlike(_ a: String, _ b: String) -> Bool {
        let pa = a.map(Pinyin.of), pb = b.map(Pinyin.of)
        if a.count == b.count, !pa.contains(nil), pa == pb { return true }
        let v = Vocabulary(terms: [b])
        return v.latinFix(a) == b
    }

    @objc private func removeMark(_ sender: NSMenuItem) {
        guard var r = current, sender.tag < r.marks.count else { return }
        r.marks.remove(at: sender.tag)
        Recordings.write(r)
        reload(keep: r.id)
    }

    @objc private func deleteCurrent() {
        guard let r = current else { return }
        stopPlayer()
        player = nil
        Recordings.remove(r.id)
        reload(keep: nil)
    }

    @objc private func revealFolder() {
        try? FileManager.default.createDirectory(at: Recordings.dir, withIntermediateDirectories: true)
        if let r = current { NSWorkspace.shared.activateFileViewerSelecting([Recordings.audioURL(r.id)]) }
        else { NSWorkspace.shared.open(Recordings.dir) }
    }

    // MARK: 播放

    @objc private func togglePlay() {
        guard let p = player else { return }
        if p.isPlaying { stopPlayer() } else {
            if p.currentTime >= p.duration - 0.05 { p.currentTime = 0 }
            p.play()
            playButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
            ticker = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        }
    }

    @objc private func tick() {
        guard let p = player else { return }
        slider.doubleValue = p.currentTime
        updateTime()
        if !p.isPlaying { stopPlayer() }
    }

    @objc private func seek() {
        player?.currentTime = slider.doubleValue
        updateTime()
    }

    private func stopPlayer() {
        player?.pause()
        ticker?.invalidate()
        ticker = nil
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放")
    }

    private func updateTime() {
        time.stringValue = "\(Self.clock(player?.currentTime ?? 0)) / \(Self.clock(player?.duration ?? current?.seconds ?? 0))"
    }

    private static func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    func windowWillClose(_ notification: Notification) { stopPlayer() }
}

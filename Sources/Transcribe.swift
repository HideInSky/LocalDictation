// 转写音频文件：把音频或视频拖进窗口 → 选识别引擎和 AI 纠错（先看预计用时和内存）→ 转成文字、分好段。
// 识别和纠错是先后做的（识别完先把识别模型放掉再开纠错模型），所以内存只算两者里大的那个。

import AppKit
import AVFoundation
import UniformTypeIdentifiers

enum AudioFile {
    /// 任意音频或视频文件（m4a、mp3、wav、mp4、mov…）→ 16 kHz 单声道 Float32
    static func load(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure("这个文件里没有声音") }
        return try await Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            ])
            reader.add(output)
            guard reader.startReading() else { throw Failure("读不了这个文件：\(reader.error?.localizedDescription ?? "")") }
            var samples: [Float] = []
            while let sb = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                let n = CMBlockBufferGetDataLength(block) / 4
                let start = samples.count
                samples.append(contentsOf: repeatElement(0, count: n))
                samples.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress! + start * 4) }
            }
            guard reader.status == .completed else { throw Failure("读这个文件时出错：\(reader.error?.localizedDescription ?? "")") }
            return samples
        }.value
    }

    static func duration(_ url: URL) async -> Double? {
        guard let d = try? await AVURLAsset(url: url).load(.duration), d.seconds.isFinite, d.seconds > 0 else { return nil }
        return d.seconds
    }
}

extension Segmenter {
    /// 整段音频一次切成句子（转写文件用）
    static func split(_ samples: [Float]) -> [[Float]] {
        let s = Segmenter()
        var out: [[Float]] = []
        s.onSegment = { out.append($0) }
        for i in stride(from: 0, to: samples.count, by: 16000) { s.push(Array(samples[i..<min(i + 16000, samples.count)])) }
        s.flush()
        return out
    }
}

/// 转写一个文件（窗口和命令行测试共用）
@MainActor
final class FileTranscriber {
    let dictation: Dictation
    var cancelled = false
    /// 进度（nil = 还不知道要多久）、状态文字、目前转好的文字
    var onProgress: (Double?, String, String?) -> Void = { _, _, _ in }

    init(dictation: Dictation) { self.dictation = dictation }

    /// 读音频 → 切句 → 一块一块识别 →（放掉识别模型）→ AI 改错字 → 分段
    func run(_ url: URL, _ kind: EngineKind, _ corrector: Corrector?) async throws -> String {
        onProgress(nil, "正在读取音频…", nil)
        let samples = try await AudioFile.load(url)
        let total = Double(samples.count) / 16000
        let maxMs = kind.maxChunkMs
        let chunks = await Task.detached { Dictation.chunks(Segmenter.split(samples), maxMs: maxMs) }.value
        guard !chunks.isEmpty else { throw Failure("没有听到说话的声音") }

        let reuse = dictation.engine.kind == kind // 和听写用的是同一个引擎就直接用，不重复加载
        let engine = reuse ? dictation.engine : makeEngine(kind)
        onProgress(nil, "正在加载 \(kind.title)…", nil)
        try await engine.prepare()

        // 识别：识别占进度条的大头；用 AI 时留后面一段给纠错
        let asrShare = corrector == nil ? 1.0 : 0.6
        let vocab = Vocabulary.load()
        var parts: [String] = [], done = 0.0
        for c in chunks {
            if cancelled { break }
            let raw = try await engine.transcribe(c).trimmingCharacters(in: .whitespacesAndNewlines)
            let t = vocab.apply(TextCleaner.removeFillers(TextCleaner.clean(await engine.punctuate(raw))))
            if !t.isEmpty { parts.append(t) }
            done += Double(c.count) / 16000
            onProgress(min(done / total, 1) * asrShare, "正在识别 \(TranscribeWindow.clock(min(done, total))) / \(TranscribeWindow.clock(total))", parts.joined(separator: "\n\n"))
        }
        if dictation.state == .idle { engine.unload() } // 先放掉识别模型，再开纠错模型，内存不会叠在一起
        else if !reuse { engine.unload() }

        var sentences = parts.flatMap(TextCleaner.sentences)
        guard let corrector, !cancelled, !sentences.isEmpty else { return TextCleaner.paragraphs(byLength: sentences).joined(separator: "\n\n") }

        onProgress(nil, "正在加载 \(corrector.title)…", nil)
        try await dictation.polisher.prepare()
        var fixed: [String] = []
        for (i, p) in parts.enumerated() {
            if cancelled { fixed += parts[i...]; break }
            fixed.append(vocab.apply((try? await dictation.polisher.polish(p)) ?? p))
            onProgress(asrShare + (1 - asrShare) * 0.7 * Double(i + 1) / Double(parts.count), "AI 正在改错字 \(i + 1) / \(parts.count)",
                       (fixed + parts[(i + 1)...]).joined(separator: "\n\n"))
        }
        sentences = fixed.flatMap(TextCleaner.sentences)

        var paragraphs = TextCleaner.paragraphs(byLength: sentences)
        if Polisher.canSplitParagraphs(corrector), !cancelled {
            onProgress(asrShare + (1 - asrShare) * 0.75, "AI 正在按意思分段…", nil)
            if let groups = try? await dictation.polisher.paragraphs(sentences) { paragraphs = TextCleaner.tidy(groups) }
        }
        onProgress(1, "完成", nil)
        if dictation.state == .idle { dictation.polisher.unload() }
        return paragraphs.joined(separator: "\n\n")
    }

}

/// 可以把文件拖进来、也可以点一下选文件的虚线框
private final class DropZone: NSView {
    var onFile: (URL) -> Void = { _ in }
    let title = NSTextField(labelWithString: "把音频或视频文件拖到这里")
    let detail = NSTextField(labelWithString: "或者点这里选择文件 · m4a、mp3、wav、mp4、mov 都可以")
    private var hovering = false { didSet { needsDisplay = true } }
    static let types: [UTType] = [.audio, .movie, .audiovisualContent]

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        let icon = NSImageView(image: NSImage(systemSymbolName: "waveform.badge.plus", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 26, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [icon, title, detail])
        stack.orientation = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24)])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        (hovering ? NSColor.controlAccentColor.withAlphaComponent(0.08) : NSColor.quaternaryLabelColor.withAlphaComponent(0.06)).setFill()
        path.fill()
        path.lineWidth = 1.5
        path.setLineDash([6, 4], count: 2, phase: 0)
        (hovering ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
        path.stroke()
    }

    private func fileURL(_ info: NSDraggingInfo) -> URL? {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            guard let t = UTType(filenameExtension: $0.pathExtension) else { return false }
            return Self.types.contains { t.conforms(to: $0) }
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { hovering = fileURL(sender) != nil; return hovering ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { hovering = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hovering = false
        guard let url = fileURL(sender) else { return false }
        onFile(url)
        return true
    }
    override func mouseDown(with event: NSEvent) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.types
        panel.message = "选择要转成文字的音频或视频"
        if panel.runModal() == .OK, let url = panel.url { onFile(url) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

@MainActor
final class TranscribeWindow: NSObject, NSWindowDelegate {
    static let shared = TranscribeWindow()

    private var window: NSWindow?
    private var dictation: Dictation!
    private let drop = DropZone()
    private let enginePopup = NSPopUpButton()
    private let engineNote = NSTextField(labelWithString: "")
    private let polishBox = NSButton(checkboxWithTitle: "AI 改错字、分段", target: nil, action: nil)
    private let correctorPopup = NSPopUpButton()
    private let polishNote = NSTextField(wrappingLabelWithString: "")
    private let estimate = NSTextField(wrappingLabelWithString: "")
    private let startButton = NSButton(title: "开始转写", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let textView = NSTextView()
    private let copyButton = NSButton(title: "复制全部", target: nil, action: nil)
    private let saveButton = NSButton(title: "存为文本…", target: nil, action: nil)

    private var file: URL?, duration: Double?
    private var job: Task<Void, Never>?
    private var transcriber: FileTranscriber?

    func show(_ dictation: Dictation) {
        self.dictation = dictation
        if window == nil { build() }
        refreshChoices()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: 界面

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "转写音频文件"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 460, height: 520)
        w.delegate = self
        w.center()
        let root = NSVisualEffectView()
        root.material = .sidebar
        w.contentView = root

        drop.onFile = { [weak self] in self?.choose($0) }
        drop.heightAnchor.constraint(equalToConstant: 104).isActive = true

        enginePopup.autoenablesItems = false
        enginePopup.target = self
        enginePopup.action = #selector(choicesChanged)
        correctorPopup.autoenablesItems = false
        correctorPopup.target = self
        correctorPopup.action = #selector(choicesChanged)
        polishBox.target = self
        polishBox.action = #selector(choicesChanged)
        polishBox.state = .on
        for l in [engineNote, polishNote, estimate] { l.font = .systemFont(ofSize: 11.5); l.textColor = .secondaryLabelColor }
        estimate.font = .systemFont(ofSize: 13)
        estimate.textColor = .labelColor
        let more = NSButton(title: "下载更多模型…", target: self, action: #selector(openSetup))
        more.bezelStyle = .accessoryBarAction
        more.controlSize = .small

        let label = { (s: String) -> NSTextField in let l = NSTextField(labelWithString: s); l.textColor = .secondaryLabelColor; return l }
        let grid = NSGridView(views: [
            [label("识别引擎"), NSStackView(views: [enginePopup, more])],
            [NSGridCell.emptyContentView, engineNote],
            [label("AI 纠错"), NSStackView(views: [polishBox, correctorPopup])],
            [NSGridCell.emptyContentView, polishNote],
            [label("预计"), estimate],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        for r in [1, 3] { grid.row(at: r).topPadding = -2 }
        grid.row(at: 4).topPadding = 6

        startButton.target = self
        startButton.action = #selector(startOrStop)
        startButton.bezelStyle = .push
        startButton.keyEquivalent = "\r"
        startButton.controlSize = .large
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.isHidden = true
        status.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let runRow = NSStackView(views: [startButton, progress, status])
        runRow.spacing = 12
        progress.widthAnchor.constraint(equalToConstant: 140).isActive = true

        textView.isRichText = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor]
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)

        for b in [copyButton, saveButton] { b.bezelStyle = .accessoryBarAction; b.controlSize = .small; b.target = self; b.isEnabled = false }
        copyButton.action = #selector(copyAll)
        saveButton.action = #selector(save)
        let footer = NSStackView(views: [NSView(), copyButton, saveButton])

        let stack = NSStackView(views: [drop, grid, runRow, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 20, bottom: 12, right: 20)
        stack.setCustomSpacing(8, after: scroll)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ] + [drop, scroll, footer].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40) })
        window = w
    }

    /// 下拉菜单：装好的能选，没装的灰着标“未下载”
    private func refreshChoices() {
        let engine = selectedEngine ?? Prefs.engine
        enginePopup.removeAllItems()
        for k in EngineKind.allCases {
            enginePopup.addItem(withTitle: k.isInstalled ? k.title : "\(k.title)（未下载）")
            enginePopup.lastItem?.representedObject = k.rawValue
            enginePopup.lastItem?.isEnabled = k.isInstalled
        }
        let pick = engine.isInstalled ? engine : EngineKind.allCases.first { $0.isInstalled }
        if let pick, let i = EngineKind.allCases.firstIndex(of: pick) { enginePopup.selectItem(at: i) }

        let corrector = selectedCorrector ?? dictation.polisher.corrector
        correctorPopup.removeAllItems()
        for c in Corrector.allCases {
            correctorPopup.addItem(withTitle: c.isInstalled ? c.title : "\(c.title)（未下载）")
            correctorPopup.lastItem?.representedObject = c.rawValue
            correctorPopup.lastItem?.isEnabled = c.isInstalled
        }
        if let corrector, corrector.isInstalled, let i = Corrector.allCases.firstIndex(of: corrector) { correctorPopup.selectItem(at: i) }
        choicesChanged()
    }

    private var selectedEngine: EngineKind? {
        (enginePopup.selectedItem?.representedObject as? String).flatMap(EngineKind.init).flatMap { $0.isInstalled ? $0 : nil }
    }
    private var selectedCorrector: Corrector? {
        (correctorPopup.selectedItem?.representedObject as? String).flatMap(Corrector.init).flatMap { $0.isInstalled ? $0 : nil }
    }
    private var polishReady: Bool { Setup.tool("llama-server") != nil && selectedCorrector != nil }
    private var usePolish: Bool { polishReady && polishBox.state == .on }

    @objc private func choicesChanged() {
        let busy = job != nil
        polishBox.isEnabled = polishReady && !busy
        correctorPopup.isEnabled = polishReady && polishBox.state == .on && !busy
        enginePopup.isEnabled = !busy
        engineNote.stringValue = selectedEngine?.note ?? "还没有下载识别引擎，点右边“下载更多模型…”"
        if !polishReady {
            polishNote.stringValue = "还没装 AI 纠错模型，可以在“下载更多模型…”里装。不用也行：会按长度自动分段。"
        } else if !usePolish {
            polishNote.stringValue = "不用 AI：只按长度自动分段，每段一两百字。"
        } else if Polisher.canSplitParagraphs(selectedCorrector) {
            polishNote.stringValue = "改同音错字，再按意思分成自然段。"
        } else {
            polishNote.stringValue = "改同音错字；这个模型不会按意思分段，会按长度分段。想按意思分段请选 Qwen3.5 2B。"
        }
        updateEstimate()
        startButton.isEnabled = busy || (file != nil && selectedEngine != nil)
    }

    private func updateEstimate() {
        guard let engine = selectedEngine else { estimate.stringValue = "—"; return }
        let gb = { (mb: Double) in String(format: "%.1f GB", mb / 1000) }
        let ram = "\(ProcessInfo.processInfo.physicalMemory >> 30) GB" // 16 GB 的 Mac 显示 16 GB
        var memory = Double(engine.memoryMB), seconds = 0.0
        if let d = duration {
            let chars = d * 7 // 普通语速一秒约 7 个字
            seconds = engine.speed.load + d * engine.speed.perSecond + d * 0.003
            memory += d * 0.064 // 音频本身：一秒 64 KB
            if usePolish, let c = selectedCorrector {
                seconds += 4 + chars / c.charsPerSecond + (Polisher.canSplitParagraphs(c) ? chars / 150 : 0)
                memory = max(memory, Double(c.memoryMB))
            }
        } else if usePolish, let c = selectedCorrector {
            memory = max(memory, Double(c.memoryMB))
        }
        let time = duration == nil ? "选好文件后显示要多久" : "用时 \(Self.spoken(seconds))"
        estimate.stringValue = "\(time) · 最多占内存约 \(gb(memory))（这台 Mac 共 \(ram)）"
    }

    /// 125 → “约 2 分钟”
    static func spoken(_ s: Double) -> String {
        if s < 10 { return "几秒钟" }
        if s < 60 { return "约 \(Int((s / 5).rounded(.up)) * 5) 秒" }
        if s < 3600 { return "约 \(Int((s / 60).rounded())) 分钟" }
        return String(format: "约 %.1f 小时", s / 3600)
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func choose(_ url: URL) {
        guard job == nil else { return }
        file = url
        duration = nil
        drop.title.stringValue = url.lastPathComponent
        drop.detail.stringValue = "正在读取时长…（点这里换一个文件）"
        textView.string = ""
        copyButton.isEnabled = false
        saveButton.isEnabled = false
        status.stringValue = ""
        progress.isHidden = true
        choicesChanged()
        Task {
            let d = await AudioFile.duration(url)
            guard file == url else { return }
            duration = d
            drop.detail.stringValue = (d.map { "时长 \(Self.clock($0))" } ?? "读不出时长，可能不是音频文件") + " · 点这里换一个文件"
            choicesChanged()
        }
    }

    // MARK: 转写

    @objc private func startOrStop() {
        if job != nil { transcriber?.cancelled = true; status.stringValue = "正在停止…"; return }
        guard let url = file, let engine = selectedEngine else { return }
        let corrector = usePolish ? selectedCorrector : nil
        if let c = corrector, c != dictation.polisher.corrector { Prefs.corrector = c; dictation.polisher.unload() } // 和菜单里的选择保持一致
        textView.string = ""
        copyButton.isEnabled = false
        saveButton.isEnabled = false
        startButton.title = "停止"
        startButton.keyEquivalent = ""
        progress.isHidden = false
        progress.doubleValue = 0
        let t0 = Date()
        job = Task {
            do {
                let t = FileTranscriber(dictation: dictation)
                t.onProgress = { fraction, message, partial in
                    self.progress.isIndeterminate = fraction == nil
                    if let f = fraction { self.progress.stopAnimation(nil); self.progress.doubleValue = f } else { self.progress.startAnimation(nil) }
                    self.status.stringValue = message
                    if let partial { self.textView.string = partial; self.textView.scrollToEndOfDocument(nil) }
                }
                transcriber = t
                let text = try await t.run(url, engine, corrector)
                textView.string = text
                textView.scrollToBeginningOfDocument(nil)
                status.stringValue = (t.cancelled ? "已停止，下面是已经转好的部分" : "完成") + " · 用时 \(Self.clock(Date().timeIntervalSince(t0))) · \(text.filter { !$0.isWhitespace }.count) 字"
                log("transcribed \(url.lastPathComponent) with \(engine.rawValue)\(corrector.map { "+\($0.rawValue)" } ?? "") in \(Int(Date().timeIntervalSince(t0)))s")
            } catch {
                status.stringValue = "出错了：\(error.localizedDescription)"
                log("transcribe failed: \(error.localizedDescription)")
            }
            copyButton.isEnabled = !textView.string.isEmpty
            saveButton.isEnabled = !textView.string.isEmpty
            progress.isHidden = true
            startButton.title = "开始转写"
            startButton.keyEquivalent = "\r"
            job = nil
            transcriber = nil
            choicesChanged()
        }
        choicesChanged()
    }

    // MARK: 结果

    @objc private func copyAll() {
        Typer.copy(textView.string)
        status.stringValue = "已复制，按 ⌘V 粘贴"
    }

    @objc private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = ((file?.deletingPathExtension().lastPathComponent) ?? "转写") + ".txt"
        guard let w = window else { return }
        panel.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let url = panel.url, let self else { return }
            do { try self.textView.string.write(to: url, atomically: true, encoding: .utf8); self.status.stringValue = "已保存到 \(url.lastPathComponent)" }
            catch { self.status.stringValue = "保存失败：\(error.localizedDescription)" }
        }
    }

    @objc private func openSetup() { ModelsWindow.shared.show() }


    func windowDidBecomeKey(_ notification: Notification) { if job == nil { refreshChoices() } } // 下载完模型回来时刷新
}

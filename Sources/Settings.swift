// “设置”窗口：通用、识别、关于三页。只放最常用的几项，改完马上生效、不用重启

import AppKit
import Carbon.HIToolbox
import ServiceManagement

/// 开机自动启动（系统的“登录项”，系统设置 → 通用 → 登录项 里也能看到、关掉）
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { log("login item \(on): \(error)") }
    }

    /// 第一次打开时默认开启开机自动启动；之后以用户的选择为准
    static func enableOnFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: "loginItemDecided") else { return }
        UserDefaults.standard.set(true, forKey: "loginItemDecided")
        set(true)
    }

    /// 这次是不是开机自动启动的（是的话不弹任何窗口）
    static var launchedAtLogin: Bool {
        let e = NSAppleEventManager.shared().currentAppleEvent
        return e?.eventID == kAEOpenApplication && e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    weak var app: AppDelegate?
    private var window: NSWindow?
    private var tabs: NSTabViewController?
    private var recorder: Any?          // 正在录快捷键时的按键监听
    private var hotKeyButton: NSButton?
    private var hotKeyNote: NSTextField?
    private var pauseLabel: NSTextField?
    private let labelWidth: CGFloat = 130, controlWidth: CGFloat = 340
    private static let hotKeyHelp = "点左边的按钮，再按下想用的组合键（要带 ⌃ ⌥ ⌘ 里至少一个）。"

    func show() {
        if window == nil {
            let t = NSTabViewController()
            t.tabStyle = .toolbar
            t.canPropagateSelectedChildViewControllerTitle = false // 不然标题会变成“Untitled”
            tabs = t
            let w = NSWindow(contentViewController: t)
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        rebuild()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { stopRecording(apply: false) }

    func windowDidBecomeKey(_ notification: Notification) { // 从下载窗口回来时，“已下载”的状态是新的
        if recorder == nil { rebuild() }
    }

    private func rebuild() {
        guard let t = tabs else { return }
        let selected = t.selectedTabViewItemIndex
        for item in t.tabViewItems { t.removeTabViewItem(item) }
        for (title, symbol, view) in [("通用", "gearshape", general()), ("识别", "waveform", recognition()), ("关于", "info.circle", about())] {
            let vc = NSViewController()
            vc.view = view
            vc.preferredContentSize = view.fittingSize // 每页多高窗口就多高，多余的空白不摊到行里
            vc.title = title
            let item = NSTabViewItem(viewController: vc)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            t.addTabViewItem(item)
        }
        t.selectedTabViewItemIndex = max(0, selected)
        window?.title = "设置"
    }

    // MARK: 三页

    private func general() -> NSView {
        let hk = button(Prefs.hotKeyLabel, #selector(recordHotKey))
        hk.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        hotKeyButton = hk
        let reset = button("恢复默认", #selector(resetHotKey))
        reset.isEnabled = Prefs.hotKeyLabel != Config.defaultHotKey.label
        let note = hint(Self.hotKeyHelp)
        hotKeyNote = note

        let mic = NSPopUpButton()
        mic.addItem(withTitle: "跟随系统默认" + (AudioInputs.systemDefault.map { "（现在是 \($0.name)）" } ?? ""))
        for d in AudioInputs.all {
            mic.addItem(withTitle: d.name)
            mic.lastItem?.representedObject = d.uid
            if d.uid == AudioInputs.pinned?.uid { mic.select(mic.lastItem) }
        }
        mic.target = self
        mic.action = #selector(chooseMic(_:))

        return page([
            ("开始/停止听写", hstack([hk, reset]), note),
            ("", check("按住快捷键说话，松开就输入", Prefs.holdToTalk, #selector(toggleHold(_:))),
             hint("不勾的话：按一下开始，说完按 Enter 输入，或再按一下快捷键。")),
            ("麦克风", mic, nil),
            ("开机时", check("自动打开本地听写", LoginItem.enabled, #selector(toggleLogin(_:))),
             hint("在菜单栏里待命，不占内存：模型要说话时才加载，停用 5 分钟自动释放。")),
            ("自己打开 App 时", check("显示“转写音频文件”窗口", Prefs.showTranscribeOnLaunch, #selector(toggleTranscribe(_:))), nil),
        ])
    }

    private func recognition() -> NSView {
        let engine = NSPopUpButton()
        let current = app?.currentEngine ?? Prefs.engine
        for k in EngineKind.allCases {
            engine.addItem(withTitle: k.isInstalled ? k.title : "\(k.title)（未下载）")
            engine.lastItem?.representedObject = k.rawValue
        }
        engine.selectItem(at: EngineKind.allCases.firstIndex(of: current) ?? 0)
        engine.target = self
        engine.action = #selector(chooseEngine(_:))

        // AI 纠错：识别完改同音错字；Qwen3.5 2B 还会边说边按意思分段
        let corrector = NSPopUpButton()
        corrector.addItem(withTitle: "不用")
        let active = Prefs.polish ? Corrector.installed : nil
        for c in Corrector.allCases {
            corrector.addItem(withTitle: c.isInstalled ? c.title : "\(c.title)（未下载）")
            corrector.lastItem?.representedObject = c.rawValue
            if c == active { corrector.select(corrector.lastItem) }
        }
        corrector.target = self
        corrector.action = #selector(chooseCorrector(_:))
        let polishNote: String
        if let c = active {
            let total = current.memoryMB + c.memoryMB
            polishNote = total <= Config.memoryBudgetMB
                ? "\(c.stats.role)。加上识别引擎一共占内存约 \(String(format: "%.1f", Double(total) / 1000)) GB。"
                : "和\(current.title)加起来超过 3 GB，用这个引擎时纠错会暂停。"
        } else {
            polishNote = "不纠错也能用：识别结果直接输入，偶尔会有同音错字，按长度分段。"
        }

        let slider = NSSlider(value: Double(Prefs.silenceMs) / 1000, minValue: 0.4, maxValue: 1.5, target: self, action: #selector(pauseChanged(_:)))
        slider.numberOfTickMarks = 12
        slider.allowsTickMarkValuesOnly = true
        slider.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let value = NSTextField(labelWithString: Self.pauseText)
        value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        pauseLabel = value

        let words = button("编辑词表…", #selector(openWords))
        let transcribe = button("转写音频文件…", #selector(openTranscribe))
        let info = button("查看模型参数…", #selector(openModelInfo))
        let models = button("下载/卸载模型…", #selector(openModels))

        return page([
            ("识别引擎", engine, hint(current.note)),
            ("AI 纠错", corrector, hint(polishNote)),
            ("停顿多久算说完一句", hstack([slider, value]), hint("说话慢、爱停顿的人调长一点；默认 0.7 秒。")),
            ("词表", words, hint("人名、公司名、专业词总被听错？加到词表里，以后就按词表写。")),
            ("音频文件", transcribe, hint("录音、播客、会议音频拖进去，转成分好段的文字。")),
            ("", hstack([info, models]), nil),
        ])
    }

    private func about() -> NSView {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let title = NSTextField(labelWithString: "本地听写 \(version)")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let privacy = hint("说的话只在这台 Mac 上识别，不上传、不联网（只有下载模型时联网）。不收费，不用注册账号。")
        privacy.textColor = .labelColor
        let author = NSTextField(labelWithString: "由 Yc 开发")
        let github = NSButton(title: "GitHub：HideInSky", target: self, action: #selector(openGitHub))
        github.isBordered = false
        github.contentTintColor = .linkColor
        github.toolTip = "https://github.com/HideInSky"

        let log = button("查看日志", #selector(openLog))
        let folder = button("打开模型文件夹", #selector(openFolder))
        let records = button("听写记录…", #selector(openRecordings))
        let reset = button("恢复全部默认设置…", #selector(resetAll))

        return page([
            ("", title, privacy),
            ("", hstack([author, github]), nil),
            ("", hstack([log, folder]), hint("遇到问题时，把日志发给作者。日志里只有用了什么模型、花了多久，没有你说的话。")),
            ("", hstack([check("保存每次听写的录音（测试版）", Prefs.saveRecordings, #selector(toggleRecordings(_:))), records]),
             hint("录音和识别结果只存在这台 Mac 上。在“听写记录”里可以回放，选中认错的词写上应该是什么。录音加起来超过 500 MB 会自动删最旧的。")),
            ("", reset, nil),
        ])
    }

    // MARK: 排版：左边标题（右对齐），右边控件，下面一行灰色说明

    private func page(_ rows: [(String, NSView, NSTextField?)]) -> NSView {
        var grid: [[NSView]] = []
        for (title, control, note) in rows {
            let l = NSTextField(labelWithString: title.isEmpty ? "" : title + "：")
            l.alignment = .right
            grid.append([l, control])
            if let note {
                note.preferredMaxLayoutWidth = controlWidth
                grid.append([NSGridCell.emptyContentView, note])
            }
        }
        let g = NSGridView(views: grid)
        g.column(at: 0).width = labelWidth
        g.column(at: 0).xPlacement = .trailing
        g.column(at: 1).width = controlWidth
        g.rowSpacing = 6
        g.columnSpacing = 10
        for i in 0..<g.numberOfRows {
            let r = g.row(at: i)
            r.yPlacement = .center
            // 说明行贴着上面的控件；每组之间空一点
            if r.cell(at: 0).contentView == nil { r.topPadding = -2 } else if i > 0 { r.topPadding = 12 }
        }
        g.translatesAutoresizingMaskIntoConstraints = false
        let v = NSVisualEffectView()
        v.material = .windowBackground
        v.addSubview(g)
        NSLayoutConstraint.activate([
            g.topAnchor.constraint(equalTo: v.topAnchor, constant: 22), g.bottomAnchor.constraint(lessThanOrEqualTo: v.bottomAnchor, constant: -24),
            g.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20), g.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -28),
        ])
        return v
    }

    private func hstack(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.spacing = 8
        return s
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .push
        return b
    }

    private func check(_ title: String, _ on: Bool, _ action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.state = on ? .on : .off
        return b
    }

    private func hint(_ s: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 11.5)
        l.textColor = .secondaryLabelColor
        l.setContentHuggingPriority(.defaultHigh, for: .vertical)
        return l
    }

    // MARK: 快捷键录制

    @objc private func recordHotKey() {
        if recorder != nil { return stopRecording(apply: false) }
        app?.suspendHotKey()
        hotKeyButton?.title = "请按下组合键…"
        hotKeyNote?.stringValue = "按 Esc 取消。"
        hotKeyNote?.textColor = .secondaryLabelColor
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            self?.captured(e)
            return nil
        }
    }

    private func captured(_ e: NSEvent) {
        let flags = e.modifierFlags.intersection([.control, .option, .shift, .command])
        if e.keyCode == UInt16(kVK_Escape), flags.isEmpty { return stopRecording(apply: false) }
        guard !flags.intersection([.control, .option, .command]).isEmpty else {
            hotKeyNote?.stringValue = "要带 ⌃ ⌥ ⌘ 里至少一个，不然打字时会误触。"
            hotKeyNote?.textColor = .systemRed
            return
        }
        var mods: UInt32 = 0, label = ""
        if flags.contains(.control) { mods |= UInt32(controlKey); label += "⌃" }
        if flags.contains(.option) { mods |= UInt32(optionKey); label += "⌥" }
        if flags.contains(.shift) { mods |= UInt32(shiftKey); label += "⇧" }
        if flags.contains(.command) { mods |= UInt32(cmdKey); label += "⌘" }
        label += Self.keyName(e)
        let old = Prefs.hotKey
        Prefs.hotKey = (UInt32(e.keyCode), mods, label)
        stopRecording(apply: true)
        if app?.registerHotKey() == false { // 被系统或别的 App 占用：换回原来的
            Prefs.hotKey = old
            app?.registerHotKey()
            hotKeyButton?.title = old.label
            hotKeyNote?.stringValue = "\(label) 被系统或别的 App 占用了，换一个吧。"
            hotKeyNote?.textColor = .systemRed
        }
    }

    private func stopRecording(apply: Bool) {
        if let r = recorder { NSEvent.removeMonitor(r) }
        guard recorder != nil else { return }
        recorder = nil
        if !apply { app?.registerHotKey() }
        hotKeyButton?.title = Prefs.hotKeyLabel
        hotKeyNote?.stringValue = Self.hotKeyHelp
        hotKeyNote?.textColor = .secondaryLabelColor
    }

    private static func keyName(_ e: NSEvent) -> String {
        let names: [Int: String] = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
                                    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                                    kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
                                    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                                    kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
        if let n = names[Int(e.keyCode)] { return n }
        return (e.charactersIgnoringModifiers ?? "?").uppercased()
    }

    // MARK: 动作

    @objc private func resetHotKey() {
        Prefs.hotKey = Config.defaultHotKey
        app?.registerHotKey()
        rebuild()
    }
    @objc private func toggleHold(_ b: NSButton) { Prefs.holdToTalk = b.state == .on }
    @objc private func toggleLogin(_ b: NSButton) {
        LoginItem.set(b.state == .on)
        b.state = LoginItem.enabled ? .on : .off
    }
    @objc private func toggleTranscribe(_ b: NSButton) { Prefs.showTranscribeOnLaunch = b.state == .on }

    @objc private func chooseEngine(_ p: NSPopUpButton) {
        if let k = EngineKind(rawValue: p.selectedItem?.representedObject as? String ?? "") { app?.setEngine(k) }
        rebuild()
    }
    @objc private func chooseMic(_ p: NSPopUpButton) { Prefs.micUID = p.selectedItem?.representedObject as? String }
    @objc private func pauseChanged(_ s: NSSlider) {
        Prefs.silenceMs = Int((s.doubleValue * 10).rounded()) * 100
        pauseLabel?.stringValue = Self.pauseText
    }
    private static var pauseText: String { String(format: "%.1f 秒", Double(Prefs.silenceMs) / 1000) }
    @objc private func chooseCorrector(_ p: NSPopUpButton) {
        app?.setCorrector((p.selectedItem?.representedObject as? String).flatMap(Corrector.init))
        rebuild()
    }

    @objc private func openModels() { ModelsWindow.shared.show() }
    @objc private func openModelInfo() { ModelInfoWindow.shared.show() }
    @objc private func openWords() { WordListWindow.shared.show() }
    @objc private func openTranscribe() { app?.openTranscribe() }
    @objc private func openGitHub() { NSWorkspace.shared.open(URL(string: "https://github.com/HideInSky")!) }
    @objc private func openLog() { NSWorkspace.shared.open(Config.logURL) }
    @objc private func openRecordings() { RecordingsWindow.shared.show() }
    @objc private func toggleRecordings(_ sender: NSButton) { Prefs.saveRecordings = sender.state == .on }
    @objc private func openFolder() {
        try? FileManager.default.createDirectory(atPath: Config.modelsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: Config.modelsDir))
    }

    @objc private func resetAll() {
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = "恢复全部默认设置？"
        a.informativeText = "快捷键、识别引擎、纠错、停顿时长等都回到默认值。下载的模型和词表不会动。"
        a.addButton(withTitle: "恢复默认")
        a.addButton(withTitle: "取消")
        a.beginSheetModal(for: w) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            Prefs.resetAll()
            app?.registerHotKey()
            app?.setEngine(Prefs.engine.isInstalled ? Prefs.engine : EngineKind.allCases.first(where: \.isInstalled) ?? .senseVoice)
            rebuild()
        }
    }
}

// 菜单栏、快捷键、把文字打进当前 App

import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - 输入到当前 App

enum Typer {
    static var canPaste: Bool { AXIsProcessTrusted() }

    static func askForAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// 借剪贴板粘贴（中文输入法下也可靠）；restore 时粘完把原来的剪贴板内容放回去
    static func paste(_ text: String, restore: Bool = true) {
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) // 剪贴板管理器别记这一条
        pb.clearContents()
        pb.writeObjects([item])
        let mine = pb.changeCount
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
        guard restore else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard pb.changeCount == mine else { return }
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 当前光标在不在可以打字的地方
enum Focus {
    enum Kind { case editable, notEditable, unknown }

    /// Electron 做的 App（Obsidian、VS Code、Slack…）默认不报告输入框，要先打开它们的辅助功能树
    static func prepare() {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    static func current() -> Kind {
        guard AXIsProcessTrusted() else { return .notEditable }
        prepare()
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return .unknown }
        let el = v as! AXUIElement
        var role: CFTypeRef?, editable: CFTypeRef?
        var settable: DarwinBoolean = false
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role as? String ?? "") { return .editable }
        if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue { return .editable }
        if AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editable) == .success, (editable as? Bool) == true { return .editable }
        return .notEditable
    }
}

/// 全局快捷键（Carbon，不需要额外权限）
final class HotKeys {
    private static var handlers: [UInt32: (press: () -> Void, release: () -> Void)] = [:]
    private var ref: EventHotKeyRef?
    private let id: UInt32

    private static let installed: Bool = {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard let h = HotKeys.handlers[hk.id] else { return OSStatus(eventNotHandledErr) }
            let press = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { press ? h.press() : h.release() }
            return noErr
        }, 2, &specs, nil, nil)
        return true
    }()

    init?(id: UInt32, keyCode: Int, modifiers: UInt32 = 0, press: @escaping () -> Void, release: @escaping () -> Void = {}) {
        self.id = id
        _ = Self.installed
        guard RegisterEventHotKey(UInt32(keyCode), modifiers, EventHotKeyID(signature: OSType(0x4C44_4354), id: id), GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
        Self.handlers[id] = (press, release)
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        Self.handlers[id] = nil
    }
}

// MARK: - App

private extension NSMenuItem {
    /// 菜单项下面的灰色小字（老系统没有，就接在标题后面）
    func setSubtitle(_ text: String) {
        if #available(macOS 14.4, *) { subtitle = text } else { title += "  —  " + text }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let dictation = Dictation(engine: Prefs.engine)
    private let overlay = Overlay()
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var hotKey: HotKeys?
    private var sessionKeys: [HotKeys] = [] // 听写时临时接管：Enter = 输入，Esc = 取消
    private var cancelled = false, startedByPress = false
    private var lastText = ""
    private var pressedAt: Date?
    private var listeningSince: Date? // 真正开始听（模型加载好、麦克风打开）的时间
    private var hideWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        LocalServer.killOrphans()
        AudioInputs.watch()
        menu.delegate = self
        statusItem.menu = menu
        refresh()
        if !registerHotKey() { notify(.warning, "快捷键 \(Prefs.hotKeyLabel) 被别的 App 占用了", detail: "可以点菜单栏图标开始听写，或在“设置”里换一个", hideAfter: 8) }
        SettingsWindow.shared.app = self
        RecordingsWindow.shared.dictation = dictation
        LoginItem.enableOnFirstLaunch()

        dictation.onChange = { [weak self] in self?.refresh() }
        dictation.onLevel = { [weak self] in self?.overlay.level($0) }
        dictation.onError = { [weak self] msg in
            log("error: \(msg)")
            self?.notify(.warning, msg, hideAfter: 5)
        }
        dictation.onFinished = { [weak self] in self?.deliver() }

        watchDownloads()
        _ = Vocabulary.entries() // 第一次运行时生成词表模板
        log("launched, engine=\(Prefs.engine.rawValue) corrector=\(Prefs.corrector.rawValue)")
        if !Prefs.engine.isInstalled { beginSetup() } else if !Typer.canPaste { Typer.askForAccessibility() }
        // 开机自动启动时不弹窗；自己双击打开时，按设置决定要不要显示转写窗口
        if Prefs.showTranscribeOnLaunch, !LoginItem.launchedAtLogin { openTranscribe() }
        if CommandLine.arguments.contains("--recordings") { RecordingsWindow.shared.show() } // open -a 本地听写 --args --recordings
    }

    /// 已经在运行时又双击打开 App：再显示转写面板
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openTranscribe()
        return false
    }

    /// 按设置注册快捷键；被别的 App 占用就返回 false
    @discardableResult
    func registerHotKey() -> Bool {
        hotKey?.unregister()
        let k = Prefs.hotKey
        hotKey = HotKeys(id: 1, keyCode: Int(k.code), modifiers: k.modifiers,
                         press: { [weak self] in self?.hotKeyDown() }, release: { [weak self] in self?.hotKeyUp() })
        return hotKey != nil
    }

    /// 设置里录新快捷键时先停掉旧的，免得按下去就开始听写
    func suspendHotKey() { hotKey?.unregister(); hotKey = nil }

    func applicationWillTerminate(_ note: Notification) { dictation.unloadAll(); ModelDownloader.shared.stopAll() }

    // MARK: 菜单（每次打开时现建，反映当前状态）

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        AudioInputs.refresh() // 在后台查，下次打开菜单时就是最新的
        let on = dictation.isListening
        add(to: menu, (on ? "停止听写　" : "开始听写　") + Prefs.hotKeyLabel, #selector(toggle)).image = symbol(on ? "stop.circle" : "mic")
        add(to: menu, "说完按 Enter 输入 · Esc 取消", nil)
        add(to: menu, "复制上次听写的文字", lastText.isEmpty ? nil : #selector(copyLast))
        add(to: menu, "转写音频文件…", #selector(openTranscribe)).image = symbol("waveform")
        menu.addItem(.separator())

        let current = dictation.engine.kind
        let engines = NSMenu()
        for k in EngineKind.allCases {
            add(to: engines, k.title, #selector(chooseEngine(_:)), value: k.rawValue, on: k == current, note: k.isInstalled ? k.note : "未下载，点一下去下载")
        }
        add(to: menu, "识别引擎", nil, note: current.title).submenu = engines

        let correctors = NSMenu()
        let active = Prefs.polish ? dictation.polisher.corrector : nil
        add(to: correctors, "不用 AI 纠错", #selector(chooseCorrector(_:)), value: "", on: !Prefs.polish)
        correctors.addItem(.separator())
        for c in Corrector.allCases {
            let total = current.memoryMB + c.memoryMB
            let fits = total <= Config.memoryBudgetMB
            add(to: correctors, c.title, fits || !c.isInstalled ? #selector(chooseCorrector(_:)) : nil, value: c.rawValue, on: c == active,
                note: !c.isInstalled ? "未下载，点一下去下载" : fits ? String(format: "加上识别引擎共约 %.1f GB", Double(total) / 1000) : "和\(current.title)一起超过 3 GB，暂停使用")
        }
        add(to: menu, "纠错模型", nil, note: !Prefs.polish ? "不用" : dictation.correctorFits ? (active?.title ?? "") : "当前引擎下暂停").submenu = correctors

        // 麦克风：默认跟随系统；接了好几个麦克风时，可以在这里固定用哪一个
        let mics = NSMenu()
        let def = AudioInputs.systemDefault, pinned = AudioInputs.pinned
        add(to: mics, "跟随系统默认", #selector(chooseMic(_:)), on: pinned == nil, note: def.map { "现在是 \($0.name)" })
        mics.addItem(.separator())
        for d in AudioInputs.all {
            add(to: mics, d.uid == def?.uid ? "\(d.name)（默认）" : d.name, #selector(chooseMic(_:)), value: d.uid, on: pinned?.uid == d.uid)
        }
        if AudioInputs.all.isEmpty { add(to: mics, "没有找到麦克风", nil) }
        add(to: menu, "麦克风", nil, note: pinned?.name ?? def.map { "\($0.name)（默认）" } ?? "未找到").submenu = mics
        menu.addItem(.separator())

        add(to: menu, "添加词到词表…", #selector(openWordList))
        add(to: menu, "打开词表文件…", #selector(editVocab))
        menu.addItem(.separator())
        add(to: menu, "打开“辅助功能”权限设置…", #selector(openAccessibility))
        add(to: menu, "查看日志", #selector(openLog))
        if Prefs.saveRecordings { add(to: menu, "听写记录（测试版）…", #selector(openRecordings)) }
        add(to: menu, "设置…", #selector(openSettings)).keyEquivalent = "," // 下载模型、模型参数都在设置的“识别”页里
        menu.addItem(.separator())
        add(to: menu, "退出本地听写", #selector(quit)) // 不设快捷键，只能从菜单里点退出
    }

    private func symbol(_ name: String) -> NSImage? {
        let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        i?.isTemplate = true
        return i
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, _ action: Selector?, value: String? = nil, on: Bool = false, note: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        item.state = on ? .on : .off
        if let note { item.setSubtitle(note) }
        menu.addItem(item)
        return item
    }

    @objc private func chooseEngine(_ sender: NSMenuItem) {
        guard let kind = EngineKind(rawValue: sender.representedObject as? String ?? "") else { return }
        if setEngine(kind) { notify(.info, "识别引擎：\(kind.title)", hideAfter: 1.8) }
    }

    /// 换识别引擎（菜单和设置窗口共用）；没下载就打开下载窗口
    @discardableResult
    func setEngine(_ kind: EngineKind) -> Bool {
        guard kind.isInstalled else { beginSetup(); return false }
        guard dictation.state == .idle else { return false }
        useEngine(kind)
        return true
    }

    /// 记下选择并换上这个引擎（正在听写时只记下，下次生效）
    private func useEngine(_ kind: EngineKind) {
        Prefs.engine = kind
        dictation.switchEngine(kind)
    }

    /// 换纠错模型；nil = 不用 AI 纠错
    @discardableResult
    func setCorrector(_ c: Corrector?) -> Bool {
        guard let c else { Prefs.polish = false; dictation.polisher.unload(); return true }
        guard c.isInstalled, Setup.tool("llama-server") != nil else { beginSetup(); return false }
        Prefs.polish = true
        if c != dictation.polisher.corrector { Prefs.corrector = c; dictation.polisher.unload() } // 下次用时加载新选的模型
        return true
    }

    var currentEngine: EngineKind { dictation.engine.kind }

    @objc private func chooseCorrector(_ sender: NSMenuItem) {
        let c = Corrector(rawValue: sender.representedObject as? String ?? "") // "" = 不用 AI 纠错
        if setCorrector(c) { notify(.info, c.map { "纠错模型：\($0.title)" } ?? "不用 AI 纠错", hideAfter: 1.8) }
    }

    @objc private func chooseMic(_ sender: NSMenuItem) {
        Prefs.micUID = sender.representedObject as? String // nil = 跟随系统
        notify(.info, "麦克风：\((AudioInputs.pinned ?? AudioInputs.systemDefault)?.name ?? "系统默认")",
               detail: dictation.state == .idle ? "" : "下一次听写开始生效", hideAfter: 1.8)
    }

    @objc private func copyLast() {
        Typer.copy(lastText)
        notify(.copied, "已复制上次听写的文字", detail: "按 ⌘V 粘贴", hideAfter: 2)
    }

    @objc private func openWordList() { WordListWindow.shared.show() }
    @objc private func openSettings() { SettingsWindow.shared.show() }
    @objc func openTranscribe() { TranscribeWindow.shared.show(dictation) }
    @objc private func editVocab() { _ = Vocabulary.entries(); open(Config.vocabURL, with: "/System/Applications/TextEdit.app") }
    @objc private func openLog() { NSWorkspace.shared.open(Config.logURL) }
    @objc private func openRecordings() { RecordingsWindow.shared.show() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openAccessibility() {
        Typer.askForAccessibility()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func beginSetup() { ModelsWindow.shared.show() }

    /// 下载窗口里有模型下好了 / 要删了
    private func watchDownloads() {
        let d = ModelDownloader.shared
        d.onInstalled = { [weak self] item in
            guard let self else { return }
            if !Prefs.engine.isInstalled, let k = EngineKind(rawValue: item.id), k.isInstalled { useEngine(k) } // 当前引擎没装：换成刚下好的
            guard item.id != "punct" else { return }
            notify(.done, "\(item.title) 下载好了", detail: Prefs.engine.isInstalled ? "在任何地方按 \(Prefs.hotKeyLabel) 开始说话" : "", hideAfter: 5)
            if Prefs.engine.isInstalled, !Typer.canPaste { Typer.askForAccessibility() }
        }
        d.onRemoving = { [weak self] item in
            guard let self, dictation.state == .idle else { return }
            dictation.unloadAll() // 正在用的引擎、纠错服务先停掉，下次用时再加载
            if item.id == Prefs.engine.rawValue, let k = EngineKind.allCases.first(where: { $0.rawValue != item.id && $0.isInstalled }) { useEngine(k) }
        }
    }

    // MARK: 听写

    // 按一下：开始/停止；按住超过 0.45 秒：松开即停止
    private func hotKeyDown() {
        pressedAt = Date()
        startedByPress = dictation.state == .idle
        toggle()
    }

    /// 按住说话：松开时已经在听、而且真正听了 0.45 秒以上才停。
    /// 模型还在加载时（Qwen3-ASR 要 1.5 秒）就松开，算“按一下”，接着听——
    /// 不然麦克风一打开就停了，提示“没听到说话”
    private func hotKeyUp() {
        defer { pressedAt = nil }
        guard Prefs.holdToTalk, startedByPress, dictation.state == .recording, let t = pressedAt, let since = listeningSince,
              Date().timeIntervalSince(max(t, since)) >= Config.holdToTalk else { return }
        startedByPress = false
        dictation.stop()
    }

    @objc private func toggle() {
        switch dictation.state {
        case .idle:
            hideWork?.cancel()
            guard Prefs.engine.isInstalled else { return beginSetup() }
            cancelled = false
            Focus.prepare()
            NSSound(named: "Tink")?.play()
            dictation.start()
        case .starting, .recording:
            NSSound(named: "Pop")?.play()
            dictation.stop()
        case .finishing: break // 识别中再按直接吞掉，免得把消息提前发出去
        }
    }

    /// 说完了：光标在输入框里就直接输入；不在就放进剪贴板
    private func deliver() {
        let text = dictation.text
        if cancelled { cancelled = false; return notify(.cancelled, "已取消", hideAfter: 1.2) }
        guard !text.isEmpty else { return notify(.info, "没听到说话", hideAfter: 1.5) }
        lastText = text
        let target = Typer.canPaste ? Focus.current() : .notEditable
        log("deliver \(text.count) chars, focus=\(target)")
        switch target {
        case .editable:
            Typer.paste(text)
            notify(.done, "已输入", hideAfter: 1.2)
        case .unknown:
            Typer.paste(text, restore: false)
            notify(.done, "已输入", detail: "剪贴板里也有一份，没输进去就按 ⌘V", hideAfter: 3)
        case .notEditable:
            Typer.copy(text)
            notify(.copied, "已复制，按 ⌘V 粘贴", detail: Typer.canPaste ? text : "打开“辅助功能”权限后，光标在输入框里时会直接输入", hideAfter: 4)
        }
    }

    private func refresh() {
        let state = dictation.state
        let on = dictation.isListening
        if state == .recording { listeningSince = listeningSince ?? Date() } else { listeningSince = nil }
        statusItem.button?.image = on ? Self.iconOn : Self.iconOff
        statusItem.button?.contentTintColor = on ? .systemRed : nil
        // 听写期间临时接管 Enter / Esc，结束后马上还给其他 App
        if state != .idle, sessionKeys.isEmpty {
            let enter = { [weak self] in if self?.dictation.isListening == true { self?.toggle() } }
            let esc = { [weak self] in if self?.dictation.state != .idle { self?.cancelled = true; self?.dictation.stop() } }
            sessionKeys = [HotKeys(id: 2, keyCode: kVK_Return, press: enter), HotKeys(id: 3, keyCode: kVK_ANSI_KeypadEnter, press: enter),
                           HotKeys(id: 4, keyCode: kVK_Escape, press: esc)].compactMap { $0 }
        } else if state == .idle {
            sessionKeys.forEach { $0.unregister() }
            sessionKeys = []
        }
        switch state {
        case .starting: hideWork?.cancel(); overlay.listen(.loading)
        case .recording: hideWork?.cancel(); overlay.listen(.live)
        case .finishing: overlay.listen(.processing)
        case .idle: break
        }
    }

    /// 菜单栏图标：麦克风 + 右边两行字（和 App 图标一个意思：说的话变成字）。模板图，自动适配深浅色
    private static let iconOn = menuBarIcon(filled: true), iconOff = menuBarIcon(filled: false)
    private static func menuBarIcon(filled: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 21, height: 16), flipped: false) { _ in
            NSColor.black.set()
            let body = NSBezierPath(roundedRect: NSRect(x: 2.6, y: 6.2, width: 5.2, height: 8.8), xRadius: 2.6, yRadius: 2.6)
            if filled { body.fill() } else { body.lineWidth = 1.4; body.stroke() }
            let p = NSBezierPath()
            p.appendArc(withCenter: NSPoint(x: 5.2, y: 9.4), radius: 4.4, startAngle: 180, endAngle: 0, clockwise: false)
            for (a, b) in [((5.2, 5.0), (5.2, 2.2)), ((2.8, 1.6), (7.6, 1.6)), ((12, 11), (19.5, 11)), ((12, 7), (17.5, 7))] {
                p.move(to: NSPoint(x: a.0, y: a.1))
                p.line(to: NSPoint(x: b.0, y: b.1))
            }
            p.lineWidth = 1.5
            p.lineCapStyle = .round
            p.stroke()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "本地听写"
        return img
    }

    private func notify(_ kind: Overlay.Kind, _ text: String, detail: String = "", hideAfter s: Double) {
        overlay.notify(kind, text, detail: detail)
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in if self?.dictation.state == .idle { self?.overlay.hide() } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }
}

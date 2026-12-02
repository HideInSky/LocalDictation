// 菜单栏、浮窗、快捷键、自动输入

import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - 输入到当前 App

enum Typer {
    static var canPaste: Bool { AXIsProcessTrusted() }

    static func askForAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// 借剪贴板粘贴（中文输入法下也可靠），粘完把原来的剪贴板内容放回去。
    static func paste(_ text: String, restore: Bool = true) {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.writeObjects([item])
        let mine = pb.changeCount

        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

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

// MARK: - 当前光标在不在可以打字的地方

enum Focus {
    enum Kind { case editable, notEditable, unknown }

    /// Electron 做的 App（Obsidian、VS Code、Slack…）默认不报告输入框，要先打开它们的辅助功能树
    static func prepare() {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    static func current() -> Kind {
        guard AXIsProcessTrusted() else { return .notEditable }
        prepare()
        let sys = AXUIElementCreateSystemWide()
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return .unknown }
        let el = v as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        let r = role as? String ?? ""
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(r) { return .editable }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
            return .editable
        }
        var editable: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editable) == .success, (editable as? Bool) == true {
            return .editable
        }
        return .notEditable
    }
}

// MARK: - 全局快捷键（Carbon，不需要额外权限）

final class HotKeys {
    nonisolated(unsafe) private static var handlers: [UInt32: (press: () -> Void, release: () -> Void)] = [:]
    nonisolated(unsafe) private static var installed = false
    private var ref: EventHotKeyRef?
    private let id: UInt32

    init?(id: UInt32, keyCode: UInt32, modifiers: UInt32, press: @escaping () -> Void, release: @escaping () -> Void = {}) {
        self.id = id
        Self.install()
        Self.handlers[id] = (press, release)
        let hid = EventHotKeyID(signature: OSType(0x4C44_4354), id: id)
        if RegisterEventHotKey(keyCode, modifiers, hid, GetApplicationEventTarget(), 0, &ref) != noErr {
            Self.handlers[id] = nil
            return nil
        }
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        Self.handlers[id] = nil
    }

    private static func install() {
        guard !installed else { return }
        installed = true
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard let h = HotKeys.handlers[hk.id] else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { h.press() } else { h.release() }
            return noErr
        }, 2, &specs, nil, nil)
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
    private var statusItem: NSStatusItem!
    private var menu = NSMenu()
    private var hotKey: HotKeys?
    /// 听写时临时接管：Enter = 输入，Esc = 取消
    private var sessionKeys: [HotKeys] = []
    private var cancelled = false
    private var lastText = ""
    private var pressedAt: Date?
    private var startedByPress = false
    private var hideWork: DispatchWorkItem?
    private var setupTimer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()
        refresh()

        hotKey = HotKeys(id: 1, keyCode: Config.hotKeyCode, modifiers: Config.hotKeyModifiers,
                         press: { [weak self] in DispatchQueue.main.async { self?.hotKeyDown() } },
                         release: { [weak self] in DispatchQueue.main.async { self?.hotKeyUp() } })
        if hotKey == nil { alert("快捷键 \(Config.hotKeyLabel) 被别的 App 占用了，可以用菜单栏图标开始听写。") }

        dictation.draftsEnabled = false // 说话时不显示文字，省下草稿识别的算力
        dictation.output = { text in log("paragraph: \(text)") } // 先攒着，停止时一次性输入
        dictation.onChange = { [weak self] in self?.refresh() }
        dictation.onLevel = { [weak self] v in self?.overlay.level(v) }
        dictation.onError = { [weak self] msg in
            log("error: \(msg)")
            self?.overlay.notify(.warning, msg)
            self?.scheduleHide(after: 5)
        }
        dictation.onFinished = { [weak self] in self?.deliver() }

        _ = Vocabulary.load() // 第一次运行时生成词表模板
        log("launched, engine=\(Prefs.engine.rawValue) corrector=\(Prefs.corrector.rawValue)")
        if Prefs.engine.isInstalled {
            if !Typer.canPaste { Typer.askForAccessibility() }
        } else {
            beginSetup()
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        dictation.unloadAll()
    }

    // MARK: 菜单

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    private func rebuildMenu() {
        menu.removeAllItems()
        let on = dictation.state == .recording || dictation.state == .starting
        add(on ? "停止听写　\(Config.hotKeyLabel)" : "开始听写　\(Config.hotKeyLabel)", #selector(toggle))
        menu.addItem(withTitle: "说完按 Enter 输入 · Esc 取消", action: nil, keyEquivalent: "")
        let again = add("复制上次听写的文字", #selector(copyLast))
        again.isEnabled = !lastText.isEmpty
        menu.addItem(.separator())

        // 识别引擎
        let current = dictation.engine.kind
        let engines = NSMenu()
        for kind in EngineKind.allCases {
            let item = NSMenuItem(title: kind.title, action: #selector(chooseEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            item.state = kind == current ? .on : .off
            item.setSubtitle(kind.isInstalled ? kind.note : "未下载，点一下去下载")
            engines.addItem(item)
        }
        let enginesItem = NSMenuItem(title: "识别引擎", action: nil, keyEquivalent: "")
        enginesItem.setSubtitle(current.title)
        enginesItem.submenu = engines
        menu.addItem(enginesItem)

        // 纠错模型（总是开着，只选用哪个）
        let correctors = NSMenu()
        let active = dictation.polisher.corrector
        var activeFits = false
        for c in Corrector.allCases {
            let total = current.memoryMB + c.memoryMB
            let fits = total <= Config.memoryBudgetMB
            let item = NSMenuItem(title: c.title, action: #selector(chooseCorrector(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.rawValue
            item.state = c == active ? .on : .off
            if !c.isInstalled {
                item.setSubtitle("未下载，点一下去下载")
            } else if fits {
                item.setSubtitle(String(format: "加上识别引擎共约 %.1f GB", Double(total) / 1000))
            } else {
                item.setSubtitle("和\(current.title)一起超过 3 GB，暂停使用")
                item.isEnabled = false
            }
            if c == active, c.isInstalled, fits { activeFits = true }
            correctors.addItem(item)
        }
        let correctorsItem = NSMenuItem(title: "纠错模型", action: nil, keyEquivalent: "")
        correctorsItem.setSubtitle(activeFits ? (active?.title ?? "") : "当前引擎下暂停")
        correctorsItem.submenu = correctors
        menu.addItem(correctorsItem)

        // 麦克风：默认跟随系统；插着耳机又接了麦克风时，可以在这里固定用哪一个
        let mics = NSMenu()
        let inputs = AudioInputs.all()
        let sysDefault = AudioInputs.systemDefault()
        let pinned = Prefs.micUID.flatMap { uid in inputs.first { $0.uid == uid } }
        let follow = NSMenuItem(title: "跟随系统默认", action: #selector(chooseMic(_:)), keyEquivalent: "")
        follow.target = self
        follow.state = pinned == nil ? .on : .off
        if let d = sysDefault { follow.setSubtitle("现在是 \(d.name)") }
        mics.addItem(follow)
        mics.addItem(.separator())
        for d in inputs {
            let item = NSMenuItem(title: d.uid == sysDefault?.uid ? "\(d.name)（默认）" : d.name,
                                  action: #selector(chooseMic(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = d.uid
            item.state = pinned?.uid == d.uid ? .on : .off
            mics.addItem(item)
        }
        if inputs.isEmpty { mics.addItem(withTitle: "没有找到麦克风", action: nil, keyEquivalent: "") }
        let micItem = NSMenuItem(title: "麦克风", action: nil, keyEquivalent: "")
        micItem.setSubtitle((pinned ?? sysDefault).map { pinned == nil && $0.uid == sysDefault?.uid ? "\($0.name)（默认）" : $0.name } ?? "未找到")
        micItem.submenu = mics
        menu.addItem(micItem)
        menu.addItem(.separator())

        add("添加词到词表…", #selector(openWordList))
        add("打开词表文件…", #selector(editVocab))
        menu.addItem(.separator())
        add("下载/卸载模型…", #selector(rerunSetup))
        add("打开“辅助功能”权限设置…", #selector(openAccessibility))
        add("释放模型内存", #selector(unloadModels))
        add("查看日志", #selector(openLog))
        menu.addItem(.separator())
        add("退出本地听写", #selector(quit)) // 不设快捷键，只能从菜单里点退出
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func chooseEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let kind = EngineKind(rawValue: raw) else { return }
        guard kind.isInstalled else { beginSetup(); return }
        guard dictation.state == .idle else { return }
        Prefs.engine = kind
        dictation.switchEngine(kind)
        overlay.notify(.info, "识别引擎：\(kind.title)")
        scheduleHide(after: 1.8)
    }

    @objc private func chooseMic(_ sender: NSMenuItem) {
        Prefs.micUID = sender.representedObject as? String // nil = 跟随系统
        let name = AudioInputs.chosen()?.name ?? "系统默认"
        overlay.notify(.info, "麦克风：\(name)", detail: dictation.state == .idle ? "" : "下一次听写开始生效")
        scheduleHide(after: 1.8)
    }

    @objc private func openWordList() { WordListWindow.shared.show() }

    @objc private func chooseCorrector(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let c = Corrector(rawValue: raw) else { return }
        guard c.isInstalled, Setup.llamaServer != nil else { beginSetup(); return }
        guard c != dictation.polisher.corrector else { return }
        Prefs.corrector = c
        dictation.polisher.unload() // 下次用时加载新选的模型
        overlay.notify(.info, "纠错模型：\(c.title)")
        scheduleHide(after: 1.8)
    }

    @objc private func copyLast() {
        Typer.copy(lastText)
        overlay.notify(.copied, "已复制上次听写的文字", detail: "按 ⌘V 粘贴")
        scheduleHide(after: 2)
    }

    @objc private func editVocab() {
        _ = Vocabulary.load()
        NSWorkspace.shared.open([Config.vocabURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: 首次准备

    private func beginSetup() {
        Setup.openSetupInTerminal()
        overlay.notify(.info, "请在刚打开的“终端”窗口里下载或删除模型")
        scheduleHide(after: 8)
        let before = Set(EngineKind.allCases.filter(\.isInstalled))
        let llmBefore = Setup.llmReady
        setupTimer?.invalidate()
        setupTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { return }
                let now = Set(EngineKind.allCases.filter(\.isInstalled))
                let newEngines = now.subtracting(before)
                guard !newEngines.isEmpty || (Setup.llmReady && !llmBefore) else { return }
                if !Prefs.engine.isInstalled, let k = EngineKind.allCases.first(where: { now.contains($0) }) {
                    Prefs.engine = k
                    self.dictation.switchEngine(k)
                }
                self.overlay.notify(.done, "模型准备好了", detail: "在任何地方按 \(Config.hotKeyLabel) 开始说话")
                self.scheduleHide(after: 6)
                if !Typer.canPaste { Typer.askForAccessibility() }
                t.invalidate()
                self.setupTimer = nil
            }
        }
    }

    @objc private func rerunSetup() { beginSetup() }

    // MARK: 听写

    // 按一下：开始/停止；按住超过 0.45 秒：松开即停止
    private func hotKeyDown() {
        pressedAt = Date()
        startedByPress = dictation.state == .idle
        toggle()
    }

    private func hotKeyUp() {
        defer { pressedAt = nil }
        guard startedByPress, let t = pressedAt, Date().timeIntervalSince(t) >= Config.holdToTalk else { return }
        startedByPress = false
        dictation.stop()
    }

    @objc private func toggle() {
        switch dictation.state {
        case .idle:
            hideWork?.cancel()
            guard Prefs.engine.isInstalled else { beginSetup(); return }
            cancelled = false
            Focus.prepare()
            NSSound(named: "Tink")?.play()
            dictation.start()
        case .starting, .recording:
            NSSound(named: "Pop")?.play()
            dictation.stop()
        case .finishing:
            break
        }
    }

    private func enterPressed() {
        switch dictation.state {
        case .starting, .recording:
            NSSound(named: "Pop")?.play()
            dictation.stop()
        default: break // 识别中再按 Enter 直接吞掉，免得把消息提前发出去
        }
    }

    private func escPressed() {
        guard dictation.state != .idle else { return }
        cancelled = true
        dictation.stop()
    }

    /// 说完了：光标在输入框里就直接输入；不在就放进剪贴板。
    private func deliver() {
        let text = dictation.doneText
        if cancelled {
            cancelled = false
            overlay.notify(.cancelled, "已取消")
            scheduleHide(after: 1.2)
            return
        }
        guard !text.isEmpty else {
            overlay.notify(.info, "没听到说话")
            scheduleHide(after: 1.5)
            return
        }
        lastText = text
        let target = Typer.canPaste ? Focus.current() : .notEditable
        log("deliver \(text.count) chars, focus=\(target)")
        switch target {
        case .editable:
            Typer.paste(text)
            overlay.notify(.done, "已输入")
            scheduleHide(after: 1.2)
        case .unknown:
            Typer.paste(text, restore: false)
            overlay.notify(.done, "已输入", detail: "剪贴板里也有一份，没输进去就按 ⌘V")
            scheduleHide(after: 3)
        case .notEditable:
            Typer.copy(text)
            overlay.notify(.copied, "已复制，按 ⌘V 粘贴",
                           detail: Typer.canPaste ? text : "打开“辅助功能”权限后，光标在输入框里时会直接输入")
            scheduleHide(after: 4)
        }
    }

    private func refresh() {
        let state = dictation.state
        let on = state == .recording || state == .starting
        statusItem.button?.image = Self.menuBarIcon(filled: on)
        statusItem.button?.contentTintColor = on ? .systemRed : nil
        // 听写期间临时接管 Enter / Esc，结束后马上还给其他 App
        if state != .idle, sessionKeys.isEmpty {
            let enter = { [weak self] in DispatchQueue.main.async { self?.enterPressed() } }
            let esc = { [weak self] in DispatchQueue.main.async { self?.escPressed() } }
            sessionKeys = [
                HotKeys(id: 2, keyCode: UInt32(kVK_Return), modifiers: 0, press: enter),
                HotKeys(id: 3, keyCode: UInt32(kVK_ANSI_KeypadEnter), modifiers: 0, press: enter),
                HotKeys(id: 4, keyCode: UInt32(kVK_Escape), modifiers: 0, press: esc),
            ].compactMap { $0 }
        } else if state == .idle, !sessionKeys.isEmpty {
            sessionKeys.forEach { $0.unregister() }
            sessionKeys = []
        }
        switch state {
        case .starting:
            hideWork?.cancel()
            overlay.listen(.loading)
        case .recording:
            hideWork?.cancel()
            overlay.listen(.live)
        case .finishing:
            overlay.listen(.processing)
        case .idle:
            break
        }
    }

    /// 菜单栏图标：麦克风 + 右边两行字（和 App 图标同一个意思：说的话变成字）。模板图，自动适配深浅色
    private static func menuBarIcon(filled: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 21, height: 16), flipped: false) { _ in
            NSColor.black.set()
            let body = NSBezierPath(roundedRect: NSRect(x: 2.6, y: 6.2, width: 5.2, height: 8.8), xRadius: 2.6, yRadius: 2.6)
            if filled { body.fill() } else { body.lineWidth = 1.4; body.stroke() }
            let holder = NSBezierPath()
            holder.appendArc(withCenter: NSPoint(x: 5.2, y: 9.4), radius: 4.4, startAngle: 180, endAngle: 0, clockwise: false)
            holder.move(to: NSPoint(x: 5.2, y: 5.0)); holder.line(to: NSPoint(x: 5.2, y: 2.2))
            holder.move(to: NSPoint(x: 2.8, y: 1.6)); holder.line(to: NSPoint(x: 7.6, y: 1.6))
            holder.lineWidth = 1.4
            holder.lineCapStyle = .round
            holder.stroke()
            let lines = NSBezierPath()
            lines.move(to: NSPoint(x: 12, y: 11)); lines.line(to: NSPoint(x: 19.5, y: 11))
            lines.move(to: NSPoint(x: 12, y: 7)); lines.line(to: NSPoint(x: 17.5, y: 7))
            lines.lineWidth = 1.6
            lines.lineCapStyle = .round
            lines.stroke()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "本地听写"
        return img
    }

    private func scheduleHide(after s: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.dictation.state == .idle else { return }
            self.overlay.hide()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "本地听写"
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc private func openAccessibility() {
        Typer.askForAccessibility()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func unloadModels() { dictation.unloadAll() }
    @objc private func openLog() { NSWorkspace.shared.open(Config.logURL) }
    @objc private func quit() { NSApp.terminate(nil) }
}

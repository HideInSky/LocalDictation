// “下载/卸载模型”窗口：在 App 里直接下载、删除模型，不用开“终端”，不用注册任何账号
// 下载用系统自带的 curl（能断点续传、自动重试），进度按硬盘上已经下了多少算。
// 官方地址 huggingface.co 和国内镜像 hf-mirror.com 先各测一下速度，哪个快用哪个。

import AppKit

struct ModelItem {
    let id: String, title: String, note: String
    let sizeMB: Int, ramGB: Double, recommended: Bool, legacy: Bool
    let folder: String, repo: String, prefix: String, files: [String]
    /// 还要一个命令行程序才能跑（用 Homebrew 装）：命令名、brew 包名、给人看的名字
    let tool: (cmd: String, formula: String, label: String)?

    var dir: String { Config.model(folder) }
    func path(_ f: String) -> String { dir + "/" + f }
    var filesPresent: Bool { files.allSatisfy { fileSize(path($0)) > ($0.hasSuffix(".txt") || $0.hasSuffix(".json") ? 0 : 1_000_000) } }
    var diskBytes: Int { files.reduce(0) { $0 + fileSize(path($1)) + fileSize(path($1) + ".part") } }
    var toolMissing: Bool { tool.map { Setup.tool($0.cmd) == nil } ?? false }
    var ready: Bool { filesPresent && !toolMissing }
    var isEngine: Bool { EngineKind(rawValue: id) != nil }

    private static let llama = (cmd: "llama-server", formula: "llama.cpp", label: "llama.cpp")
    static let punct = ModelItem(id: "punct", title: "标点模型", note: "加逗号、顿号、句号", sizeMB: 80, ramGB: 0.1, recommended: false, legacy: false,
                                 folder: "punct", repo: "ifreeking/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8",
                                 prefix: "sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8/", files: ["model.int8.onnx", "tokens.json"], tool: nil)

    static let engines: [ModelItem] = [
        ModelItem(id: EngineKind.senseVoice.rawValue, title: "阿里 SenseVoice", note: "最快，说完几乎不用等；中英文都不错",
                  sizeMB: 239, ramGB: 0.85, recommended: true, legacy: false, folder: "sense-voice",
                  repo: "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17", prefix: "", files: ["model.int8.onnx", "tokens.txt"], tool: nil),
        ModelItem(id: EngineKind.qwen3.rawValue, title: "阿里 Qwen3-ASR", note: "英文、中英混说最准，中文也准；每段多等 1–2 秒",
                  sizeMB: 987, ramGB: 2.2, recommended: false, legacy: false, folder: "qwen3-asr",
                  repo: "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25", prefix: "",
                  files: ["conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx", "tokenizer/vocab.json", "tokenizer/merges.txt", "tokenizer/tokenizer_config.json"], tool: nil),
        ModelItem(id: EngineKind.fireRedAED.rawValue, title: "小红书 FireRed", note: "中文最准，每段多等几秒",
                  sizeMB: 1235, ramGB: 2.2, recommended: false, legacy: false, folder: "fire-red-aed",
                  repo: "csukuangfj2/sherpa-onnx-fire-red-asr2-zh_en-int8-2026-02-26", prefix: "", files: ["encoder.int8.onnx", "decoder.int8.onnx", "tokens.txt"], tool: nil),
        ModelItem(id: EngineKind.whisper.rawValue, title: "OpenAI Whisper", note: "中英混说、英文都准，中文略差；会顺带装好 whisper.cpp",
                  sizeMB: 1625, ramGB: 1.9, recommended: false, legacy: false, folder: "whisper",
                  repo: "ggerganov/whisper.cpp", prefix: "", files: ["ggml-large-v3-turbo.bin"], tool: (cmd: "whisper-server", formula: "whisper-cpp", label: "whisper.cpp")),
        ModelItem(id: "fireRedCTC", title: "小红书 FireRed 快速版（旧）", note: "已不再提供：各方面都不如 Qwen3-ASR，建议删掉",
                  sizeMB: 776, ramGB: 1.45, recommended: false, legacy: true, folder: "fire-red-ctc",
                  repo: "", prefix: "", files: ["model.int8.onnx", "tokens.txt"], tool: nil),
    ]
    static let correctors: [ModelItem] = [
        ModelItem(id: Corrector.qwen2b.rawValue, title: "Qwen3.5 2B", note: "边说边按意思分段，顺便改同音错字；说完多等不到 0.5 秒",
                  sizeMB: 1281, ramGB: 1.7, recommended: true, legacy: false, folder: "llm",
                  repo: "unsloth/Qwen3.5-2B-GGUF", prefix: "", files: ["Qwen3.5-2B-Q4_K_M.gguf"], tool: llama),
        ModelItem(id: "ctc15b", title: "中文纠错 1.5B（旧）", note: "已不再提供：只改字、不会分段，下载地址也失效了；Qwen3.5 2B 全都能做，建议删掉",
                  sizeMB: 986, ramGB: 1.2, recommended: false, legacy: true, folder: "llm",
                  repo: "", prefix: "", files: ["chinese-text-correction-1.5b.Q4_K_M.gguf"], tool: nil),
    ]
    static var recommendedSet: [ModelItem] { (engines + correctors).filter(\.recommended) }
}

// MARK: - 下载队列（一次下一个；关掉窗口也照样在后台下）

@MainActor
final class ModelDownloader {
    static let shared = ModelDownloader()
    static let hf = "https://huggingface.co", mirror = "https://hf-mirror.com"

    private(set) var queue: [ModelItem] = []
    private(set) var current: ModelItem?
    private(set) var status = ""            // 正在下的那一项：“45% · 3.2 MB/s · 还剩 4 分钟”
    private(set) var fraction: Double?      // nil = 不知道进度（比如正在用 Homebrew 装程序）
    private(set) var errors: [String: String] = [:]
    private(set) var base: String?          // 测速后选好的下载地址
    private(set) var bytesPerSecond: Double = 0
    private(set) var probing = false, offline = false

    var onChange: [() -> Void] = []         // 开始、完成、失败、取消
    var onProgress: (() -> Void)?           // 每半秒一次
    var onInstalled: ((ModelItem) -> Void)?
    var onRemoving: ((ModelItem) -> Void)?  // 删之前：先让正在用它的引擎、纠错服务停掉

    private var process: Process?
    private var cancelled = false
    private var running = false

    private func changed() { onChange.forEach { $0() } }

    func isQueued(_ id: String) -> Bool { queue.contains { $0.id == id } }

    /// 按测出来的网速估一下要下多久
    func eta(_ mb: Int) -> String {
        guard bytesPerSecond > 0 else { return "" }
        let s = Double(mb) * 1e6 / bytesPerSecond
        return s < 60 ? "不到 1 分钟" : "约 \(Int((s / 60).rounded(.up))) 分钟"
    }

    /// 测网速：huggingface.co 和 hf-mirror.com 各下几 MB，哪个快用哪个
    func measure() async {
        guard base == nil, !probing else { return }
        probing = true; offline = false; changed()
        var best: (String, Double)?
        for b in [Self.hf, Self.mirror] {
            let probe = "\(b)/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx"
            let r = await exec("/usr/bin/curl", ["-L", "-s", "-r", "0-9999999", "-o", "/dev/null", "--max-time", "6",
                                                 "-w", "%{size_download} %{time_starttransfer} %{time_total}", probe], track: false)
            let n = r.out.split(separator: " ").compactMap { Double($0) }
            // 只按“开始传数据以后”的速度算，不把连接、跳转的时间算进去
            guard n.count == 3, n[0] > 500_000, n[2] - n[1] > 0.2 else { continue }
            let speed = n[0] / (n[2] - n[1])
            if speed > best?.1 ?? 0 { best = (b, speed) }
        }
        probing = false
        if let best, best.1 > 20_000 { (base, bytesPerSecond) = best; log("download mirror \(best.0) \(Int(best.1 / 1000)) KB/s") }
        else { offline = true; log("download probe failed") }
        changed()
    }

    func enqueue(_ items: [ModelItem]) {
        for i in items where !i.ready && !i.legacy && current?.id != i.id && !isQueued(i.id) {
            queue.append(i); errors[i.id] = nil
        }
        // 每个识别引擎都要用标点模型（加逗号、顿号），跟着第一个引擎一起下
        if items.contains(where: \.isEngine), !ModelItem.punct.filesPresent, current?.id != "punct", !isQueued("punct") {
            queue.append(.punct)
        }
        changed()
        if !running { Task { await pump() } }
    }

    func cancel(_ id: String) {
        if current?.id == id { cancelled = true; process?.terminate() }
        queue.removeAll { $0.id == id }
        changed()
    }

    func stopAll() { queue.removeAll(); cancelled = true; process?.terminate() }

    private func pump() async {
        running = true
        defer { running = false; current = nil; changed() }
        if base == nil { await measure() }
        guard base != nil else {
            for i in queue { errors[i.id] = "连不上下载地址，检查网络后再试" }
            queue.removeAll()
            return
        }
        while !queue.isEmpty {
            let item = queue.removeFirst()
            current = item; cancelled = false; fraction = 0; status = "准备下载…"
            changed()
            var ok = item.filesPresent
            if !ok { ok = await download(item) }
            if ok, let t = item.tool { ok = await install(t, for: item) }
            current = nil
            if ok { log("installed \(item.id)"); onInstalled?(item) }
            changed()
        }
    }

    private func download(_ item: ModelItem) async -> Bool {
        guard let base else { return false }
        try? FileManager.default.createDirectory(atPath: item.dir, withIntermediateDirectories: true)
        let total = Double(item.sizeMB) * 1e6
        var last = (Date(), Double(item.diskBytes))
        var speed = bytesPerSecond
        let ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { [self] in
                let now = (Date(), Double(item.diskBytes))
                let dt = now.0.timeIntervalSince(last.0)
                if dt > 0 { speed = speed * 0.8 + max(0, now.1 - last.1) / dt * 0.2 } // 平滑一下，数字别乱跳
                last = now
                let f = min(0.99, now.1 / total)
                self.fraction = f
                let left = speed > 1000 ? (total - now.1) / speed : 0
                self.status = String(format: "%d%% · %.1f MB/s", Int(f * 100), speed / 1e6)
                    + (left > 0 ? " · 还剩" + (left < 60 ? "不到 1 分钟" : " \(Int((left / 60).rounded(.up))) 分钟") : "")
                self.onProgress?()
            }
        }
        defer { ticker.invalidate() }

        for f in item.files where fileSize(item.path(f)) == 0 || FileManager.default.fileExists(atPath: item.path(f) + ".part") {
            let dest = item.path(f), part = dest + ".part"
            try? FileManager.default.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            var ok = false
            for attempt in 1...3 {
                let r = await exec("/usr/bin/curl", ["-L", "-C", "-", "--fail", "--retry", "3", "-s", "-S", "-o", part,
                                                     "\(base)/\(item.repo)/resolve/main/\(item.prefix)\(f)"])
                if cancelled { return false }
                if r.status == 0 { ok = true; break }
                log("download \(f) attempt \(attempt) failed: \(r.out.suffix(300))")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard ok else {
                errors[item.id] = "没下完，点“重试”会从断点接着下"
                return false
            }
            try? FileManager.default.removeItem(atPath: dest)
            try? FileManager.default.moveItem(atPath: part, toPath: dest)
        }
        return item.filesPresent
    }

    /// whisper.cpp / llama.cpp 这种运行程序用 Homebrew 装（用 Homebrew 装本地听写的话 llama.cpp 已经装好了）
    private func install(_ t: (cmd: String, formula: String, label: String), for item: ModelItem) async -> Bool {
        guard Setup.tool(t.cmd) == nil else { return true }
        guard let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: FileManager.default.isExecutableFile) else {
            errors[item.id] = "模型下好了，还差 \(t.label)：要先装 Homebrew（brew.sh），装好后点“安装”"
            return false
        }
        fraction = nil; status = "正在安装 \(t.label)，1–3 分钟…"
        onProgress?()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        if base == Self.mirror { // 国内镜像比较快，说明在国内：Homebrew 也换成清华镜像，不然从 ghcr.io 下很慢
            env["HOMEBREW_API_DOMAIN"] = env["HOMEBREW_API_DOMAIN"] ?? "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles/api"
            env["HOMEBREW_BOTTLE_DOMAIN"] = env["HOMEBREW_BOTTLE_DOMAIN"] ?? "https://mirrors.tuna.tsinghua.edu.cn/homebrew-bottles"
        }
        let r = await exec(brew, ["install", t.formula], env: env)
        log("brew install \(t.formula) → \(r.status)\n\(r.out.suffix(1500))")
        if cancelled { return false }
        guard Setup.tool(t.cmd) != nil else {
            errors[item.id] = "模型下好了，但 \(t.label) 没装上（详见“查看日志”），可以点“安装”再试"
            return false
        }
        return true
    }

    /// 删掉一项的文件。所有识别引擎都删了的话，标点模型也一起删
    func remove(_ item: ModelItem) {
        onRemoving?(item)
        for f in item.files {
            try? FileManager.default.removeItem(atPath: item.path(f))
            try? FileManager.default.removeItem(atPath: item.path(f) + ".part")
        }
        removeEmptyDirs(item.dir) // 只删空文件夹：llm 文件夹里可能还有另一个纠错模型
        if !ModelItem.engines.contains(where: \.filesPresent) {
            try? FileManager.default.removeItem(atPath: ModelItem.punct.dir)
        }
        errors[item.id] = nil
        log("removed \(item.id)")
        changed()
    }

    private func removeEmptyDirs(_ dir: String) {
        let fm = FileManager.default
        for sub in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir + "/" + sub, isDirectory: &isDir), isDir.boolValue { removeEmptyDirs(dir + "/" + sub) }
        }
        if ((try? fm.contentsOfDirectory(atPath: dir)) ?? ["x"]).filter({ $0 != ".DS_Store" }).isEmpty { try? fm.removeItem(atPath: dir) }
    }

    /// 跑一个命令，等它结束；输出写到临时文件里（Homebrew 输出很长，用管道会卡住）
    private func exec(_ exe: String, _ args: [String], env: [String: String]? = nil, track: Bool = true) async -> (status: Int32, out: String) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("ld-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: out) }
        guard let h = try? FileHandle(forWritingTo: out) else { return (-1, "") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env { p.environment = env }
        p.standardOutput = h; p.standardError = h
        if track { process = p }
        let status: Int32 = await withCheckedContinuation { c in
            p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { c.resume(returning: -1) }
        }
        try? h.close()
        if track { process = nil }
        return (status, (try? String(contentsOf: out, encoding: .utf8)) ?? "")
    }
}

// MARK: - 窗口

@MainActor
final class ModelsWindow: NSObject, NSWindowDelegate {
    static let shared = ModelsWindow()
    private var window: NSWindow?
    private let d = ModelDownloader.shared
    private var bar: NSProgressIndicator?, barLabel: NSTextField?
    private let width: CGFloat = 640

    override init() {
        super.init()
        d.onChange.append { [weak self] in self?.reload() }
        d.onProgress = { [weak self] in self?.tick() }
    }

    func show() {
        let w = window ?? NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "下载/卸载模型"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        window = w
        reload()
        if window?.isVisible != true { w.center() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        Task { await d.measure() } // 测一下网速，好估计每个要下多久
    }

    private func reload() {
        guard let w = window else { return }
        w.contentView = content()
        w.setContentSize(w.contentView!.fittingSize)
    }

    private func tick() {
        if let f = d.fraction { bar?.isIndeterminate = false; bar?.doubleValue = f } else { bar?.isIndeterminate = true; bar?.startAnimation(nil) }
        barLabel?.stringValue = d.status
    }

    private func content() -> NSView {
        let root = NSVisualEffectView()
        root.material = .sidebar
        bar = nil; barLabel = nil

        var views: [NSView] = []
        let speed: String
        if d.probing { speed = "正在测网速，好估计每个模型要下多久…" }
        else if d.offline { speed = "连不上下载地址（huggingface.co 和国内镜像都不行），检查网络后再点下载。" }
        else if d.bytesPerSecond > 0 { speed = String(format: "网速约 %.1f MB/s，从 %@ 下载。", d.bytesPerSecond / 1e6, d.base == ModelDownloader.mirror ? "国内镜像 hf-mirror.com" : "huggingface.co") }
        else { speed = "" }
        views.append(note("全部在你的 Mac 上识别，不联网、不收费、不用注册账号。模型只要下载一次。" + (speed.isEmpty ? "" : "\n" + speed)))

        if !ModelItem.engines.contains(where: \.ready), d.current == nil, d.queue.isEmpty {
            let mb = ModelItem.recommendedSet.reduce(80) { $0 + $1.sizeMB }
            let eta = d.eta(mb)
            let b = NSButton(title: String(format: "下载推荐组合：SenseVoice + Qwen3.5 2B（%.1f GB%@）", Double(mb) / 1000, eta.isEmpty ? "" : "，" + eta),
                             target: self, action: #selector(downloadRecommended))
            b.bezelStyle = .push
            b.keyEquivalent = "\r"
            views.append(b)
        }

        views.append(section("识别引擎", "选一个就够，之后在菜单栏图标里随时切换"))
        for i in ModelItem.engines where !i.legacy || i.diskBytes > 0 { views.append(row(i)) }
        views.append(section("AI 纠错和分段", "可选：边说边按意思分段，顺便改同音错字"))
        for i in ModelItem.correctors where !i.legacy || i.diskBytes > 0 { views.append(row(i)) }

        let advice = note("怎么选：日常说中文用 SenseVoice；常说英文或中英夹杂用 Qwen3-ASR；只要中文最准、不在乎多等几秒用 FireRed。各项准确率见菜单里的“模型参数…”。")
        let folder = NSButton(title: "在访达中显示模型文件夹", target: self, action: #selector(revealFolder))
        folder.bezelStyle = .push
        folder.controlSize = .small
        views += [advice, folder]

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 36, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in views where v is NSTextField { v.widthAnchor.constraint(equalToConstant: width).isActive = true }
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        return root
    }

    private func section(_ title: String, _ sub: String) -> NSView {
        let t = NSMutableAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor])
        t.append(NSAttributedString(string: "　" + sub, attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor]))
        let l = NSTextField(labelWithAttributedString: t)
        let box = NSStackView(views: [l])
        box.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
        return box
    }

    /// 一行：左边名字、说明、大小；右边状态和按钮
    private func row(_ i: ModelItem) -> NSView {
        let name = NSMutableAttributedString(string: i.title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        if i.recommended { name.append(NSAttributedString(string: "  ★ 推荐", attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.systemOrange])) }
        let title = NSTextField(labelWithAttributedString: name)
        let desc = small(i.note, .secondaryLabelColor)
        let eta = d.eta(i.sizeMB)
        let meta = small(String(format: "下载 %.2g GB%@ · 运行时占内存 %.2g GB", Double(i.sizeMB) / 1000, eta.isEmpty ? "" : "（\(eta)）", i.ramGB), .tertiaryLabelColor)
        let left = NSStackView(views: i.legacy ? [title, desc] : [title, desc, meta])
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 2
        left.widthAnchor.constraint(equalToConstant: 380).isActive = true

        var right: [NSView] = []
        if d.current?.id == i.id {
            let b = NSProgressIndicator()
            b.style = .bar
            b.minValue = 0; b.maxValue = 1
            b.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let l = small(d.status, .secondaryLabelColor)
            let s = NSStackView(views: [b, l])
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 2
            bar = b; barLabel = l
            right = [s, button("取消", i, #selector(cancel(_:)))]
            DispatchQueue.main.async { [weak self] in self?.tick() }
        } else if d.isQueued(i.id) {
            right = [small("排队中", .secondaryLabelColor), button("取消", i, #selector(cancel(_:)))]
        } else if let err = d.errors[i.id] {
            let l = small(err, .systemRed)
            l.preferredMaxLayoutWidth = 160
            right = [l, button(i.filesPresent ? "安装" : "重试", i, #selector(download(_:)))]
        } else if i.legacy {
            right = [small(String(format: "占 %.2g GB", Double(i.diskBytes) / 1e9), .secondaryLabelColor), button("删除", i, #selector(remove(_:)))]
        } else if i.ready {
            right = [small(String(format: "✓ 已下载 · 占 %.2g GB", Double(i.diskBytes) / 1e9), .systemGreen), button("删除", i, #selector(remove(_:)))]
        } else if i.filesPresent, let t = i.tool {
            right = [small("还差 \(t.label)", .secondaryLabelColor), button("安装", i, #selector(download(_:)))]
        } else {
            right = [button(i.diskBytes > 0 ? "继续下载" : "下载", i, #selector(download(_:)))]
        }
        let r = NSStackView(views: right)
        r.spacing = 10
        let line = NSStackView(views: [left, NSView(), r])
        line.alignment = .centerY
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return line
    }

    private func button(_ title: String, _ i: ModelItem, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .push
        b.identifier = NSUserInterfaceItemIdentifier(i.id)
        return b
    }

    private func small(_ s: String, _ color: NSColor) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 11.5)
        l.textColor = color
        return l
    }

    private func note(_ s: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func item(_ sender: NSButton) -> ModelItem? {
        (ModelItem.engines + ModelItem.correctors).first { $0.id == sender.identifier?.rawValue }
    }

    @objc private func downloadRecommended() { d.enqueue(ModelItem.recommendedSet) }
    @objc private func download(_ sender: NSButton) { if let i = item(sender) { d.enqueue([i]) } }
    @objc private func cancel(_ sender: NSButton) { if let i = item(sender) { d.cancel(i.id) } }

    @objc private func remove(_ sender: NSButton) {
        guard let i = item(sender), let w = window else { return }
        let a = NSAlert()
        a.messageText = "删除 \(i.title)？"
        a.informativeText = String(format: "腾出 %.2g GB 硬盘。之后想用，在这里再下载就行。", Double(i.diskBytes) / 1e9)
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        a.buttons.first?.hasDestructiveAction = true
        a.beginSheetModal(for: w) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.d.remove(i) }
        }
    }

    @objc private func revealFolder() {
        try? FileManager.default.createDirectory(atPath: Config.modelsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Config.modelsDir)])
    }
}

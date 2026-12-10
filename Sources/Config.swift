// 配置、模型清单、用户设置

import AppKit
import Carbon.HIToolbox

enum Config {
    static let whisperPort = 8178, llmPort = 8179
    static let paragraphPauseMs = 1200      // 停顿多久就把前面说的先在后台识别好，按 Enter 时只剩最后一小段
    static let maxSegmentMs = 15_000.0      // 一句最长多久强制切开
    static let maxChunkMs = 25_000.0        // 每次送进模型的音频最长多久
    static let sensitivity: Float = 2.5     // 比底噪大几倍才算在说话
    /// 再安静的房间，音量也要超过这个才算在说话。原来是 0.006：DJI MIC MINI 这种夹在衣服上的麦克风，
    /// 轻声说的字只有 0.005 左右，句尾“怎么做”被当成没声音丢掉，轻声说一整句会“没听到说话”
    static let minSpeechLevel: Float = 0.003
    static let memoryBudgetMB = 3000        // 识别引擎 + 纠错模型同时运行的内存上限
    static let idleShutdown: TimeInterval = 300 // 停用 5 分钟后自动释放模型内存（用户不用管）
    static let holdToTalk: TimeInterval = 0.45  // 按住快捷键超过这个时间，松开即停止
    static let defaultHotKey = (code: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey), label: "⌃⌥Space")

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let supportDir = home.appendingPathComponent("Library/Application Support/LocalDictation")
    static let vocabURL = supportDir.appendingPathComponent("词表.txt")
    static let logURL = home.appendingPathComponent("Library/Logs/LocalDictation.log")
    /// 模型目录；测试时可用环境变量 LD_MODELS_DIR 换一个
    static let modelsDir = ProcessInfo.processInfo.environment["LD_MODELS_DIR"] ?? supportDir.appendingPathComponent("models").path
    static func model(_ path: String) -> String { modelsDir + "/" + path }
}

private let logStamp = ISO8601DateFormatter()

func log(_ msg: String) {
    let line = Data("\(logStamp.string(from: Date())) \(msg)\n".utf8)
    if let h = try? FileHandle(forWritingTo: Config.logURL) { h.seekToEndOfFile(); h.write(line); try? h.close() }
    else { try? line.write(to: Config.logURL) }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

func fileSize(_ path: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0 }

/// 用指定的 App 打开文件（词表用“文本编辑”）
func open(_ url: URL, with app: String) {
    NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: app), configuration: NSWorkspace.OpenConfiguration())
}

// MARK: - 识别引擎和纠错模型

enum EngineKind: String, CaseIterable {
    case senseVoice, qwen3, fireRedAED, whisper

    // 数字来自 5 分钟中文口播、4.5 分钟英文朗读、2 分钟中英混说的实测（见 README）
    private var info: (title: String, note: String, memoryMB: Int, folder: String, files: [String]) {
        switch self {
        case .senseVoice: return ("阿里 SenseVoice", "最快，中英文都不错 · 内存 0.85 GB · 推荐", 850, "sense-voice", ["model.int8.onnx", "tokens.txt"])
        case .qwen3: return ("阿里 Qwen3-ASR", "英文、中英混说最准，每段多等 1–2 秒 · 内存 2.2 GB", 2200, "qwen3-asr",
                             ["conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx", "tokenizer/vocab.json", "tokenizer/merges.txt", "tokenizer/tokenizer_config.json"])
        case .fireRedAED: return ("小红书 FireRed", "中文最准，每段多等几秒 · 内存 2.2 GB", 2200, "fire-red-aed",
                                  ["encoder.int8.onnx", "decoder.int8.onnx", "tokens.txt"])
        case .whisper: return ("OpenAI Whisper", "中英混说、英文都准，中文略差 · 内存 1.9 GB", 1900, "whisper", ["ggml-large-v3-turbo.bin"])
        }
    }
    var title: String { info.title }
    var note: String { info.note }
    var memoryMB: Int { info.memoryMB } // 实测运行时内存，含标点模型
    /// 转写文件时估算用时：加载几秒 + 每秒音频要算几秒（在 Apple 芯片的 Mac 上实测）
    var speed: (load: Double, perSecond: Double) {
        switch self {
        case .senseVoice: return (1, 0.015)
        case .qwen3: return (2, 0.12)
        case .fireRedAED: return (2, 0.35)
        case .whisper: return (2, 0.17)
        }
    }
    /// 每次送进模型的音频最长多久。Qwen3-ASR 一次送 25 秒内存会涨到 2.8 GB，15 秒以内是 2.2 GB，准确率一样
    /// “模型参数”窗口里的实测数字：中文错字率、英文错词率、中英混说错误率、每说 15 秒要等多久、下载大小
    var stats: (zh: String, en: String, mixed: String, wait: String, download: String) {
        switch self {
        case .senseVoice: return ("7.8%", "6.4%", "10.8%", "0.3 秒", "0.24 GB")
        case .qwen3: return ("6.8%", "2.9%", "6.8%", "2 秒", "0.99 GB")
        case .fireRedAED: return ("6.3%", "4.3%", "3.6%", "4–7 秒", "1.2 GB")
        case .whisper: return ("10.1%", "4.1%", "3.6%", "2.5 秒", "1.6 GB")
        }
    }
    var maxChunkMs: Double { self == .qwen3 ? 15_000 : Config.maxChunkMs }
    func file(_ name: String) -> String { Config.model("\(info.folder)/\(name)") }
    var isInstalled: Bool {
        info.files.allSatisfy { fileSize(file($0)) > ($0.hasSuffix(".onnx") || $0.hasSuffix(".bin") ? 1_000_000 : 0) }
            && (self != .whisper || Setup.tool("whisper-server") != nil)
    }
}

enum Corrector: String, CaseIterable {
    // 只留 Qwen3.5 2B：改同音错字，还能边说边按意思分段。
    // 试过、拿掉的：中文纠错 1.5B（5 分钟口播只改对 4 个字、不会分段，而且原作者的下载地址已经失效）、
    // Qwen3.5 0.8B（一个字都没改对，分段也分不出来）。
    case qwen2b

    var title: String { "Qwen3.5 2B" }
    var memoryMB: Int { 1700 } // 实测 1.7 GB（其中 1.28 GB 是模型文件本身）
    /// “模型参数”窗口里的：做什么、每句多等、下载大小
    var stats: (role: String, wait: String, download: String) { ("改同音错字，边说边按意思分段", "0.35 秒", "1.28 GB") }
    var charsPerSecond: Double { 135 } // 4 路并行时每秒能改多少字（实测）
    var path: String { Config.model("llm/Qwen3.5-2B-Q4_K_M.gguf") }
    var isInstalled: Bool { fileSize(path) > 500_000_000 }
    /// 实际能用的：选中的装好了就用它，没装就用别的装好的；一个都没装是 nil
    static var installed: Corrector? { Prefs.corrector.isInstalled ? Prefs.corrector : allCases.first { $0.isInstalled } }

    func messages(_ text: String) -> [[String: String]] {
        return [["role": "system", "content": """
        你是语音输入法的纠错器。输入是语音识别结果，里面常有“读音相同或相近、但字写错了”的词。
        结合上下文，把听错的词换成读音相近、意思通顺的正确词语，修正标点。
        只替换听错的字词，其余内容和语序保持原样；原文如果是问题，不要回答；只输出纠正后的文本。
        """], ["role": "user", "content": text]]
    }
}

enum Setup {
    /// 命令行工具（whisper-server / llama-server）：先用 App 里自带的（Apple 芯片版带了 llama-server），
    /// 没有再找 Homebrew 装的
    static func tool(_ name: String) -> String? {
        if bundledRuns, let bundled = Bundle.main.path(forAuxiliaryExecutable: name),
           FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 自带的 llama-server 只有 Apple 芯片版：Intel Mac 跑不了，改用 Homebrew 装的
    private static let bundledRuns: Bool = {
        #if arch(arm64)
        return true
        #else
        var translated: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        #endif
    }()
}

/// 菜单里的选择，存在 UserDefaults
enum Prefs {
    private static let d = UserDefaults.standard
    static var engine: EngineKind {
        get { EngineKind(rawValue: d.string(forKey: "engine") ?? "") ?? .senseVoice }
        set { d.set(newValue.rawValue, forKey: "engine") }
    }
    static var corrector: Corrector {
        get { Corrector(rawValue: d.string(forKey: "corrector") ?? "") ?? .qwen2b }
        set { d.set(newValue.rawValue, forKey: "corrector") }
    }
    /// 菜单里固定的麦克风（设备 UID）；nil = 跟随系统默认
    static var micUID: String? {
        get { d.string(forKey: "micUID") }
        set { d.set(newValue, forKey: "micUID") }
    }

    // ---- “设置”窗口里的 ----

    /// 开始/停止听写的快捷键（Carbon 键码 + 修饰键）和显示用的文字
    static var hotKey: (code: UInt32, modifiers: UInt32, label: String) {
        get {
            guard let label = d.string(forKey: "hotKeyLabel") else { return Config.defaultHotKey }
            return (UInt32(d.integer(forKey: "hotKeyCode")), UInt32(d.integer(forKey: "hotKeyModifiers")), label)
        }
        set { d.set(Int(newValue.code), forKey: "hotKeyCode"); d.set(Int(newValue.modifiers), forKey: "hotKeyModifiers"); d.set(newValue.label, forKey: "hotKeyLabel") }
    }
    static var hotKeyLabel: String { hotKey.label }
    /// 按住快捷键说话、松开就输入
    static var holdToTalk: Bool {
        get { d.object(forKey: "holdToTalk") as? Bool ?? true }
        set { d.set(newValue, forKey: "holdToTalk") }
    }
    /// 停顿多久算一句说完（毫秒）
    static var silenceMs: Int {
        get { (d.object(forKey: "silenceMs") as? Int).map { min(1500, max(400, $0)) } ?? 700 }
        set { d.set(newValue, forKey: "silenceMs") }
    }
    /// 说完以后用 AI 改同音错字
    static var polish: Bool {
        get { d.object(forKey: "polish") as? Bool ?? true }
        set { d.set(newValue, forKey: "polish") }
    }
    /// 自己双击打开 App 时显示“转写音频文件”窗口（开机自动启动时不弹）
    static var showTranscribeOnLaunch: Bool {
        get { d.bool(forKey: "showTranscribeOnLaunch") }
        set { d.set(newValue, forKey: "showTranscribeOnLaunch") }
    }

    /// 测试版：每次听写存一份录音和识别结果（“听写记录”窗口里看、标认错的词）
    static var saveRecordings: Bool {
        get { d.bool(forKey: "saveRecordings") }
        set { d.set(newValue, forKey: "saveRecordings") }
    }

    static func resetAll() {
        for k in ["engine", "corrector", "micUID", "hotKeyCode", "hotKeyModifiers", "hotKeyLabel", "holdToTalk", "silenceMs", "polish", "showTranscribeOnLaunch", "saveRecordings"] {
            d.removeObject(forKey: k)
        }
    }
}

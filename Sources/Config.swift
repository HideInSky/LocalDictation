// 配置、设置、模型位置

import AppKit
import Carbon.HIToolbox

enum Config {
    static let whisperPort = 8178
    static let llmPort = 8179
    static let language = "zh"
    static let basePrompt = "以下是普通话的句子，使用简体中文和标点符号。"

    static let silenceMs = 700              // 停顿多久算一句说完（只用于浮窗草稿）
    static let paragraphPauseMs = 1200      // 停顿多久就把前面说的先在后台识别好，按 Enter 时只剩最后一小段
    static let maxSegmentMs = 15_000.0      // 一句最长多久强制切开
    static let maxChunkMs = 25_000.0        // 整段识别时，每次送进模型的音频最长多久
    static let partialIntervalMs = 1000.0   // 说话中途多久刷新一次浮窗
    static let sensitivity: Float = 2.5     // 比底噪大几倍才算在说话
    static let memoryBudgetMB = 3000       // 识别引擎 + AI 纠错同时运行的内存上限
    static let idleShutdown: TimeInterval = 300 // 停用多久后释放模型内存
    static let holdToTalk: TimeInterval = 0.45  // 按住快捷键超过这个时间，松开即停止

    // 快捷键：⌃⌥Space
    static let hotKeyCode = UInt32(kVK_Space)
    static let hotKeyModifiers = UInt32(controlKey | optionKey)
    static let hotKeyLabel = "⌃⌥Space"

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let supportDir = home.appendingPathComponent("Library/Application Support/LocalDictation")
    static let modelsDir = supportDir.appendingPathComponent("models")
    static let vocabURL = supportDir.appendingPathComponent("词表.txt")
    static let logURL = home.appendingPathComponent("Library/Logs/LocalDictation.log")
}

func log(_ msg: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: Config.logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: Config.logURL)
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func fileSize(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
}

// MARK: - 识别引擎

enum EngineKind: String, CaseIterable {
    case senseVoice, fireRedCTC, fireRedAED, whisper

    var title: String {
        switch self {
        case .senseVoice: return "阿里 SenseVoice"
        case .fireRedCTC: return "小红书 FireRed 快速版"
        case .fireRedAED: return "小红书 FireRed 精准版"
        case .whisper: return "OpenAI Whisper"
        }
    }

    var note: String {
        switch self {
        case .senseVoice: return "最快 · 内存 0.85 GB · 推荐"
        case .fireRedCTC: return "较快 · 内存 1.45 GB"
        case .fireRedAED: return "最准，每段多等几秒 · 内存 2.1 GB"
        case .whisper: return "中英混说 · 内存 1.85 GB"
        }
    }

    /// 实测运行时内存（MB，含标点模型）
    var memoryMB: Int {
        switch self {
        case .senseVoice: return 850
        case .fireRedCTC: return 1450
        case .fireRedAED: return 2100
        case .whisper: return 1850
        }
    }

    /// models/ 下的子文件夹
    var folder: String {
        switch self {
        case .senseVoice: return "sense-voice"
        case .fireRedCTC: return "fire-red-ctc"
        case .fireRedAED: return "fire-red-aed"
        case .whisper: return "whisper"
        }
    }

    var dir: URL { Config.modelsDir.appendingPathComponent(folder) }

    func file(_ name: String) -> String { dir.appendingPathComponent(name).path }

    var isInstalled: Bool {
        switch self {
        case .senseVoice: return fileSize(file("model.int8.onnx")) > 100_000_000 && fileSize(file("tokens.txt")) > 0
        case .fireRedCTC: return fileSize(file("model.int8.onnx")) > 100_000_000 && fileSize(file("tokens.txt")) > 0
        case .fireRedAED:
            return fileSize(file("encoder.int8.onnx")) > 100_000_000 && fileSize(file("decoder.int8.onnx")) > 100_000_000
                && fileSize(file("tokens.txt")) > 0
        case .whisper: return Setup.whisperServer != nil && Setup.whisperModel != nil
        }
    }
}

enum Setup {
    static let whisperServerCandidates = ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
    static let llamaServerCandidates = ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"]

    static var whisperServer: String? { whisperServerCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }
    static var llamaServer: String? { llamaServerCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    static var whisperModel: String? {
        let dirs = [EngineKind.whisper.dir.path, "\(Config.home.path)/models/whisper"]
        for d in dirs {
            for n in ["ggml-large-v3-turbo.bin", "ggml-large-v3-turbo-q5_0.bin"] where fileSize("\(d)/\(n)") > 100_000_000 {
                return "\(d)/\(n)"
            }
        }
        return nil
    }

    static var llmReady: Bool { llamaServer != nil && Corrector.allCases.contains { $0.isInstalled } }
    static var anyEngineReady: Bool { EngineKind.allCases.contains { $0.isInstalled } }

    /// 把 App 里带的 setup.command 复制出来，用“终端”打开运行。
    static func openSetupInTerminal() {
        guard let src = Bundle.main.url(forResource: "setup", withExtension: "command") else {
            log("setup.command missing from bundle")
            return
        }
        let dst = Config.supportDir.appendingPathComponent("setup.command")
        do {
            try FileManager.default.createDirectory(at: Config.supportDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: src, to: dst)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.path)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", "Terminal", dst.path]
            try p.run()
        } catch {
            log("open setup failed: \(error)")
        }
    }
}

// MARK: - 用户设置（菜单里切换，存在 UserDefaults）

enum Prefs {
    static var engine: EngineKind {
        get {
            if let raw = UserDefaults.standard.string(forKey: "engine"), let k = EngineKind(rawValue: raw) { return k }
            return .senseVoice
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "engine") }
    }

    /// 菜单里选的麦克风（设备 UID）；nil = 跟随系统默认
    static var micUID: String? {
        get { UserDefaults.standard.string(forKey: "micUID") }
        set { UserDefaults.standard.set(newValue, forKey: "micUID") }
    }

    static var corrector: Corrector {
        get { Corrector(rawValue: UserDefaults.standard.string(forKey: "corrector") ?? "") ?? .ctc15b }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "corrector") }
    }
}

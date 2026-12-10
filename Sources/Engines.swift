// 识别引擎：SenseVoice / Qwen3-ASR / FireRed（sherpa-onnx，App 内运行）和 Whisper（whisper.cpp 服务）

import Foundation

protocol ASREngine: AnyObject {
    var kind: EngineKind { get }
    func prepare() async throws // 加载模型，已加载就直接返回
    /// 识别一块音频；FireRed、Whisper 的中文不带标点，几块接起来后再统一 punctuate
    func transcribe(_ samples: [Float]) async throws -> String
    func punctuate(_ text: String) async -> String
    func unload() // 释放模型内存
}

func makeEngine(_ kind: EngineKind) -> ASREngine { kind == .whisper ? WhisperEngine() : SherpaEngine(kind) }

// MARK: - 标点模型（识别结果一个标点都没有时补上；中英文都支持）

final class Punctuator: @unchecked Sendable { // model 只在 queue 上碰
    static let shared = Punctuator() // 识别引擎和整段重新断句共用一份，只占一份内存
    private var model: OpaquePointer?
    private let path = Config.model("punct/model.int8.onnx")
    private let modelPath: UnsafeMutablePointer<CChar>, cpu: UnsafeMutablePointer<CChar>
    private let queue = DispatchQueue(label: "punct")

    init() { (modelPath, cpu) = (strdup(path)!, strdup("cpu")!) }
    deinit { free(modelPath); free(cpu) }

    func add(_ text: String) async -> String {
        guard !text.isEmpty, text.range(of: "[，。！？、,.!?]", options: .regularExpression) == nil else { return text }
        return await withCheckedContinuation { cont in
            queue.async { [self] in
                if model == nil, fileSize(path) > 10_000_000 {
                    var pc = SherpaOnnxOfflinePunctuationConfig()
                    pc.model.ct_transformer = UnsafePointer(modelPath)
                    pc.model.num_threads = 2
                    pc.model.provider = UnsafePointer(cpu)
                    model = SherpaOnnxCreateOfflinePunctuation(&pc)
                }
                guard let m = model, let out = SherpaOfflinePunctuationAddPunct(m, text) else { return cont.resume(returning: text) }
                defer { SherpaOfflinePunctuationFreeText(out) }
                cont.resume(returning: TextCleaner.englishPunctuation(String(cString: out)))
            }
        }
    }

    func unload() {
        queue.async { [self] in
            if let m = model { SherpaOnnxDestroyOfflinePunctuation(m) }
            model = nil
        }
    }
}

// MARK: - 本机 HTTP 服务（whisper-server / llama-server）

final class LocalServer {
    let name: String, port: Int, healthPath: String
    private var proc: Process?

    init(name: String, port: Int, healthPath: String) { (self.name, self.port, self.healthPath) = (name, port, healthPath) }

    /// 上次 App 被强制退出时留下的服务还占着内存和端口，启动时先清掉
    static func killOrphans() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", "(llama|whisper)-server .*--port (\(Config.llmPort)|\(Config.whisperPort))"]
        try? p.run()
        p.waitUntilExit()
    }

    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    func isUp() async -> Bool {
        var r = URLRequest(url: base.appendingPathComponent(healthPath))
        r.timeoutInterval = 1
        return ((try? await URLSession.shared.data(for: r))?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    func ensureRunning(executable: String, arguments: [String]) async throws {
        if await isUp() { return }
        if proc?.isRunning != true {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = arguments
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            proc = p
            log("\(name) started pid=\(p.processIdentifier)")
        }
        for _ in 0..<480 {
            try await Task.sleep(nanoseconds: 250_000_000)
            if await isUp() { return }
            if proc?.isRunning != true { break }
        }
        stop()
        throw Failure("\(name) 没能启动（端口 \(port) 可能被占用）")
    }

    func stop() {
        if let p = proc { p.terminate(); log("\(name) stopped") }
        proc = nil
    }

    func post(_ path: String, _ body: Data, type: String = "application/json", timeout: TimeInterval) async throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("\(name) 出错：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        if let err = obj["error"] as? String { throw Failure(err) }
        return obj
    }
}

// MARK: - Whisper

final class WhisperEngine: ASREngine {
    let kind = EngineKind.whisper
    let server = LocalServer(name: "whisper-server", port: Config.whisperPort, healthPath: "")
    private let punct = Punctuator.shared

    func prepare() async throws {
        guard let exe = Setup.tool("whisper-server"), kind.isInstalled else { throw Failure("还没下载 Whisper，请在菜单里点“下载/卸载模型”") }
        try await server.ensureRunning(executable: exe, arguments: [
            "-m", kind.file("ggml-large-v3-turbo.bin"), "--host", "127.0.0.1", "--port", String(Config.whisperPort), "-l", "auto",
        ])
    }

    func unload() { server.stop(); punct.unload() }
    /// 不给中文提示词时，中文结果没有标点，用标点模型补
    func punctuate(_ text: String) async -> String { await punct.add(text) }

    /// 语言让 Whisper 自己听（指定中文的话它会把英文翻成中文），也不给提示词（中文提示词同样会把英文带成中文）。
    /// 卡住重复同一句时，换个温度再来一次。
    func transcribe(_ samples: [Float]) async throws -> String {
        let raw = Self.simplified(try await request(samples, temperature: 0))
        guard TextCleaner.hasLoop(raw) else { return raw }
        let again = Self.simplified(try await request(samples, temperature: 0.4))
        return TextCleaner.hasLoop(again) ? raw : again
    }

    /// 不给提示词时偶尔出繁体字
    private static func simplified(_ s: String) -> String { s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s }

    private func request(_ samples: [Float], temperature: Double) async throws -> String {
        let boundary = "----ld" + UUID().uuidString
        var body = Data()
        for (k, v) in [("response_format", "json"), ("temperature", String(temperature)), ("language", "auto")] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(Wav.encode(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return try await server.post("inference", body, type: "multipart/form-data; boundary=\(boundary)", timeout: 120)["text"] as? String ?? ""
    }
}

// MARK: - SenseVoice / Qwen3-ASR / FireRed（sherpa-onnx C API，在 App 进程里跑）

final class SherpaEngine: ASREngine {
    let kind: EngineKind
    private var recognizer: OpaquePointer?
    private var hotwords = ""
    private let punct = Punctuator.shared
    private var cStrings: [UnsafeMutablePointer<CChar>] = []
    private let queue = DispatchQueue(label: "sherpa-asr")

    init(_ kind: EngineKind) { self.kind = kind }

    private func c(_ s: String) -> UnsafePointer<CChar> {
        let p = strdup(s)!
        cStrings.append(p)
        return UnsafePointer(p)
    }

    /// 在识别线程上做一件事，结果交回来
    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in queue.async { cont.resume(with: Result(catching: work)) } }
    }

    func prepare() async throws {
        let hot = kind == .qwen3 ? Vocabulary.hotwords() : ""
        try await run { [self] in
            if let rec = recognizer, hot != hotwords { // 词表改了：Qwen3-ASR 要带着新热词重新加载
                SherpaOnnxDestroyOfflineRecognizer(rec); recognizer = nil
            }
            hotwords = hot
            guard recognizer == nil else { return }
            guard kind.isInstalled else { throw Failure("还没下载 \(kind.title)，请在菜单里点“下载/卸载模型”") }
            let t0 = Date()
            var cfg = SherpaOnnxOfflineRecognizerConfig()
            cfg.feat_config.sample_rate = 16000
            cfg.feat_config.feature_dim = 80
            cfg.model_config.num_threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
            cfg.model_config.provider = c("cpu")
            cfg.decoding_method = c("greedy_search")
            switch kind {
            case .senseVoice:
                cfg.model_config.tokens = c(kind.file("tokens.txt"))
                cfg.model_config.sense_voice.model = c(kind.file("model.int8.onnx"))
                cfg.model_config.sense_voice.language = c("auto") // 实测比固定 "zh" 中文不差、英文更准
                cfg.model_config.sense_voice.use_itn = 1
            case .qwen3: // 自带标点，中英混说最好
                cfg.model_config.qwen3_asr.conv_frontend = c(kind.file("conv_frontend.onnx"))
                cfg.model_config.qwen3_asr.encoder = c(kind.file("encoder.int8.onnx"))
                cfg.model_config.qwen3_asr.decoder = c(kind.file("decoder.int8.onnx"))
                cfg.model_config.qwen3_asr.tokenizer = c(kind.file("tokenizer"))
                cfg.model_config.qwen3_asr.max_total_len = 512 // 15 秒音频 + 输出文字够用
                cfg.model_config.qwen3_asr.max_new_tokens = 256
                cfg.model_config.qwen3_asr.temperature = 1e-6
                cfg.model_config.qwen3_asr.top_p = 0.8
                cfg.model_config.qwen3_asr.seed = 42
                cfg.model_config.qwen3_asr.hotwords = c(hotwords) // 常用英文词 + 词表，让它往这些写法上认
            case .fireRedAED:
                cfg.model_config.tokens = c(kind.file("tokens.txt"))
                cfg.model_config.fire_red_asr.encoder = c(kind.file("encoder.int8.onnx"))
                cfg.model_config.fire_red_asr.decoder = c(kind.file("decoder.int8.onnx"))
            case .whisper: break
            }
            recognizer = SherpaOnnxCreateOfflineRecognizer(&cfg)
            guard recognizer != nil else { throw Failure("\(kind.title) 模型加载失败") }
            log("\(kind.rawValue) loaded in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
        }
    }

    /// 识别结果一个标点都没有时补上（FireRed 不出标点，SenseVoice 偶尔漏；Qwen3-ASR 自带标点）
    func punctuate(_ text: String) async -> String { kind == .qwen3 ? text : await punct.add(text) }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await prepare()
        let text = try await decode(samples)
        // Qwen3-ASR 偶尔把一整块话听成几个字（实测 15 秒 120 字变成“确实，系统”）：
        // 字数明显少于正常语速，就从中间最安静的地方切成两半再识别一次
        let secs = Double(samples.count) / 16000
        guard kind == .qwen3, secs > 6, Double(text.filter { $0.isLetter || $0.isNumber }.count) < secs * 1.5 else { return text }
        let mid = Self.quietest(samples)
        let again = TextCleaner.join(try await decode(Array(samples[..<mid])), try await decode(Array(samples[mid...])))
        guard again.count > text.count else { return text }
        log("asr retry in halves: \(text) ⇒ \(again)")
        return again
    }

    /// 中间三分之一里最安静的 30 ms 的位置（从这里切开不会切断字）
    private static func quietest(_ s: [Float]) -> Int {
        stride(from: s.count / 3, to: s.count * 2 / 3 - 480, by: 480).min { a, b in
            s[a..<a + 480].reduce(0) { $0 + $1 * $1 } < s[b..<b + 480].reduce(0) { $0 + $1 * $1 }
        } ?? s.count / 2
    }

    private func decode(_ samples: [Float]) async throws -> String {
        try await run { [self] in
            guard let rec = recognizer, let stream = SherpaOnnxCreateOfflineStream(rec) else { throw Failure("识别器没有准备好") }
            defer { SherpaOnnxDestroyOfflineStream(stream) }
            samples.withUnsafeBufferPointer { SherpaOnnxAcceptWaveformOffline(stream, 16000, $0.baseAddress, Int32($0.count)) }
            SherpaOnnxDecodeOfflineStream(rec, stream)
            guard let r = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
            defer { SherpaOnnxDestroyOfflineRecognizerResult(r) }
            return r.pointee.text.map { String(cString: $0) } ?? ""
        }
    }

    func unload() {
        punct.unload()
        queue.async { [self] in
            if let rec = recognizer { SherpaOnnxDestroyOfflineRecognizer(rec); log("\(kind.rawValue) unloaded") }
            recognizer = nil
            cStrings.forEach { free($0) }
            cStrings = []
        }
    }
}

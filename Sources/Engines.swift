// 识别引擎：SenseVoice / FireRed（sherpa-onnx，App 内运行）和 Whisper（whisper.cpp 服务）

import Foundation

protocol ASREngine: AnyObject {
    var kind: EngineKind { get }
    /// 加载模型（已加载就直接返回）
    func prepare() async throws
    func transcribe(_ samples: [Float], prompt: String) async throws -> String
    /// 识别但不加标点（整段识别时几块拼起来再统一加标点）
    func transcribeRaw(_ samples: [Float], prompt: String) async throws -> String
    /// 给没有标点的文字加标点（Whisper 自带标点，原样返回）
    func punctuate(_ text: String) async -> String
    /// 释放模型内存
    func unload()
}

func makeEngine(_ kind: EngineKind) -> ASREngine {
    kind == .whisper ? WhisperEngine() : SherpaEngine(kind)
}

// MARK: - 本机 HTTP 服务（whisper-server / llama-server）

final class LocalServer {
    let name: String
    let port: Int
    let healthPath: String
    private var proc: Process?

    init(name: String, port: Int, healthPath: String) {
        self.name = name
        self.port = port
        self.healthPath = healthPath
    }

    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var pid: Int32? { proc?.isRunning == true ? proc!.processIdentifier : nil }

    func isUp() async -> Bool {
        var r = URLRequest(url: base.appendingPathComponent(healthPath))
        r.timeoutInterval = 1
        guard let (_, resp) = try? await URLSession.shared.data(for: r) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    func ensureRunning(executable: String, arguments: [String]) async throws {
        if await isUp() { return }
        if proc?.isRunning == false { proc = nil } // 被外面停掉了（比如删模型时），重新开
        if proc == nil {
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
        if let p = proc {
            p.terminate()
            log("\(name) stopped")
        }
        proc = nil
    }

    func postJSON(_ path: String, _ body: [String: Any], timeout: TimeInterval = 60) async throws -> [String: Any] {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("\(name) 出错：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        return obj
    }
}

// MARK: - Whisper（whisper.cpp 的 whisper-server）

final class WhisperEngine: ASREngine {
    let kind = EngineKind.whisper
    let server = LocalServer(name: "whisper-server", port: Config.whisperPort, healthPath: "")

    func prepare() async throws {
        guard let exe = Setup.whisperServer else { throw Failure("还没装 whisper.cpp，请先运行首次准备") }
        guard let model = Setup.whisperModel else { throw Failure("还没下载 Whisper 模型，请先运行首次准备") }
        try await server.ensureRunning(executable: exe, arguments: [
            "-m", model, "--host", "127.0.0.1", "--port", String(Config.whisperPort), "-l", Config.language,
        ])
    }

    func unload() { server.stop() }

    func transcribeRaw(_ samples: [Float], prompt: String) async throws -> String {
        try await transcribe(samples, prompt: prompt)
    }

    func punctuate(_ text: String) async -> String { text }

    /// 识别；卡住重复或明显漏字时换参数再来一次。
    func transcribe(_ samples: [Float], prompt: String) async throws -> String {
        let raw = try await request(samples, temperature: 0, prompt: prompt)
        if TextCleaner.hasLoop(raw) {
            let raw2 = try await request(samples, temperature: 0.4, prompt: nil)
            if !TextCleaner.hasLoop(raw2) { return raw2 }
        }
        return raw
    }

    private func request(_ samples: [Float], temperature: Double, prompt: String?) async throws -> String {
        let boundary = "----ld" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "json")
        field("temperature", String(temperature))
        field("language", Config.language)
        if let prompt, !prompt.isEmpty { field("prompt", prompt) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(Wav.encode(samples))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: server.base.appendingPathComponent("inference"))
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("whisper-server 出错：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        if let err = obj["error"] as? String { throw Failure(err) }
        return obj["text"] as? String ?? ""
    }
}

// MARK: - SenseVoice / FireRed（sherpa-onnx C API，在 App 进程里跑）

final class SherpaEngine: ASREngine {
    let kind: EngineKind
    private var recognizer: OpaquePointer?
    private var punct: OpaquePointer?
    private var cStrings: [UnsafeMutablePointer<CChar>] = []
    private let queue = DispatchQueue(label: "sherpa-asr")

    init(_ kind: EngineKind) { self.kind = kind }

    private func c(_ s: String) -> UnsafePointer<CChar> {
        let p = strdup(s)!
        cStrings.append(p)
        return UnsafePointer(p)
    }

    func prepare() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if recognizer != nil { return cont.resume() }
                guard kind.isInstalled else { return cont.resume(throwing: Failure("还没下载 \(kind.title) 模型，请先运行首次准备")) }
                var cfg = SherpaOnnxOfflineRecognizerConfig()
                cfg.feat_config.sample_rate = 16000
                cfg.feat_config.feature_dim = 80
                cfg.model_config.tokens = c(kind.file("tokens.txt"))
                cfg.model_config.num_threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
                cfg.model_config.provider = c("cpu")
                cfg.decoding_method = c("greedy_search")
                switch kind {
                case .senseVoice:
                    cfg.model_config.sense_voice.model = c(kind.file("model.int8.onnx"))
                    cfg.model_config.sense_voice.language = c("zh")
                    cfg.model_config.sense_voice.use_itn = 1
                case .fireRedCTC:
                    cfg.model_config.fire_red_asr_ctc.model = c(kind.file("model.int8.onnx"))
                case .fireRedAED:
                    cfg.model_config.fire_red_asr.encoder = c(kind.file("encoder.int8.onnx"))
                    cfg.model_config.fire_red_asr.decoder = c(kind.file("decoder.int8.onnx"))
                case .whisper:
                    break
                }
                let t0 = Date()
                recognizer = SherpaOnnxCreateOfflineRecognizer(&cfg)
                if recognizer == nil { return cont.resume(throwing: Failure("\(kind.title) 模型加载失败")) }
                // SenseVoice / FireRed 输出没有标点，用一个小的标点模型补上
                let punctPath = Config.modelsDir.appendingPathComponent("punct/model.int8.onnx").path
                if punct == nil, fileSize(punctPath) > 10_000_000 {
                    var pc = SherpaOnnxOfflinePunctuationConfig()
                    pc.model.ct_transformer = c(punctPath)
                    pc.model.num_threads = 2
                    pc.model.provider = c("cpu")
                    punct = SherpaOnnxCreateOfflinePunctuation(&pc)
                }
                log("\(kind.rawValue) loaded in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
                cont.resume()
            }
        }
    }

    func transcribe(_ samples: [Float], prompt: String) async throws -> String {
        await punctuate(try await transcribeRaw(samples, prompt: prompt))
    }

    func punctuate(_ text: String) async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            queue.async { [self] in
                guard let p = punct, !text.isEmpty,
                      text.range(of: "[，。！？、,.!?]", options: .regularExpression) == nil,
                      let out = SherpaOfflinePunctuationAddPunct(p, text) else { return cont.resume(returning: text) }
                let r = String(cString: out)
                SherpaOfflinePunctuationFreeText(out)
                cont.resume(returning: r)
            }
        }
    }

    func transcribeRaw(_ samples: [Float], prompt: String) async throws -> String {
        try await prepare()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                guard let rec = recognizer, let stream = SherpaOnnxCreateOfflineStream(rec) else {
                    return cont.resume(throwing: Failure("识别器没有准备好"))
                }
                samples.withUnsafeBufferPointer { SherpaOnnxAcceptWaveformOffline(stream, 16000, $0.baseAddress, Int32($0.count)) }
                SherpaOnnxDecodeOfflineStream(rec, stream)
                var text = ""
                if let r = SherpaOnnxGetOfflineStreamResult(stream) {
                    if let t = r.pointee.text { text = String(cString: t) }
                    SherpaOnnxDestroyOfflineRecognizerResult(r)
                }
                SherpaOnnxDestroyOfflineStream(stream)
                cont.resume(returning: text)
            }
        }
    }

    func unload() {
        queue.async { [self] in
            if let rec = recognizer {
                SherpaOnnxDestroyOfflineRecognizer(rec)
                log("\(kind.rawValue) unloaded")
            }
            recognizer = nil
            if let p = punct { SherpaOnnxDestroyOfflinePunctuation(p) }
            punct = nil
            cStrings.forEach { free($0) }
            cStrings = []
        }
    }
}

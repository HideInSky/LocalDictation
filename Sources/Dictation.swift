// 听写流程：边说边在浮窗显示草稿；一整段说完（停顿 2.5 秒或按键停止）后，
// 把整段音频一次识别 → 词表替换 → AI 润色 → 粘贴。

import AVFoundation

@MainActor
final class Dictation {
    enum State { case idle, starting, recording, finishing }

    private(set) var state = State.idle
    private(set) var engine: ASREngine
    let polisher = Polisher()
    var polishEnabled = true // 纠错一直开着；内存超出 3 GB 的组合自动跳过
    /// 测试时可以关掉草稿，只做整段识别
    var draftsEnabled = true

    private let mic = Microphone()
    private let segmenter = Segmenter()

    // 正在说的这一段
    private var paraId = 0
    private var paraAudio: [[Float]] = []
    private var paraDrafts: [String] = []
    private var partial = ""
    private var lastPartialMs = 0.0
    private var lastPartialSeg = -1

    // 说完了、等着整段识别的段落
    private var paragraphs: [(id: Int, audio: [[Float]], draft: String)] = []
    private var sentenceJobs: [(para: Int, index: Int, samples: [Float])] = []
    private var busy = false
    private(set) var polishing = false
    private var idleTimer: Timer?
    private var vocab = Vocabulary()

    private(set) var doneText = ""
    var output: (String) -> Void = { _ in }
    var onChange: () -> Void = {}
    var onError: (String) -> Void = { _ in }
    var onFinished: () -> Void = {}
    var onLevel: (Float) -> Void = { _ in }

    /// 浮窗里显示的草稿：还没粘贴的段落 + 正在说的这段
    var draftText: String {
        let pending = paragraphs.map(\.draft).joined()
        return TextCleaner.join(TextCleaner.join(pending, paraDrafts.joined()), partial)
    }

    init(engine kind: EngineKind) {
        engine = makeEngine(kind)
        segmenter.onSegment = { [weak self] samples in self?.sentenceEnded(samples) }
        segmenter.onLevel = { [weak self] v in self?.onLevel(v) }
    }

    func switchEngine(_ kind: EngineKind) {
        guard state == .idle, kind != engine.kind else { return }
        engine.unload()
        engine = makeEngine(kind)
        log("engine -> \(kind.rawValue)")
    }

    // MARK: 开始 / 停止

    func start(withMic: Bool = true) {
        guard state == .idle else { return }
        state = .starting
        idleTimer?.invalidate()
        doneText = ""
        partial = ""
        vocab = Vocabulary.load()
        onChange()
        if polishEnabled, Setup.llmReady, let c = polisher.corrector,
           engine.kind.memoryMB + c.memoryMB <= Config.memoryBudgetMB {
            // 润色模型在后台加载，不耽误开口
            Task { try? await polisher.prepare() }
        }
        Task {
            do {
                try await engine.prepare()
                if withMic {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw Failure("没有麦克风权限：系统设置 → 隐私与安全性 → 麦克风，允许“本地听写”")
                    }
                    try mic.start { [weak self] s in self?.feed(s) }
                }
                state = .recording
                onChange()
                if stopRequested { stopRequested = false; stop() }
            } catch {
                state = .idle
                onError(error.localizedDescription)
                onChange()
                scheduleIdleUnload()
            }
        }
    }

    private var stopRequested = false

    func stop(withMic: Bool = true) {
        if state == .starting { stopRequested = true; return }
        guard state == .recording else { return }
        if withMic { mic.stop() }
        segmenter.flush()
        closeParagraph()
        state = .finishing
        onChange()
        pump()
    }

    func feed(_ samples: [Float]) {
        guard state == .recording else { return }
        segmenter.push(samples)
        if !segmenter.inSpeech, !paraAudio.isEmpty, segmenter.idleMs >= Config.paragraphPauseMs {
            closeParagraph()
        }
        pump()
    }

    // MARK: 段落

    private func sentenceEnded(_ samples: [Float]) {
        paraAudio.append(samples)
        paraDrafts.append(partial) // 先用说话中途的草稿占位，整句草稿出来再替换
        partial = ""
        if draftsEnabled { sentenceJobs.append((paraId, paraDrafts.count - 1, samples)) }
        onChange()
    }

    private func closeParagraph() {
        guard !paraAudio.isEmpty else { return }
        paragraphs.append((paraId, paraAudio, paraDrafts.joined()))
        paraId += 1
        paraAudio = []
        paraDrafts = []
        partial = ""
        sentenceJobs.removeAll { $0.para < paraId }
        onChange()
    }

    // MARK: 任务调度（一次只跑一个识别：整段 > 整句草稿 > 说话中途草稿）

    private func wantPartial() -> Bool {
        guard draftsEnabled, state == .recording, segmenter.inSpeech, segmenter.currentMs >= 600 else { return false }
        return lastPartialSeg != segmenter.segId || segmenter.currentMs - lastPartialMs >= Config.partialIntervalMs
    }

    private func pump() {
        guard !busy else { return }
        if let p = paragraphs.first {
            busy = true
            Task {
                await finalize(p)
                paragraphs.removeFirst()
                busy = false
                onChange()
                pump()
            }
            return
        }
        if !sentenceJobs.isEmpty {
            let j = sentenceJobs.removeFirst()
            busy = true
            Task {
                if let raw = try? await engine.transcribe(j.samples, prompt: vocab.whisperPrompt),
                   j.para == paraId, j.index < paraDrafts.count {
                    paraDrafts[j.index] = vocab.apply(TextCleaner.clean(raw))
                    onChange()
                }
                busy = false
                pump()
            }
            return
        }
        if wantPartial() {
            let seg = segmenter.segId
            lastPartialSeg = seg
            lastPartialMs = segmenter.currentMs
            let samples = segmenter.current()
            busy = true
            Task {
                if let raw = try? await engine.transcribe(samples, prompt: vocab.whisperPrompt),
                   segmenter.inSpeech, segmenter.segId == seg {
                    partial = vocab.apply(TextCleaner.clean(raw))
                    onChange()
                }
                busy = false
                pump()
            }
            return
        }
        if state == .finishing {
            state = .idle
            partial = ""
            onChange()
            scheduleIdleUnload()
            onFinished()
        }
    }

    /// 整段识别：按停顿把这一段拼成不超过 25 秒的几块，逐块识别后接起来，再润色。
    private func finalize(_ p: (id: Int, audio: [[Float]], draft: String)) async {
        let t0 = Date()
        do {
            var text = try await Self.transcribeParagraph(p.audio, engine: engine, prompt: vocab.whisperPrompt)
            if Double(text.count) < Double(p.draft.count) * 0.6 { text = p.draft } // 整段识别明显漏字时用草稿兜底
            text = TextCleaner.removeFillers(text)
            text = vocab.apply(text)
            let asrTime = Date().timeIntervalSince(t0)
            if polishEnabled, Setup.llmReady, text.count >= 2,
               let c = polisher.corrector, engine.kind.memoryMB + c.memoryMB <= Config.memoryBudgetMB {
                polishing = true
                onChange()
                do {
                    if let out = try await polisher.polish(text, vocab: vocab) { text = vocab.apply(out) }
                } catch {
                    log("polish failed: \(error.localizedDescription)")
                }
                polishing = false
            }
            log(String(format: "paragraph %.1fs audio, asr %.2fs, total %.2fs", Double(p.audio.reduce(0) { $0 + $1.count }) / 16000, asrTime, Date().timeIntervalSince(t0)))
            if !text.isEmpty {
                let piece = TextCleaner.join(doneText, text).dropFirst(doneText.count)
                doneText += piece
                output(String(piece))
            }
        } catch {
            onError(error.localizedDescription)
        }
    }

    static func transcribeParagraph(_ sentences: [[Float]], engine: ASREngine, prompt: String) async throws -> String {
        let gap = [Float](repeating: 0, count: 2400) // 句子之间垫 0.15 秒静音
        let maxSamples = Int(Config.maxChunkMs * 16)
        var chunks: [[Float]] = []
        var cur: [Float] = []
        for s in sentences {
            if !cur.isEmpty, cur.count + gap.count + s.count > maxSamples {
                chunks.append(cur)
                cur = []
            }
            if !cur.isEmpty { cur += gap }
            cur += s
        }
        if !cur.isEmpty { chunks.append(cur) }
        var text = ""
        for c in chunks {
            let raw = try await engine.transcribeRaw(c, prompt: prompt)
            text = TextCleaner.join(text, raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return TextCleaner.clean(await engine.punctuate(text))
    }

    // MARK: 空闲释放内存

    private func scheduleIdleUnload() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Config.idleShutdown, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .idle else { return }
                log("idle, unloading models")
                self.unloadAll()
            }
        }
    }

    func unloadAll() {
        engine.unload()
        polisher.unload()
    }
}

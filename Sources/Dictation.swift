// 听写流程：说话时按停顿切句；停顿超过 1.2 秒，就把前面这段先在后台识别好。
// 每段：识别 → 去口头禅 → 词表替换 → AI 改同音错字。停止后只剩最后一小段要等；
// 全部好了再整体断句（每段末尾都被当成句号，接起来重新加逗号、句号）、分段，交给界面一次性输入。
// 纠错模型是 Qwen3.5 2B 时边说边按意思分段：每识别好一段就让模型看看还没定段的文字，换话题的地方先定下来，
// 说完时只剩最后一小段要分。

import AVFoundation

@MainActor
final class Dictation {
    enum State { case idle, starting, recording, finishing }

    private(set) var state = State.idle
    /// 正在开麦或在听（还没说完）
    var isListening: Bool { state == .starting || state == .recording }
    private(set) var engine: ASREngine
    private(set) var text = "" // 这次听写识别好的全部文字（停止后是断好句、分好段的）
    private var pieces: [String] = [] // 每次停顿识别出的一小段
    private var settled: [[String]] = [] // 边说边分好、已经定下来的段落（每段是几句话）
    private var tail: [String] = []      // 还没定段的文字
    private var splitting: Task<Void, Never>?
    private var generation = 0 // 说完以后还没回来的分段结果作废
    let polisher = Polisher()
    var polishEnabled = true // 命令行测试时可关
    var recordWithoutMic = false // 命令行测试：用文件里的声音模拟听写时也存录音

    private let mic = Microphone()
    private let segmenter = Segmenter()
    private var paragraph: [[Float]] = [] // 正在说的这段，一句一块
    private var waiting: [[[Float]]] = []  // 说完了、等着识别的段落
    private var busy = false, stopRequested = false
    private var idleTimer: Timer?
    private var vocab = Vocabulary()
    private var recorded: [Float] = []   // 测试版“保存听写录音”打开时，这次说的全部声音
    private var rawPieces: [String] = [] // 每段的原始识别结果，跟录音一起存
    private var recordThis = false

    var onChange: () -> Void = {}
    var onError: (String) -> Void = { _ in }
    var onFinished: () -> Void = {}
    var onLevel: (Float) -> Void = { _ in }

    init(engine kind: EngineKind) {
        engine = makeEngine(kind)
        segmenter.onSegment = { [weak self] in self?.paragraph.append($0) }
        segmenter.onLevel = { [weak self] in self?.onLevel($0) }
    }

    /// 纠错模型装好了，而且和识别引擎加起来不超过内存上限，才用
    var correctorFits: Bool {
        guard polishEnabled, Prefs.polish, Setup.tool("llama-server") != nil, let c = polisher.corrector else { return false }
        return engine.kind.memoryMB + c.memoryMB <= Config.memoryBudgetMB
    }

    func switchEngine(_ kind: EngineKind) {
        guard state == .idle, kind != engine.kind else { return }
        engine.unload()
        engine = makeEngine(kind)
        log("engine -> \(kind.rawValue)")
    }

    func start(withMic: Bool = true) {
        guard state == .idle else { return }
        state = .starting
        idleTimer?.invalidate()
        text = ""
        pieces = []
        settled = []
        tail = []
        splitting = nil
        generation += 1
        vocab = Vocabulary.load()
        recorded = []
        rawPieces = []
        recordThis = (withMic || recordWithoutMic) && Prefs.saveRecordings
        onChange()
        if correctorFits { Task { try? await polisher.prepare() } } // 纠错模型在后台加载，不耽误开口
        Task { [weak self] in
            guard let self else { return }
            do {
                try await engine.prepare()
                if withMic {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw Failure("没有麦克风权限：系统设置 → 隐私与安全性 → 麦克风，允许“本地听写”")
                    }
                    AudioInputs.refresh()
                    try await mic.start(uid: AudioInputs.pinned?.uid) { [weak self] in self?.feed($0) }
                }
                state = .recording
                onChange()
                if stopRequested { stopRequested = false; stop(withMic: withMic) }
            } catch {
                state = .idle
                stopRequested = false
                onError(error.localizedDescription)
                onChange()
                scheduleIdleUnload()
            }
        }
    }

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
        if recordThis { recorded.append(contentsOf: samples) }
        segmenter.push(samples)
        if !segmenter.inSpeech, segmenter.idleMs >= max(Config.paragraphPauseMs, Prefs.silenceMs + 300) { closeParagraph() }
    }

    private func closeParagraph() {
        guard !paragraph.isEmpty else { return }
        waiting.append(paragraph)
        paragraph = []
        pump()
    }

    /// 一次只识别一段，按顺序来；都识别完了、又已经停止，就交出去
    private func pump() {
        guard !busy else { return }
        guard !waiting.isEmpty else {
            guard state == .finishing else { return }
            busy = true
            Task {
                text = await assemble()
                if recordThis {
                    Recordings.save(samples: recorded, engine: engine.kind.title, corrector: correctorFits ? polisher.corrector?.title : nil,
                                    raw: rawPieces, text: text)
                    recorded = []
                }
                busy = false
                state = .idle
                onChange()
                scheduleIdleUnload()
                onFinished()
            }
            return
        }
        busy = true
        Task {
            await finalize(waiting.removeFirst())
            busy = false
            pump()
        }
    }

    private func finalize(_ sentences: [[Float]]) async {
        let t0 = Date()
        do {
            let rawText = try await transcribe(sentences)
            rawPieces.append(rawText)
            var t = vocab.apply(TextCleaner.removeFillers(rawText))
            let asr = Date().timeIntervalSince(t0)
            if correctorFits, t.count >= 2 {
                do { t = vocab.apply(try await polisher.polish(t)) } catch { log("polish failed: \(error.localizedDescription)") }
            }
            log(String(format: "paragraph %.1fs audio, asr %.2fs, total %.2fs: %@",
                       Double(sentences.reduce(0) { $0 + $1.count }) / 16000, asr, Date().timeIntervalSince(t0), t))
            pieces.append(t)
            tail.append(t)
            text = TextCleaner.join(text, t)
            splitWhileSpeaking()
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// 能不能按意思分段：开着 AI 纠错，Qwen3.5 2B 装好了，而且和识别引擎加起来不超过内存上限
    private var splitsByMeaning: Bool { correctorFits && Polisher.canSplitParagraphs(polisher.corrector) }

    /// 重新断句：每次停顿识别出的一小段，末尾都被识别模型当成句号（“只要我做好我的。写字写作助手。”）。
    /// 以中文为主时，去掉断句标点、接成一整段，用标点模型按上下文重新加逗号、顿号、句号。
    private func repunctuate(_ chunks: [String]) async -> String {
        let t = chunks.reduce("", TextCleaner.join)
        guard TextCleaner.mostlyChinese(t), chunks.count > 1 || !t.contains("，") else { return t }
        return vocab.rejoinTerms(TextCleaner.clean(await Punctuator.shared.add(TextCleaner.stripPunctuation(t))))
    }

    /// 边说边分段：还没定段的文字够 6 句、100 字了，就让模型找换话题的地方。找到的话，最后一处之前的都定下来，
    /// 之后的留着（话可能还没说完），和后面说的接在一起下次再看。一次只跑一个，不耽误识别下一段；
    /// 已经说完（在识别最后一段）就不再开新的，免得说完还要等它。
    private func splitWhileSpeaking() {
        guard state == .recording, splitting == nil, splitsByMeaning, tail.reduce(0, { $0 + $1.count }) >= 100 else { return }
        let n = tail.count, chunks = tail, gen = generation
        splitting = Task {
            defer { if gen == generation { splitting = nil } }
            let t0 = Date()
            let s = TextCleaner.sentences(await repunctuate(chunks))
            guard s.count >= 6 else { return }
            var cuts = Self.sensible((try? await polisher.cutPoints(s)) ?? [], s)
            if cuts.isEmpty, s.count > 20 { cuts = [s.count - 5] } // 一直没换话题：前面的先定下来，免得越攒越长
            guard let last = cuts.last, gen == generation else { return }
            settled += slices(s, [0] + cuts)
            tail = [s[last...].reduce("", TextCleaner.join)] + tail[n...]
            log(String(format: "split while speaking: %d sentences → %d paragraphs settled in %.2fs", s.count, cuts.count, Date().timeIntervalSince(t0)))
        }
    }

    /// 模型分得太碎时（一句一段），去掉会切出不到 2 句或不到 50 字的段的分段点
    nonisolated static func sensible(_ cuts: [Int], _ s: [String]) -> [Int] {
        var out: [Int] = [], start = 0
        for c in cuts where c - start >= 2 && s[start..<c].reduce(0, { $0 + $1.count }) >= 50 { out.append(c); start = c }
        return out
    }

    /// 说完以后整理：还没定段的文字重新断句，再分段——Qwen3.5 2B 按意思分（大部分边说边分好了，
    /// 剩下的 450 字以内就按长度分，不用再等模型），否则按长度分（约 150 字一段）；短的不分。
    private func assemble() async -> String {
        let t0 = Date()
        // 说完时还有一次分段在跑：最多等它 1 秒；还没好就不要了，剩下的按长度分，不让人干等
        var gaveUp = false
        if let job = splitting {
            gaveUp = await !withTaskGroup(of: Bool.self) { g in
                g.addTask { await job.value; return true }
                g.addTask { try? await Task.sleep(nanoseconds: 1_000_000_000); return false }
                let first = await g.next() ?? false
                g.cancelAll()
                return first
            }
        }
        generation += 1
        splitting = nil
        let chinese = TextCleaner.mostlyChinese(pieces.reduce("", TextCleaner.join))
        let target = chinese ? 150 : 400
        let s = TextCleaner.sentences(await repunctuate(tail))
        let paragraphs: [String]
        if splitsByMeaning || !settled.isEmpty {
            var groups = settled
            let rest = s.joined().count
            if rest <= target * 3 / 2 {
                groups.append(s) // 剩下的不长，就是最后一段
            } else if gaveUp || rest <= target * 3 {
                groups += TextCleaner.paragraphs(byLength: s, target: target).map { [$0] } // 说完不再等模型，按长度分
            } else if splitsByMeaning { // 一口气说了很久、中间没停顿：只能现在按意思分
                if s.count > 12, let g = try? await polisher.paragraphs(s) { groups += g } // 很长：分几组同时分
                else if let c = try? await polisher.cutPoints(s) { groups += slices(s, [0] + Self.sensible(c, s) + [s.count]) }
                else { groups.append(s) }
            } else { groups.append(s) }
            paragraphs = TextCleaner.tidy(groups, min: target / 3, max: target * 2)
        } else {
            paragraphs = TextCleaner.paragraphs(byLength: s, target: target)
        }
        let out = paragraphs.joined(separator: "\n\n")
        log(String(format: "assembled %d pieces (%d settled while speaking%@) → %d paragraphs in %.2fs",
                   pieces.count, settled.count, gaveUp ? ", gave up waiting" : "", paragraphs.count, Date().timeIntervalSince(t0)))
        return out
    }

    /// 把这段的句子逐块识别后接起来，再统一加标点
    private func transcribe(_ sentences: [[Float]]) async throws -> String {
        var text = ""
        for c in Self.chunks(sentences, maxMs: engine.kind.maxChunkMs) {
            text = TextCleaner.join(text, try await engine.transcribe(c).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return TextCleaner.clean(await engine.punctuate(text))
    }

    /// 把句子拼成不超过 maxMs 的几块（句间垫 0.15 秒静音）：一块一块送进模型，比一句一句快
    nonisolated static func chunks(_ sentences: [[Float]], maxMs: Double) -> [[Float]] {
        var chunks: [[Float]] = [[]]
        for s in sentences {
            let last = chunks[chunks.count - 1]
            if !last.isEmpty, last.count + 2400 + s.count > Int(maxMs * 16) { chunks.append(s) }
            else { chunks[chunks.count - 1] = last + (last.isEmpty ? [] : [Float](repeating: 0, count: 2400)) + s }
        }
        return chunks.filter { !$0.isEmpty }
    }

    private func scheduleIdleUnload() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Config.idleShutdown, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .idle else { return }
                log("idle, unloading models")
                self.unloadAll()
            }
        }
    }

    func unloadAll() {
        engine.unload()
        Punctuator.shared.unload()
        polisher.unload()
    }
}

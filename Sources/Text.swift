// 文本清理、词表、AI 润色

import Foundation

enum TextCleaner {
    private static let junk: [NSRegularExpression] = [
        #"^(谢谢|謝謝)(大家|各位)?(的)?(观看|觀看|收看|收听|收聽)"#,
        #"^(请|請)?(不吝)?(点赞|點贊|订阅|訂閱)"#,
        #"字幕(由|製作|制作|提供|by)"#,
        #"^(明镜|明鏡)与点点"#,
        #"^(?i:thank you|thanks for watching|you)[.!]?$"#,
        #"^[\s\p{P}\p{S}]*$"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let loop = try! NSRegularExpression(pattern: #"(.{2,20}?)\1{2,}"#)
    static let cjk = #"\x{3400}-\x{9fff}\x{f900}-\x{faff}"#

    static func hasLoop(_ t: String) -> Bool {
        loop.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    static func sub(_ t: String, _ pattern: String, _ template: String) -> String {
        let re = try! NSRegularExpression(pattern: pattern)
        return re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: template)
    }

    static func clean(_ raw: String) -> String {
        var t = raw
        t = sub(t, #"<\|[^|]*\|>"#, "")
        t = sub(t, #"\[(BLANK_AUDIO|MUSIC|Music|音乐|音樂)[^\]]*\]"#, "")
        t = sub(t, #"[（(](音乐|音樂|笑声|掌声|(?i:music|laughs?))[)）]"#, "")
        t = sub(t, #"\s*\n\s*"#, " ")
        t = t.replacingOccurrences(of: Config.basePrompt, with: "")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        t = sub(t, #"(.{2,20}?)\1{2,}"#, "$1")
        if junk.contains(where: { $0.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil }) { return "" }
        return fullwidth(t)
    }

    /// 中文用全角标点，去掉汉字之间多余的空格
    static func fullwidth(_ s: String) -> String {
        var t = s
        let full: [String: String] = [",": "，", ".": "。", "!": "！", "?": "？", ":": "：", ";": "；"]
        for (h, f) in full {
            let e = NSRegularExpression.escapedPattern(for: h)
            t = sub(t, "([\(cjk)])\\s*\(e)", "$1\(f)")
            if h != "." { t = sub(t, "\(e)\\s*(?=[\(cjk)])", f) }
        }
        t = sub(t, "([\(cjk)，。！？：；、])\\s+(?=[\(cjk)])", "$1")
        return t
    }

    /// 两段文字接在一起时要不要加空格（英文单词之间）
    static func join(_ a: String, _ b: String) -> String {
        guard let l = a.last, let f = b.first else { return a + b }
        let latinEnd = l.isASCII && (l.isLetter || l.isNumber || ".,!?;:".contains(l))
        let latinStart = f.isASCII && (f.isLetter || f.isNumber)
        return a + (latinEnd && latinStart ? " " : "") + b
    }

    /// 字符级相似度（0～1），用来检查 AI 润色有没有改过头
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return x.isEmpty && y.isEmpty ? 1 : 0 }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }
}

// MARK: - 拼音（macOS 自带的汉字转拼音）

enum Pinyin {
    nonisolated(unsafe) private static var cache: [Character: String] = [:]

    /// 一个汉字的模糊拼音（无声调，z/zh、c/ch、s/sh、in/ing、en/eng 视为相同）；不是汉字返回 nil
    static func of(_ c: Character) -> String? {
        guard let v = c.unicodeScalars.first?.value, (0x3400...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) else { return nil }
        if let p = cache[c] { return p }
        let m = NSMutableString(string: String(c))
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        var s = (m as String).lowercased().trimmingCharacters(in: .whitespaces)
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(a) { s = b + s.dropFirst(2) }
        if s.hasSuffix("ing") || s.hasSuffix("eng") { s.removeLast() }
        cache[c] = s
        return s
    }
}

// MARK: - 词表

/// ~/Library/Application Support/LocalDictation/词表.txt
/// 每行一个词（人名、术语）；或者写“错的 => 对的”强制替换。
struct Vocabulary {
    var terms: [String] = []
    var replacements: [(String, String)] = []

    static let template = """
    # 本地听写 · 词表
    # 每行写一个词：人名、地名、专业术语、常用英文名……识别和 AI 校对时会优先用这些写法。
    # 也可以写“错的 => 对的”：识别结果里只要出现左边，就直接换成右边。
    # 以 # 开头的行是说明，不起作用。改完保存即可，下一段话就生效。
    #
    # 例子（去掉行首的 # 就会生效）：
    # Obsidian
    # 小红书
    # 威信主义 => 唯心主义

    """

    static func load() -> Vocabulary {
        let url = Config.vocabURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: Config.supportDir, withIntermediateDirectories: true)
            try? template.write(to: url, atomically: true, encoding: .utf8)
        }
        var v = Vocabulary()
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let r = line.range(of: "=>") {
                let from = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                let to = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !from.isEmpty { v.replacements.append((from, to)) }
                if !to.isEmpty { v.terms.append(to) }
            } else {
                v.terms.append(line)
            }
        }
        return v
    }

    /// 菜单「添加词」：往词表文件末尾追加一行（已有就不重复加）。返回实际写入的那一行。
    @discardableResult
    static func add(_ input: String) -> String? {
        var line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for arrow in ["→", "->", "＝>", "=》", "＝》"] { line = line.replacingOccurrences(of: arrow, with: "=>") }
        if let r = line.range(of: "=>") {
            let from = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let to = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !from.isEmpty, !to.isEmpty else { return nil }
            line = "\(from) => \(to)"
        }
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        _ = load() // 确保文件存在
        let url = Config.vocabURL
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let existing = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        if existing.contains(line) { return line }
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        text += line + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return line
    }

    /// 先做“错的 => 对的”替换，再按拼音把读音相同的词换成词表里的写法
    func apply(_ s: String) -> String {
        latinFix(pinyinFix(replacements.reduce(s) { $0.replacingOccurrences(of: $1.0, with: $1.1) }))
    }

    /// 英文词：识别出的英文单词和词表里的英文词拼写很接近，就换成词表里的写法。
    /// 例：词表里有 Obsidian，识别成 obsceian / obsidion / obsidian 都换回 Obsidian。
    func latinFix(_ text: String) -> String {
        let latinTerms = terms.filter { t in t.count >= 3 && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == ".") } }
        guard !latinTerms.isEmpty, let re = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9.\\-]*") else { return text }
        let ns = text as NSString
        var out = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let word = ns.substring(with: m.range)
            let w = word.lowercased()
            var best: (term: String, dist: Int)?
            for t in latinTerms {
                let tl = t.lowercased()
                if tl == w { best = (t, 0); break }
                guard w.count >= 4, abs(tl.count - w.count) <= 2 else { continue }
                let d = Self.editDistance(Array(w), Array(tl))
                // 长度 4–7 的词最多错 1 个字母，8 个以上最多错 2 个
                if d <= (tl.count >= 8 ? 2 : 1), d < (best?.dist ?? .max) { best = (t, d) }
            }
            if let b = best, b.term != word, let r = Range(m.range, in: out) { out.replaceSubrange(r, with: b.term) }
        }
        return out
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var cur = [i] + [Int](repeating: 0, count: b.count)
            for j in stride(from: 1, through: b.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return a.isEmpty ? b.count : prev[b.count]
    }

    /// 例：词表里有“唯心主义”，识别成“威信主义”（拼音都是 wei xin zhu yi）就换回来。
    /// 拼音比较时不分声调，也不分 z/zh、c/ch、s/sh、in/ing、en/eng。
    func pinyinFix(_ text: String) -> String {
        var chars = Array(text)
        var py = chars.map { Pinyin.of($0) }
        for term in terms {
            let t = Array(term)
            guard t.count >= 2 else { continue }
            let tp = t.map { Pinyin.of($0) }
            guard tp.allSatisfy({ $0 != nil }) else { continue }
            var i = 0
            while i + t.count <= chars.count {
                let window = i..<(i + t.count)
                if Array(chars[window]) != t, (0..<t.count).allSatisfy({ py[i + $0] != nil && py[i + $0] == tp[$0] }) {
                    chars.replaceSubrange(window, with: t)
                    py.replaceSubrange(window, with: tp)
                    i += t.count
                } else {
                    i += 1
                }
            }
        }
        return String(chars)
    }

    /// 给 Whisper 的提示词
    var whisperPrompt: String {
        terms.isEmpty ? Config.basePrompt : Config.basePrompt + "常用词：" + terms.prefix(40).joined(separator: "、") + "。"
    }
}

// MARK: - 去口头禅（规则，不用模型）

extension TextCleaner {
    static func removeFillers(_ s: String) -> String {
        var t = s
        t = sub(t, "[嗯呃额]+[，,、。]?", "")
        t = sub(t, "(^|[，。！？；])啊[，,、]", "$1")
        t = sub(t, "那个([，,、]?那个)+[，,、]?", "")
        t = sub(t, "(^|[，。！？；])那个[，,、]", "$1")
        t = sub(t, "就是([，,、]?就是)+", "就是")
        t = sub(t, "([，、])[，、]+", "$1")
        t = sub(t, "^[，、。]+", "")
        t = sub(t, "[，、]+([。！？])", "$1")
        return t
    }
}

// MARK: - AI 纠错（本机 llama.cpp + 专门做中文纠错的小模型）

enum Corrector: String, CaseIterable {
    case ctc15b, qwen2b

    var file: String {
        switch self {
        case .ctc15b: return "chinese-text-correction-1.5b.Q4_K_M.gguf"
        case .qwen2b: return "Qwen3.5-2B-Q4_K_M.gguf"
        }
    }

    var title: String {
        switch self {
        case .ctc15b: return "中文纠错 1.5B"
        case .qwen2b: return "Qwen3.5 2B"
        }
    }

    /// 实测运行时内存（MB）
    var memoryMB: Int {
        switch self {
        case .ctc15b: return 1190
        case .qwen2b: return 1490
        }
    }

    var path: String { Config.modelsDir.appendingPathComponent("llm/\(file)").path }
    var isInstalled: Bool { fileSize(path) > 500_000_000 }

    /// 发给模型的消息
    func messages(_ text: String) -> [[String: String]] {
        switch self {
        case .ctc15b:
            return [["role": "user", "content": "文本纠错：\n" + text]]
        case .qwen2b:
            return [["role": "system", "content": """
            你是语音输入法的纠错器。输入是语音识别结果，里面常有“读音相同或相近、但字写错了”的词。
            结合上下文，把听错的词换成读音相近、意思通顺的正确词语，修正标点。
            只替换听错的字词，其余内容和语序保持原样；原文如果是问题，不要回答；只输出纠正后的文本。
            """], ["role": "user", "content": text]]
        }
    }
}

@MainActor
final class Polisher {
    let server = LocalServer(name: "llama-server", port: Config.llmPort, healthPath: "health")
    private var loaded: Corrector?
    private var preparing: Task<Void, Error>?

    var corrector: Corrector? {
        let pref = Prefs.corrector
        if pref.isInstalled { return pref }
        return Corrector.allCases.first { $0.isInstalled }
    }

    /// 启动纠错模型并预热（开口说话时就在后台做，等说完时已经热好了）。同时多次调用只会启动一次。
    func prepare() async throws {
        if let t = preparing { return try await t.value }
        if let c = corrector, loaded == c, await server.isUp() { return }
        let t = Task { try await self.load() }
        preparing = t
        defer { preparing = nil }
        try await t.value
    }

    private func load() async throws {
        guard let exe = Setup.llamaServer else { throw Failure("还没装 llama.cpp，请先运行首次准备") }
        guard let c = corrector else { throw Failure("还没下载 AI 纠错模型，请先运行首次准备") }
        if loaded != c { server.stop() }
        try await server.ensureRunning(executable: exe, arguments: [
            "-m", c.path, "--host", "127.0.0.1", "--port", String(Config.llmPort),
            "-c", "4096", "-np", "4", "-ngl", "99", // 4 路并行：一段里的几句话同时纠错
        ])
        loaded = c
        let t0 = Date()
        _ = try? await correct("今天天气很好，我们去公园散步。", c) // 预热：第一次推理最慢，别让用户等
        log(String(format: "corrector %@ warm in %.2fs", c.rawValue, Date().timeIntervalSince(t0)))
    }

    func unload() {
        server.stop()
        loaded = nil
    }

    /// 按句子逐句纠错（纠错模型是按单句训练的）。改动太大的句子保留原文。
    func polish(_ text: String, vocab: Vocabulary) async throws -> String? {
        try await prepare()
        guard let c = loaded else { return nil }
        // 每句同时发出去（服务器 4 路并行），再按原顺序拼回来
        let jobs: [(text: String, task: Task<String?, Error>?)] = Self.sentences(text).map { sentence in
            let core = sentence.trimmingCharacters(in: .whitespaces)
            if core.count < 4 { return (sentence, nil) }
            return (core, Task { try await self.correct(core, c) })
        }
        var out = ""
        for j in jobs {
            out += (try await j.task?.value ?? nil) ?? j.text
        }
        return out
    }

    static func sentences(_ text: String) -> [String] {
        var res: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if "。！？；!?;".contains(ch) { res.append(cur); cur = "" }
        }
        if !cur.isEmpty { res.append(cur) }
        return res
    }

    private func correct(_ s: String, _ c: Corrector) async throws -> String? {
        let body: [String: Any] = [
            "messages": c.messages(s),
            "temperature": 0,
            "max_tokens": s.count * 2 + 32,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        let obj = try await server.postJSON("v1/chat/completions", body, timeout: 30)
        guard let choices = obj["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              var out = msg["content"] as? String else { return nil }
        out = TextCleaner.sub(out, #"(?s)<think>.*?</think>"#, "")
        out = TextCleaner.fullwidth(out.trimmingCharacters(in: .whitespacesAndNewlines))
        // 句末标点保持和原句一致
        if let l = s.last, "。！？；".contains(l), let ol = out.last, !"。！？；".contains(ol) { out.append(l) }
        if out.isEmpty { return nil }
        let kept = Self.homophoneOnly(s, out)
        if kept != out { log("correction filtered: \(s) → \(out) ⇒ \(kept)") }
        return kept
    }

    /// 只接受“同音/近音字替换”：把原句和模型输出逐字对齐，
    /// 某个字被换掉时，新字和旧字的模糊拼音相同才采用；增字、删字、换成不同音的字一律不采用。
    /// 标点的替换照单全收。
    static func homophoneOnly(_ src: String, _ dst: String) -> String {
        let a = Array(src), b = Array(dst)
        let n = a.count, m = b.count
        var d = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                }
            }
        }
        // 回溯得到每个原字对应的新字（只记录一对一替换）
        var result = a
        var i = n, j = m
        while i > 0 && j > 0 {
            if a[i - 1] == b[j - 1], d[i][j] == d[i - 1][j - 1] {
                i -= 1; j -= 1
            } else if d[i][j] == d[i - 1][j - 1] + 1 {
                let old = a[i - 1], new = b[j - 1]
                let oldP = Pinyin.of(old), newP = Pinyin.of(new)
                let isPunct = { (c: Character) in c.isPunctuation }
                if (oldP != nil && oldP == newP) || (isPunct(old) && isPunct(new)) { result[i - 1] = new }
                i -= 1; j -= 1
            } else if d[i][j] == d[i - 1][j] + 1 {
                i -= 1
            } else {
                j -= 1
            }
        }
        return String(result)
    }
}

// 文本清理、拼音、词表、AI 纠错同音字

import Foundation

enum TextCleaner {
    private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()
    static let cjk = #"\x{3400}-\x{9fff}\x{f900}-\x{faff}"#

    /// 正则编译一次就缓存起来（每段话要跑几十次）
    static func regex(_ pattern: String) -> NSRegularExpression {
        lock.lock(); defer { lock.unlock() }
        if let r = cache[pattern] { return r }
        let r = try! NSRegularExpression(pattern: pattern)
        cache[pattern] = r
        return r
    }

    static func sub(_ t: String, _ pattern: String, _ template: String) -> String {
        regex(pattern).stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: template)
    }

    static func matches(_ t: String, _ pattern: String) -> Bool {
        regex(pattern).firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    /// 整段文字里所有匹配的位置
    static func allMatches(_ pattern: String, in t: String) -> [NSTextCheckingResult] {
        regex(pattern).matches(in: t, range: NSRange(t.startIndex..., in: t))
    }

    /// 同一段话重复三遍以上（模型卡住了）
    private static let loop = #"(.{2,20}?)\1{2,}"#
    static func hasLoop(_ t: String) -> Bool { matches(t, loop) }

    /// 模型在静音时会编出来的话（“谢谢观看”“字幕由…提供”之类）
    private static let junk = [
        #"^(谢谢|謝謝)(大家|各位)?(的)?(观看|觀看|收看|收听|收聽)"#, #"^(请|請)?(不吝)?(点赞|點贊|订阅|訂閱)"#, #"字幕(由|製作|制作|提供|by)"#,
        #"^(明镜|明鏡)与点点"#, #"^(?i:thank you|thanks for watching|you)[.!]?$"#, #"^[\s\p{P}\p{S}]*$"#,
    ].map { "(?:\($0))" }.joined(separator: "|")

    static func clean(_ raw: String) -> String {
        var t = sub(raw, #"<\|[^|]*\|>|\[(BLANK_AUDIO|MUSIC|Music|音乐|音樂)[^\]]*\]|[（(](音乐|音樂|笑声|掌声|(?i:music|laughs?))[)）]"#, "")
        t = sub(t, #"\s*\n\s*"#, " ").trimmingCharacters(in: .whitespacesAndNewlines)
        t = sub(t, loop, "$1")
        return matches(t, junk) ? "" : sub(sub(fullwidth(t), "[，、。](?=[：；！？])", ""), "[，、](?=。)", "") // “这样的。：” → “这样的：”
    }

    /// 中文用全角标点，去掉汉字之间多余的空格
    static func fullwidth(_ s: String) -> String {
        var t = s
        for (h, f) in [(",", "，"), (".", "。"), ("!", "！"), ("?", "？"), (":", "："), (";", "；")] {
            let e = NSRegularExpression.escapedPattern(for: h)
            t = sub(t, "([\(cjk)])\\s*\(e)", "$1\(f)")
            if h != "." { t = sub(t, "\(e)\\s*(?=[\(cjk)])", f) }
        }
        return sub(t, "([\(cjk)，。！？：；、])\\s+(?=[\(cjk)])", "$1")
    }

    /// 两段文字接起来；英文单词之间补一个空格
    static func join(_ a: String, _ b: String) -> String {
        guard let l = a.last, let f = b.first else { return a + b }
        let latinEnd = l.isASCII && (l.isLetter || l.isNumber || ".,!?;:".contains(l))
        return a + (latinEnd && f.isASCII && (f.isLetter || f.isNumber) ? " " : "") + b
    }

    /// 去掉断句用的标点（保留引号、冒号；英文的点只去句末的，3.5 这种不动），好让标点模型按整段上下文重新断句
    static func stripPunctuation(_ s: String) -> String {
        sub(sub(s, "[，。！？、；…]+", ""), #"[,.!?;]+(?=\s|$|[^\x00-\x7F])"#, "")
    }

    /// 以中文为主（汉字比英文单词多）。英文为主的不重新加标点：标点模型会把英文标点换成全角，还会漏
    static func hasChinese(_ s: String) -> Bool { s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }

    static func mostlyChinese(_ s: String) -> Bool {
        s.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count > allMatches("[A-Za-z]+", in: s).count
    }

    /// 标点模型给英文加的也是中文标点（“hello，how are you。”），整段都是英文时换回英文标点、句首和 I 大写
    static func englishPunctuation(_ s: String) -> String {
        guard !s.isEmpty, !hasChinese(s) else { return s }
        var t = s
        for (full, half) in [("，", ","), ("。", "."), ("？", "?"), ("！", "!"), ("；", ";"), ("：", ":"), ("、", ",")] {
            t = t.replacingOccurrences(of: full, with: half + " ")
        }
        t = sub(sub(t, " {2,}", " "), " +([,.?!;:])", "$1").trimmingCharacters(in: .whitespaces)
        t = sub(t, #"\bi\b"#, "I")
        for m in allMatches(#"(?:^|[.?!]\s+)([a-z])"#, in: t).reversed() { // 句首字母大写
            if let r = Range(m.range(at: 1), in: t) { t.replaceSubrange(r, with: t[r].uppercased()) }
        }
        return t
    }

    /// 切成句子：中文句末标点（连同后面的引号）处切；英文句点后面跟空格才切，免得切开 3.5 这种数字
    static func sentences(_ text: String) -> [String] {
        var out: [String] = [], cur = "", ended = false
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            if ended, !"”」’\"'".contains(ch) {
                if !cur.trimmingCharacters(in: .whitespaces).isEmpty { out.append(cur) }
                cur = ""
                ended = false
            }
            if ch.isWhitespace && cur.isEmpty { continue }
            cur.append(ch)
            if "。！？!?；…".contains(ch) || (ch == "." && (i + 1 == chars.count || chars[i + 1].isWhitespace)) { ended = true }
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { out.append(cur) }
        return out
    }

    /// 没有模型分段时：按字数分，每段凑够约 150 字、在句末断开
    static func paragraphs(byLength sentences: [String], target: Int = 150) -> [String] {
        var out: [String] = [], cur = ""
        for s in sentences {
            cur = join(cur, s)
            if cur.count >= target { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { if cur.count < target / 3, !out.isEmpty { out[out.count - 1] = join(out[out.count - 1], cur) } else { out.append(cur) } }
        return out
    }

    /// 模型分好的段整理一下：太短的并到前一段，太长的按字数再切开
    static func tidy(_ groups: [[String]], min: Int = 50, max: Int = 320) -> [String] {
        var merged: [[String]] = []
        for p in groups where !p.isEmpty {
            if let last = merged.last, last.joined().count < min || p.joined().count < min / 2 { merged[merged.count - 1] += p }
            else { merged.append(p) }
        }
        if merged.count > 1, merged[merged.count - 1].joined().count < min { merged[merged.count - 2] += merged.removeLast() }
        return merged.flatMap { $0.joined().count > max ? paragraphs(byLength: $0, target: max / 2) : [$0.reduce("", join)] }
    }

    /// 中文数字写成阿拉伯数字：二十五 → 25，六百 → 600，百分之五十 → 50%，三分钟 → 3分钟。
    /// 只换有十、百、千、万的多位数，和后面跟着时长单位的单个数字；“一下”“一些”“万一”“千万”“三三两两”这种不动。
    static func arabicNumerals(_ s: String) -> String {
        let run = "[零〇一二两三四五六七八九十百千万亿]+"
        var t = s
        for m in allMatches("百分之(\(run))", in: t).reversed() {
            guard let r = Range(m.range, in: t), let n = chineseNumber(String(t[Range(m.range(at: 1), in: t)!])) else { continue }
            t.replaceSubrange(r, with: "\(n)%")
        }
        for m in allMatches(run, in: t).reversed() {
            guard let r = Range(m.range, in: t), let n = chineseNumber(String(t[r])) else { continue }
            let word = t[r], after = t[r.upperBound...]
            let multi = word.count >= 2 && word.contains { "十百千万亿".contains($0) }
            let timed = word.count == 1 && n >= 2 && ["分钟", "秒", "小时", "个小时", "个月", "岁", "倍"].contains { after.hasPrefix($0) }
            if multi || timed { t.replaceSubrange(r, with: String(n)) }
        }
        return t
    }

    /// 读一个规范写法的中文数字，读不懂（或者可能是别的意思）就返回 nil。
    /// “二百五”“一万五”这种省掉末位单位的不认（可能是骂人的话，也可能是 205 / 250）。
    static func chineseNumber(_ s: String) -> Int? {
        let digit: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let small: [Character: Int] = ["十": 10, "百": 100, "千": 1000], big: [Character: Int] = ["万": 10_000, "亿": 100_000_000]
        var total = 0, section = 0, pending: Int?, lastSmall = 10_000, lastBig = Int.max, afterZero = false
        for c in s {
            if let v = digit[c] {
                if pending != nil { return nil } // 两个数字挨着：三三、四五
                if v == 0 { if afterZero || (section == 0 && total == 0) { return nil }; afterZero = true; continue }
                pending = v
            } else if let u = small[c] {
                guard u < lastSmall else { return nil } // 单位要从大到小
                let n = pending ?? (u == 10 && section == 0 ? 1 : 0) // “十五”开头的十 = 一十
                if n == 0 { return nil } // “百分”“千万”开头没有数字
                section += n * u
                (pending, lastSmall, afterZero) = (nil, u, false)
            } else if let u = big[c] {
                guard u < lastBig else { return nil }
                section += pending ?? 0
                if section == 0 { return nil } // “万一”
                total += section * u
                (section, pending, lastSmall, lastBig, afterZero) = (0, nil, 10_000, u, false)
            } else { return nil }
        }
        if afterZero, pending == nil { return nil } // 末尾是零
        if let n = pending {
            if lastSmall > 10, lastSmall < 10_000, !afterZero { return nil } // 二百五、三千八
            if lastSmall == 10_000, lastBig != Int.max, !afterZero { return nil } // 一万五
            section += n
        }
        let value = total + section
        return value > 0 ? value : nil
    }

    /// 去口头禅（规则，不用模型）
    static func removeFillers(_ s: String) -> String {
        [("[嗯呃额]+[，,、。]?", ""), ("(^|[，。！？；])啊[，,、]", "$1"), ("那个([，,、]?那个)+[，,、]?", ""),
         ("(^|[，。！？；])那个[，,、]", "$1"), ("就是([，,、]?就是)+", "就是"), ("([，、])[，、]+", "$1"),
         ("^[，、。]+", ""), ("[，、]+([。！？])", "$1")].reduce(s) { sub($0, $1.0, $1.1) }
    }
}

/// 编辑距离表：d[i][j] = a 的前 i 个字变成 b 的前 j 个字最少要改几下
func editTable<T: Equatable>(_ a: [T], _ b: [T]) -> [[Int]] {
    var d = (0...a.count).map { i in (0...b.count).map { j in i == 0 ? j : (j == 0 ? i : 0) } }
    for i in a.indices { for j in b.indices { d[i + 1][j + 1] = min(d[i][j + 1] + 1, d[i + 1][j] + 1, d[i][j] + (a[i] == b[j] ? 0 : 1)) } }
    return d
}

/// 按下标把数组切成几段：bounds = [0, 3, 5] → items[0..<3]、items[3..<5]
func slices<T>(_ items: [T], _ bounds: [Int]) -> [[T]] {
    zip(bounds, bounds.dropFirst()).map { Array(items[$0..<$1]) }
}

/// 一个汉字的模糊拼音（无声调，z/zh、c/ch、s/sh、in/ing、en/eng 视为相同）；不是汉字返回 nil
enum Pinyin {
    private static var cache: [Character: String] = [:]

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

/// ~/Library/Application Support/LocalDictation/词表.txt：每行一个词（人名、术语），或者“错的 => 对的”
struct Vocabulary {
    var terms: [String] = []
    var replacements: [(String, String)] = []

    /// 自带的常用英文词：说中文时常夹的 AI、软件名和术语。
    /// 用途：① 交给 Qwen3-ASR 当热词，让它往这些写法上认；② 统一大小写（FireRed 会输出 GEMINI、SKILL）。
    /// 只做“字母完全一样、大小写不同”的替换，不做模糊纠正，免得把 still 改成 skill。
    static let builtIn = """
    Claude ChatGPT GPT OpenAI Anthropic Gemini DeepSeek Kimi Qwen Llama Cursor Copilot Codex Midjourney
    GitHub Gitee Homebrew Python JavaScript TypeScript Swift SwiftUI Xcode HTML CSS JSON SQL API SDK MCP
    prompt token skill agent session context workflow bug debug commit push PR Markdown
    Notion Obsidian Figma Excel PPT Word Mac macOS iPhone iPad Windows Linux YouTube Twitter
    """.split(whereSeparator: \.isWhitespace).map(String.init)

    /// 给 Qwen3-ASR 的热词：自带的常用词 + 词表里的词，逗号分隔
    static func hotwords() -> String {
        var seen = Set<String>()
        return (builtIn + load().terms).filter { !$0.contains(",") && seen.insert($0.lowercased()).inserted }.joined(separator: ",")
    }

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

    /// 词表文件里生效的行（去掉说明和空行）；还没有文件就先建一个带说明的
    static func entries() -> [String] {
        if !FileManager.default.fileExists(atPath: Config.vocabURL.path) {
            try? FileManager.default.createDirectory(at: Config.supportDir, withIntermediateDirectories: true)
            try? template.write(to: Config.vocabURL, atomically: true, encoding: .utf8)
        }
        return ((try? String(contentsOf: Config.vocabURL, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// “错的 => 对的”拆成两半；不是这种格式返回 nil
    static func split(_ line: String) -> (from: String, to: String)? {
        guard let r = line.range(of: "=>") else { return nil }
        return (line[..<r.lowerBound].trimmingCharacters(in: .whitespaces), line[r.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    static func load() -> Vocabulary {
        var v = Vocabulary()
        for line in entries() {
            guard let (from, to) = split(line) else { v.terms.append(line); continue }
            if !from.isEmpty { v.replacements.append((from, to)) }
            if !to.isEmpty { v.terms.append(to) }
        }
        return v
    }

    /// 往词表末尾加一行（已有就不重复加），返回整理后的这一行；“=>”两边没写全返回 nil
    @discardableResult
    static func add(_ input: String) -> String? {
        var line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for arrow in ["→", "->", "＝>", "=》", "＝》"] { line = line.replacingOccurrences(of: arrow, with: "=>") }
        if let (from, to) = split(line) {
            guard !from.isEmpty, !to.isEmpty else { return nil }
            line = "\(from) => \(to)"
        }
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        if entries().contains(line) { return line }
        var text = (try? String(contentsOf: Config.vocabURL, encoding: .utf8)) ?? ""
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        try? (text + line + "\n").write(to: Config.vocabURL, atomically: true, encoding: .utf8)
        return line
    }

    /// 删掉一行（说明文字保留）
    static func remove(_ entry: String) {
        guard var lines = (try? String(contentsOf: Config.vocabURL, encoding: .utf8))?.components(separatedBy: "\n"),
              let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == entry }) else { return }
        lines.remove(at: i)
        try? lines.joined(separator: "\n").write(to: Config.vocabURL, atomically: true, encoding: .utf8)
    }

    /// 先做“错的 => 对的”替换，再把读音相同的中文词、拼写接近的英文词换成词表里的写法，最后数字写成阿拉伯数字
    func apply(_ s: String) -> String {
        TextCleaner.arabicNumerals(caseFix(latinFix(pinyinFix(replacements.reduce(s) { $0.replacingOccurrences(of: $1.0, with: $1.1) }))))
    }

    /// 重新加标点时偶尔把词表里的中文词从中间断开（“太低，音炮了”），接回去
    func rejoinTerms(_ s: String) -> String {
        terms.filter { $0.count >= 2 && $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }.reduce(s) { text, term in
            let pattern = term.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[，、。；]?")
            return TextCleaner.sub(text, pattern, NSRegularExpression.escapedTemplate(for: term))
        }
    }

    /// 文字里每个匹配到的英文词交给 replacement 决定换成什么（nil = 不换）
    private func replacingWords(_ text: String, _ pattern: String, _ replacement: (String) -> String?) -> String {
        var out = text
        for m in TextCleaner.allMatches(pattern, in: text).reversed() { // 从后往前换，前面的位置不会变
            guard let r = Range(m.range, in: out), let new = replacement(String(out[r])) else { continue }
            out.replaceSubrange(r, with: new)
        }
        return out
    }

    /// 自带常用词只统一大小写：GEMINI、gemini → Gemini。
    /// 说的主要是英文时，本身就是普通英文单词的（skill、push、Word、Swift…）只改全大写的 SKILL、WORD，
    /// 不然 “one word” 会变成 “one Word”，句首的 “Push” 会变成 “push”
    func caseFix(_ text: String) -> String {
        let english = !TextCleaner.hasChinese(text)
        return replacingWords(text, "[A-Za-z][A-Za-z0-9]*") { w in
            guard let t = Self.builtInByLower[w.lowercased()] else { return nil }
            let ordinary = english && (t == t.lowercased() || Self.ordinaryWords.contains(t))
            return !ordinary || (w.count > 1 && w == w.uppercased()) ? t : nil
        }
    }
    private static let ordinaryWords: Set = ["Word", "Notion", "Swift", "Cursor", "Excel", "Llama"]
    private static let builtInByLower = Dictionary(builtIn.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })

    /// 例：词表里有 Obsidian，识别成 obsceian / obsidion 都换回来。4–7 个字母最多错 1 个，8 个以上最多错 2 个。
    func latinFix(_ text: String) -> String {
        let latin = terms.filter { t in t.count >= 3 && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " -.".contains($0)) } }
        guard !latin.isEmpty else { return text }
        return replacingWords(text, "[A-Za-z][A-Za-z0-9.\\-]*") { word in
            let w = Array(word.lowercased())
            var best: (term: String, dist: Int)?
            for t in latin {
                let tl = Array(t.lowercased())
                if tl == w { best = (t, 0); break }
                guard w.count >= 4, abs(tl.count - w.count) <= 2 else { continue }
                let d = editTable(w, tl)[w.count][tl.count]
                if d <= (tl.count >= 8 ? 2 : 1), d < (best?.dist ?? .max) { best = (t, d) }
            }
            return best?.term
        }
    }

    /// 例：词表里有“唯心主义”，识别成“威信主义”（拼音都是 wei xin zhu yi）就换回来
    func pinyinFix(_ text: String) -> String {
        var chars = Array(text)
        var py = chars.map(Pinyin.of)
        for term in terms where term.count >= 2 {
            let t = Array(term), tp = t.map(Pinyin.of)
            guard !tp.contains(nil) else { continue }
            var i = 0
            while i + t.count <= chars.count {
                let w = i..<(i + t.count)
                if Array(chars[w]) != t, Array(py[w]) == tp { chars.replaceSubrange(w, with: t); py.replaceSubrange(w, with: tp); i += t.count }
                else { i += 1 }
            }
        }
        return String(chars)
    }
}

// MARK: - AI 纠错和分段（本机 llama.cpp + Qwen3.5 2B），纠错只采纳同音字替换

@MainActor
final class Polisher {
    let server = LocalServer(name: "llama-server", port: Config.llmPort, healthPath: "health")
    private var loaded: Corrector?
    private var preparing: Task<Void, Error>?

    var corrector: Corrector? { Corrector.installed }

    /// 启动纠错模型并预热（开口说话时就在后台做，说完时已经热好了）。同时多次调用只启动一次。
    func prepare() async throws {
        if let t = preparing { return try await t.value }
        if let c = corrector, loaded == c, await server.isUp() { return }
        let t = Task { try await load() }
        preparing = t
        defer { preparing = nil }
        try await t.value
    }

    private func load() async throws {
        guard let exe = Setup.tool("llama-server"), let c = corrector else { throw Failure("还没装好 AI 纠错，请在菜单里点“下载/卸载模型”") }
        if loaded != c { server.stop() }
        try await server.ensureRunning(executable: exe, arguments: [
            "-m", c.path, "--host", "127.0.0.1", "--port", String(Config.llmPort), "-c", "4096", "-np", "4", "-ngl", "99", // 4 路并行
        ])
        loaded = c
        let t0 = Date()
        _ = try? await correct("今天天气很好，我们去公园散步。", c) // 预热：第一次推理最慢
        log(String(format: "corrector %@ warm in %.2fs", c.rawValue, Date().timeIntervalSince(t0)))
    }

    func unload() {
        server.stop()
        loaded = nil
    }

    /// 逐句纠错（模型是按单句训练的），每句同时发出去，再按原顺序拼回来
    func polish(_ text: String) async throws -> String {
        try await prepare()
        guard let c = loaded else { return text }
        let sentences = TextCleaner.allMatches("[^。！？；!?;]*[。！？；!?;]|[^。！？；!?;]+$", in: text)
        let jobs = sentences.map { (text as NSString).substring(with: $0.range) }.map { s -> (String, Task<String?, Error>?) in
            let core = s.trimmingCharacters(in: .whitespaces)
            return core.count < 4 ? (s, nil) : (core, Task { try await self.correct(core, c) })
        }
        var out = ""
        for (orig, job) in jobs { out += (try await job?.value ?? nil) ?? orig }
        return out
    }

    private func correct(_ s: String, _ c: Corrector) async throws -> String? {
        let content = try await chat(c.messages(s), maxTokens: s.count * 2 + 32, timeout: 30)
        var out = TextCleaner.fullwidth(TextCleaner.sub(content, #"(?s)<think>.*?</think>"#, "").trimmingCharacters(in: .whitespacesAndNewlines))
        if out.isEmpty { return nil }
        if let l = s.last, "。！？；".contains(l), let ol = out.last, !"。！？；".contains(ol) { out.append(l) } // 句末标点和原句一致
        let kept = Self.homophoneOnly(s, out)
        if kept != out { log("correction filtered: \(s) → \(out) ⇒ \(kept)") }
        return kept
    }

    private func chat(_ messages: [[String: String]], maxTokens: Int, timeout: TimeInterval) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "messages": messages, "temperature": 0, "max_tokens": maxTokens, "chat_template_kwargs": ["enable_thinking": false],
        ] as [String: Any])
        let obj = try await server.post("v1/chat/completions", body, timeout: timeout)
        guard let msg = (obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any], let content = msg["content"] as? String else { return "" }
        return content
    }

    /// 能不能按意思分段（以前的“中文纠错 1.5B”只会改字，让它分段它原样照抄）
    static func canSplitParagraphs(_ c: Corrector?) -> Bool { c == .qwen2b }

    /// 把一长串句子按意思分成自然段。每 20 句一组交给模型，让它照抄原文、在该分段处空一行；
    /// 只取“在哪分”（按字数对回原文的句子边界），文字一律用原文，模型抄错了也不影响。
    func paragraphs(_ sentences: [String]) async throws -> [[String]] {
        try await prepare()
        // 分成 4 组同时发（服务开了 4 路并行），每组至少 6 句：组越小越快，但太小就看不出哪里换话题
        let size = max(6, (sentences.count + 3) / 4)
        let groups = stride(from: 0, to: sentences.count, by: size).map { Array(sentences[$0..<min($0 + size, sentences.count)]) }
        var cuts: [[Int]] = []
        for batch in stride(from: 0, to: groups.count, by: 4) { // 服务开了 4 路并行
            let jobs = groups[batch..<min(batch + 4, groups.count)].map { g in Task { try await self.cutPoints(g) } }
            for j in jobs { cuts.append((try? await j.value) ?? []) }
        }
        var out: [[String]] = []
        for (g, c) in zip(groups, cuts) { out += slices(g, [0] + c + [g.count]) }
        return out
    }

    /// 一组句子里该在哪几句前面分段（句子下标）。让模型照抄原文、在该分段处空一行，再按字数对回句子
    func cutPoints(_ group: [String]) async throws -> [Int] {
        guard group.count > 2 else { return [] }
        try await prepare()
        let text = group.joined()
        let reply = try await chat([
            ["role": "system", "content": "把用户发来的语音转写文字分成自然段：在换话题、换场景、换时间的地方空一行。每段一般 2 到 6 句。文字一个字都不要改，原样照抄，只加空行。"],
            ["role": "user", "content": text],
        ], maxTokens: text.count * 2 + 64, timeout: 180)
        let letters = { (s: String) in s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count }
        var cum = [0]
        for s in group { cum.append(cum.last! + letters(s)) }
        let chunks = reply.components(separatedBy: "\n").split { $0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.joined() }.filter { letters($0) > 0 }
        var cuts = Set<Int>(), acc = 0
        for c in chunks.dropLast() {
            acc += letters(c)
            if let k = (1..<group.count).min(by: { abs(cum[$0] - acc) < abs(cum[$1] - acc) }) { cuts.insert(k) }
        }
        return cuts.sorted()
    }

    /// 只采纳“同音字替换”和标点替换：原句和模型输出逐字对齐，换掉的字和原字模糊拼音相同才用；增字、删字、换成不同音的字都不要。
    static func homophoneOnly(_ src: String, _ dst: String) -> String {
        let a = Array(src), b = Array(dst), d = editTable(a, b)
        var result = a, i = a.count, j = b.count
        while i > 0 && j > 0 {
            if a[i - 1] == b[j - 1], d[i][j] == d[i - 1][j - 1] { i -= 1; j -= 1 }
            else if d[i][j] == d[i - 1][j - 1] + 1 {
                let (old, new) = (a[i - 1], b[j - 1])
                if Pinyin.of(old).map({ $0 == Pinyin.of(new) }) == true || (old.isPunctuation && new.isPunctuation) { result[i - 1] = new }
                i -= 1; j -= 1
            } else if d[i][j] == d[i - 1][j] + 1 { i -= 1 }
            else { j -= 1 }
        }
        return String(result)
    }
}

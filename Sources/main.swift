// 本地听写 —— 按快捷键说话，文字直接打进当前光标所在的任何 App。
//
// 麦克风 → 16 kHz 单声道 → 按停顿切段 → 本机识别（SenseVoice / FireRed / Whisper）
// → 词表替换 → 本机小模型润色（可关）→ 粘贴到当前光标处。全部离线、免费。
//
// 命令行测试：
//   LocalDictation --bench 音频.wav 引擎      整段识别一个 16 kHz WAV，打印文字、耗时、内存
//   LocalDictation --polish 文本.txt          逐行做 AI 润色，打印前后对比、耗时、内存

import AppKit

func rssMB(pid: Int32? = nil) -> Double {
    if let pid {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "rss=", "-p", String(pid)]
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) / 1024
    }
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_maxrss) / 1_048_576
}

@MainActor
func runBench(wav: String, kind: EngineKind) {
    guard let audio = Wav.read(wav) else { print("读不了 \(wav)"); exit(1) }
    let d = Dictation(engine: kind)
    d.draftsEnabled = false
    d.polishEnabled = false
    var out = ""
    let t0 = Date()
    var tLoaded = t0
    d.output = { out += $0 }
    d.onError = { print("ERROR", $0) }
    d.onChange = { if d.state == .recording, tLoaded == t0 { tLoaded = Date() } }
    d.onFinished = {
        let total = Date().timeIntervalSince(t0)
        let serverRSS = (d.engine as? WhisperEngine)?.server.pid.map { rssMB(pid: $0) } ?? 0
        print(String(format: "RESULT engine=%@ audio=%.0fs load=%.1fs asr=%.1fs appRSS=%.0fMB serverRSS=%.0fMB",
                     kind.rawValue, Double(audio.count) / 16000, tLoaded.timeIntervalSince(t0), total - tLoaded.timeIntervalSince(t0),
                     rssMB(), serverRSS))
        print("TEXT " + out)
        d.unloadAll()
        exit(0)
    }
    d.start(withMic: false)
    Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { t in
        MainActor.assumeIsolated {
            guard d.state == .recording else { return }
            t.invalidate()
            var i = 0
            while i < audio.count {
                let n = min(1600, audio.count - i)
                d.feed(Array(audio[i..<(i + n)]))
                i += n
            }
            d.stop(withMic: false)
        }
    }
}

@MainActor
func runPolishTest(file: String) {
    let lines = ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    let p = Polisher()
    let vocab = Vocabulary.load()
    Task {
        let t0 = Date()
        do { try await p.prepare() } catch { print("ERROR", error.localizedDescription); exit(1) }
        print(String(format: "LOAD %.1fs", Date().timeIntervalSince(t0)))
        for line in lines where !line.isEmpty {
            let t = Date()
            let out = (try? await p.polish(line, vocab: vocab)) ?? nil
            print(String(format: "[%.2fs] %@\n     → %@", Date().timeIntervalSince(t), line, out ?? "（保留原文）"))
        }
        print(String(format: "llamaRSS=%.0fMB", p.server.pid.map { rssMB(pid: $0) } ?? 0))
        p.unload()
        exit(0)
    }
}

/// LocalDictation --overlay-demo 音频.wav 输出前缀   按真实速度播放音量，每秒存一张浮窗截图
@MainActor
func runOverlayDemo(wav: String, out: String) {
    guard let audio = Wav.read(wav) else { exit(1) }
    NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    let overlay = Overlay()
    let seg = Segmenter()
    seg.onLevel = { overlay.level($0) }
    overlay.listen(.live)
    var i = 0, shot = 0
    Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { t in
        MainActor.assumeIsolated {
            let n = min(480, audio.count - i)
            if n <= 0 || shot >= 6 {
                t.invalidate()
                WordListWindow.shared.snapshot(to: "\(out)-words.png")
                exit(0)
            }
            seg.push(Array(audio[i..<(i + n)]))
            i += n
            if i % 8000 < 480 { overlay.snapshot(to: "\(out)\(shot).png"); shot += 1 }
        }
    }
}

let args = CommandLine.arguments
if args.count >= 2, args[1] == "--mics" {
    // LocalDictation --mics   列出能录音的设备
    let def = AudioInputs.systemDefault()
    for d in AudioInputs.all() { print(d.uid == def?.uid ? "* \(d.name)（默认）" : "  \(d.name)") }
    exit(0)
}
if args.count >= 4, args[1] == "--overlay-demo" {
    _ = NSApplication.shared
    MainActor.assumeIsolated { runOverlayDemo(wav: args[2], out: args[3]) }
    RunLoop.main.run()
}
if args.count >= 3, args[1] == "--fix" {
    // LocalDictation --fix "识别结果" 词1 词2 …   测试词表的拼音替换
    var v = Vocabulary()
    v.terms = Array(args.dropFirst(3))
    print(v.apply(TextCleaner.removeFillers(args[2])))
    exit(0)
}
if args.count >= 4, args[1] == "--bench", let kind = EngineKind(rawValue: args[3]) {
    MainActor.assumeIsolated { runBench(wav: args[2], kind: kind) }
    RunLoop.main.run()
} else if args.count >= 3, args[1] == "--polish" {
    MainActor.assumeIsolated { runPolishTest(file: args[2]) }
    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

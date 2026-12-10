// 本地听写 —— 按快捷键说话，文字直接打进当前光标所在的任何 App。
// 麦克风 → 16 kHz → 按停顿切段 → 本机识别（SenseVoice / FireRed / Whisper）→ 去口头禅、词表替换
// → 本机小模型改同音错字 → 粘贴到光标处。全部离线、免费。
//
// 命令行测试：
//   LocalDictation --bench 音频.wav 引擎 [--polish]   把 16 kHz WAV 当成说话走一遍完整流程，打印文字、耗时、内存
//   LocalDictation --fix "识别结果" 词1 词2 …          测试去口头禅和词表替换
//   LocalDictation --transcribe 文件 引擎 [纠错模型]     和“转写音频文件”窗口一样转一个文件，打印分好段的文字
//   LocalDictation --download 编号…                   和“下载/卸载模型”窗口一样下载（比如 senseVoice、punct），打印进度

import AppKit

let args = CommandLine.arguments
if args.count >= 3, args[1] == "--punct" { // 测试：去掉标点后用标点模型重新加
    let sem = DispatchSemaphore(value: 0)
    Task.detached { print(await Punctuator.shared.add(TextCleaner.stripPunctuation(args[2]))); sem.signal() }
    sem.wait()
    exit(0)
}
if args.count >= 3, args[1] == "--download" {
    MainActor.assumeIsolated {
        let d = ModelDownloader.shared
        let items = (ModelItem.engines + ModelItem.correctors + [.punct]).filter { args.dropFirst(2).contains($0.id) }
        var last = ""
        d.onProgress = { if d.status != last { last = d.status; print(d.status) } }
        d.onInstalled = { print("INSTALLED", $0.id, $0.diskBytes) }
        d.onChange.append {
            if d.current == nil, d.queue.isEmpty, !d.probing, d.base != nil || d.offline {
                print("DONE errors=\(d.errors)", String(format: "%.1f MB/s", d.bytesPerSecond / 1e6), d.base ?? "-")
                exit(d.errors.isEmpty ? 0 : 1)
            }
        }
        d.enqueue(items)
    }
    RunLoop.main.run()
}
if args.count >= 4, args[1] == "--polish-text", let c = Corrector(rawValue: args[3]) { // 测试：用某个纠错模型改一整段文字
    Prefs.corrector = c
    MainActor.assumeIsolated {
        let p = Polisher()
        Task {
            let text = (try? String(contentsOfFile: args[2], encoding: .utf8)) ?? ""
            let t0 = Date()
            do { try await p.prepare() } catch { print("ERROR", error.localizedDescription); exit(1) }
            let t1 = Date()
            let out = (try? await p.polish(text)) ?? text
            print(String(format: "RESULT corrector=%@ load=%.1fs polish=%.1fs chars=%d", c.rawValue, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1), text.count))
            print("TEXT " + out)
            p.unload()
            exit(0)
        }
    }
    RunLoop.main.run()
}
if args.count >= 3, args[1] == "--fix" {
    print(Vocabulary(terms: Array(args.dropFirst(3))).apply(TextCleaner.removeFillers(args[2])))
    exit(0)
}
if args.count >= 4, args[1] == "--bench", let kind = EngineKind(rawValue: args[3]), let audio = Wav.read(args[2]) {
    MainActor.assumeIsolated {
        let d = Dictation(engine: kind)
        d.polishEnabled = args.contains("--polish")
        d.recordWithoutMic = args.contains("--record")
        let t0 = Date()
        var loaded: Date?, stopAt: Date?
        d.onError = { print("ERROR", $0); exit(1) }
        d.onChange = { // 模型加载好就把整段音频按 0.1 秒一块喂进去，然后停止
            guard d.state == .recording, loaded == nil else { return }
            loaded = Date()
            if args.contains("--realtime") { // 按真实说话的速度喂，看说完以后还要等多久
                for (k, i) in stride(from: 0, to: audio.count, by: 1600).enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) * 0.1) {
                        d.feed(Array(audio[i..<min(i + 1600, audio.count)]))
                        if i + 1600 >= audio.count { stopAt = Date(); d.stop(withMic: false) }
                    }
                }
                return
            }
            for i in stride(from: 0, to: audio.count, by: 1600) { d.feed(Array(audio[i..<min(i + 1600, audio.count)])) }
            d.stop(withMic: false)
        }
        d.onFinished = {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            print(String(format: "RESULT engine=%@ audio=%.0fs load=%.1fs asr=%.1fs appRSS=%.0fMB", kind.rawValue, Double(audio.count) / 16000,
                         loaded?.timeIntervalSince(t0) ?? 0, -(loaded ?? t0).timeIntervalSinceNow, Double(u.ru_maxrss) / 1_048_576))
            if let stopAt { print(String(format: "WAIT after stop %.2fs", Date().timeIntervalSince(stopAt))) }
            print("TEXT " + d.text)
            d.unloadAll()
            exit(0)
        }
        d.start(withMic: false)
    }
    RunLoop.main.run()
}
if args.count >= 4, args[1] == "--transcribe", let kind = EngineKind(rawValue: args[3]) {
    MainActor.assumeIsolated {
        let corrector = args.count > 4 ? Corrector(rawValue: args[4]) : nil
        if let corrector { Prefs.corrector = corrector }
        let d = Dictation(engine: kind)
        let t = FileTranscriber(dictation: d)
        var last = ""
        t.onProgress = { _, msg, _ in if msg != last { last = msg; FileHandle.standardError.write(Data("\(msg)\n".utf8)) } }
        let t0 = Date()
        Task {
            do {
                let text = try await t.run(URL(fileURLWithPath: args[2]), kind, corrector)
                print(text)
                print(String(format: "RESULT %.1fs, %d paragraphs", Date().timeIntervalSince(t0), text.components(separatedBy: "\n\n").count))
            } catch { print("ERROR", error.localizedDescription) }
            d.unloadAll()
            exit(0)
        }
    }
    RunLoop.main.run()
}
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

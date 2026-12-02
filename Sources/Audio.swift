// 麦克风、断句、WAV

import AVFoundation

/// 基于能量的断句：自适应底噪，连续 90 ms 有声开始一句，静音超过阈值结束；
/// 句子越长越容易在短停顿处断开，超过上限强制断开。
final class Segmenter {
    static let frameSize = 480 // 30 ms @ 16 kHz
    private var noise: Float = 0.003
    private var pending: [Float] = []
    private var preroll: [[Float]] = []
    private var frames: [[Float]]?
    private var voicedRun = 0
    private var silentMs = 0
    private var speechMs = 0
    private(set) var segId = 0
    /// 上一句结束后已经安静了多久（正在说话时为 0）
    private(set) var idleMs = 0
    var onSegment: ([Float]) -> Void = { _ in }
    /// 每 30 ms 报一次音量：0 = 和底噪一样安静，1 = 很大声
    var onLevel: (Float) -> Void = { _ in }

    var inSpeech: Bool { frames != nil }
    var currentMs: Double { Double((frames?.count ?? 0) * 30) }
    func current() -> [Float] { frames?.flatMap { $0 } ?? [] }

    func push(_ samples: [Float]) {
        pending.append(contentsOf: samples)
        var i = 0
        while i + Self.frameSize <= pending.count {
            frame(Array(pending[i..<(i + Self.frameSize)]))
            i += Self.frameSize
        }
        pending.removeFirst(i)
    }

    private func frame(_ f: [Float]) {
        var sum: Float = 0
        for x in f { sum += x * x }
        let level = (sum / Float(f.count)).squareRoot()
        let voiced = level > max(0.006, noise * Config.sensitivity)
        if !voiced || frames == nil {
            let a: Float = level < noise ? 0.2 : 0.02
            noise = min(0.05, max(0.0005, noise * (1 - a) + level * a))
        }
        // 比底噪高多少分贝：3 dB 以内当作没声音，高 33 dB 算满格
        let db = 20 * log10(max(level, 1e-6) / max(noise, 1e-6))
        onLevel(min(1, max(0, (db - 3) / 30)))

        guard frames != nil else {
            idleMs += 30
            preroll.append(f)
            if preroll.count > 10 { preroll.removeFirst() }
            voicedRun = voiced ? voicedRun + 1 : 0
            if voicedRun >= 3 {
                frames = preroll
                preroll = []
                silentMs = 0
                speechMs = 90
                idleMs = 0
                segId += 1
            }
            return
        }

        frames!.append(f)
        if voiced { silentMs = 0; speechMs += 30 } else { silentMs += 30 }
        let need = currentMs > Config.maxSegmentMs * 0.5 ? min(250, Config.silenceMs) : Config.silenceMs
        if silentMs >= need { end(continuing: false) }
        else if currentMs >= Config.maxSegmentMs { end(continuing: true) }
    }

    private func end(continuing: Bool) {
        guard var kept = frames else { return }
        let trailing = max(0, silentMs / 30 - 7) // 句尾只留 ~200 ms 静音
        if trailing > 0 { kept.removeLast(min(trailing, kept.count)) }
        let speech = speechMs
        idleMs = silentMs
        frames = continuing ? [] : nil
        if continuing { segId += 1 }
        voicedRun = 0
        silentMs = 0
        speechMs = 0
        if speech >= 250 { onSegment(kept.flatMap { $0 }) }
    }

    /// 停止时把没说完的那句交出去。
    func flush() {
        if frames != nil, !pending.isEmpty {
            var pad = pending
            pad.append(contentsOf: [Float](repeating: 0, count: Self.frameSize - pending.count))
            frames!.append(pad)
        }
        pending = []
        if let f = frames, !f.isEmpty { end(continuing: false) }
        frames = nil
    }
}

final class Microphone {
    private let engine = AVAudioEngine()

    /// onSamples 在主线程上回调，给出 16 kHz 单声道 Float32。
    func start(onSamples: @escaping ([Float]) -> Void) throws {
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw Failure("找不到可用的麦克风")
        }
        let ratio = 16000 / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { buf, _ in
            let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 64)
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buf
            }
            guard err == nil, let ch = out.floatChannelData else { return }
            let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
            DispatchQueue.main.async { onSamples(samples) }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

enum Wav {
    static func encode(_ samples: [Float], rate: UInt32 = 16000) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (i, s) in samples.enumerated() {
            let c = max(-1, min(1, s))
            pcm[i] = Int16(c < 0 ? c * 32768 : c * 32767)
        }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    /// 读 16 kHz 单声道 16-bit WAV（测试用）。
    static func read(_ path: String) -> [Float]? {
        guard let d = FileManager.default.contents(atPath: path), d.count > 12 else { return nil }
        var i = 12
        while i + 8 <= d.count {
            let id = String(data: d[i..<(i + 4)], encoding: .ascii) ?? ""
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" {
                let body = Data(d[(i + 8)..<min(d.count, i + 8 + size)])
                return body.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32768 } }
            }
            i += 8 + size
        }
        return nil
    }
}

// 麦克风、断句、WAV

import AVFoundation
import CoreAudio
import AudioToolbox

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

// MARK: - 麦克风列表（CoreAudio）

struct AudioInput: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum AudioInputs {
    /// 所有能录音的设备
    static func all() -> [AudioInput] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioInput(id: id, uid: uid, name: name)
        }
    }

    /// 系统设置里的默认输入设备
    static func systemDefault() -> AudioInput? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        return all().first { $0.id == id }
    }

    /// 这次听写要用的设备：用户在菜单里选过、而且现在还插着就用它，否则跟随系统默认
    static func chosen() -> AudioInput? {
        if let uid = Prefs.micUID, let d = all().first(where: { $0.uid == uid }) { return d }
        return systemDefault()
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }
}

final class Microphone {
    private var engine = AVAudioEngine()

    /// onSamples 在主线程上回调，给出 16 kHz 单声道 Float32。
    func start(onSamples: @escaping ([Float]) -> Void) throws {
        engine = AVAudioEngine() // 每次重新建，换了麦克风也不会沿用旧设备的格式
        let input = engine.inputNode
        if let device = AudioInputs.chosen(), let unit = input.audioUnit {
            var id = device.id
            let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            log("mic: \(device.name)\(st == noErr ? "" : " (switch failed \(st))")")
        }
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

// 断句、麦克风、WAV

import AVFoundation

/// 基于能量的断句：自适应底噪，连续 90 ms 有声开始一句，静音超过阈值结束；
/// 句子说得越久越容易在短停顿处断开，超过上限强制断开。
final class Segmenter {
    private var noise: Float = 0.003
    private var pending: [Float] = []
    private var preroll: [[Float]] = []
    private var frames: [[Float]]?
    private var voicedRun = 0, silentMs = 0, speechMs = 0
    private(set) var idleMs = 0 // 上一句结束后已经安静了多久
    var onSegment: ([Float]) -> Void = { _ in }
    var onLevel: (Float) -> Void = { _ in } // 每 30 ms 一次：0 = 和底噪一样安静，1 = 很大声
    var inSpeech: Bool { frames != nil }

    func push(_ samples: [Float]) {
        pending += samples
        var i = 0
        while i + 480 <= pending.count { frame(pending[i..<(i + 480)]); i += 480 } // 30 ms 一帧
        pending.removeFirst(i)
    }

    private func frame(_ f: ArraySlice<Float>) {
        let level = (f.reduce(0) { $0 + $1 * $1 } / Float(f.count)).squareRoot()
        let voiced = level > max(Config.minSpeechLevel, noise * Config.sensitivity)
        if !voiced || frames == nil {
            let a: Float = level < noise ? 0.2 : 0.02
            noise = min(0.05, max(0.0005, noise * (1 - a) + level * a))
        }
        let db = 20 * log10(max(level, 1e-6) / max(noise, 1e-6)) // 比底噪高 3 dB 以内算没声音，高 33 dB 算满格
        onLevel(min(1, max(0, (db - 3) / 30)))

        guard frames != nil else {
            idleMs += 30
            preroll.append(Array(f))
            if preroll.count > 10 { preroll.removeFirst() }
            voicedRun = voiced ? voicedRun + 1 : 0
            if voicedRun >= 3 { frames = preroll; preroll = []; silentMs = 0; speechMs = 90; idleMs = 0 }
            return
        }
        frames!.append(Array(f))
        if voiced { silentMs = 0; speechMs += 30 } else { silentMs += 30 }
        let ms = Double(frames!.count * 30)
        if silentMs >= (ms > Config.maxSegmentMs / 2 ? 250 : Prefs.silenceMs) { end(continuing: false) }
        else if ms >= Config.maxSegmentMs { end(continuing: true) }
    }

    /// 有声音不到 minSpeechMs 的一段当成咔哒声、呼吸声丢掉
    private func end(continuing: Bool, minSpeechMs: Int = 250) {
        guard var kept = frames else { return }
        kept.removeLast(min(max(0, silentMs / 30 - 7), kept.count)) // 句尾只留 ~200 ms 静音
        let speech = speechMs
        idleMs = silentMs
        frames = continuing ? [] : nil
        voicedRun = 0; silentMs = 0; speechMs = 0
        if speech >= minSpeechMs { onSegment(kept.flatMap { $0 }) }
    }

    /// 停止时把没说完的那句交出去。说完马上按停止的最后几个字（“怎么做”）往往很短，门槛放低一点
    func flush() {
        if frames != nil, !pending.isEmpty { frames!.append(pending + [Float](repeating: 0, count: 480 - pending.count)) }
        pending = []
        if frames?.isEmpty == false { end(continuing: false, minSpeechMs: 150) }
        frames = nil
    }
}

// MARK: - 麦克风列表

struct AudioInput { let uid: String, name: String }

/// 能录音的设备。缓存着，在后台刷新（启动、插拔设备、每次听写、每次打开菜单）——
/// 声卡驱动偶尔会卡，查设备不能卡住菜单。
enum AudioInputs {
    private(set) static var all: [AudioInput] = []
    private(set) static var systemDefault: AudioInput?
    /// 菜单里固定的设备（还插着才算）
    static var pinned: AudioInput? { Prefs.micUID.flatMap { uid in all.first { $0.uid == uid } } }

    static func watch() {
        refresh()
        for n in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: nil) { _ in refresh() }
        }
    }

    static func refresh() {
        DispatchQueue.global().async {
            let list = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
                .devices.map { AudioInput(uid: $0.uniqueID, name: $0.localizedName) }
            let def = AVCaptureDevice.default(for: .audio)?.uniqueID
            DispatchQueue.main.async { (all, systemDefault) = (list, list.first { $0.uid == def }) }
        }
    }
}

// MARK: - 麦克风

/// 让系统直接转成识别要的格式：16 kHz 单声道 Float32（麦克风和音频文件共用）
let speechAudioSettings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                                          AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]

/// 只让第一次 resume 生效（麦克风打开成功、出错、超时三者谁先到算谁）
private final class Once: @unchecked Sendable {
    private var cont: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<Void, Error>) { cont = c }
    @discardableResult func resume(_ error: Error?) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        if let error { c?.resume(throwing: error) } else { c?.resume() }
        return c != nil
    }
}

/// 用 AVCaptureSession 录音：能直接打开指定的设备，系统替我们转成 16 kHz 单声道 Float32。
/// 开、关都在自己的线程上做，打开还有超时：驱动卡住时卡的只是这条线程，菜单和“退出”照样能点。
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable { // session 只在 queue 上碰
    private let queue = DispatchQueue(label: "mic")
    private var session: AVCaptureSession?
    private var onSamples: ([Float]) -> Void = { _ in }

    /// uid = nil 时用系统默认输入
    func start(uid: String?, onSamples: @escaping ([Float]) -> Void) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = Once(cont)
            queue.async { [self] in
                do {
                    try open(uid, onSamples)
                    if !once.resume(nil) { close() } // 已经超时报错了，别让麦克风一直开着
                } catch { once.resume(error) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { once.resume(Failure("麦克风没有响应。换一个麦克风，或者把它拔掉重插再试。")) }
        }
    }

    func stop() { queue.async { [self] in close() } }

    private func open(_ uid: String?, _ onSamples: @escaping ([Float]) -> Void) throws {
        guard let device = uid.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device) else { throw Failure("找不到可用的麦克风") }
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = speechAudioSettings
        output.setSampleBufferDelegate(self, queue: queue)
        let s = AVCaptureSession()
        guard s.canAddInput(input), s.canAddOutput(output) else { throw Failure("打不开麦克风 \(device.localizedName)") }
        s.addInput(input)
        s.addOutput(output)
        self.onSamples = onSamples
        s.startRunning()
        session = s
        log("mic: \(device.localizedName)")
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
        var samples = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        samples.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        let deliver = onSamples
        DispatchQueue.main.async { deliver(samples) }
    }

    private func close() {
        session?.stopRunning()
        session = nil
    }
}

enum Wav {
    /// 16 kHz 单声道 16-bit（发给 whisper-server）
    static func encode(_ samples: [Float]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(Data("RIFF".utf8)); u32(36 + bytes); d.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(bytes)
        samples.map { Int16(max(-1, min(1, $0)) * 32767) }.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    /// 读 16 kHz 单声道音频文件（命令行测试用）
    static func read(_ path: String) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false),
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)), (try? f.read(into: b)) != nil
        else { return nil }
        return Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
    }
}

import Foundation
import AVFoundation

// MARK: - 16 kHz PCM16 mono capture + playback

/// Captures microphone audio (converted to 16 kHz Int16 mono, 20 ms frames) and plays back incoming PCM.
final class PTTAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// Dedicated node that continuously renders near-silent buffers so iOS always sees
    /// active audio output while the app is in the background / screen locked.
    private let silenceNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat

    private let playbackQueue = DispatchQueue(label: "witalk.audio.playback")
    private let processQueue = DispatchQueue(label: "witalk.audio.process")
    private let procLock = NSLock()

    private var converter: AVAudioConverter?
    private var hwFormat: AVAudioFormat?
    private var tapInstalled = false
    private var playerAttached = false
    private var silenceAttached = false
    private var keepAliveTimer: DispatchSourceTimer?
    private var started = false

    // Only touched on processQueue
    private var transmitting = false
    private var pending = Data()

    /// Called on the internal processing queue with exactly WProtocol.frameBytes bytes while transmitting.
    var onFrame: ((Data) -> Void)?

    init?() {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: WProtocol.sampleRate,
                                      channels: 1,
                                      interleaved: true) else { return nil }
        pcmFormat = fmt
    }

    func start() throws {
        if started { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
        try startEngineOnly()
    }

    private func startEngineOnly() throws {
        let input = engine.inputNode
        let hw = input.outputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else {
            throw NSError(domain: "WiTalk", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "麦克风不可用（未找到输入设备）"])
        }
        guard let conv = AVAudioConverter(from: hw, to: pcmFormat) else {
            throw NSError(domain: "WiTalk", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音频格式转换初始化失败"])
        }
        procLock.lock()
        converter = conv
        hwFormat = hw
        procLock.unlock()

        if !playerAttached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: pcmFormat)
            playerAttached = true
        }

        if !silenceAttached {
            engine.attach(silenceNode)
            engine.connect(silenceNode, to: engine.mainMixerNode, format: pcmFormat)
            silenceNode.volume = 0.05
            silenceAttached = true
        }

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 1024, format: hw) { [weak self] buffer, _ in
                self?.capture(buffer)
            }
            tapInstalled = true
        }

        engine.prepare()
        try engine.start()
        player.play()
        silenceNode.play()
        started = true
        startKeepAlive()
    }

    /// True while the AVAudioEngine is actually running (audio IO active). A watchdog uses
    /// this to detect the engine having been stopped by an interruption / route change.
    var isRunning: Bool {
        started && engine.isRunning
    }

    /// Continuously schedules silent output so the audio session stays "playing" and the
    /// app keeps its background-audio execution time while the screen is locked.
    private func startKeepAlive() {
        keepAliveTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: playbackQueue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.4)
        t.setEventHandler { [weak self] in
            guard let self = self, self.started else { return }
            let frames = AVAudioFrameCount(WProtocol.sampleRate / 2) // 0.5 s of silence
            guard frames > 0,
                  let buf = AVAudioPCMBuffer(pcmFormat: self.pcmFormat, frameCapacity: frames),
                  let dst = buf.int16ChannelData?[0] else { return }
            buf.frameLength = frames
            memset(dst, 0, Int(frames) * MemoryLayout<Int16>.size)
            self.silenceNode.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
            if !self.silenceNode.isPlaying { self.silenceNode.play() }
        }
        t.resume()
        keepAliveTimer = t
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        procLock.lock()
        let conv = converter
        let hw = hwFormat
        procLock.unlock()
        guard let conv = conv, let hw = hw, hw.sampleRate > 0 else { return }

        let ratio = WProtocol.sampleRate / hw.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else { return }

        var err: NSError?
        var provided = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        let status = conv.convert(to: out, error: &err, withInputFrom: inputBlock)
        guard status != .error, out.frameLength > 0, let ptr = out.int16ChannelData?[0] else { return }
        let data = Data(bytes: ptr, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
        processQueue.async { [weak self] in self?.consume(data) }
    }

    private func consume(_ data: Data) {
        guard transmitting else { return }
        pending.append(data)
        while pending.count >= WProtocol.frameBytes {
            let chunk = pending.prefix(WProtocol.frameBytes)
            pending.removeFirst(WProtocol.frameBytes)
            onFrame?(Data(chunk))
        }
    }

    /// Enable / disable microphone transmission. Enabling clears any buffered partial frame.
    func setTransmitting(_ on: Bool) {
        processQueue.sync {
            self.transmitting = on
            self.pending.removeAll()
        }
    }

    // MARK: - Playback

    func playPCM(_ data: Data) {
        playbackQueue.async { [weak self] in self?.schedule(data) }
    }

    private func schedule(_ data: Data) {
        guard started else { return }
        let frames = data.count / 2
        guard frames > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buf.int16ChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(dst, base, frames * MemoryLayout<Int16>.size)
            }
        }
        player.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    func playBeep(freq: Double, ms: Int) {
        let data = PTTAudio.tone(freq: freq, milliseconds: ms)
        playPCM(data)
    }

    static func tone(freq: Double, milliseconds: Int, gain: Double = 0.22) -> Data {
        let sr = WProtocol.sampleRate
        let count = max(1, Int(sr * Double(milliseconds) / 1000.0))
        var samples = [Int16](repeating: 0, count: count)
        let fade = max(1, min(count / 4, Int(sr * 0.005)))
        let amp = gain * 32767.0
        for i in 0..<count {
            let t = Double(i) / sr
            var env = 1.0
            if i < fade { env = Double(i) / Double(fade) }
            else if i >= count - fade { env = Double(count - i - 1) / Double(fade) }
            let v = sin(2.0 * Double.pi * freq * t) * env * amp
            samples[i] = Int16(max(-32768.0, min(32767.0, v)))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    func stop() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        processQueue.sync {
            self.transmitting = false
            self.pending.removeAll()
        }
        playbackQueue.sync {
            self.player.stop()
            self.silenceNode.stop()
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if started || engine.isRunning {
            engine.stop()
        }
        if playerAttached {
            engine.detach(player)
            playerAttached = false
        }
        if silenceAttached {
            engine.detach(silenceNode)
            silenceAttached = false
        }
        started = false
        procLock.lock()
        converter = nil
        hwFormat = nil
        procLock.unlock()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

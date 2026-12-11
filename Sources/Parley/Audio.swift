import AVFoundation
import Foundation
import ObjCExceptions

private enum RecorderError: LocalizedError {
    case noInput

    var errorDescription: String? { "no microphone input available" }
}

/// Runs `body`, turning an Objective-C exception it raises into a Swift error.
private func catchingObjCException(_ body: () -> Void) throws {
    var error: NSError?
    guard ParleyCatchException(body, &error) else {
        throw error ?? NSError(domain: "NSException", code: 0)
    }
}

/// Warm microphone with a rolling pre-roll ring. The engine stays running
/// so hotkey-down never waits on start-up latency; the ring holds the last
/// `preRollSeconds` even before the key is pressed, which is what stops the
/// first syllables being clipped.
///
/// The engine itself is main-thread state. `lock` guards only the sample
/// buffers the tap thread writes, and is never held across an AVFoundation
/// call: those can raise Objective-C exceptions, which skip Swift `defer`
/// blocks and would leave the lock held and the main thread hung.
final class Recorder {
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let lock = NSLock()
    private var ring: [Float] = []
    private var take: [Float] = []
    private var recording = false
    private(set) var inputRate: Double = 48_000

    /// Seconds of pre-roll to retain while idle. Read on every buffer.
    var preRollSeconds: () -> Double = { 1.5 }

    /// Called on the main queue after a hardware change has dropped the warm
    /// mic, so the owner can start it again on the new device.
    var onInputChanged: (() -> Void)?

    var isWarm: Bool { engine != nil }

    func startWarm() throws {
        guard engine == nil else { return }
        // A new engine every start. One made before sleep or a device change
        // keeps the old device's format, and installTap then raises "Format
        // mismatch" against the hardware's current rate.
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        lock.withLock {
            inputRate = format.sampleRate
            ring = []
        }
        try catchingObjCException {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.append(buffer)
            }
        }
        do {
            try catchingObjCException { engine.prepare() }
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        // macOS stops the engine when the input hardware changes (sleep and
        // wake, a headset plugged in). Drop it so the next start builds a
        // fresh one for the new device.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            AppLog.log("audio input changed; restarting the mic")
            self.tearDown()
            self.onInputChanged?()
        }
        self.engine = engine
        AppLog.log("recorder warm at \(format.sampleRate) Hz")
    }

    func stop() {
        tearDown()
        lock.withLock { recording = false }
    }

    /// Stops and releases the engine. A take in progress keeps what it has.
    private func tearDown() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let engine else { return }
        self.engine = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    func beginTake(preRoll: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        let n = preRoll ? Int(preRollSeconds() * inputRate) : 0
        take = Array(ring.suffix(n))
        recording = true
    }

    func endTake() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        recording = false
        let out = take
        take = []
        return out
    }

    private func append(_ buffer: AVAudioBuffer) {
        guard let buffer = buffer as? AVAudioPCMBuffer else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        if let channels = buffer.floatChannelData {
            let count = Int(buffer.format.channelCount)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in 0..<count { sum += channels[ch][i] }
                mono[i] = sum / Float(count)
            }
        } else if let channels = buffer.int16ChannelData {
            let count = Int(buffer.format.channelCount)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in 0..<count { sum += Float(channels[ch][i]) / 32768 }
                mono[i] = sum / Float(count)
            }
        } else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        if recording {
            take.append(contentsOf: mono)
        } else {
            ring.append(contentsOf: mono)
            let maxSamples = Int(preRollSeconds() * inputRate) + frames * 4
            if ring.count > maxSamples {
                ring.removeFirst(ring.count - maxSamples)
            }
        }
    }
}

/// Streaming s16le mono PCM player; buffers are scheduled as they arrive
/// behind whatever is already queued. The rate follows the TTS stream's WAV
/// header via `setSampleRate`.
private struct PlayerError: Error {}

final class Player {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var started = false
    private var leftover = Data()
    private var format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    var isPlaying: Bool { playerNode.isPlaying }

    init() {
        // macOS stops an AVAudioEngine whenever the audio hardware changes (another output
        // device, headphones, sleep and wake). Without this the player keeps scheduling into a
        // stopped engine and every reply plays to nobody, silently.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            AppLog.log("audio output changed; reconnecting the player")
            self?.restart()
        }
    }

    /// Reconnects and starts the engine if it is not running; true when it is.
    @discardableResult
    private func ensureRunning() -> Bool {
        if !started {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            started = true
        }
        if engine.isRunning { return true }
        do {
            engine.prepare()
            try engine.start()
            return true
        } catch {
            AppLog.log("player engine failed to start: \(error)")
            return false
        }
    }

    private func restart() {
        guard started else { return }
        playerNode.stop()
        engine.stop()
        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        if ensureRunning() { AppLog.log("player engine restarted") }
    }

    func unlock() {
        do {
            if !ensureRunning() { throw PlayerError() }
            // A breath of silence inside the user's gesture gets WebKit/AV
            // fully running before real audio is scheduled.
            let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            silence.frameLength = 1024
            playerNode.scheduleBuffer(silence, at: nil, options: []) {}
            if !playerNode.isPlaying { playerNode.play() }
        } catch {
            AppLog.log("player unlock failed: \(error)")
        }
    }

    func schedule(pcm: Data) {
        var data = leftover
        data.append(pcm)
        let usable = data.count - (data.count % 2)
        leftover = data.suffix(data.count - usable)
        let samples = data.prefix(usable).withUnsafeBytes { raw -> [Float] in
            let ints = raw.bindMemory(to: Int16.self)
            return ints.map { Float($0) / 32768 }
        }
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for i in 0..<samples.count { channel[0][i] = samples[i] }
        if !engine.isRunning {
            AppLog.log("player engine was stopped; restarting before playback")
            restart()
        }
        playerNode.scheduleBuffer(buffer, at: nil, options: []) {}
        if !playerNode.isPlaying { playerNode.play() }
    }

    func stop() {
        playerNode.stop()
        leftover = Data()
    }

    /// Reconnects the node when a stream arrives at a different rate. Only
    /// changes between models, so queued audio of the old rate is already
    /// played out in practice; it is dropped if not.
    func setSampleRate(_ rate: Double) {
        guard rate > 0, rate != format.sampleRate,
            let newFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        else { return }
        format = newFormat
        guard started else { return }
        playerNode.stop()
        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        playerNode.play()
    }
}

enum WavWriter {
    /// Float samples at `rate` Hz -> 16 kHz mono s16 WAV (what ASR wants).
    static func wav16k(samples: [Float], rate: Double) -> Data {
        let targetRate = 16_000.0
        var resampled: [Float] = []
        if rate == targetRate {
            resampled = samples
        } else {
            let step = rate / targetRate
            var pos = 0.0
            while Int(pos) < samples.count {
                let i = Int(pos)
                let frac = Float(pos - Double(i))
                let a = samples[i]
                let b = i + 1 < samples.count ? samples[i + 1] : a
                resampled.append(a + (b - a) * frac)
                pos += step
            }
        }
        var pcm = Data(capacity: resampled.count * 2)
        for sample in resampled {
            let clamped = max(-1.0, min(1.0, sample))
            var value = Int16(clamped * 32767)
            withUnsafeBytes(of: &value) { pcm.append(contentsOf: $0) }
        }
        return wav(pcm: pcm, sampleRate: 16_000)
    }

    static func wav(pcm: Data, sampleRate: Int) -> Data {
        var out = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        out.append(contentsOf: "RIFF".utf8)
        u32(UInt32(36 + pcm.count))
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        out.append(contentsOf: "data".utf8)
        u32(UInt32(pcm.count))
        out.append(pcm)
        return out
    }
}

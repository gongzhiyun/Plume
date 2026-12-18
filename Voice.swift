@preconcurrency import AVFoundation
import os

/// Streams 16 kHz mono PCM in memory with a short pre-roll ring buffer and adaptive endpointing.
/// Zero temp files and zero mic stop/restart overhead between phrases.
@MainActor
final class Voice {
    var level: (Float) -> Void = { _ in }
    var phrase: (Data) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }

    private var engine: AVAudioEngine?
    private var processor: Processor?
    private var configObserver: NSObjectProtocol?
    private var restartTask: Task<Void, Never>?

    func start() throws {
        if engine?.isRunning == true { return }
        stop()
        try startEngine()
    }

    private func startEngine() throws {
        let audioEngine = AVAudioEngine()
        let input = audioEngine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw Notice("无法启用麦克风，请检查系统的声音输入。")
        }
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                               channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw Notice("无法初始化语音输入格式。")
        }

        if hwFormat.channelCount > 2 { converter.channelMap = [0] }
        let proc = Processor(
            converter: converter,
            targetFormat: targetFormat,
            onLevel: { [weak self] source, val in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.processor === source else { return }
                    self.level(val)
                }
            },
            onPhrase: { [weak self] source, wav in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.processor === source else { return }
                    self.phrase(wav)
                }
            }
        )

        let tapFrames = AVAudioFrameCount(max(512, Int(hwFormat.sampleRate * 0.05)))
        input.installTap(onBus: 0, bufferSize: tapFrames, format: hwFormat) { buffer, _ in
            proc.process(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            proc.deactivate()
            throw Notice("无法启用麦克风，请检查系统的声音输入。")
        }

        engine = audioEngine
        processor = proc
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine === audioEngine else { return }
                self.scheduleRestart()
            }
        }
    }

    private func scheduleRestart() {
        processor?.deactivate()
        processor = nil
        level(0)
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            // Bluetooth input devices may briefly expose zero channels during route changes.
            for delay in [250, 500, 1000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.stopEngine()
                do {
                    try self.startEngine()
                    self.restartTask = nil
                    return
                } catch { continue }
            }
            self?.restartTask = nil
            self?.failed("录音中断了，请检查麦克风。")
        }
    }

    func stop() {
        restartTask?.cancel()
        restartTask = nil
        stopEngine()
        level(0)
    }

    private func stopEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        processor?.deactivate()
        processor = nil
        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            engine = nil
        }
    }

    // Encodes little-endian 16 kHz mono 16-bit PCM into an in-memory RIFF/WAVE payload.
    nonisolated static func makeWAV(samples: [Int16]) -> Data {
        let dataBytes = samples.count * MemoryLayout<Int16>.size
        var wav = Data(capacity: 44 + dataBytes)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(UInt32(36 + dataBytes))
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))
        appendLE(UInt16(1))     // PCM
        appendLE(UInt16(1))     // mono
        appendLE(UInt32(16000)) // sample rate
        appendLE(UInt32(32000)) // byte rate
        appendLE(UInt16(2))     // block align
        appendLE(UInt16(16))    // bits per sample
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(UInt32(dataBytes))
        samples.withUnsafeBytes { wav.append(contentsOf: $0) }
        return wav
    }
}

private final class Processor: @unchecked Sendable {
    private static let sampleRate = 16000.0
    private static let preRollMax = 5600       // 0.35s leading context
    private static let maxSamples = 16000 * 45 // 45s safety cap
    private static let hangoverSeconds = 0.65
    private static let keepTailSamples = 2400  // 0.15s trailing context

    private let lock = OSAllocatedUnfairLock()
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private let onLevel: @Sendable (Processor, Float) -> Void
    private let onPhrase: @Sendable (Processor, Data) -> Void

    private var active = true
    private var noiseFloor: Float = -52
    private var output: AVAudioPCMBuffer?
    private var loudSamples = 0
    private var inSpeech = false
    private var silenceDuration = 0.0
    private var lastSentLevel: Float = -1
    private var preRoll = [Int16](repeating: 0, count: preRollMax)
    private var rollIndex = 0
    private var rollFull = false
    private var speech: [Int16] = []

    init(converter: AVAudioConverter,
         targetFormat: AVAudioFormat,
         onLevel: @escaping @Sendable (Processor, Float) -> Void,
         onPhrase: @escaping @Sendable (Processor, Data) -> Void) {
        self.converter = converter
        self.targetFormat = targetFormat
        self.onLevel = onLevel
        self.onPhrase = onPhrase
        self.speech.reserveCapacity(16000 * 6)
    }

    func deactivate() {
        lock.withLock { active = false }
    }

    func process(_ inputBuffer: AVAudioPCMBuffer) {
        let (emittedLevel, captured): (Float?, [Int16]?) = lock.withLock {
            guard active, inputBuffer.frameLength > 0, inputBuffer.format == converter.inputFormat else { return (nil, nil) }
            let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
            if (output?.frameCapacity ?? 0) < outCapacity {
                output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
            }
            guard let outBuffer = output else { return (nil, nil) }
            outBuffer.frameLength = 0

            var consumed = false
            var convError: NSError?
            let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            guard convError == nil, status != .error, outBuffer.frameLength > 0,
                  let ptr = outBuffer.int16ChannelData?[0] else { return (nil, nil) }

            let count = Int(outBuffer.frameLength)
            // Bound the analysis window to 10 ms even when a device delivers long buffers.
            var power: Float = -120
            var phrase: [Int16]?
            for offset in stride(from: 0, to: count, by: 160) {
                let samples = UnsafeBufferPointer(start: ptr + offset, count: min(160, count - offset))
                var energy = 0.0
                for sample in samples { energy += Double(sample) * Double(sample) }
                let rms = sqrt(energy / Double(samples.count)) / 32768.0
                let db = Float(20 * log10(max(rms, 1e-6)))
                power = max(power, db)
                if let captured = consume(samples, power: db) { phrase = captured }
            }
            let lvl = min(1, max(0, (power + 55) / 38))
            var levelOut: Float?
            if abs(lvl - lastSentLevel) >= 0.025 || (lvl == 0 && lastSentLevel != 0) {
                lastSentLevel = lvl
                levelOut = lvl
            }

            return (levelOut, phrase)
        }

        if let emittedLevel { onLevel(self, emittedLevel) }
        if let captured { onPhrase(self, Voice.makeWAV(samples: captured)) }
    }

    private func consume(_ samples: UnsafeBufferPointer<Int16>, power: Float) -> [Int16]? {
        let count = samples.count
        let dt = Double(count) / Self.sampleRate
        let threshold = min(-25 as Float, max(-43 as Float, noiseFloor + 11))

        if power > threshold {
            if !inSpeech && loudSamples == 0 {
                speech.removeAll(keepingCapacity: true)
                if rollFull { speech.append(contentsOf: preRoll[rollIndex...]) }
                speech.append(contentsOf: preRoll[..<rollIndex])
            }
            speech.append(contentsOf: samples)
            loudSamples += count
            silenceDuration = 0
            if loudSamples >= 2240 { inSpeech = true } // 140 ms at 16 kHz
        } else if inSpeech {
            speech.append(contentsOf: samples)
            silenceDuration += dt
        } else {
            noiseFloor = noiseFloor + Float(1 - pow(0.93, dt / 0.05)) * (max(-65, power) - noiseFloor)
            for sample in samples {
                preRoll[rollIndex] = sample
                rollIndex += 1
                if rollIndex == Self.preRollMax {
                    rollFull = true
                    rollIndex = 0
                }
            }
            if loudSamples > 0 {
                speech.append(contentsOf: samples)
                silenceDuration += dt
                if silenceDuration > 0.35 {
                    loudSamples = 0
                    silenceDuration = 0
                    speech.removeAll(keepingCapacity: true)
                }
            }
        }

        if inSpeech && (silenceDuration >= Self.hangoverSeconds || speech.count >= Self.maxSamples) {
            let excessSilence = max(0, Int(silenceDuration * Self.sampleRate) - Self.keepTailSamples)
            let trim = min(excessSilence, max(0, speech.count - 1600))
            if trim > 0 { speech.removeLast(trim) }
            let captured = speech
            speech = []
            rollIndex = 0
            rollFull = false
            inSpeech = false
            loudSamples = 0
            silenceDuration = 0
            return captured
        }
        return nil
    }
}

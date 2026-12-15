import AVFoundation
import Foundation

/// Microphone capture. Taps the current input device in its native format and delivers
/// 16 kHz mono signed 16-bit little-endian PCM in ~100 ms chunks.
/// Call everything from the main thread; every callback runs on the main thread.
final class AudioCapture {
    /// 16 kHz, mono, Int16 little-endian; about 100 ms (3200 bytes) per chunk. Main thread.
    var onChunk: ((Data) -> Void)?
    /// Linear RMS (0...1) of the latest input buffer. Main thread.
    var onLevel: ((Float) -> Void)?
    private(set) var isRunning = false

    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    /// The run that start() opened and stop() hasn't closed yet.
    private var run: Chunker?
    private var restarts = 0

    init() {}

    deinit { tearDownEngine() }

    /// Starts a fresh AVAudioEngine on the current input device. Does nothing if already running.
    func start() throws {
        guard !isRunning else { return }
        if run != nil { stop(nil) } // a run whose engine died: close it before opening another
        let newRun = Chunker()
        try startEngine(feeding: newRun)
        run = newRun
        restarts = 0
        isRunning = true
    }

    /// Removes the tap and stops the engine. Then, on main and after any chunks already queued to main,
    /// delivers the remaining audio through onChunk and calls `done`. Safe to call when not running.
    func stop(_ done: (() -> Void)? = nil) {
        tearDownEngine()
        let closing = run
        run = nil
        isRunning = false
        // The main queue is FIFO, so chunks the tap queued before this point are delivered first.
        DispatchQueue.main.async { [weak self] in
            closing?.close { self?.onChunk?($0) }
            done?()
        }
    }

    // MARK: - Engine

    private func startEngine(feeding run: Chunker) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // Throws a clear error for a 0 Hz / 0 channel format (no usable input device).
        let converter = try Converter(inputFormat: format)
        // Ask for ~50 ms buffers so the level meter stays lively; macOS may choose another size.
        let frames = AVAudioFrameCount(max(512, (format.sampleRate / 20).rounded()))
        // nil = the bus's own (native) format; passing a format that no longer matches the hardware
        // raises an Objective-C exception, which would crash the app.
        input.installTap(onBus: 0, bufferSize: frames, format: nil) { [weak self] buffer, _ in
            let out = converter.process(buffer)
            DispatchQueue.main.async { self?.receive(out.pcm, level: out.level, for: run) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            self.configurationChanged(engine)
        }
        Log.info("audio: capture started, \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
    }

    /// The engine stops itself when the input's sample rate or channel count changes
    /// (for example AirPods switching to their headset mic). Restart on the new format, same run.
    private func configurationChanged(_ changed: AVAudioEngine) {
        guard isRunning, changed === engine, let run else { return }
        tearDownEngine()
        restarts += 1
        guard restarts <= 5 else {
            isRunning = false
            Log.info("audio: input keeps changing; capture stopped")
            return
        }
        do {
            try startEngine(feeding: run)
            Log.info("audio: input changed; capture restarted")
        } catch {
            isRunning = false
            Log.info("audio: input changed and capture could not restart: \(error.localizedDescription)")
        }
    }

    private func tearDownEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    /// Main thread.
    private func receive(_ pcm: Data, level: Float, for run: Chunker) {
        if isRunning, run === self.run { onLevel?(level) }
        run.append(pcm) { onChunk?($0) }
    }
}

extension AudioCapture {
    enum CaptureError: LocalizedError {
        case noInput(sampleRate: Double, channels: AVAudioChannelCount)
        case unsupportedFormat(String)
        case engineFailed(String)

        var errorDescription: String? {
            switch self {
            case let .noInput(rate, channels):
                return "No usable microphone: the input reports \(Int(rate)) Hz and \(channels) channels. "
                    + "Choose an input in System Settings > Sound > Input."
            case let .unsupportedFormat(format):
                return "The microphone's audio format isn't supported: \(format)"
            case let .engineFailed(reason):
                return "Couldn't start the microphone: \(reason)"
            }
        }
    }

    /// Main-thread accumulator for one start()...stop() run. Emits 3200-byte chunks as they fill,
    /// then whatever is left when closed. Ignores audio after it is closed.
    final class Chunker {
        static let chunkBytes = 1280   // 40 ms: words show up ~80 ms sooner than with 100 ms chunks
        private var pending = Data()
        private(set) var isOpen = true

        func append(_ pcm: Data, emit: (Data) -> Void) {
            guard isOpen, !pcm.isEmpty else { return }
            pending.append(pcm)
            while pending.count >= Self.chunkBytes {
                let chunk = Data(pending.prefix(Self.chunkBytes))
                pending = Data(pending.dropFirst(Self.chunkBytes))
                emit(chunk)
            }
        }

        func close(emit: (Data) -> Void) {
            guard isOpen else { return }
            isOpen = false
            let rest = pending
            pending = Data()
            if !rest.isEmpty { emit(rest) }
        }
    }

    /// Turns input buffers in the device's native format into 16 kHz mono Int16 little-endian PCM.
    /// Channels are averaged into mono, then resampled. The resampler keeps state between buffers,
    /// so push one continuous stream through one instance, from one thread at a time.
    final class Converter {
        static let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

        let inputFormat: AVAudioFormat
        private let monoFormat: AVAudioFormat
        private let resampler: AVAudioConverter

        init(inputFormat: AVAudioFormat) throws {
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw CaptureError.noInput(sampleRate: inputFormat.sampleRate, channels: inputFormat.channelCount)
            }
            switch inputFormat.commonFormat {
            case .pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32: break
            default: throw CaptureError.unsupportedFormat(inputFormat.description)
            }
            guard let mono = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate, channels: 1, interleaved: false),
                  let resampler = AVAudioConverter(from: mono, to: Self.outputFormat)
            else { throw CaptureError.unsupportedFormat(inputFormat.description) }
            self.inputFormat = inputFormat
            self.monoFormat = mono
            self.resampler = resampler
        }

        /// The converted PCM (may be empty) and the linear RMS of the input over all channels, 0...1.
        func process(_ buffer: AVAudioPCMBuffer) -> (pcm: Data, level: Float) {
            guard buffer.frameLength > 0,
                  buffer.format.sampleRate == inputFormat.sampleRate,
                  buffer.format.channelCount == inputFormat.channelCount,
                  buffer.format.commonFormat == inputFormat.commonFormat,
                  let mixed = mixToMono(buffer)
            else { return (Data(), 0) }
            return (resample(mixed.mono), mixed.rms)
        }

        /// Averages all channels into a new Float32 mono buffer and measures RMS over every input sample.
        private func mixToMono(_ input: AVAudioPCMBuffer) -> (mono: AVAudioPCMBuffer, rms: Float)? {
            let frames = Int(input.frameLength)
            let channels = Int(input.format.channelCount)
            let interleaved = input.format.isInterleaved
            guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: input.frameLength),
                  let out = mono.floatChannelData?[0]
            else { return nil }
            var sumSquares: Double = 0

            func mix<T>(_ planes: UnsafePointer<UnsafeMutablePointer<T>>, _ toFloat: (T) -> Float) {
                let gain = 1 / Float(channels)
                for i in 0..<frames {
                    var sum: Float = 0
                    for ch in 0..<channels {
                        // Interleaved data lives in plane 0 as L R L R...; otherwise one plane per channel.
                        let sample = toFloat(interleaved ? planes[0][i * channels + ch] : planes[ch][i])
                        sum += sample
                        sumSquares += Double(sample * sample)
                    }
                    out[i] = sum * gain
                }
            }

            switch input.format.commonFormat {
            case .pcmFormatFloat32:
                guard let planes = input.floatChannelData else { return nil }
                mix(planes) { $0 }
            case .pcmFormatInt16:
                guard let planes = input.int16ChannelData else { return nil }
                mix(planes) { Float($0) / 32_768 }
            case .pcmFormatInt32:
                guard let planes = input.int32ChannelData else { return nil }
                mix(planes) { Float($0) / 2_147_483_648 }
            default:
                return nil
            }
            mono.frameLength = input.frameLength
            let rms = Float((sumSquares / Double(frames * channels)).squareRoot())
            return (mono, min(rms, 1))
        }

        /// Hands each input frame to the converter once, then reports `.noDataNow` (never `.endOfStream`:
        /// the converter lives across buffers and keeps its filter state). Frames are served in pieces no
        /// larger than the converter asks for: given a bigger buffer, AVAudioConverter holds back a partial
        /// block (up to ~4096 input frames) until the next buffer arrives, so the end of a dictation
        /// would be cut off at stop. Served this way, only the ~0.75 ms filter delay stays inside.
        private func resample(_ mono: AVAudioPCMBuffer) -> Data {
            let ratio = Self.outputFormat.sampleRate / monoFormat.sampleRate
            let capacity = AVAudioFrameCount((Double(mono.frameLength) * ratio).rounded(.up)) + 64
            let total = Int(mono.frameLength)
            let cursor = Cursor()
            var pcm = Data()
            while true {
                guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { break }
                var error: NSError?
                let status = resampler.convert(to: out, error: &error) { requested, inputStatus in
                    let left = total - cursor.offset
                    let count = requested > 0 ? min(Int(requested), left) : left
                    guard count > 0, let piece = Self.frames(of: mono, from: cursor.offset, count: count) else {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    cursor.offset += count
                    inputStatus.pointee = .haveData
                    return piece
                }
                if out.frameLength > 0, let samples = out.int16ChannelData?[0] {
                    // Apple platforms are little-endian, so native Int16 bytes are already LE.
                    pcm.append(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
                }
                // .haveData means the output buffer filled and more may be waiting; otherwise we're done for now.
                guard status == .haveData, out.frameLength > 0 else {
                    if status == .error {
                        Log.info("audio: conversion failed: \(error?.localizedDescription ?? "unknown error")")
                    }
                    break
                }
            }
            return pcm
        }

        /// `count` frames of a Float32 mono buffer starting at `start`; the buffer itself when that's all of it.
        private static func frames(of mono: AVAudioPCMBuffer, from start: Int, count: Int) -> AVAudioPCMBuffer? {
            if start == 0, count == Int(mono.frameLength) { return mono }
            guard let piece = AVAudioPCMBuffer(pcmFormat: mono.format, frameCapacity: AVAudioFrameCount(count)),
                  let src = mono.floatChannelData?[0], let dst = piece.floatChannelData?[0]
            else { return nil }
            dst.update(from: src + start, count: count)
            piece.frameLength = AVAudioFrameCount(count)
            return piece
        }

        private final class Cursor { var offset = 0 }
    }
}

import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// Microphone capture. Taps the current input device in its native format and delivers
/// 16 kHz mono signed 16-bit little-endian PCM in 40 ms chunks.
///
/// Call start() and stop() from the main thread; every callback runs on the main thread. The engine itself is
/// built, started and stopped on a private queue, so the main thread (hotkey, pill, network) never waits for the
/// microphone. Between dictations one engine is kept built but not started: the microphone stays off (no
/// privacy dot), and a press skips the 60-100 ms it takes to create one. Only for built-in and wired inputs;
/// Bluetooth and virtual devices get a fresh engine per dictation, as before.
final class AudioCapture {
    /// 16 kHz, mono, Int16 little-endian; 40 ms (1280 bytes) per chunk. Main thread.
    var onChunk: ((Data) -> Void)?
    /// Linear RMS (0...1) of the latest input buffer. Main thread.
    var onLevel: ((Float) -> Void)?
    /// The microphone couldn't start. Main thread.
    var onFailure: ((Error) -> Void)?
    /// Between start() and stop(). Main thread.
    private(set) var isRunning = false

    /// The run that start() opened and stop() hasn't closed yet. Main thread.
    private var run: Chunker?

    private let queue = DispatchQueue(label: "vaani.audio", qos: .userInteractive)
    // Owned by `queue`.
    private var engine: AVAudioEngine?          // running, feeding `engineRun`
    private var engineRun: Chunker?
    private var configObserver: NSObjectProtocol?
    private var restarts = 0
    private var spare: AVAudioEngine?           // built (input unit created), never started
    private var spareObserver: NSObjectProtocol?
    private var spareItem: DispatchWorkItem?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var wakeObserver: NSObjectProtocol?

    init() {
        watchDevices()
        scheduleSpare(after: 2)
    }

    deinit {
        if let deviceListener {
            var address = Self.defaultInputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, deviceListener)
        }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        for observer in [configObserver, spareObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    /// Starts capturing (asynchronously). Does nothing if already running. A failure arrives through onFailure.
    func start() {
        guard !isRunning else { return }
        if run != nil { stop(nil) }
        let newRun = Chunker()
        run = newRun
        isRunning = true
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.startEngine(feeding: newRun)
                self.restarts = 0
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.run === newRun else { return }
                    self.run = nil
                    self.isRunning = false
                    newRun.close { _ in }
                    self.onFailure?(error)
                }
            }
        }
    }

    /// Removes the tap and stops the engine. Then, on main and after any chunks already queued to main,
    /// delivers the remaining audio through onChunk and calls `done`. Safe to call when not running.
    func stop(_ done: (() -> Void)? = nil) {
        let closing = run
        run = nil
        isRunning = false
        queue.async { [weak self] in
            self?.tearDownEngine(keepAsSpare: true)
            // The main queue is FIFO, so chunks the tap queued before the tap was removed are delivered first.
            DispatchQueue.main.async { [weak self] in
                closing?.close { self?.onChunk?($0) }
                done?()
            }
        }
    }

    // MARK: - Engine (queue)

    private func startEngine(feeding run: Chunker) throws {
        if let prepared = takeSpare() {
            do {
                try start(prepared, feeding: run)
                return
            } catch {
                Log.info("audio: the prepared engine didn't start (\(error.localizedDescription)); building a new one")
            }
        }
        try start(AVAudioEngine(), feeding: run)
    }

    private func start(_ engine: AVAudioEngine, feeding run: Chunker) throws {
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
            engine.stop()
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        self.engine = engine
        engineRun = run
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            self.queue.async { self.configurationChanged(engine) }
        }
        Log.info("audio: capture started, \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
    }

    /// The engine stops itself when the input's sample rate or channel count changes
    /// (for example AirPods switching to their headset mic). Restart on the new format, same run.
    private func configurationChanged(_ changed: AVAudioEngine) {
        guard changed === engine, let run = engineRun else { return }
        tearDownEngine(keepAsSpare: false)
        restarts += 1
        guard restarts <= 5 else {
            Log.info("audio: input keeps changing; capture stopped")
            return
        }
        do {
            try start(AVAudioEngine(), feeding: run)
            Log.info("audio: input changed; capture restarted")
        } catch {
            Log.info("audio: input changed and capture could not restart: \(error.localizedDescription)")
        }
    }

    private func tearDownEngine(keepAsSpare: Bool) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        engineRun = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        // A stopped engine starts again faster than a new one; keep it for the next dictation.
        if keepAsSpare { keepSpare(engine) } else { scheduleSpare(after: 1) }
    }

    // MARK: - Spare engine (queue)

    private func keepSpare(_ engine: AVAudioEngine) {
        dropSpare()
        guard Self.inputSuitsSpare() else { return }
        spare = engine
        spareObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.dropSpare()
                self.scheduleSpare(after: 1)
            }
        }
    }

    private func takeSpare() -> AVAudioEngine? {
        let engine = spare
        dropSpare()
        return engine
    }

    private func dropSpare() {
        spareItem?.cancel()
        spareItem = nil
        if let observer = spareObserver {
            NotificationCenter.default.removeObserver(observer)
            spareObserver = nil
        }
        spare = nil
    }

    /// Builds a spare engine after `delay` unless one exists or a dictation is running.
    private func scheduleSpare(after delay: TimeInterval) {
        spareItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.spare == nil, self.engine == nil, Self.inputSuitsSpare(),
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            else { return }
            let engine = AVAudioEngine()
            // Creates the input unit only. The microphone stays off until start().
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return }
            self.keepSpare(engine)
        }
        spareItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Rebuild the spare when the default input changes or the Mac wakes.
    private func watchDevices() {
        var address = Self.defaultInputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.dropSpare()
            self.scheduleSpare(after: 1)
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            deviceListener = listener
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.dropSpare()
                self.scheduleSpare(after: 2)
            }
        }
    }

    private static var defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    /// Built-in and wired inputs only. Bluetooth (an engine bound to AirPods could hold them in headset mode),
    /// virtual and unknown devices get a fresh engine per dictation.
    private static func inputSuitsSpare() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = defaultInputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown
        else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
                kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI,
                kAudioDeviceTransportTypeFireWire].contains(transport)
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

    /// Main-thread accumulator for one start()...stop() run. Emits 1280-byte chunks as they fill,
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

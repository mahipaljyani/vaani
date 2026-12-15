import Foundation
import AVFoundation

/// Test mode: stream an audio file through a Transcriber in real time and print the result.
enum FileTranscribeTest {
    /// Reads any file AVAudioFile understands and converts it to 16 kHz mono Int16 little-endian PCM.
    static func loadPCM16k(_ path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let inFormat = file.processingFormat
        guard file.length > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { return nil }
        converter.downmix = true
        do { try file.read(into: inBuf) } catch { return nil }

        let ratio = 16000 / inFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 4096
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else { return nil }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: outBuf, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, error == nil, let channel = outBuf.int16ChannelData else { return nil }
        return Data(bytes: channel[0], count: Int(outBuf.frameLength) * MemoryLayout<Int16>.size)
    }

    /// Feeds the file in 100 ms chunks in real time, calls finish, prints `FINAL: <text>` and exits.
    /// Exit codes: 0 done, 1 onFailure, 2 unreadable file, 4 overall 60 s timeout.
    static func run(path: String, transcriber: Transcriber) -> Never {
        Log.echo = true
        guard let pcm = loadPCM16k(path) else {
            print("FAILURE: could not read audio file \(path)")
            exit(2)
        }
        let chunkBytes = 3200  // 100 ms at 16 kHz mono Int16
        err(String(format: "file: %d bytes of PCM, %.2f s of audio, engine %@", pcm.count,
                   Double(pcm.count) / 32000, transcriber.name))

        transcriber.onUpdate = { committed, interim in
            err("~ \(committed)\(committed.isEmpty || interim.isEmpty ? "" : " ")[\(interim)]")
        }
        transcriber.onFailure = { message in
            print("FAILURE: \(message)")
            exit(1)
        }

        let startedAt = Date()
        transcriber.start()

        var offset = 0
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
            if offset < pcm.count {
                let end = min(offset + chunkBytes, pcm.count)
                transcriber.feed(pcm.subdata(in: offset..<end))
                offset = end
                return
            }
            timer.invalidate()
            let finishAt = Date()
            err(String(format: "finish() after %.2f s", finishAt.timeIntervalSince(startedAt)))
            transcriber.finish { text in
                let latency = Date().timeIntervalSince(finishAt)
                print("FINAL: \(text)")
                print(String(format: "FINALIZE_LATENCY_MS: %.0f", latency * 1000))
                exit(0)
            }
        }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in
            print("TIMEOUT: no result within 60 s")
            exit(4)
        }
        RunLoop.main.run()
        print("FAILURE: run loop exited")
        exit(1)
    }

    private static func err(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }
}

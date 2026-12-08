import Foundation
import AVFoundation

/// Mono 16-bit PCM na handa nang ipadala sa ESP32 (s16le).
struct PcmAudio {
    var samples: [Int16]
    var sampleRate: Int

    var durationMs: Int {
        guard sampleRate > 0 else { return 0 }
        return samples.count * 1000 / sampleRate
    }

    /// Little-endian bytes (s16le mono) - eksaktong hinihintay ng robot_voice.h.
    /// Little-endian ang ARM64 (lahat ng sinusuportahang iPhone), kaya raw Int16 bytes na ito.
    var littleEndianData: Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Mga helper para gawing PCM ang ElevenLabs MP3 o ang lokal na iOS TTS.
enum Pcm {

    /// Pareho sa Android (`espVoiceRate`).
    static let espSampleRate = 22050

    // MARK: - MP3 -> PCM

    /// Binabasa ang MP3 (ElevenLabs) at ginagawang 22050 Hz mono s16le.
    static func decodeMP3(_ data: Data) -> PcmAudio? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rustech-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: url) }

        guard (try? data.write(to: url)) != nil else { return nil }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }

        let frames = AVAudioFrameCount(file.length)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            return nil
        }
        do { try file.read(into: buffer) } catch { return nil }
        guard buffer.frameLength > 0 else { return nil }

        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(espSampleRate),
                                         channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: buffer.format, to: target) else {
            return nil
        }

        let ratio = Double(espSampleRate) / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }

        if case .error = status { return nil }
        guard let channel = output.int16ChannelData?[0], output.frameLength > 0 else { return nil }

        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        return PcmAudio(samples: samples, sampleRate: espSampleRate)
    }

    // MARK: - Local TTS -> PCM

    /// Sariling synthesizer kada tawag para hindi pumila sa lumang `write` na hindi
    /// kayang kanselahin (kapag bago ang sasabihin, agad itong magsisimula).
    private final class SynthBox {
        var synth: AVSpeechSynthesizer?
    }

    /// Ginagamit ang `AVSpeechSynthesizer.write` para makuha ang audio nang HINDI tumutunog sa phone,
    /// tapos ginagawang 22050 Hz mono s16le.
    static func synthesize(text: String,
                           voice: AVSpeechSynthesisVoice?,
                           rate: Float = AVSpeechUtteranceDefaultSpeechRate,
                           pitch: Float = 1.0,
                           completion: @escaping (PcmAudio?) -> Void) {
        let box = SynthBox()
        box.synth = AVSpeechSynthesizer()
        guard let synthesizer = box.synth else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate
        utterance.pitchMultiplier = max(0.5, min(2.0, pitch))
        utterance.volume = 1.0

        var collected: [Int16] = []
        var sourceRate: Double = 0
        var finished = false

        synthesizer.write(utterance) { buffer in
            if finished { return }

            // Ang write() callback ay AVAudioBuffer; ang frameLength/format ay nasa
            // AVAudioPCMBuffer, kaya i-cast muna bago ito gamitin.
            guard let pcmBuffer = buffer as? AVAudioPCMBuffer else { return }

            if pcmBuffer.frameLength == 0 {
                finished = true
                box.synth = nil // tapos na - bitawan ang synthesizer
                var samples = collected
                if sourceRate > 0, abs(sourceRate - Double(espSampleRate)) >= 1 {
                    samples = resampleLinear(samples, from: sourceRate, to: Double(espSampleRate))
                }
                let audio = samples.isEmpty ? nil : PcmAudio(samples: samples, sampleRate: espSampleRate)
                DispatchQueue.main.async { completion(audio) }
                return
            }

            if sourceRate == 0 { sourceRate = pcmBuffer.format.sampleRate }
            if let part = pcm16(pcmBuffer) {
                collected.append(contentsOf: part)
            }
        }
    }

    // MARK: - Helpers

    /// Peak-normalize (tulad ng PcmUtil.normalize sa Android) para pantay ang lakas sa speaker ng robot.
    static func normalize(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return samples }

        var peak: Int32 = 0
        for sample in samples {
            let value = sample == Int16.min ? 32768 : abs(Int32(sample))
            if value > peak { peak = value }
        }

        guard peak > 0, peak < 32000 else { return samples }
        let gain = 32000.0 / Double(peak)
        return samples.map { sample in
            let value = Double(sample) * gain
            return Int16(max(-32768, min(32767, value)))
        }
    }

    private static func pcm16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        if buffer.format.commonFormat == .pcmFormatInt16,
           let channel = buffer.int16ChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: buffer.format.sampleRate,
                                         channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: buffer.format, to: target) else {
            return nil
        }

        let capacity = buffer.frameLength + 2048
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }

        if case .error = status { return nil }
        guard let channel = output.int16ChannelData?[0], output.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    /// Simpleng linear resampling (pang-voice lang; ginagamit kapag hindi 22050 ang TTS).
    private static func resampleLinear(_ input: [Int16], from: Double, to: Double) -> [Int16] {
        guard !input.isEmpty, from > 0, to > 0 else { return input }
        if abs(from - to) < 1 { return input }

        let ratio = to / from
        let count = Int(Double(input.count) * ratio)
        guard count > 0 else { return [] }

        var output = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) / ratio
            let lower = min(Int(position), input.count - 1)
            let upper = min(lower + 1, input.count - 1)
            let fraction = position - Double(lower)
            let value = Double(input[lower]) * (1 - fraction) + Double(input[upper]) * fraction
            output[index] = Int16(max(-32768, min(32767, value)))
        }
        return output
    }
}

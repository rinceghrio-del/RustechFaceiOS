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
    ///
    /// May dalawang subok: una hiwalay sa audio session ng app (`usesApplicationAudioSession = false`),
    /// tapos gamit ang session kung walang naibigay ang una. May mga iOS version na isa lang sa dalawa
    /// ang tumatawag sa buffer callback kapag aktibo ang mic/speech recognition.
    static func synthesize(text: String,
                           voice: AVSpeechSynthesisVoice?,
                           rate: Float = AVSpeechUtteranceDefaultSpeechRate,
                           pitch: Float = 1.0,
                           completion: @escaping (PcmAudio?) -> Void) {
        synthesizeOnce(text: text, voice: voice, rate: rate, pitch: pitch,
                       usesAppSession: false, timeout: 4.0) { audio in
            if let audio = audio {
                completion(audio)
                return
            }
            synthesizeOnce(text: text, voice: voice, rate: rate, pitch: pitch,
                           usesAppSession: true, timeout: 5.0, completion: completion)
        }
    }

    private static func synthesizeOnce(text: String,
                                       voice: AVSpeechSynthesisVoice?,
                                       rate: Float,
                                       pitch: Float,
                                       usesAppSession: Bool,
                                       timeout: TimeInterval,
                                       completion: @escaping (PcmAudio?) -> Void) {
        let box = SynthBox()
        let synth = AVSpeechSynthesizer()
        synth.usesApplicationAudioSession = usesAppSession
        box.synth = synth

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate
        utterance.pitchMultiplier = max(0.5, min(2.0, pitch))
        utterance.volume = 1.0

        let lock = NSLock()
        var collected: [Int16] = []
        var sourceRate: Double = 0
        var finished = false

        func makeAudio() -> PcmAudio? {
            var samples = collected
            if sourceRate > 0, abs(sourceRate - Double(espSampleRate)) >= 1 {
                samples = resampleLinear(samples, from: sourceRate, to: Double(espSampleRate))
            }
            return samples.isEmpty ? nil : PcmAudio(samples: samples, sampleRate: espSampleRate)
        }

        func finish(_ audio: PcmAudio?) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            DispatchQueue.main.async {
                box.synth = nil
                completion(audio)
            }
        }

        synth.write(utterance) { buffer in
            lock.lock()
            let alreadyDone = finished
            lock.unlock()
            if alreadyDone { return }

            // Ang huling callback ay zero-length. Kailangan munang i-cast sa
            // AVAudioPCMBuffer (ang AVAudioBuffer mismo ay walang frameLength).
            guard let pcmBuffer = buffer as? AVAudioPCMBuffer else { return }

            if pcmBuffer.frameLength == 0 {
                lock.lock()
                let audio = makeAudio()
                lock.unlock()
                finish(audio)
                return
            }

            if let part = pcm16(pcmBuffer) {
                lock.lock()
                collected.append(contentsOf: part)
                if sourceRate == 0 { sourceRate = pcmBuffer.format.sampleRate }
                lock.unlock()
            }
        }

        // Proteksyon: kung hindi dumating ang zero-length callback, huwag hayaang
        // mag-hang nang matagal bago mag-fallback sa boses ng phone o sa ikalawang subok.
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            lock.lock()
            if finished { lock.unlock(); return }
            let audio = makeAudio()
            lock.unlock()
            finish(audio)
            synth.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Test tone

    /// Simpleng sine tone para sa "Test tone (app → robot)".
    /// Wala itong TTS o ElevenLabs, kaya sinusukat nito ang TCP 8765 + speaker
    /// nang hiwalay sa speech synthesis.
    static func sineTone(seconds: Double = 0.9,
                         frequency: Double = 660,
                         amplitude: Double = 0.35) -> PcmAudio {
        let count = max(1, Int(Double(espSampleRate) * seconds))
        let amp = max(0.0, min(1.0, amplitude)) * 32000.0
        let fade = max(1, Int(Double(espSampleRate) * 0.03)) // 30 ms fade in/out
        var samples = [Int16](repeating: 0, count: count)

        for i in 0..<count {
            let phase = 2.0 * Double.pi * frequency * Double(i) / Double(espSampleRate)
            var envelope = 1.0
            if i < fade { envelope = Double(i) / Double(fade) }
            let remaining = count - i
            if remaining < fade { envelope = min(envelope, Double(remaining) / Double(fade)) }
            let value = sin(phase) * amp * envelope
            samples[i] = Int16(max(-32768, min(32767, value)))
        }
        return PcmAudio(samples: samples, sampleRate: espSampleRate)
    }

    // MARK: - Helpers

    /// WAV (16-bit mono, little-endian) para mapatugtog sa phone ang PCM na galing sa Google TTS.
    static func wavData(_ audio: PcmAudio) -> Data {
        var data = Data()

        func u32(_ value: UInt32) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        }
        func u16(_ value: UInt16) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }

        let pcm = audio.littleEndianData
        data.append(contentsOf: Array("RIFF".utf8))
        u32(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        u32(16)                                  // fmt chunk size
        u16(1)                                   // PCM
        u16(1)                                   // mono
        u32(UInt32(audio.sampleRate))
        u32(UInt32(audio.sampleRate * 2))        // byte rate
        u16(2)                                   // block align
        u16(16)                                  // bits per sample
        data.append(contentsOf: Array("data".utf8))
        u32(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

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

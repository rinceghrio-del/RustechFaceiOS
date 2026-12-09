import Foundation
import AVFoundation

/// Cloud speech-to-text (Whisper sa Groq) para sa **tumpak na Tagalog/Taglish**.
///
/// Bakit kailangan: ang iPhone ay walang Filipino (`fil-PH`) na speech recognizer.
/// Kapag `en-PH` ang gamit, English ang pinipilit niyang intindihin ang Tagalog,
/// kaya mali-mali ang naririnig. Ang Whisper (`language=tl`) ang ginagamit ng
/// Android app mo para dito.
///
/// Endpoint: https://api.groq.com/openai/v1/audio/transcriptions
/// Model:    whisper-large-v3 (tumpak) o whisper-large-v3-turbo (mabilis)
final class GroqAsr {

    static let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!

    /// Mga kilalang "multo" na isinusulat ng Whisper kapag ingay/katahimikan lang.
    private static let hallucinations = [
        "thank you for watching", "thanks for watching", "please subscribe",
        "subscribe to my channel", "subtitles by", "subtitle by", "amara org",
        "salamat sa panonood", "www", "you"
    ]

    /// Isang pangungusap (16 kHz mono s16le) -> text. Ang `message` ay para sa log.
    func transcribe(samples: [Int16],
                    sampleRate: Int,
                    apiKey: String,
                    model: String,
                    prompt: String,
                    completion: @escaping (String?, String?) -> Void) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            completion(nil, "walang Groq API key")
            return
        }
        guard sampleRate > 0, samples.count > 800 else {
            completion(nil, nil)
            return
        }

        let audio = PcmAudio(samples: samples, sampleRate: sampleRate)
        let wav = Pcm.wavData(audio)
        let boundary = "----RustechBoundary\(UUID().uuidString)"
        let body = multipartBody(boundary: boundary, wav: wav, model: model, prompt: prompt)

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                DispatchQueue.main.async { completion(nil, "error: \(error.localizedDescription)") }
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let raw = data ?? Data()

            guard code == 200 else {
                let text = String(data: raw, encoding: .utf8) ?? ""
                let short = text.count > 140 ? String(text.prefix(140)) : text
                let message: String
                switch code {
                case 401: message = "mali ang Groq API key (401)"
                case 429: message = "rate limit ng Groq (429) - hintay muna"
                default: message = "Groq error \(code): \(short)"
                }
                DispatchQueue.main.async { completion(nil, message) }
                return
            }

            guard let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                DispatchQueue.main.async { completion(nil, "hindi maintindihan ang sagot ng Groq") }
                return
            }
            let text = Self.filterResult(json)
            DispatchQueue.main.async { completion(text, nil) }
        }.resume()
    }

    // MARK: - Multipart

    private func multipartBody(boundary: String, wav: Data, model: String, prompt: String) -> Data {
        var body = Data()

        func put(_ string: String) {
            body.append(Data(string.utf8))
        }
        func field(_ name: String, _ value: String) {
            put("--\(boundary)\r\n")
            put("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            put("\(value)\r\n")
        }

        put("--\(boundary)\r\n")
        put("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n")
        put("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        put("\r\n")

        field("model", model)
        field("response_format", "verbose_json")
        field("temperature", "0")
        field("language", "tl")
        if !prompt.isEmpty {
            field("prompt", String(prompt.prefix(350)))
        }
        put("--\(boundary)--\r\n")
        return body
    }

    // MARK: - Filter

    /// Sinasala ang resulta kung mukhang ingay/katahimikan lang (tulad ng Android).
    private static func filterResult(_ json: [String: Any]) -> String? {
        let raw = (json["text"] as? String) ?? ""
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count < 2 { return nil }

        if let segments = json["segments"] as? [[String: Any]], !segments.isEmpty {
            var allSilent = true
            var logprobSum = 0.0
            var maxCompression = 0.0
            for segment in segments {
                let nsp = (segment["no_speech_prob"] as? NSNumber)?.doubleValue ?? 0
                let logprob = (segment["avg_logprob"] as? NSNumber)?.doubleValue ?? 0
                let compression = (segment["compression_ratio"] as? NSNumber)?.doubleValue ?? 0
                logprobSum += logprob
                maxCompression = max(maxCompression, compression)
                if !(nsp > 0.6 && logprob < -0.7) { allSilent = false }
            }
            let avg = logprobSum / Double(segments.count)
            if allSilent { return nil }
            if avg < -1.6 { return nil }
            if maxCompression > 2.6 { return nil }
        }

        let normalized = text.lowercased()
            .filter { $0.isLetter || $0.isNumber || $0.isWhitespace }
            .split(separator: " ")
            .joined(separator: " ")
        for ghost in hallucinations
        where normalized == ghost || (normalized.hasPrefix(ghost) && normalized.count < ghost.count + 12) {
            return nil
        }
        return text
    }
}

/// Nagko-convert ng mic buffer (hal. 48 kHz float) sa 16 kHz mono s16le
/// na hinihingi ng Whisper.
final class Downsampler {
    let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init?(input: AVAudioFormat) {
        guard let out = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: 16000,
                                      channels: 1,
                                      interleaved: true) else { return nil }
        guard let conv = AVAudioConverter(from: input, to: out) else { return nil }
        inputFormat = input
        outputFormat = out
        converter = conv
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 512
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return []
        }

        var error: NSError?
        var provided = false
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error,
              let channel = out.int16ChannelData,
              out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))
    }
}

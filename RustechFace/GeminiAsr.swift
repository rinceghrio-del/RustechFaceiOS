import Foundation

/// Cloud speech-to-text gamit ang **Gemini** (libreng API key mula sa AI Studio).
///
/// Alternatibo ito sa `GroqAsr` kapag ayaw gumana o walang Groq key.
/// Ipinapadala ang buong pangungusap (WAV, 16 kHz mono) bilang `inlineData`
/// at hinihinging i-transcribe sa Tagalog/Taglish.
///
/// Endpoint: https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent
/// Models:   gemini-2.5-flash (default), gemini-2.0-flash (fallback)
final class GeminiAsr {

    private static let models = ["gemini-2.5-flash", "gemini-2.0-flash"]

    /// Mga kilalang "multo" na isinusulat kapag ingay/katahimikan lang.
    private static let hallucinations = [
        "thank you for watching", "thanks for watching", "please subscribe",
        "subscribe to my channel", "subtitles by", "subtitle by", "amara org",
        "salamat sa panonood", "www", "you"
    ]

    /// Isang pangungusap (16 kHz mono s16le) -> text. Ang `message` ay para sa log.
    func transcribe(samples: [Int16],
                    sampleRate: Int,
                    apiKey: String,
                    prompt: String,
                    completion: @escaping (String?, String?) -> Void) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            completion(nil, "walang Gemini API key")
            return
        }
        guard sampleRate > 0, samples.count > 800 else {
            completion(nil, nil)
            return
        }

        let wav = Pcm.wavData(PcmAudio(samples: samples, sampleRate: sampleRate))
        let base64 = wav.base64EncodedString()

        var hint = "Transcribe the speech in this audio verbatim. "
        hint += "The speaker uses Tagalog or Taglish (Filipino). "
        hint += "Return ONLY the exact transcript, without quotes, labels, or explanation. "
        hint += "If there is no clear speech, return an empty string."
        if !prompt.isEmpty {
            hint += " Known words and commands: \(String(prompt.prefix(300)))"
        }

        attempt(modelIndex: 0, key: key, base64: base64, hint: hint, completion: completion)
    }

    // MARK: - Request

    private func attempt(modelIndex: Int,
                         key: String,
                         base64: String,
                         hint: String,
                         completion: @escaping (String?, String?) -> Void) {
        guard modelIndex < Self.models.count else {
            completion(nil, "walang available na Gemini model")
            return
        }
        let model = Self.models[modelIndex]

        var components = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")
        components?.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components?.url else {
            completion(nil, "maling Gemini URL")
            return
        }

        let parts: [[String: Any]] = [
            ["text": hint],
            ["inlineData": ["mimeType": "audio/wav", "data": base64]]
        ]
        var generation: [String: Any] = [
            "temperature": 0,
            "maxOutputTokens": 300
        ]
        // I-off ang "thinking" ng 2.5 Flash para mabilis ang transcription.
        if model.hasPrefix("gemini-2.5") {
            generation["thinkingConfig"] = ["thinkingBudget": 0]
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": generation
        ]

        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            completion(nil, "hindi mabuo ang Gemini request")
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async { completion(nil, "error: \(error.localizedDescription)") }
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let raw = data ?? Data()
            let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]

            if code != 200 {
                let apiMessage = self.errorMessage(json) ?? String(data: raw, encoding: .utf8) ?? ""
                let short = apiMessage.count > 160 ? String(apiMessage.prefix(160)) : apiMessage
                // Kung wala/deprecated ang model, subukan ang susunod.
                if code == 404 || (code == 400 && apiMessage.lowercased().contains("model")) {
                    self.attempt(modelIndex: modelIndex + 1, key: key, base64: base64, hint: hint, completion: completion)
                    return
                }
                let message: String
                switch code {
                case 400: message = "mali ang request/key ng Gemini (400): \(short)"
                case 401, 403: message = "hindi tinanggap ang Gemini key (\(code))"
                case 429: message = "rate limit ng Gemini (429) - hintay muna"
                default: message = "Gemini error \(code): \(short)"
                }
                DispatchQueue.main.async { completion(nil, message) }
                return
            }

            guard let json = json else {
                DispatchQueue.main.async { completion(nil, "hindi maintindihan ang sagot ng Gemini") }
                return
            }
            if let block = self.blockReason(json) {
                DispatchQueue.main.async { completion(nil, "na-block ng Gemini: \(block)") }
                return
            }
            let text = Self.clean(self.extractText(json))
            DispatchQueue.main.async { completion(text, nil) }
        }.resume()
    }

    // MARK: - Response parsing

    private func extractText(_ json: [String: Any]) -> String {
        guard let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ""
        }
        return parts.compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func blockReason(_ json: [String: Any]) -> String? {
        guard let feedback = json["promptFeedback"] as? [String: Any] else { return nil }
        return feedback["blockReason"] as? String
    }

    private func errorMessage(_ json: [String: Any]?) -> String? {
        guard let error = json?["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }

    private static func clean(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Alisin ang mga quotes o "Transcript:" na pwedeng idagdag ng model.
        for prefix in ["transcript:", "transcription:", "tagalog:"] {
            if text.lowercased().hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ "))
        if text.count < 2 { return nil }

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

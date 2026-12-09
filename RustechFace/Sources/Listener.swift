import Foundation
import AVFoundation
import Speech

// MARK: - Groq Whisper engine (VAD + cloud transcription)

/// "Alexa-style" na pakikinig: sariling VAD (noise floor + gate + pre-roll + AGC), tapos ipinapadala
/// ang pangungusap sa Groq Whisper. Pinakamaganda sa Taglish.
final class GroqMic {

    var onText: ((String, Int) -> Void)?       // text, latency ms
    var onInfo: ((String) -> Void)?
    var onSpeechStart: (() -> Void)?
    /// Peak level ng mic (0...1) para sa silence/mode detection.
    var onLevel: ((Float) -> Void)?
    var apiKey: () -> String = { "" }
    var model: () -> String = { "whisper-large-v3-turbo" }
    var language: () -> String = { "tl" }
    var prompt: () -> String = { "" }
    var hangoverFrames: () -> Int = { 26 }
    /// `"groq"` o `"gemini"` - aling cloud ASR ang gagamitin.
    var provider: () -> String = { "groq" }
    /// Gemini API key (libre sa AI Studio).
    var geminiKey: () -> String = { "" }
    var geminiModel: () -> String = { "gemini-2.5-flash" }

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private(set) var running = false
    private var paused = false

    // VAD state (audio thread lang)
    private let frameSize = 320
    private var carry: [Int16] = []
    private var pre: [[Int16]] = []
    private var utter: [Int16] = []
    private var inSpeech = false
    private var onset = 0
    private var hang = 0
    private var loudFrames = 0
    private var noiseFloor: Float = 40
    private var hpX1: Float = 0
    private var hpY1: Float = 0
    private var lastLevelSent = Date.distantPast

    // Cloud queue
    private let http: URLSession
    private let queue = DispatchQueue(label: "rustech.groq")
    private var pendingCount = 0
    private var blockedUntil: TimeInterval = 0
    private let stateLock = NSLock()

    init() {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 20
        http = URLSession(configuration: c)
    }

    func setPaused(_ p: Bool) {
        stateLock.lock()
        paused = p
        if p { resetVAD() }
        stateLock.unlock()
    }

    private func resetVAD() {
        carry.removeAll()
        pre.removeAll()
        utter.removeAll()
        inSpeech = false
        onset = 0
        hang = 0
        loudFrames = 0
        hpX1 = 0
        hpY1 = 0
    }

    func start() throws {
        if running { return }
        let input = engine.inputNode
        var inFormat = input.outputFormat(forBus: 0)
        if inFormat.sampleRate <= 0 || inFormat.channelCount == 0 {
            inFormat = input.inputFormat(forBus: 0)
        }
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "rustech", code: 1, userInfo: [NSLocalizedDescriptionKey: "walang mic input"])
        }
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "rustech", code: 3, userInfo: [NSLocalizedDescriptionKey: "hindi ma-convert ang mic format"])
        }
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            self?.handle(buffer: buffer, inRate: inFormat.sampleRate)
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        if !running { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        stateLock.lock()
        resetVAD()
        stateLock.unlock()
    }

    private func handle(buffer: AVAudioPCMBuffer, inRate: Double) {
        guard let conv = converter else { return }
        let ratio = 16000.0 / inRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var consumed = false
        var err: NSError? = nil
        conv.convert(to: outBuf, error: &err) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if err != nil { return }
        guard let ch = outBuf.int16ChannelData else { return }
        let n = Int(outBuf.frameLength)
        if n == 0 { return }
        let samples = Array(UnsafeBufferPointer(start: ch[0], count: n))

        // Ipaalam ang peak level para makapagpalit ng audio mode kapag tahimik.
        if let levelCB = onLevel, Date().timeIntervalSince(lastLevelSent) >= 0.2 {
            lastLevelSent = Date()
            var peak: Float = 0
            for s in samples {
                let v = abs(Float(s)) / 32767.0
                if v > peak { peak = v }
            }
            DispatchQueue.main.async { levelCB(peak) }
        }

        stateLock.lock()
        if paused {
            stateLock.unlock()
            return
        }
        carry.append(contentsOf: samples)
        var finished: [Int16]? = nil
        var started = false
        while carry.count >= frameSize {
            let frame = Array(carry.prefix(frameSize))
            carry.removeFirst(frameSize)
            let r = processFrame(frame)
            if r.started { started = true }
            if let f = r.finished { finished = f }
        }
        stateLock.unlock()

        if started { onSpeechStart?() }
        if let f = finished { submit(f) }
    }

    /// Ibinabalik kung nagsimula ang pangungusap at/o natapos (audio).
    private func processFrame(_ frame: [Int16]) -> (started: Bool, finished: [Int16]?) {
        // high-pass para sa pagsukat lang
        var sumSq: Float = 0
        for s in frame {
            let x = Float(s)
            let y = 0.97 * (hpY1 + x - hpX1)
            hpX1 = x
            hpY1 = y
            sumSq += y * y
        }
        let rms = (sumSq / Float(frame.count)).squareRoot()
        let threshold = max(90, noiseFloor * 2.5)
        let loud = rms > threshold

        if !inSpeech && !loud {
            noiseFloor = min(600, max(15, noiseFloor * 0.97 + rms * 0.03))
        }
        onset = loud ? onset + 1 : 0

        if !inSpeech {
            pre.append(frame)
            if pre.count > 15 { pre.removeFirst() }
            if onset >= 2 {
                inSpeech = true
                utter = pre.flatMap { $0 }
                pre.removeAll()
                hang = 0
                loudFrames = onset
                return (true, nil)
            }
            return (false, nil)
        }

        utter.append(contentsOf: frame)
        if loud {
            hang = 0
            loudFrames += 1
        } else {
            hang += 1
        }
        if hang >= hangoverFrames() || utter.count > 16000 * 15 {
            let done = utter
            let loudCount = loudFrames
            inSpeech = false
            utter.removeAll()
            pre.removeAll()
            onset = 0
            hang = 0
            loudFrames = 0
            if loudCount < 6 { return (false, nil) }   // ingay lang
            return (false, done)
        }
        return (false, nil)
    }

    // MARK: - Cloud

    private func normalizeGain(_ pcm: [Int16]) -> [Int16] {
        var sumSq: Double = 0
        var peak: Int = 1
        for s in pcm {
            let v = Int(s)
            sumSq += Double(v * v)
            peak = max(peak, abs(v))
        }
        let rms = max(1.0, (sumSq / Double(max(1, pcm.count))).squareRoot())
        var gain = 2800.0 / rms
        gain = min(gain, 12.0)
        gain = min(gain, 30000.0 / Double(peak))
        gain = max(gain, 1.0)
        if gain <= 1.01 { return pcm }
        return pcm.map { Int16(max(-32767.0, min(32767.0, Double($0) * gain))) }
    }

    static func wav(from pcm: [Int16], rate: Int) -> Data {
        var d = Data()
        let dataLen = pcm.count * 2
        func w32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func w16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!)
        w32(36 + dataLen)
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!)
        w32(16); w16(1); w16(1); w32(rate); w32(rate * 2); w16(2); w16(16)
        d.append("data".data(using: .ascii)!)
        w32(dataLen)
        pcm.withUnsafeBufferPointer { p in
            d.append(UnsafeBufferPointer(start: UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: UInt8.self), count: dataLen))
        }
        return d
    }

    private func submit(_ pcm: [Int16]) {
        if Date().timeIntervalSince1970 < blockedUntil { return }
        stateLock.lock()
        if pendingCount >= 3 {
            stateLock.unlock()
            onInfo?("☁ masyadong maraming nakapila - nilaktawan")
            return
        }
        pendingCount += 1
        stateLock.unlock()
        let boosted = normalizeGain(pcm)
        queue.async { [weak self] in
            self?.transcribe(boosted)
        }
    }

    private func transcribe(_ pcm: [Int16]) {
        defer {
            stateLock.lock()
            pendingCount = max(0, pendingCount - 1)
            stateLock.unlock()
        }
        if provider() == "gemini" {
            transcribeGemini(pcm)
        } else {
            transcribeGroq(pcm)
        }
    }

    private func transcribeGroq(_ pcm: [Int16]) {
        let key = apiKey().trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { onInfo?("☁ walang Groq API key"); return }
        let t0 = Date()
        let wav = GroqMic.wav(from: pcm, rate: 16000)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n".data(using: .utf8)!)
        field("model", model())
        field("response_format", "verbose_json")
        field("temperature", "0")
        let lang = language().trimmingCharacters(in: .whitespaces)
        if !lang.isEmpty { field("language", lang) }
        let pr = prompt().trimmingCharacters(in: .whitespacesAndNewlines)
        if !pr.isEmpty { field("prompt", pr) }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        http.dataTask(with: req) { [weak self] data, response, error in
            defer { sem.signal() }
            guard let self = self else { return }
            if let error = error {
                self.onInfo?("☁ error: \(error.localizedDescription)")
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let raw = String(data: data ?? Data(), encoding: .utf8) ?? ""
            if code != 200 {
                if code == 401 {
                    self.onInfo?("☁ mali ang Groq API key (401)")
                } else if code == 429 {
                    var wait = 10.0
                    if let h = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after"), let w = Double(h) { wait = w }
                    wait = min(120, max(2, wait))
                    self.blockedUntil = Date().timeIntervalSince1970 + wait
                    self.onInfo?("☁ rate limit ng Groq - hintay \(Int(wait))s")
                } else {
                    self.onInfo?("☁ Groq error \(code): \(raw.prefix(100))")
                }
                return
            }
            guard let d = data, let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                self.onInfo?("☁ hindi maintindihan ang sagot ng Groq")
                return
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let text = GroqMic.filterResult(json) ?? ""
            self.onText?(text, ms)
        }.resume()
        _ = sem.wait(timeout: .now() + 20)
    }

    // MARK: - Gemini ASR

    private func transcribeGemini(_ pcm: [Int16]) {
        let key = geminiKey().trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { onInfo?("☁ walang Gemini API key"); return }
        let t0 = Date()
        let wav = GroqMic.wav(from: pcm, rate: 16000)
        let base64 = wav.base64EncodedString()

        var hint = "Transcribe the speech in this audio verbatim. "
        hint += "The speaker uses Tagalog or Taglish (Filipino). "
        hint += "Return ONLY the exact transcript, without quotes, labels, or explanation. "
        hint += "If there is no clear speech, return an empty string."
        let pr = prompt().trimmingCharacters(in: .whitespacesAndNewlines)
        if !pr.isEmpty { hint += " Known words and commands: \(String(pr.prefix(300)))" }

        let models = [geminiModel(), "gemini-2.0-flash"]
        attemptGemini(models: models, index: 0, key: key, base64: base64, hint: hint, t0: t0)
    }

    private func attemptGemini(models: [String], index: Int, key: String,
                               base64: String, hint: String, t0: Date) {
        guard index < models.count else {
            onInfo?("☁ walang available na Gemini model")
            return
        }
        let model = models[index]
        var components = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")
        components?.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components?.url else {
            onInfo?("☁ maling Gemini URL")
            return
        }

        let parts: [[String: Any]] = [
            ["text": hint],
            ["inlineData": ["mimeType": "audio/wav", "data": base64]]
        ]
        var generation: [String: Any] = ["temperature": 0, "maxOutputTokens": 300]
        if model.hasPrefix("gemini-2.5") {
            generation["thinkingConfig"] = ["thinkingBudget": 0]
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": generation
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            onInfo?("☁ hindi mabuo ang Gemini request")
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload

        let sem = DispatchSemaphore(value: 0)
        http.dataTask(with: req) { [weak self] data, response, error in
            defer { sem.signal() }
            guard let self = self else { return }
            if let error = error {
                self.onInfo?("☁ Gemini error: \(error.localizedDescription)")
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let rawData = data ?? Data()
            let json = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any]

            if code != 200 {
                let apiMsg = ((json?["error"] as? [String: Any])?["message"] as? String)
                    ?? (String(data: rawData, encoding: .utf8) ?? "")
                let lower = apiMsg.lowercased()
                if (code == 404 || code == 400) && lower.contains("model") && index + 1 < models.count {
                    self.attemptGemini(models: models, index: index + 1, key: key,
                                       base64: base64, hint: hint, t0: t0)
                    return
                }
                if code == 429 {
                    self.blockedUntil = Date().timeIntervalSince1970 + 30
                    self.onInfo?("☁ rate limit ng Gemini - hintay 30s")
                } else if code == 401 || code == 403 {
                    self.onInfo?("☁ hindi tinanggap ang Gemini key (\(code))")
                } else {
                    self.onInfo?("☁ Gemini error \(code): \(apiMsg.prefix(100))")
                }
                return
            }

            guard let json = json else {
                self.onInfo?("☁ hindi maintindihan ang sagot ng Gemini")
                return
            }
            if let feedback = json["promptFeedback"] as? [String: Any],
               let block = feedback["blockReason"] as? String {
                self.onInfo?("☁ na-block ng Gemini: \(block)")
                return
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let text = GroqMic.cleanGemini(json) ?? ""
            self.onText?(text, ms)
        }.resume()
        _ = sem.wait(timeout: .now() + 25)
    }

    static func cleanGemini(_ json: [String: Any]) -> String? {
        guard let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }
        var text = parts.compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["transcript:", "transcription:", "tagalog:"] {
            if text.lowercased().hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ "))
        if text.count < 2 { return nil }
        let norm = TextUtil.normalizeHeard(text)
        for h in hallucinations {
            if norm == h || (norm.hasPrefix(h + " ") && norm.count < h.count + 12) { return nil }
        }
        return text
    }

    private static let hallucinations = [
        "thank you for watching", "thanks for watching", "please subscribe", "subscribe to my channel",
        "subtitles by", "subtitle by", "amara org", "salamat sa panonood", "www", "you"
    ]

    /// Sinasala ang mga "multo" ng Whisper (ingay/katahimikan).
    static func filterResult(_ json: [String: Any]) -> String? {
        let text = ((json["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count < 2 { return nil }
        if let segs = json["segments"] as? [[String: Any]], !segs.isEmpty {
            var allSilent = true
            var lpSum = 0.0
            var maxComp = 0.0
            for sg in segs {
                let nsp = (sg["no_speech_prob"] as? Double) ?? 0
                let lp = (sg["avg_logprob"] as? Double) ?? 0
                lpSum += lp
                maxComp = max(maxComp, (sg["compression_ratio"] as? Double) ?? 0)
                if !(nsp > 0.6 && lp < -0.7) { allSilent = false }
            }
            if allSilent { return nil }
            if lpSum / Double(segs.count) < -1.6 { return nil }
            if maxComp > 2.6 { return nil }
        }
        let norm = TextUtil.normalizeHeard(text)
        for h in hallucinations {
            if norm == h || (norm.hasPrefix(h + " ") && norm.count < h.count + 12) { return nil }
        }
        return text
    }
}

// MARK: - Apple Speech engine

final class AppleMic {

    var onFinal: (([String]) -> Void)?
    var onPartial: ((String) -> Void)?
    var onInfo: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var contextual: () -> [String] = { [] }
    var endpointSeconds: () -> Double = { 0.8 }

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private(set) var running = false
    private var paused = false
    private var generation = 0
    private var endpointTimer: Timer?
    private(set) var localeId = ""
    private var lastLevelSent = Date.distantPast

    static func pickLocale(english: Bool) -> Locale {
        let supported = Set(SFSpeechRecognizer.supportedLocales().map { $0.identifier.replacingOccurrences(of: "_", with: "-") })
        let order = english ? ["en-PH", "en-US"] : ["fil-PH", "tl-PH", "en-PH", "en-US"]
        for id in order where supported.contains(id) { return Locale(identifier: id) }
        return Locale(identifier: "en-US")
    }

    func start() throws {
        if running { return }
        let loc = AppleMic.pickLocale(english: SettingsStore.shared.isEnglish)
        localeId = loc.identifier
        recognizer = SFSpeechRecognizer(locale: loc)
        guard recognizer != nil else {
            throw NSError(domain: "rustech", code: 2, userInfo: [NSLocalizedDescriptionKey: "walang speech recognizer"])
        }
        let input = engine.inputNode
        var format = input.outputFormat(forBus: 0)
        if format.sampleRate <= 0 || format.channelCount == 0 {
            format = input.inputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "rustech", code: 4, userInfo: [NSLocalizedDescriptionKey: "walang mic input"])
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.lock.lock()
            let req = self.request
            self.lock.unlock()
            req?.append(buffer)

            if let levelCB = self.onLevel, Date().timeIntervalSince(self.lastLevelSent) >= 0.2 {
                self.lastLevelSent = Date()
                var peak: Float = 0
                let n = Int(buffer.frameLength)
                if let ch = buffer.floatChannelData {
                    for i in 0..<n {
                        let v = abs(ch[0][i])
                        if v > peak { peak = v }
                    }
                } else if let ch = buffer.int16ChannelData {
                    for i in 0..<n {
                        let v = abs(Float(ch[0][i])) / 32767.0
                        if v > peak { peak = v }
                    }
                }
                DispatchQueue.main.async { levelCB(peak) }
            }
        }
        engine.prepare()
        try engine.start()
        running = true
        beginTask()
    }

    func stop() {
        if !running { return }
        running = false
        DispatchQueue.main.async {
            self.endpointTimer?.invalidate()
            self.endpointTimer = nil
        }
        endTask()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    func setPaused(_ p: Bool) {
        if paused == p { return }
        paused = p
        if p {
            endTask()
        } else if running {
            beginTask()
        }
    }

    private func endTask() {
        lock.lock()
        generation += 1
        let t = task
        let r = request
        task = nil
        request = nil
        lock.unlock()
        r?.endAudio()
        t?.cancel()
    }

    private func beginTask() {
        guard running, !paused, let rec = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .unspecified
        req.contextualStrings = contextual()
        lock.lock()
        generation += 1
        let gen = generation
        request = req
        lock.unlock()

        let t = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            self.lock.lock()
            let current = (gen == self.generation)
            self.lock.unlock()
            if !current { return }

            if let result = result {
                let best = result.bestTranscription.formattedString
                if result.isFinal {
                    var cands: [String] = []
                    for tr in result.transcriptions.prefix(3) {
                        let s = tr.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty && !cands.contains(s) { cands.append(s) }
                    }
                    self.cancelEndpoint()
                    if !cands.isEmpty { self.onFinal?(cands) }
                    self.restartSoon(0.15)
                    return
                }
                if !best.isEmpty {
                    self.onPartial?(best)
                    self.scheduleEndpoint(gen: gen)
                }
            }
            if error != nil {
                self.cancelEndpoint()
                self.restartSoon(0.6)
            }
        }
        lock.lock()
        if gen == generation { task = t }
        lock.unlock()
    }

    private func scheduleEndpoint(gen: Int) {
        DispatchQueue.main.async {
            self.endpointTimer?.invalidate()
            self.endpointTimer = Timer.scheduledTimer(withTimeInterval: self.endpointSeconds(), repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.lock.lock()
                let ok = (gen == self.generation)
                let r = self.request
                self.lock.unlock()
                if ok { r?.endAudio() }
            }
        }
    }

    private func cancelEndpoint() {
        DispatchQueue.main.async {
            self.endpointTimer?.invalidate()
            self.endpointTimer = nil
        }
    }

    private func restartSoon(_ delay: Double) {
        endTask()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            if self.running && !self.paused { self.beginTask() }
        }
    }
}

// MARK: - MicManager

final class MicManager {

    var onCandidates: (([String]) -> Void)?
    var onPartial: ((String) -> Void)?
    var onInfo: ((String) -> Void)?
    var onSpeechStart: (() -> Void)?
    /// Peak level (0...1) para sa mic test sa Settings.
    var onLevel: ((Float) -> Void)?
    var whisperPrompt: () -> String = { "" }
    var contextual: () -> [String] = { [] }

    private let settings = SettingsStore.shared
    private let groq = GroqMic()
    private let apple = AppleMic()
    private(set) var activeEngine = ""
    var micModeName: String { return currentMode.rawValue }
    private var wantRunning = false
    private var paused = false
    private var retry = 0

    /// Sinusubukang audio modes (kapareho ng dating fix): measurement -> videoRecording -> default.
    private let micModes: [AVAudioSession.Mode] = [.measurement, .videoRecording, .default]
    private var modeIndex = 0
    private var lastLevel: Float = 0
    private var lastLoudAt = Date()
    private var silenceTimer: Timer?

    init() {
        groq.apiKey = { [weak self] in self?.settings.groqKey ?? "" }
        groq.model = { [weak self] in (self?.settings.groqAccurate ?? false) ? "whisper-large-v3" : "whisper-large-v3-turbo" }
        groq.language = { [weak self] in (self?.settings.isEnglish ?? false) ? "en" : "tl" }
        groq.prompt = { [weak self] in self?.whisperPrompt() ?? "" }
        groq.provider = { [weak self] in self?.settings.effectiveMicEngine == "gemini" ? "gemini" : "groq" }
        groq.geminiKey = { [weak self] in self?.settings.geminiKey ?? "" }
        groq.geminiModel = { "gemini-2.5-flash" }
        groq.hangoverFrames = { [weak self] in
            switch self?.settings.listenSpeed ?? 1 {
            case 0: return 18
            case 2: return 40
            default: return 26
            }
        }
        groq.onText = { [weak self] text, ms in
            guard let self = self else { return }
            if text.isEmpty { return }
            self.retry = 0
            self.onInfo?("☁ \(ms)ms: \"\(text)\"")
            self.onCandidates?([text])
        }
        groq.onInfo = { [weak self] msg in self?.onInfo?(msg) }
        groq.onSpeechStart = { [weak self] in self?.onSpeechStart?() }
        groq.onLevel = { [weak self] level in self?.handleLevel(level) }

        apple.contextual = { [weak self] in self?.contextual() ?? [] }
        apple.endpointSeconds = { [weak self] in
            switch self?.settings.listenSpeed ?? 1 {
            case 0: return 0.55
            case 2: return 1.2
            default: return 0.85
            }
        }
        apple.onPartial = { [weak self] t in self?.onPartial?(t) }
        apple.onFinal = { [weak self] cands in
            guard let self = self else { return }
            self.retry = 0
            self.onCandidates?(cands)
        }
        apple.onInfo = { [weak self] m in self?.onInfo?(m) }
        apple.onLevel = { [weak self] level in self?.handleLevel(level) }

        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if AVAudioSession.InterruptionType(rawValue: typeVal) == .ended {
                self.restart(reason: "natapos ang interruption")
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restart(reason: "media services reset")
        }
    }

    static func requestPermissions(completion: @escaping (Bool, Bool) -> Void) {
        AVAudioSession.sharedInstance().requestRecordPermission { micOK in
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async { completion(micOK, status == .authorized) }
            }
        }
    }

    private var currentMode: AVAudioSession.Mode {
        return micModes[min(modeIndex, micModes.count - 1)]
    }

    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: currentMode,
                          options: [.defaultToSpeaker, .allowBluetooth])
        try s.setActive(true, options: [])
    }

    func start() {
        guard AVAudioSession.sharedInstance().recordPermission == .granted else {
            onInfo?("walang mic permission - Settings > Rustech > Microphone")
            return
        }
        wantRunning = true
        modeIndex = 0
        startEngine()
    }

    private func startEngine() {
        stopEngines()
        do {
            try configureSession()
            let eng = settings.effectiveMicEngine
            let route = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType.rawValue ?? "wala"
            if eng == "groq" || eng == "gemini" {
                try groq.start()
                activeEngine = eng
                if eng == "gemini" {
                    onInfo?("engine: Gemini ASR • \(currentMode.rawValue) • mic \(route)")
                } else {
                    onInfo?("engine: Cloud Whisper (\(settings.groqAccurate ? "large-v3" : "turbo")) • \(currentMode.rawValue) • mic \(route)")
                }
            } else {
                if SFSpeechRecognizer.authorizationStatus() != .authorized {
                    onInfo?("walang Speech permission - Settings > Rustech > Speech Recognition")
                }
                try apple.start()
                activeEngine = "apple"
                onInfo?("engine: Apple Speech (\(apple.localeId)) • \(currentMode.rawValue) • mic \(route)")
            }
            retry = 0
            if paused { setPaused(true) }
            startSilenceMonitor()
        } catch {
            activeEngine = ""
            stopEngines()
            onInfo?("mic error: \(error.localizedDescription)")
            if nextMicMode() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self, self.wantRunning else { return }
                    self.startEngine()
                }
            } else {
                scheduleRetry()
            }
        }
    }

    /// `true` kung may susunod pang audio mode.
    @discardableResult
    private func nextMicMode() -> Bool {
        if modeIndex + 1 < micModes.count {
            modeIndex += 1
            onInfo?("mic: sinusubukan ang mode \(currentMode.rawValue)")
            return true
        }
        return false
    }

    private func handleLevel(_ level: Float) {
        lastLevel = level
        if level > 0.01 { lastLoudAt = Date() }
        onLevel?(level)
    }

    /// Kapag halos walang tunog sa loob ng 8s, magpalit ng audio mode.
    private func startSilenceMonitor() {
        silenceTimer?.invalidate()
        lastLoudAt = Date()
        lastLevel = 0
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.wantRunning, !self.paused, !self.activeEngine.isEmpty else { return }
            if Date().timeIntervalSince(self.lastLoudAt) >= 6.0 {
                if self.nextMicMode() {
                    self.startEngine()
                } else {
                    self.onInfo?("mic: tahimik sa lahat ng mode - check permission/hardware")
                    self.silenceTimer?.invalidate()
                    self.silenceTimer = nil
                }
            }
        }
    }

    private func scheduleRetry() {
        if !wantRunning { return }
        retry += 1
        // Ulit-ulitin hanggang gumana (hal. kapag late nag-init ang audio route).
        let delay = min(8.0, 1.0 + Double(retry) * 0.75)
        if retry <= 3 || retry % 5 == 0 {
            onInfo?("mic retry \(retry) (\(currentMode.rawValue))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.wantRunning else { return }
            self.modeIndex = 0
            self.startEngine()
        }
    }

    private func stopEngines() {
        groq.stop()
        apple.stop()
    }

    func stop() {
        wantRunning = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        retry = 0
        stopEngines()
        activeEngine = ""
    }

    func restart(reason: String) {
        if !wantRunning {
            // Hal. binigyan na ng permission sa Settings habang bukas ang app.
            start()
            return
        }
        onInfo?("restart mic (\(reason))")
        modeIndex = 0
        retry = 0
        startEngine()
    }

    func setPaused(_ p: Bool) {
        paused = p
        if !p { lastLoudAt = Date() }
        groq.setPaused(p)
        apple.setPaused(p)
    }
}

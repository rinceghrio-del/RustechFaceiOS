import Foundation
import AVFoundation

/// TTS: ElevenLabs (kung naka-ON at may API key) na may awtomatikong fallback sa lokal na
/// iOS TTS (fil-PH kung meron).
///
/// Dalawa ang output:
///   - phone speaker (default) - AVAudioPlayer / AVSpeechSynthesizer
///   - robot speaker (Phase 2B) - ElevenLabs MP3 o lokal na TTS -> 22050 Hz PCM -> TCP 8765 (RVOX)
///
/// Lahat ng method ay tinatawag sa main thread.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {

    var onSpeakingChanged: ((Bool) -> Void)?
    var onLog: ((String, String) -> Void)?

    private let settings: Settings
    private let synth = AVSpeechSynthesizer()
    private let espVoice = EspVoiceClient()
    private var robotWatchdog: DispatchWorkItem?
    private var player: AVAudioPlayer?
    private var playerURL: URL?
    private var currentUtterance: AVSpeechUtterance?
    private var remotePending = false
    private var robotPending = false
    private var speaking = false
    private var token = 0
    private var espBlockedUntil = Date.distantPast
    /// Callback para sa "Test PCM sa robot" - para may makikitang resulta sa Settings.
    private var robotTestResult: ((String) -> Void)?

    init(settings: Settings) {
        self.settings = settings
        super.init()
        synth.delegate = self
    }

    var isSpeaking: Bool { speaking }

    // MARK: - Public

    func speak(_ phrase: String) {
        guard settings.appTtsEnabled else { return }
        let clean = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        stopAll()
        token += 1

        if settings.robotVoice && Date() >= espBlockedUntil {
            startRobotSpeech(clean, token: token)
            return
        }
        if settings.robotVoice {
            onLog?("ESP voice", "naka-pause muna ang robot voice - boses ng phone")
        }
        startPhoneSpeech(clean, token: token)
    }

    /// Para sa "Test PCM" button - pilitin ang robot speaker kahit naka-OFF ang setting.
    func testRobotVoice(done: ((String) -> Void)? = nil) {
        stopAll()
        token += 1
        robotTestResult = done
        startRobotSpeech("Kumusta! Ito ang boses ng RUSTECH robot.", token: token)
    }

    /// Test na WALANG TTS/ElevenLabs: app-generated tone lang ang ipinapadala sa TCP 8765.
    /// Ito ang nagsasabi kung ang network/firmware/wiring ang problema (hindi ang synthesis).
    func testRobotTone(done: ((String) -> Void)? = nil) {
        stopAll()
        token += 1
        robotTestResult = done
        robotPending = true
        refreshSpeakingState()

        let t = token
        let tone = Pcm.sineTone()
        onLog?("ESP voice", "test tone 660 Hz → \(settings.hostOnly):8765")
        sendPcmToRobot(tone.littleEndianData, sampleRate: tone.sampleRate,
                       text: "", token: t, useEleven: false, attempt: 0)

        let item = DispatchWorkItem { [weak self] in
            guard let self = self, t == self.token, self.robotPending else { return }
            self.robotPending = false
            self.finishRobotTest("⌛ Walang sagot sa tone test. Check ang TCP 8765 / WiFi.")
            self.refreshSpeakingState()
        }
        robotWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: item)
    }

    // MARK: - Routing

    private func startPhoneSpeech(_ text: String, token t: Int) {
        activateSession()
        if let key = elevenKey() {
            speakEleven(text, apiKey: key, token: t)
        } else if settings.freeTagalogVoice {
            speakGoogle(text, token: t)
        } else {
            speakLocal(text)
        }
    }

    /// Siguraduhing aktibo at nakasaksak sa speaker ang audio session bago magsalita.
    /// Kailangan ito pagkatapos ng permission dialog, tawag, o pagbabalik mula background -
    /// kung hindi, puwedeng tahimik lang ang TTS (o sa earpiece lumabas).
    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default,
                                  options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
    }

    private func elevenKey() -> String? {
        let key = settings.elevenKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return (settings.elevenEnabled && !key.isEmpty) ? key : nil
    }

    private func elevenVoice() -> String {
        let trimmed = settings.elevenVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Settings.defaultVoiceId : trimmed
    }

    // MARK: - ESP32 voice (TCP 8765)

    private func startRobotSpeech(_ text: String, token t: Int) {
        robotPending = true
        refreshSpeakingState()
        armRobotWatchdog(text: text, token: t, useEleven: elevenKey() != nil)

        if let key = elevenKey() {
            onLog?("ESP voice", "gumagawa ng boses (ElevenLabs) ...")
            fetchElevenAudio(text, apiKey: key, timeout: 5) { [weak self] data in
                guard let self = self, t == self.token else { return }
                guard let data = data else {
                    self.onLog?("ESP voice", "walang sagot ang ElevenLabs - lokal na TTS")
                    self.synthesizeAndSend(text, token: t, useEleven: true)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let audio = Pcm.decodeMP3(data)
                    DispatchQueue.main.async {
                        guard t == self.token else { return }
                        if let audio = audio {
                            self.dispatchToRobot(audio, text: text, token: t, useEleven: true)
                        } else {
                            self.synthesizeAndSend(text, token: t, useEleven: true)
                        }
                    }
                }
            }
        } else if settings.freeTagalogVoice {
            onLog?("ESP voice", "gumagawa ng boses (Google Tagalog) ...")
            fetchGooglePcm(text) { [weak self] audio in
                guard let self = self, t == self.token else { return }
                guard let audio = audio else {
                    self.onLog?("ESP voice", "bigo ang Google TTS - lokal na TTS")
                    self.synthesizeAndSend(text, token: t, useEleven: false)
                    return
                }
                self.dispatchToRobot(audio, text: text, token: t, useEleven: false)
            }
        } else {
            onLog?("ESP voice", "gumagawa ng boses (lokal na TTS) ...")
            synthesizeAndSend(text, token: t, useEleven: false)
        }
    }

    /// Kung hindi matapos ang synthesis/pagpapadala (hal. hang ang ESP32), huwag hayaang
    /// manatiling "nagsasalita" ang app nang walang hanggan - lumipat sa boses ng phone.
    private func armRobotWatchdog(text: String, token t: Int, useEleven: Bool) {
        robotWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, t == self.token, self.robotPending else { return }
            self.robotPending = false
            self.espBlockedUntil = Date().addingTimeInterval(10)
            self.finishRobotTest("⌛ Masyadong matagal ang robot voice. Boses muna sa phone.")
            self.fallbackToPhone(text, useEleven: useEleven, reason: "masyadong matagal ang robot voice")
        }
        robotWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: item)
    }

    private func synthesizeAndSend(_ text: String, token t: Int, useEleven: Bool) {
        activateSession()
        Pcm.synthesize(text: text, voice: pickVoice()) { [weak self] audio in
            guard let self = self, t == self.token else { return }
            guard let audio = audio else {
                self.robotPending = false
                self.espBlockedUntil = Date().addingTimeInterval(30)
                self.finishRobotTest("❌ Walang nagawang audio para sa robot. Boses muna sa phone.")
                self.fallbackToPhone(text, useEleven: useEleven, reason: "walang nagawang audio")
                return
            }
            self.dispatchToRobot(audio, text: text, token: t, useEleven: useEleven)
        }
    }

    private func dispatchToRobot(_ audio: PcmAudio, text: String, token t: Int, useEleven: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let normalized = Pcm.normalize(audio.samples)
            let data = PcmAudio(samples: normalized, sampleRate: audio.sampleRate).littleEndianData
            let rate = audio.sampleRate

            DispatchQueue.main.async {
                guard t == self.token else { return }
                let seconds = Double(data.count) / (Double(rate) * 2.0)
                self.onLog?("ESP voice", String(format: "PCM %.1f KB, %.1fs → %@:8765",
                                               Double(data.count) / 1024.0, seconds,
                                               self.settings.hostOnly))
                self.sendPcmToRobot(data, sampleRate: rate, text: text, token: t, useEleven: useEleven, attempt: 0)
            }
        }
    }

    private func sendPcmToRobot(_ pcm: Data,
                                sampleRate: Int,
                                text: String,
                                token t: Int,
                                useEleven: Bool,
                                attempt: Int) {
        espVoice.send(host: settings.hostOnly, pcm: pcm, sampleRate: sampleRate) { [weak self] outcome in
            guard let self = self, t == self.token else { return }

            switch outcome {
            case .done:
                self.robotWatchdog?.cancel()
                self.robotWatchdog = nil
                self.robotPending = false
                self.espBlockedUntil = Date.distantPast
                self.finishRobotTest("✅ Tumunog sa robot speaker.")
                self.onLog?("ESP voice", "✅ tapos sa robot")
                self.refreshSpeakingState()

            case .notStarted(let reason, let connected):
                if !connected {
                    // Talagang hindi maabot ang ESP32 - boses ng phone muna, subukan ulit pagkalipas ng 30s.
                    self.espBlockedUntil = Date().addingTimeInterval(30)
                    self.robotPending = false
                    self.finishRobotTest("❌ Hindi maabot ang ESP32 voice (\(reason)). Boses muna sa phone.")
                    self.fallbackToPhone(text, useEleven: useEleven,
                                         reason: "hindi maabot ang ESP32 voice (\(reason))")
                } else if attempt < 2 {
                    // Nakakonekta pero busy - ulitin.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        guard let self = self, t == self.token else { return }
                        self.sendPcmToRobot(pcm, sampleRate: sampleRate, text: text,
                                            token: t, useEleven: useEleven, attempt: attempt + 1)
                    }
                } else {
                    // Naabot ang ESP32 pero hindi natanggap ang RVOX (hal. lumang firmware).
                    // Huwag hayaang tahimik ang app - lumipat sa boses ng phone.
                    self.finishRobotTest("❌ Naabot ang ESP32 pero hindi tumanggap ng RVOX (\(reason)). Boses muna sa phone.")
                    self.fallbackToPhone(text, useEleven: useEleven,
                                         reason: "hindi sinuportahan ng robot voice (\(reason))")
                }

            case .interrupted(let reason):
                self.robotWatchdog?.cancel()
                self.robotWatchdog = nil
                self.robotPending = false
                self.finishRobotTest("⚠️ Naputol ang robot voice: \(reason)")
                self.onLog?("ESP voice", "naputol: \(reason)")
                self.refreshSpeakingState()
            }
        }
    }

    private func fallbackToPhone(_ text: String, useEleven: Bool, reason: String) {
        robotWatchdog?.cancel()
        robotWatchdog = nil
        robotPending = false
        onLog?("ESP voice", "\(reason) - gamit muna ang boses ng phone")
        activateSession()
        if useEleven, let key = elevenKey() {
            speakEleven(text, apiKey: key, token: token)
        } else {
            speakLocal(text)
        }
    }

    /// Isang beses lang i-report ang resulta ng "Test PCM sa robot".
    private func finishRobotTest(_ message: String) {
        guard let done = robotTestResult else { return }
        robotTestResult = nil
        done(message)
    }

    // MARK: - Libreng Tagalog TTS (Google Translate voice)

    /// Walang Filipino voice ang iPhone (`AVSpeechSynthesisVoice`), kaya ang lokal na TTS
    /// ay English ang bigkas sa Tagalog ("foreigner" accent). Ito ang libreng Tagalog voice
    /// kapag walang ElevenLabs API key.
    private func speakGoogle(_ text: String, token t: Int) {
        remotePending = true
        refreshSpeakingState()
        onLog?("Google TTS", "gumagawa ng boses ...")

        fetchGooglePcm(text) { [weak self] audio in
            guard let self = self, t == self.token else { return }
            self.remotePending = false
            guard let audio = audio else {
                self.onLog?("Google TTS", "bigo - lokal na TTS (English accent)")
                self.speakLocal(text)
                return
            }
            self.playPcm(audio, text: text, token: t)
        }
    }

    private func playPcm(_ audio: PcmAudio, text: String, token t: Int) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rustech-tts-\(UUID().uuidString).wav")
        do {
            try Pcm.wavData(audio).write(to: url)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.volume = 1.0
            p.prepareToPlay()
            playerURL = url
            player = p
            p.play()
            refreshSpeakingState()
        } catch {
            onLog?("Google TTS", "playback error: \(error.localizedDescription)")
            speakLocal(text)
        }
    }

    /// Hinahati ang mahabang linya dahil ~200 characters lang ang limit ng Google TTS.
    private func googleChunks(_ text: String, maxLength: Int = 180) -> [String] {
        var result: [String] = []
        var current = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            let w = String(word)
            if current.isEmpty {
                current = w
            } else if current.count + 1 + w.count <= maxLength {
                current += " " + w
            } else {
                result.append(current)
                current = w
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private func fetchGooglePcm(_ text: String, completion: @escaping (PcmAudio?) -> Void) {
        // Cache: ang mga sagot ay paulit-ulit (hal. "Opo", "Sige") - para hindi
        // maghintay ng network bawat beses.
        if let cached = readGoogleCache(text) {
            completion(cached)
            return
        }

        let parts = googleChunks(text)
        guard !parts.isEmpty else {
            completion(nil)
            return
        }

        var samples: [Int16] = []
        var rate = Pcm.espSampleRate

        func next(_ index: Int) {
            guard index < parts.count else {
                guard !samples.isEmpty else { completion(nil); return }
                let audio = PcmAudio(samples: samples, sampleRate: rate)
                writeGoogleCache(text, audio)
                completion(audio)
                return
            }
            fetchGoogleChunk(parts[index]) { data in
                guard let data = data, data.count > 512 else {
                    completion(nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let audio = Pcm.decodeMP3(data)
                    DispatchQueue.main.async {
                        guard let audio = audio else {
                            completion(nil)
                            return
                        }
                        samples.append(contentsOf: audio.samples)
                        rate = audio.sampleRate
                        next(index + 1)
                    }
                }
            }
        }
        next(0)
    }

    private func fetchGoogleChunk(_ text: String, completion: @escaping (Data?) -> Void) {
        var comps = URLComponents(string: "https://translate.google.com/translate_tts")
        comps?.queryItems = [
            URLQueryItem(name: "ie", value: "UTF-8"),
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "tl", value: "tl"),          // Filipino/Tagalog
            URLQueryItem(name: "client", value: "tw-ob"),
            URLQueryItem(name: "ttsspeed", value: "1")
        ]
        guard let url = comps?.url else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { data, response, error in
            let ok = error == nil
                && (response as? HTTPURLResponse)?.statusCode == 200
                && (data?.count ?? 0) > 512
            DispatchQueue.main.async { completion(ok ? data : nil) }
        }.resume()
    }

    // MARK: - Google TTS cache (mabilis ang paulit-ulit na sagot)

    private func googleCacheDir() -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tts-google", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    private func googleCacheURL(_ text: String) -> URL? {
        guard let dir = googleCacheDir() else { return nil }
        return dir.appendingPathComponent(Self.hash(text + "|tl") + ".pcm")
    }

    private func readGoogleCache(_ text: String) -> PcmAudio? {
        guard let url = googleCacheURL(text),
              let data = try? Data(contentsOf: url),
              data.count > 8 else { return nil }
        let b = [UInt8](data.prefix(4))
        let rate = Int(b[0]) | (Int(b[1]) << 8) | (Int(b[2]) << 16) | (Int(b[3]) << 24)
        guard rate > 0 else { return nil }
        let pcm = data.dropFirst(4)
        let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard !samples.isEmpty else { return nil }
        return PcmAudio(samples: samples, sampleRate: rate)
    }

    private func writeGoogleCache(_ text: String, _ audio: PcmAudio) {
        guard let url = googleCacheURL(text) else { return }
        var data = Data()
        let rate = UInt32(audio.sampleRate)
        data.append(UInt8(rate & 0xFF))
        data.append(UInt8((rate >> 8) & 0xFF))
        data.append(UInt8((rate >> 16) & 0xFF))
        data.append(UInt8((rate >> 24) & 0xFF))
        data.append(audio.littleEndianData)
        try? data.write(to: url)
    }

    // MARK: - ElevenLabs (phone)

    private func speakEleven(_ text: String, apiKey: String, token t: Int) {
        remotePending = true
        refreshSpeakingState()

        let voice = elevenVoice()

        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voice)") else {
            remotePending = false
            onLog?("ElevenLabs TTS", "Mali ang voice ID - fallback sa lokal na TTS")
            speakLocal(text)
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "text": text,
            "model_id": "eleven_multilingual_v2",
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self, t == self.token else { return }
                self.remotePending = false

                if let error = error {
                    self.onLog?("ElevenLabs TTS", "HTTP FAILED: \(error.localizedDescription) - fallback sa lokal na TTS")
                    self.speakLocal(text)
                    return
                }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data = data, !data.isEmpty else {
                    self.onLog?("ElevenLabs TTS", "HTTP \(code) - fallback sa lokal na TTS")
                    self.speakLocal(text)
                    return
                }
                do {
                    let p = try AVAudioPlayer(data: data)
                    p.delegate = self
                    p.volume = 1.0
                    p.prepareToPlay()
                    self.player = p
                    p.play()
                    self.refreshSpeakingState()
                } catch {
                    self.onLog?("ElevenLabs TTS", "Playback error: \(error.localizedDescription) - fallback sa lokal na TTS")
                    self.speakLocal(text)
                }
            }
        }.resume()
    }

    /// Kinukuha ang MP3 (may cache para hindi muli-muling magbayad ng quota sa parehong linya).
    private func fetchElevenAudio(_ text: String,
                                  apiKey: String,
                                  timeout: TimeInterval = 8,
                                  completion: @escaping (Data?) -> Void) {
        if let cached = readCache(text) {
            completion(cached)
            return
        }

        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(elevenVoice())") else {
            completion(nil)
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "text": text,
            "model_id": "eleven_multilingual_v2",
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            var audio: Data? = nil
            if error == nil,
               let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               let data = data, !data.isEmpty {
                audio = data
                self?.writeCache(text, data)
            }
            DispatchQueue.main.async { completion(audio) }
        }.resume()
    }

    private func readCache(_ text: String) -> Data? {
        try? Data(contentsOf: cacheURL(text))
    }

    private func writeCache(_ text: String, _ data: Data) {
        try? data.write(to: cacheURL(text))
    }

    private func cacheURL(_ text: String) -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("eleven", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let key = Self.hash(text + "|" + elevenVoice())
        return directory.appendingPathComponent("\(key).mp3")
    }

    private static func hash(_ string: String) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            value = (value ^ UInt64(byte)) &* 0x100000001b3
        }
        return String(value, radix: 16)
    }

    // MARK: - Local TTS

    private func pickVoice() -> AVSpeechSynthesisVoice? {
        for code in ["fil-PH", "en-PH", "en-US"] {
            if let v = AVSpeechSynthesisVoice(language: code) { return v }
        }
        return nil
    }

    private func speakLocal(_ text: String) {
        activateSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = pickVoice()
        utterance.volume = 1.0
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        currentUtterance = utterance
        refreshSpeakingState()
        synth.speak(utterance)
    }

    // MARK: - State

    private func stopAll() {
        robotWatchdog?.cancel()
        robotWatchdog = nil
        robotTestResult = nil
        remotePending = false
        robotPending = false
        currentUtterance = nil
        synth.stopSpeaking(at: .immediate)
        player?.stop()
        player = nil
        removePlayerFile()
        espVoice.cancel()
        refreshSpeakingState()
    }

    private func removePlayerFile() {
        if let url = playerURL {
            try? FileManager.default.removeItem(at: url)
            playerURL = nil
        }
    }

    private func refreshSpeakingState() {
        let now = (currentUtterance != nil) || remotePending || robotPending || (player != nil)
        if now != speaking {
            speaking = now
            onSpeakingChanged?(now)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if utterance === self.currentUtterance { self.currentUtterance = nil }
            self.refreshSpeakingState()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if utterance === self.currentUtterance { self.currentUtterance = nil }
            self.refreshSpeakingState()
        }
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            if p === self.player {
                self.player = nil
                self.removePlayerFile()
            }
            self.refreshSpeakingState()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ p: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            if p === self.player {
                self.player = nil
                self.removePlayerFile()
            }
            self.refreshSpeakingState()
        }
    }
}

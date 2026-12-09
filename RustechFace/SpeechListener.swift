import Foundation
import Speech
import AVFoundation

/// Voice input.
///
/// Dalawang engine:
///  - **Cloud (Groq Whisper)** kapag may Groq API key at naka-ON ang `cloudAsr`.
///    Ito ang tumpak sa Tagalog/Taglish (walang Filipino voice ang Apple).
///  - **Lokal (Apple Speech)** kung walang key - mabilis pero English ang
///    pag-intindi sa Tagalog.
///
/// Tuloy-tuloy na nakikinig; kapag natahimik, ibinibigay ang narinig bilang isang utterance.
/// Lahat ng callback ay sa main thread.
final class SpeechListener {

    var onUtterance: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    /// Live na naririnig (partial transcript) - para makita kung gumagana ang mic.
    var onPartial: ((String) -> Void)?
    /// Lakas ng tunog na pumapasok sa mic (0...1) - para makita kung may audio talaga.
    var onLevel: ((Float) -> Void)?
    /// Bagong utterance na binibigkas (bago pa ang partial) - para i-reset ang fast trigger.
    var onUtteranceStart: (() -> Void)?
    /// Prompt para sa Whisper (mga trigger ng utos) - mas tama ang mga custom na salita.
    var promptProvider: (() -> String)?

    private let settings: Settings?
    private let engine = AVAudioEngine()
    private let groq = GroqAsr()
    private let gemini = GeminiAsr()

    // Lokal (Apple Speech)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Kailangang i-retain ang recognizer habang tumatakbo ang task.
    private var recognizer: SFSpeechRecognizer?
    private let lock = NSLock()
    private var silenceTimer: Timer?
    private var lastText = ""

    // Cloud (Groq Whisper)
    private var cloudActive = false
    private var cloudDown: Downsampler?
    private var cloudSpeech = false
    private var cloudUtterance: [Int16] = []
    private var cloudPreroll: [Int16] = []
    private var cloudSilence = 0
    private var cloudPending = 0
    private var cloudStatusShown = false
    private var cloudPrompt = ""
    /// Naka-capture sa main thread para hindi na basahin ang Settings mula sa audio thread.
    private var cloudModel = "whisper-large-v3"
    private var cloudKey = ""
    /// `"groq"` o `"gemini"`
    private var cloudProvider = "groq"

    // Shared
    private var generation = 0
    private var running = false
    private var paused = false
    private var tapInstalled = false
    private var tapFormat: AVAudioFormat?
    private var lastLocaleUsed = ""
    private var lastErrorText = ""
    private var retryScheduled = false
    private var peakLevel: Float = 0
    private var heardAnything = false
    private var taskStartedAt = Date()
    private var cycleTimer: Timer?
    private var diagTimer: Timer?
    private var lastLevel = Date.distantPast
    /// Sunod-sunod na sinusubukang audio mode.
    private let micModes: [AVAudioSession.Mode] = [.measurement, .videoRecording, .default]
    private var modeIndex = 0
    private var silentTicks = 0
    private var loggedNoTranscript = false
    private var loggedAllModes = false

    init(settings: Settings? = nil) {
        self.settings = settings
    }

    /// Totoong gumagana ba ang cloud ASR ngayon?
    private var useCloud: Bool {
        settings?.activeCloudProvider != nil
    }

    func start() {
        guard !running else { return }
        running = true
        paused = false
        modeIndex = 0
        loggedAllModes = false
        beginListening()
    }

    /// Pagkatapos baguhin ang Groq key sa Settings - agad na magpalit ng engine.
    func restart() {
        pause()
        running = true
        paused = false
        beginListening()
    }

    func pause() {
        paused = true
        silenceTimer?.invalidate()
        silenceTimer = nil
        stopTimers()
        endCloudUtterance(force: true)
        generation += 1
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()
        lastText = ""
        peakLevel = 0
        onPartial?("")
        onLevel?(0)
        stopEngine()
    }

    func resume() {
        guard running else { return }
        paused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.beginListening()
        }
    }

    // MARK: - Dispatch

    private func beginListening() {
        guard running, !paused else { return }

        if useCloud {
            // Kung may lokal na task pa, isara bago mag-cloud.
            task?.cancel()
            task = nil
            lock.lock(); request?.endAudio(); request = nil; lock.unlock()
            startCloudSession()
            return
        }

        if cloudActive { endCloudUtterance(force: true) }
        guard task == nil else { return }
        beginLocalListening()
    }

    // MARK: - Lokal (Apple Speech)

    private func pickRecognizer() -> (SFSpeechRecognizer, Bool)? {
        for code in ["fil-PH", "en-PH", "en-US"] {
            if let r = SFSpeechRecognizer(locale: Locale(identifier: code)), r.isAvailable {
                if code != lastLocaleUsed {
                    lastLocaleUsed = code
                    onStatus?("Mic: nakikinig sa \(code)")
                }
                return (r, false)
            }
        }
        for code in ["fil-PH", "en-PH", "en-US"] {
            if let r = SFSpeechRecognizer(locale: Locale(identifier: code)),
               r.supportsOnDeviceRecognition {
                let tag = code + "-offline"
                if tag != lastLocaleUsed {
                    lastLocaleUsed = tag
                    onStatus?("Mic: offline mode (\(code))")
                }
                return (r, true)
            }
        }
        return nil
    }

    private func beginLocalListening() {
        guard running, !paused, task == nil, !useCloud else { return }
        guard let picked = pickRecognizer() else {
            onStatus?("Walang speech recognizer (kailangan ng internet?)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in self?.beginListening() }
            return
        }
        let recognizer = picked.0
        onUtteranceStart?()

        generation += 1
        let gen = generation
        heardAnything = false
        peakLevel = 0
        silentTicks = 0
        loggedNoTranscript = false
        taskStartedAt = Date()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = picked.1
        req.taskHint = .dictation
        lock.lock(); request = req; lock.unlock()

        self.recognizer = recognizer
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, gen == self.generation else { return }
                if let result = result {
                    self.lastText = result.bestTranscription.formattedString
                    self.lastErrorText = ""
                    if !self.lastText.isEmpty { self.heardAnything = true }
                    self.onPartial?(self.lastText)
                    if result.isFinal {
                        self.finishUtterance()
                    } else {
                        self.armSilenceTimer()
                    }
                } else if let error = error {
                    self.reportSpeechError(error)
                    self.finishUtterance()
                }
            }
        }

        startEngineIfNeeded()
        startLocalTimers()
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            self?.finishUtterance()
        }
    }

    private func finishUtterance() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        stopTimers()

        let text = lastText.trimmingCharacters(in: .whitespacesAndNewlines)
        lastText = ""
        peakLevel = 0
        onPartial?("")
        onLevel?(0)

        generation += 1
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()

        if !text.isEmpty { onUtterance?(text) }

        let delay: TimeInterval = text.isEmpty ? 0.35 : 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.beginListening()
        }
    }

    // MARK: - Cloud (Groq Whisper)

    private func startCloudSession() {
        cloudActive = true
        cloudSpeech = false
        cloudUtterance = []
        cloudPreroll = []
        cloudSilence = 0
        cloudStatusShown = false
        cloudDown = nil
        peakLevel = 0
        silentTicks = 0
        heardAnything = false
        taskStartedAt = Date()
        cloudPrompt = promptProvider?() ?? ""
        cloudProvider = settings?.activeCloudProvider ?? "groq"
        cloudModel = (settings?.groqAccurate ?? true) ? "whisper-large-v3" : "whisper-large-v3-turbo"
        if cloudProvider == "gemini" {
            cloudKey = settings?.geminiKey ?? ""
        } else {
            cloudKey = settings?.groqKey ?? ""
        }
        onUtteranceStart?()
        startEngineIfNeeded()
        startCloudTimers()
        onStatus?("Mic: nakikinig (\(cloudProvider == "gemini" ? "Gemini" : "Groq Whisper"), tl)")
    }

    private func endCloudUtterance(force: Bool) {
        if cloudSpeech || force {
            cloudSpeech = false
            cloudUtterance = []
            cloudPreroll = []
            cloudSilence = 0
        }
        cloudActive = false
        cloudDown = nil
    }

    /// Tinatawag mula sa audio thread kapag cloud mode.
    private func cloudFeed(_ buffer: AVAudioPCMBuffer, peak: Float) {
        if cloudDown?.inputFormat != buffer.format {
            cloudDown = Downsampler(input: buffer.format)
        }
        guard let samples = cloudDown?.convert(buffer), !samples.isEmpty else { return }

        let startThreshold: Float = 0.030
        let endThreshold: Float = 0.015
        let maxSamples = 16000 * 12
        let prerollMax = 16000 / 3

        if !cloudSpeech {
            cloudPreroll.append(contentsOf: samples)
            if cloudPreroll.count > prerollMax {
                cloudPreroll.removeFirst(cloudPreroll.count - prerollMax)
            }
            if peak > startThreshold {
                cloudSpeech = true
                cloudSilence = 0
                cloudUtterance = cloudPreroll
                cloudPreroll = []
                if !cloudStatusShown {
                    cloudStatusShown = true
                    DispatchQueue.main.async { [weak self] in self?.onStatus?("🎤 Nakikinig...") }
                }
            }
        } else {
            cloudUtterance.append(contentsOf: samples)
            if peak < endThreshold {
                cloudSilence += samples.count
            } else {
                cloudSilence = 0
            }
            if cloudSilence > 16000 * 6 / 10 || cloudUtterance.count > maxSamples {
                let audio = cloudUtterance
                cloudUtterance = []
                cloudSpeech = false
                cloudSilence = 0
                cloudPreroll = []
                cloudStatusShown = false
                submitCloudAudio(audio)
            }
        }
    }

    private func submitCloudAudio(_ samples: [Int16]) {
        guard samples.count >= 16000 / 3 else { return }
        guard !cloudKey.isEmpty else { return }

        lock.lock()
        let canSubmit = cloudPending < 3
        if canSubmit { cloudPending += 1 }
        lock.unlock()
        guard canSubmit else {
            DispatchQueue.main.async { [weak self] in self?.onStatus?("☁️ Masyadong maraming nakapila - nilaktawan") }
            return
        }

        let prompt = cloudPrompt
        let model = cloudModel
        let key = cloudKey
        let provider = cloudProvider
        let label = provider == "gemini" ? "Gemini" : "Whisper"

        DispatchQueue.main.async { [weak self] in self?.onStatus?("☁️ Kinikilala (\(label))...") }
        // Gawin sa background para hindi ma-stall ang audio thread habang binubuo ang WAV/multipart.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let done: (String?, String?) -> Void = { [weak self] text, message in
                guard let self = self else { return }
                self.lock.lock()
                self.cloudPending = max(0, self.cloudPending - 1)
                self.lock.unlock()
                let idleStatus = "Mic: nakikinig (\(provider == "gemini" ? "Gemini" : "Groq Whisper"), tl)"
                if let message = message {
                    self.onStatus?("☁️ \(message)")
                }
                guard let text = text, !text.isEmpty else {
                    self.onStatus?(idleStatus)
                    return
                }
                self.onStatus?(idleStatus)
                self.lastText = text
                self.onPartial?(text)
                self.onUtterance?(text)
                self.lastText = ""
            }
            if provider == "gemini" {
                self.gemini.transcribe(samples: samples, sampleRate: 16000, apiKey: key, prompt: prompt, completion: done)
            } else {
                self.groq.transcribe(samples: samples, sampleRate: 16000, apiKey: key, model: model, prompt: prompt, completion: done)
            }
        }
    }

    // MARK: - Timers / diagnostics

    private func startLocalTimers() {
        stopTimers()

        cycleTimer = Timer.scheduledTimer(withTimeInterval: 28.0, repeats: false) { [weak self] _ in
            guard let self = self, self.task != nil else { return }
            self.finishUtterance()
        }

        diagTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.task != nil else { return }
            let elapsed = Date().timeIntervalSince(self.taskStartedAt)
            if self.peakLevel < 0.004 {
                self.silentTicks += 1
                if self.silentTicks >= 2 { self.nextMicMode() }
            } else if !self.heardAnything && elapsed >= 9.0 && !self.loggedNoTranscript {
                self.loggedNoTranscript = true
                self.onStatus?(String(format: "Mic: may tunog (%.2f) pero walang transcript", self.peakLevel))
            }
        }
    }

    private func startCloudTimers() {
        stopTimers()
        diagTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.cloudActive else { return }
            if self.peakLevel < 0.004 {
                self.silentTicks += 1
                if self.silentTicks >= 2 { self.nextMicMode() }
            } else {
                self.silentTicks = 0
            }
        }
    }

    private func stopTimers() {
        cycleTimer?.invalidate()
        cycleTimer = nil
        diagTimer?.invalidate()
        diagTimer = nil
    }

    @discardableResult
    private func updateLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let frames = Int(buffer.frameLength)
        let channel = data[0]
        var peak: Float = 0
        var i = 0
        while i < frames {
            let v = abs(channel[i])
            if v > peak { peak = v }
            i += 4
        }
        if peak > peakLevel { peakLevel = peak }
        if peak > 0.004 { silentTicks = 0 }
        let now = Date()
        if now.timeIntervalSince(lastLevel) >= 0.1 {
            lastLevel = now
            let value = min(1.0, peak * 2.5)
            DispatchQueue.main.async { [weak self] in self?.onLevel?(value) }
        }
        return peak
    }

    /// Magpalit ng audio mode at i-restart ang engine/tap. `true` kung may susunod pa.
    @discardableResult
    private func nextMicMode() -> Bool {
        guard modeIndex + 1 < micModes.count else {
            if !loggedAllModes {
                loggedAllModes = true
                let route = AVAudioSession.sharedInstance().currentRoute.inputs
                    .first.map { $0.portType.rawValue } ?? "wala"
                if useCloud {
                    onStatus?("☁️ Tahimik ang mic (\(route)) - check permission/hardware")
                } else {
                    onStatus?("Mic: tahimik sa lahat ng mode (\(route)) - hardware/OS issue")
                }
            }
            return false
        }
        modeIndex += 1
        silentTicks = 0
        let mode = micModes[modeIndex]
        onStatus?("Mic: tahimik - sinusubukan ang mode \(mode.rawValue)")

        generation += 1
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()
        lastText = ""
        onPartial?("")
        endCloudUtterance(force: true)
        stopEngine()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.beginListening()
        }
        return true
    }

    // MARK: - Audio engine

    private func startEngineIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        let mode = micModes[min(modeIndex, micModes.count - 1)]
        try? session.setCategory(.playAndRecord, mode: mode,
                                  options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)

        let input = engine.inputNode
        var format = input.outputFormat(forBus: 0)
        if format.sampleRate <= 0 || format.channelCount == 0 {
            format = input.inputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onStatus?("Mic: hinihintay ang audio input...")
            retryEngineStart()
            return
        }

        if tapInstalled, let old = tapFormat,
           old.sampleRate != format.sampleRate || old.channelCount != format.channelCount {
            if engine.isRunning { engine.stop() }
            input.removeTap(onBus: 0)
            tapInstalled = false
        }

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self = self else { return }
                let peak = self.updateLevel(buffer)
                if self.cloudActive {
                    self.cloudFeed(buffer, peak: peak)
                } else {
                    self.lock.lock()
                    let req = self.request
                    self.lock.unlock()
                    req?.append(buffer)
                }
            }
            tapInstalled = true
            tapFormat = format
            onStatus?("Mic: nakikinig (\(Int(format.sampleRate)) Hz, \(mode.rawValue))")
        }
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                onStatus?("Audio engine error: \(error.localizedDescription)")
                retryEngineStart()
            }
        }
    }

    private func retryEngineStart() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self = self else { return }
            self.retryScheduled = false
            guard self.running, !self.paused else { return }
            self.startEngineIfNeeded()
        }
    }

    private func reportSpeechError(_ error: Error) {
        let message = "Speech: \(error.localizedDescription)"
        guard message != lastErrorText else { return }
        lastErrorText = message
        onStatus?(message)
    }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        tapFormat = nil
    }
}

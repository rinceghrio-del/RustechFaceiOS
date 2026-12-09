import Foundation
import Speech
import AVFoundation

/// Voice input gamit ang Apple Speech framework (fil-PH, fallback en-PH/en-US).
/// Tuloy-tuloy na nakikinig; kapag natahimik ng ~1.2s, ibibigay ang buong narinig bilang isang "utterance".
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

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Kailangang i-retain ang recognizer habang tumatakbo ang task - kung hindi,
    /// puwedeng mawala ito at tumigil ang partial results.
    private var recognizer: SFSpeechRecognizer?
    private let lock = NSLock()
    private var silenceTimer: Timer?
    private var lastText = ""
    private var generation = 0
    private var running = false
    private var paused = false
    private var tapInstalled = false
    private var lastLocaleUsed = ""
    private var lastErrorText = ""
    private var retryScheduled = false
    private var peakLevel: Float = 0
    private var heardAnything = false
    private var taskStartedAt = Date()
    private var cycleTimer: Timer?
    private var diagTimer: Timer?
    private var lastLevel = Date.distantPast
    private var tapFormat: AVAudioFormat?
    /// Sunod-sunod na sinusubukang audio mode. Iba-iba ang ginagamit ng calls,
    /// video recording, at voice apps - kaya sinusubukan lahat kung tahimik.
    private let micModes: [AVAudioSession.Mode] = [.measurement, .videoRecording, .default]
    private var modeIndex = 0
    private var silentTicks = 0
    private var loggedNoTranscript = false
    private var loggedAllModes = false

    func start() {
        guard !running else { return }
        running = true
        paused = false
        modeIndex = 0
        loggedAllModes = false
        beginListening()
    }

    func pause() {
        paused = true
        silenceTimer?.invalidate()
        silenceTimer = nil
        stopTimers()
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

    // MARK: - Internals

    /// (recognizer, forceOnDevice)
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
        // Walang internet (hal. naka-connect sa WiFi ng robot): subukan ang on-device model.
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

    private func beginListening() {
        guard running, !paused, task == nil else { return }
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
        startTimers()
    }

    // MARK: - Timers / diagnostics

    /// Ang Apple speech task ay may limit (~1 minuto) at minsan tumitigil nang tahimik.
    /// Kaya iniikot natin ito kada 28s kahit walang narinig.
    private func startTimers() {
        cycleTimer?.invalidate()
        diagTimer?.invalidate()

        cycleTimer = Timer.scheduledTimer(withTimeInterval: 28.0, repeats: false) { [weak self] _ in
            guard let self = self, self.task != nil else { return }
            self.finishUtterance()
        }

        diagTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.task != nil else { return }
            let elapsed = Date().timeIntervalSince(self.taskStartedAt)

            if self.peakLevel < 0.004 {
                self.silentTicks += 1
                // ~6s na tahimik: subukan ang susunod na audio mode.
                if self.silentTicks >= 2 {
                    if !self.nextMicMode() && !self.loggedAllModes {
                        self.loggedAllModes = true
                        let route = AVAudioSession.sharedInstance().currentRoute.inputs
                            .first.map { $0.portType.rawValue } ?? "wala"
                        self.onStatus?("Mic: tahimik sa lahat ng mode (\(route)) - hardware/OS issue")
                    }
                }
            } else if !self.heardAnything && elapsed >= 9.0 && !self.loggedNoTranscript {
                self.loggedNoTranscript = true
                self.onStatus?(String(format: "Mic: may tunog (%.2f) pero walang transcript", self.peakLevel))
            }
        }
    }

    /// Magpalit ng audio mode at i-restart ang engine/tap. `true` kung may susunod pa.
    @discardableResult
    private func nextMicMode() -> Bool {
        guard modeIndex + 1 < micModes.count else { return false }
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
        stopEngine()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.beginListening()
        }
        return true
    }

    private func stopTimers() {
        cycleTimer?.invalidate()
        cycleTimer = nil
        diagTimer?.invalidate()
        diagTimer = nil
    }

    /// RMS ng buffer (0...1) - para malaman kung may audio talaga.
    private func updateLevel(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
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

        generation += 1 // ibasura ang mga susunod na callback ng lumang task
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()

        if !text.isEmpty { onUtterance?(text) }

        let delay: TimeInterval = text.isEmpty ? 0.35 : 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.beginListening()
        }
    }

    private func startEngineIfNeeded() {
        // I-activate ulit ang session: may mga pagkakataon na na-deactivate ito
        // pagkatapos ng permission dialog / tawag / background, at 0 Hz ang input
        // format - kaya tahimik na hindi nakikinig ang app.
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

        // Kapag nagbago ang sample rate (hal. dahil sa TTS/route change), kailangang
        // i-install ulit ang tap - kung hindi, silent/garbage ang nakukuha.
        if tapInstalled, let old = tapFormat,
           old.sampleRate != format.sampleRate || old.channelCount != format.channelCount {
            if engine.isRunning { engine.stop() }
            input.removeTap(onBus: 0)
            tapInstalled = false
        }

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self = self else { return }
                self.updateLevel(buffer)
                self.lock.lock()
                let req = self.request
                self.lock.unlock()
                req?.append(buffer)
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

    /// Paulit-ulit na subok hanggang maging handa ang mic (hal. bagong grant ng permission).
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

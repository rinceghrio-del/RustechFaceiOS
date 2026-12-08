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

    func start() {
        guard !running else { return }
        running = true
        paused = false
        beginListening()
    }

    func pause() {
        paused = true
        silenceTimer?.invalidate()
        silenceTimer = nil
        generation += 1
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()
        lastText = ""
        onPartial?("")
        stopEngine()
    }

    func resume() {
        guard running else { return }
        paused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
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

        generation += 1
        let gen = generation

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
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            self?.finishUtterance()
        }
    }

    private func finishUtterance() {
        silenceTimer?.invalidate()
        silenceTimer = nil

        let text = lastText.trimmingCharacters(in: .whitespacesAndNewlines)
        lastText = ""
        onPartial?("")

        generation += 1 // ibasura ang mga susunod na callback ng lumang task
        task?.cancel()
        task = nil
        lock.lock(); request?.endAudio(); request = nil; lock.unlock()

        if !text.isEmpty { onUtterance?(text) }

        let delay: TimeInterval = text.isEmpty ? 1.0 : 0.4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.beginListening()
        }
    }

    private func startEngineIfNeeded() {
        // I-activate ulit ang session: may mga pagkakataon na na-deactivate ito
        // pagkatapos ng permission dialog / tawag / background, at 0 Hz ang input
        // format - kaya tahimik na hindi nakikinig ang app.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default,
                                  options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)

        if !tapInstalled {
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
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self = self else { return }
                self.lock.lock()
                let req = self.request
                self.lock.unlock()
                req?.append(buffer)
            }
            tapInstalled = true
            onStatus?("Mic: nakikinig (\(Int(format.sampleRate)) Hz)")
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
    }
}

import Foundation
import AVFoundation

/// Boses ng robot (AVSpeechSynthesizer). Filipino (fil-PH) kung meron; kung wala, en-PH / en-US.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {

    private let synth = AVSpeechSynthesizer()
    private let settings = SettingsStore.shared
    private var pending = 0

    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    private(set) var isSpeaking = false

    override init() {
        super.init()
        synth.delegate = self
    }

    struct VoiceInfo: Identifiable {
        let id: String
        let name: String
        let language: String
    }

    static func availableVoices() -> [VoiceInfo] {
        let all = AVSpeechSynthesisVoice.speechVoices()
        var out: [VoiceInfo] = []
        for v in all {
            let lang = v.language.lowercased()
            if lang.hasPrefix("fil") || lang.hasPrefix("tl") || lang.hasPrefix("en") {
                out.append(VoiceInfo(id: v.identifier, name: v.name, language: v.language))
            }
        }
        out.sort { a, b in
            let af = a.language.lowercased().hasPrefix("fil") || a.language.lowercased().hasPrefix("tl")
            let bf = b.language.lowercased().hasPrefix("fil") || b.language.lowercased().hasPrefix("tl")
            if af != bf { return af }
            return a.name < b.name
        }
        return out
    }

    private func chooseVoice() -> AVSpeechSynthesisVoice? {
        if !settings.ttsVoiceId.isEmpty, let v = AVSpeechSynthesisVoice(identifier: settings.ttsVoiceId) { return v }
        let order = settings.isEnglish ? ["en-PH", "en-US", "fil-PH"] : ["fil-PH", "tl-PH", "en-PH", "en-US"]
        for code in order {
            if let v = AVSpeechSynthesisVoice(language: code) { return v }
        }
        return nil
    }

    func voiceDescription() -> String {
        if let v = chooseVoice() { return "\(v.name) (\(v.language))" }
        return "default"
    }

    func speak(_ text: String) {
        let clean = TextUtil.cleanForSpeech(text)
        if clean.isEmpty { return }
        DispatchQueue.main.async {
            let u = AVSpeechUtterance(string: clean)
            u.voice = self.chooseVoice()
            u.rate = Float(min(1.0, max(0.0, self.settings.ttsRate)))
            u.pitchMultiplier = Float(min(2.0, max(0.5, self.settings.ttsPitch)))
            u.volume = 1.0
            u.preUtteranceDelay = 0.05
            self.pending += 1
            self.synth.speak(u)
        }
    }

    func stop() {
        DispatchQueue.main.async {
            if self.synth.isSpeaking { self.synth.stopSpeaking(at: .immediate) }
        }
    }

    // MARK: - Delegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        isSpeaking = true
        onStart?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        utteranceEnded()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        utteranceEnded()
    }

    private func utteranceEnded() {
        pending = max(0, pending - 1)
        if pending == 0 {
            isSpeaking = false
            onFinish?()
        }
    }
}

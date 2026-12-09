import Foundation

/// Mga setting ng app (naka-save sa UserDefaults, parang SharedPreferences sa Android).
final class Settings: ObservableObject {
    static let defaultVoiceId = "21m00Tcm4TlvDq8ikWAM" // "Rachel" - pre-made voice ng ElevenLabs
    static let defaultPitPhrase = "Ay nako, mahuhulog pala ako dito!"

    private let store = UserDefaults.standard

    @Published var esp32Host: String { didSet { store.set(esp32Host, forKey: "esp32_host") } }
    @Published var esp32AutoFind: Bool { didSet { store.set(esp32AutoFind, forKey: "esp32_autofind") } }
    @Published var appTtsEnabled: Bool { didSet { store.set(appTtsEnabled, forKey: "app_tts_enabled") } }
    @Published var elevenEnabled: Bool { didSet { store.set(elevenEnabled, forKey: "elevenlabs_enabled") } }
    @Published var elevenKey: String { didSet { store.set(elevenKey, forKey: "elevenlabs_api_key") } }
    @Published var elevenVoiceId: String { didSet { store.set(elevenVoiceId, forKey: "elevenlabs_voice_id") } }
    /// Libreng Tagalog TTS (Google Translate voice) kapag walang ElevenLabs.
    /// Walang Filipino voice ang iPhone, kaya "foreigner" ang accent ng lokal na TTS.
    @Published var freeTagalogVoice: Bool { didSet { store.set(freeTagalogVoice, forKey: "free_tagalog_voice") } }
    /// Agad ipadala ang aksyon kapag narinig na ang buong utos (habang nagsasalita pa),
    /// para hindi na hintayin ang final result ng speech recognition.
    @Published var fastTrigger: Bool { didSet { store.set(fastTrigger, forKey: "fast_trigger") } }
    /// Gumamit ng cloud speech-to-text para tumpak ang Tagalog.
    /// Kailangan ng API key ng napiling provider. Kapag wala, lokal na Apple
    /// speech recognizer pa rin.
    @Published var cloudAsr: Bool { didSet { store.set(cloudAsr, forKey: "cloud_asr") } }
    /// Aling cloud engine: `"groq"` (Whisper) o `"gemini"`.
    @Published var asrProvider: String { didSet { store.set(asrProvider, forKey: "asr_provider") } }
    @Published var groqKey: String { didSet {
        store.set(groqKey, forKey: "groq_api_key")
        if !groqKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && asrProvider == "gemini" {
            asrProvider = "groq"
        }
    } }
    /// `true` = whisper-large-v3 (tumpak), `false` = whisper-large-v3-turbo (mabilis).
    @Published var groqAccurate: Bool { didSet { store.set(groqAccurate, forKey: "groq_accurate") } }
    /// Libreng Gemini API key (AI Studio) - alternatibo sa Groq.
    @Published var geminiKey: String { didSet {
        store.set(geminiKey, forKey: "gemini_api_key")
        if !geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && groqKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && asrProvider == "groq" {
            asrProvider = "gemini"
        }
    } }
    @Published var robotVoice: Bool { didSet { store.set(robotVoice, forKey: "robot_voice") } }
    @Published var showCamera: Bool { didSet { store.set(showCamera, forKey: "show_camera") } }
    @Published var cameraMirrored: Bool { didSet { store.set(cameraMirrored, forKey: "camera_mirrored") } }
    @Published var flipLeftRight: Bool { didSet { store.set(flipLeftRight, forKey: "flip_lr") } }
    @Published var flipServo: Bool { didSet { store.set(flipServo, forKey: "flip_servo") } }
    @Published var closeRatio: Double { didSet { store.set(closeRatio, forKey: "close_face_ratio") } }
    @Published var farRatio: Double { didSet { store.set(farRatio, forKey: "far_face_ratio") } }
    @Published var tooFarRatio: Double { didSet { store.set(tooFarRatio, forKey: "too_far_face_ratio") } }

    // Pit sensor (butas/bangin)
    @Published var pitEnabled: Bool { didSet { store.set(pitEnabled, forKey: "pit_enabled") } }
    @Published var pitPhrase: String { didSet { store.set(pitPhrase, forKey: "pit_phrase") } }
    @Published var pitTrack: Int { didSet { store.set(pitTrack, forKey: "pit_track") } }

    init() {
        let d = UserDefaults.standard
        esp32Host = d.string(forKey: "esp32_host") ?? "192.168.4.1"
        esp32AutoFind = d.object(forKey: "esp32_autofind") as? Bool ?? true
        appTtsEnabled = d.object(forKey: "app_tts_enabled") as? Bool ?? true
        elevenEnabled = d.object(forKey: "elevenlabs_enabled") as? Bool ?? false
        elevenKey = d.string(forKey: "elevenlabs_api_key") ?? ""
        elevenVoiceId = d.string(forKey: "elevenlabs_voice_id") ?? Settings.defaultVoiceId
        freeTagalogVoice = d.object(forKey: "free_tagalog_voice") as? Bool ?? true
        fastTrigger = d.object(forKey: "fast_trigger") as? Bool ?? true
        cloudAsr = d.object(forKey: "cloud_asr") as? Bool ?? true
        let groq = d.string(forKey: "groq_api_key") ?? ""
        let gemini = d.string(forKey: "gemini_api_key") ?? ""
        groqKey = groq
        geminiKey = gemini
        asrProvider = d.string(forKey: "asr_provider") ?? ((groq.isEmpty && !gemini.isEmpty) ? "gemini" : "groq")
        groqAccurate = d.object(forKey: "groq_accurate") as? Bool ?? true
        robotVoice = d.object(forKey: "robot_voice") as? Bool ?? false
        showCamera = d.object(forKey: "show_camera") as? Bool ?? false
        cameraMirrored = d.object(forKey: "camera_mirrored") as? Bool ?? true // default ng iPhone front camera
        flipLeftRight = d.object(forKey: "flip_lr") as? Bool ?? false
        flipServo = d.object(forKey: "flip_servo") as? Bool ?? false
        closeRatio = d.object(forKey: "close_face_ratio") as? Double ?? 0.40
        farRatio = d.object(forKey: "far_face_ratio") as? Double ?? 0.23
        tooFarRatio = d.object(forKey: "too_far_face_ratio") as? Double ?? 0.15
        pitEnabled = d.object(forKey: "pit_enabled") as? Bool ?? true
        pitPhrase = d.string(forKey: "pit_phrase") ?? Settings.defaultPitPhrase
        pitTrack = d.object(forKey: "pit_track") as? Int ?? 75
    }

    /// Totoong gumagana ba ang cloud ASR ngayon (naka-ON at may key)?
    var cloudSpeechActive: Bool { activeCloudProvider != nil }

    /// `"groq"`, `"gemini"`, o `nil` kapag lokal lang ang gagamitin.
    var activeCloudProvider: String? {
        guard cloudAsr else { return nil }
        let groq = groqKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let gemini = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        switch asrProvider {
        case "gemini":
            return gemini.isEmpty ? nil : "gemini"
        case "groq":
            return groq.isEmpty ? nil : "groq"
        default:
            // Hindi kilala ang provider - gamitin ang may key.
            if !groq.isEmpty { return "groq" }
            if !gemini.isEmpty { return "gemini" }
            return nil
        }
    }

    /// "192.168.4.1" -> "http://192.168.4.1"
    var baseURL: String {
        var h = esp32Host.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("http://") { h = String(h.dropFirst(7)) }
        if h.hasPrefix("https://") { h = String(h.dropFirst(8)) }
        while h.hasSuffix("/") { h.removeLast() }
        return "http://" + h
    }

    /// "http://192.168.4.1:80" -> "192.168.4.1" (para sa TCP 8765 voice protocol)
    var hostOnly: String {
        var h = esp32Host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = h.range(of: "://") {
            h = String(h[range.upperBound...])
        }
        if let slash = h.firstIndex(of: "/") {
            h = String(h[..<slash])
        }
        if let colon = h.firstIndex(of: ":") {
            h = String(h[..<colon])
        }
        return h
    }
}

import Foundation
import SwiftUI

/// Maliit na wrapper ng UserDefaults.
enum UD {
    static func str(_ k: String, _ def: String) -> String {
        return UserDefaults.standard.object(forKey: k) as? String ?? def
    }
    static func bool(_ k: String, _ def: Bool) -> Bool {
        return UserDefaults.standard.object(forKey: k) as? Bool ?? def
    }
    static func int(_ k: String, _ def: Int) -> Int {
        return UserDefaults.standard.object(forKey: k) as? Int ?? def
    }
    static func dbl(_ k: String, _ def: Double) -> Double {
        return UserDefaults.standard.object(forKey: k) as? Double ?? def
    }
    static func set(_ v: Any?, _ k: String) {
        UserDefaults.standard.set(v, forKey: k)
    }
}

enum Defaults {
    static let wakeAliases = "rustech, rustek, rastek, rostek, rastech, rustic, roasted, prostate, plastic, class tech, class tek, rus tek"
    static let sleepPhrases = "matulog ka muna\ntulog ka muna\nmatulog ka na\nsleep mode\ngo to sleep"
    static let sleepSay = "Sige, matutulog muna ako. Gisingin mo lang ako kapag kailangan mo ako."
    static let sleepWake = "Gising na po ako! Ano po 'yun?"
    static let pitPhrase = "Ay mahuhulog pala ako dito!"
    static let geminiModel = "gemini-3.1-flash-lite"
    static let esp32IP = "192.168.1.184"
}

/// Lahat ng settings ng app. Bawat pagbabago ay kusang nase-save.
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    // --- ESP32 ---
    @Published var esp32IP: String { didSet { UD.set(esp32IP.trimmingCharacters(in: .whitespaces), "esp32_ip") } }
    @Published var esp32AutoFind: Bool { didSet { UD.set(esp32AutoFind, "esp32_autofind") } }

    // --- Display / wika ---
    @Published var showEyes: Bool { didSet { UD.set(showEyes, "display_roboeyes") } }
    @Published var language: String { didSet { UD.set(language, "app_language") } }   // "fil" | "en"

    // --- Wake word ---
    @Published var wakeEnabled: Bool { didSet { UD.set(wakeEnabled, "wake_enabled") } }
    @Published var wakeAliases: String { didSet { UD.set(wakeAliases, "wake_aliases") } }
    @Published var wakeWindowSec: Int { didSet { UD.set(wakeWindowSec, "wake_window_sec") } }

    // --- Mic ---
    @Published var micEngine: String { didSet { UD.set(micEngine, "mic_engine") } }   // "auto" | "groq" | "apple"
    @Published var groqKey: String { didSet { UD.set(groqKey.trimmingCharacters(in: .whitespacesAndNewlines), "groq_api_key") } }
    @Published var groqAccurate: Bool { didSet { UD.set(groqAccurate, "groq_accurate") } }
    @Published var listenSpeed: Int { didSet { UD.set(listenSpeed, "listen_speed") } }   // 0 mabilis, 1 normal, 2 mabagal

    // --- Gemini ---
    @Published var geminiEnabled: Bool { didSet { UD.set(geminiEnabled, "gemini_enabled") } }
    @Published var geminiKey: String { didSet { UD.set(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines), "gemini_api_key") } }
    @Published var geminiModel: String { didSet { UD.set(geminiModel.trimmingCharacters(in: .whitespaces), "gemini_model") } }
    @Published var geminiSearch: Bool { didSet { UD.set(geminiSearch, "gemini_search") } }
    @Published var geminiBroadSearch: Bool { didSet { UD.set(geminiBroadSearch, "gemini_broad_search") } }
    @Published var geminiMoodEyes: Bool { didSet { UD.set(geminiMoodEyes, "gemini_mood_eyes") } }
    @Published var geminiMemory: Bool { didSet { UD.set(geminiMemory, "gemini_memory") } }
    @Published var geminiDailyLimit: Int { didSet { UD.set(geminiDailyLimit, "gemini_daily_limit") } }

    // --- Boses ng robot (TTS) ---
    @Published var ttsEnabled: Bool { didSet { UD.set(ttsEnabled, "app_tts_enabled") } }
    @Published var ttsRate: Double { didSet { UD.set(ttsRate, "tts_rate") } }
    @Published var ttsPitch: Double { didSet { UD.set(ttsPitch, "tts_pitch") } }
    @Published var ttsVoiceId: String { didSet { UD.set(ttsVoiceId, "tts_voice_id") } }

    // --- Face tracking ---
    @Published var closeRatio: Double { didSet { UD.set(closeRatio, "close_face_ratio") } }
    @Published var farRatio: Double { didSet { UD.set(farRatio, "far_face_ratio") } }
    @Published var tooFarRatio: Double { didSet { UD.set(tooFarRatio, "too_far_face_ratio") } }
    @Published var trackInvertTurn: Bool { didSet { UD.set(trackInvertTurn, "track_invert_turn") } }
    @Published var voiceInvertTurn: Bool { didSet { UD.set(voiceInvertTurn, "voice_invert_turn") } }
    @Published var servoInvert: Bool { didSet { UD.set(servoInvert, "servo_invert") } }
    @Published var voiceMoveMs: Int { didSet { UD.set(voiceMoveMs, "voice_move_ms") } }

    // --- Sleep ---
    @Published var sleepIdleMinutes: Int { didSet { UD.set(sleepIdleMinutes, "sleep_idle_minutes") } }
    @Published var sleepForceTimer: Bool { didSet { UD.set(sleepForceTimer, "sleep_force_timer") } }
    @Published var sleepPhrases: String { didSet { UD.set(sleepPhrases, "sleep_phrases") } }
    @Published var sleepSayText: String { didSet { UD.set(sleepSayText, "sleep_say_text") } }
    @Published var sleepWakeText: String { didSet { UD.set(sleepWakeText, "sleep_wake_text") } }

    // --- Iba pa ---
    @Published var personSearchEnabled: Bool { didSet { UD.set(personSearchEnabled, "person_search_enabled") } }
    @Published var pitEnabled: Bool { didSet { UD.set(pitEnabled, "pit_enabled") } }
    @Published var pitPhrase: String { didSet { UD.set(pitPhrase, "pit_phrase") } }
    @Published var greetingsEnabled: Bool { didSet { UD.set(greetingsEnabled, "greetings_enabled") } }

    init() {
        esp32IP = UD.str("esp32_ip", Defaults.esp32IP)
        esp32AutoFind = UD.bool("esp32_autofind", true)
        showEyes = UD.bool("display_roboeyes", true)
        language = UD.str("app_language", "fil")

        wakeEnabled = UD.bool("wake_enabled", true)
        let aliases = UD.str("wake_aliases", "")
        wakeAliases = aliases.trimmingCharacters(in: .whitespaces).isEmpty ? Defaults.wakeAliases : aliases
        wakeWindowSec = min(120, max(5, UD.int("wake_window_sec", 15)))

        micEngine = UD.str("mic_engine", "auto")
        groqKey = UD.str("groq_api_key", "")
        groqAccurate = UD.bool("groq_accurate", false)
        listenSpeed = UD.int("listen_speed", 1)

        geminiEnabled = UD.bool("gemini_enabled", true)
        geminiKey = UD.str("gemini_api_key", "")
        let gm = UD.str("gemini_model", Defaults.geminiModel)
        geminiModel = gm.trimmingCharacters(in: .whitespaces).isEmpty ? Defaults.geminiModel : gm
        geminiSearch = UD.bool("gemini_search", true)
        geminiBroadSearch = UD.bool("gemini_broad_search", true)
        geminiMoodEyes = UD.bool("gemini_mood_eyes", true)
        geminiMemory = UD.bool("gemini_memory", true)
        geminiDailyLimit = max(1, UD.int("gemini_daily_limit", 500))

        ttsEnabled = UD.bool("app_tts_enabled", true)
        ttsRate = UD.dbl("tts_rate", 0.5)
        ttsPitch = UD.dbl("tts_pitch", 1.0)
        ttsVoiceId = UD.str("tts_voice_id", "")

        closeRatio = UD.dbl("close_face_ratio", 0.40)
        farRatio = UD.dbl("far_face_ratio", 0.23)
        tooFarRatio = UD.dbl("too_far_face_ratio", 0.15)
        trackInvertTurn = UD.bool("track_invert_turn", false)
        voiceInvertTurn = UD.bool("voice_invert_turn", true)
        servoInvert = UD.bool("servo_invert", false)
        voiceMoveMs = UD.int("voice_move_ms", 3000)

        sleepIdleMinutes = min(240, max(0, UD.int("sleep_idle_minutes", 10)))
        sleepForceTimer = UD.bool("sleep_force_timer", true)
        sleepPhrases = UD.str("sleep_phrases", Defaults.sleepPhrases)
        sleepSayText = UD.str("sleep_say_text", Defaults.sleepSay)
        sleepWakeText = UD.str("sleep_wake_text", Defaults.sleepWake)

        personSearchEnabled = UD.bool("person_search_enabled", true)
        pitEnabled = UD.bool("pit_enabled", true)
        pitPhrase = UD.str("pit_phrase", Defaults.pitPhrase)
        greetingsEnabled = UD.bool("greetings_enabled", true)
    }

    // MARK: - Mga computed helper

    var esp32BaseURL: String {
        var ip = esp32IP.trimmingCharacters(in: .whitespaces)
        if ip.hasPrefix("http://") { ip = String(ip.dropFirst(7)) }
        if ip.hasPrefix("https://") { ip = String(ip.dropFirst(8)) }
        while ip.hasSuffix("/") { ip = String(ip.dropLast()) }
        return "http://" + ip
    }

    var esp32Host: String {
        return String(esp32BaseURL.dropFirst(7))
    }

    var isEnglish: Bool { return language == "en" }

    /// Anong mic engine ang gagamitin ngayon.
    var effectiveMicEngine: String {
        if micEngine == "groq" || micEngine == "gemini" || micEngine == "apple" { return micEngine }
        if !groqKey.isEmpty { return "groq" }
        if !geminiKey.isEmpty { return "gemini" }
        return "apple"
    }

    // MARK: - Gemini daily counter (nagre-reset ng midnight Pacific time)

    private func quotaDay() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "America/Los_Angeles")
        return f.string(from: Date())
    }

    func geminiUsedToday() -> Int {
        return UD.str("gemini_count_day", "") == quotaDay() ? UD.int("gemini_count", 0) : 0
    }

    func bumpGeminiCount() {
        let used = geminiUsedToday() + 1
        UD.set(quotaDay(), "gemini_count_day")
        UD.set(used, "gemini_count")
    }

    // MARK: - Backup / restore (JSON text; hindi kasama ang mukha at alaala)

    private static let backupKeys: [String] = [
        "esp32_ip", "esp32_autofind", "display_roboeyes", "app_language", "wake_enabled", "wake_aliases", "wake_window_sec",
        "mic_engine", "groq_api_key", "groq_accurate", "listen_speed", "gemini_enabled", "gemini_api_key", "gemini_model",
        "gemini_search", "gemini_broad_search", "gemini_mood_eyes", "gemini_memory", "gemini_daily_limit",
        "app_tts_enabled", "tts_rate", "tts_pitch", "tts_voice_id", "close_face_ratio", "far_face_ratio", "too_far_face_ratio",
        "track_invert_turn", "voice_invert_turn", "servo_invert", "voice_move_ms", "sleep_idle_minutes", "sleep_force_timer",
        "sleep_phrases", "sleep_say_text", "sleep_wake_text", "person_search_enabled", "pit_enabled", "pit_phrase",
        "greetings_enabled"
    ]

    func exportJSON() -> String {
        var dict: [String: Any] = [:]
        for k in SettingsStore.backupKeys {
            if let v = UserDefaults.standard.object(forKey: k) { dict[k] = v }
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    /// Ibinabalik ang bilang ng na-import na setting, o nil kung hindi valid ang JSON.
    func importJSON(_ text: String) -> Int? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var n = 0
        for (k, v) in obj where SettingsStore.backupKeys.contains(k) {
            UserDefaults.standard.set(v, forKey: k)
            n += 1
        }
        reloadFromDefaults()
        return n
    }

    private func reloadFromDefaults() {
        esp32IP = UD.str("esp32_ip", Defaults.esp32IP)
        esp32AutoFind = UD.bool("esp32_autofind", true)
        showEyes = UD.bool("display_roboeyes", true)
        language = UD.str("app_language", "fil")
        wakeEnabled = UD.bool("wake_enabled", true)
        wakeAliases = UD.str("wake_aliases", Defaults.wakeAliases)
        wakeWindowSec = min(120, max(5, UD.int("wake_window_sec", 15)))
        micEngine = UD.str("mic_engine", "auto")
        groqKey = UD.str("groq_api_key", "")
        groqAccurate = UD.bool("groq_accurate", false)
        listenSpeed = UD.int("listen_speed", 1)
        geminiEnabled = UD.bool("gemini_enabled", true)
        geminiKey = UD.str("gemini_api_key", "")
        geminiModel = UD.str("gemini_model", Defaults.geminiModel)
        geminiSearch = UD.bool("gemini_search", true)
        geminiBroadSearch = UD.bool("gemini_broad_search", true)
        geminiMoodEyes = UD.bool("gemini_mood_eyes", true)
        geminiMemory = UD.bool("gemini_memory", true)
        geminiDailyLimit = max(1, UD.int("gemini_daily_limit", 500))
        ttsEnabled = UD.bool("app_tts_enabled", true)
        ttsRate = UD.dbl("tts_rate", 0.5)
        ttsPitch = UD.dbl("tts_pitch", 1.0)
        ttsVoiceId = UD.str("tts_voice_id", "")
        closeRatio = UD.dbl("close_face_ratio", 0.40)
        farRatio = UD.dbl("far_face_ratio", 0.23)
        tooFarRatio = UD.dbl("too_far_face_ratio", 0.15)
        trackInvertTurn = UD.bool("track_invert_turn", false)
        voiceInvertTurn = UD.bool("voice_invert_turn", true)
        servoInvert = UD.bool("servo_invert", false)
        voiceMoveMs = UD.int("voice_move_ms", 3000)
        sleepIdleMinutes = min(240, max(0, UD.int("sleep_idle_minutes", 10)))
        sleepForceTimer = UD.bool("sleep_force_timer", true)
        sleepPhrases = UD.str("sleep_phrases", Defaults.sleepPhrases)
        sleepSayText = UD.str("sleep_say_text", Defaults.sleepSay)
        sleepWakeText = UD.str("sleep_wake_text", Defaults.sleepWake)
        personSearchEnabled = UD.bool("person_search_enabled", true)
        pitEnabled = UD.bool("pit_enabled", true)
        pitPhrase = UD.str("pit_phrase", Defaults.pitPhrase)
        greetingsEnabled = UD.bool("greetings_enabled", true)
    }
}

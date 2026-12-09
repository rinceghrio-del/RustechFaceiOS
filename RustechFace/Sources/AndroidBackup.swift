import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Import / Export gamit ang **eksaktong JSON format ng Android app**
/// (`RUSTECH_APP_ESP32`, `rustech-settings` v1).
///
/// ```json
/// {
///   "format": "rustech-settings", "version": 1, "created": "...", "secrets": true,
///   "sections": {
///     "app": { "esp32_ip": {"t":"s","v":"192.168.4.1"}, ... },
///     "commands": { "custom_commands_json": {"t":"s","v":"[...]"} }
///   }
/// }
/// ```
enum AndroidBackup {

    static let format = "rustech-settings"
    static let version = 1
    static let maxBytes = 8 * 1024 * 1024

    struct Report {
        var settings = 0
        var commands = 0
        var hadSecrets = false
        var created = ""
    }

    enum BackupError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let m): return m
            }
        }
    }

    // MARK: - Import

    static func apply(json text: String,
                      settings: SettingsStore = .shared,
                      commands: CommandStore = .shared) throws -> Report {
        let data = Data(text.utf8)
        guard data.count <= maxBytes else {
            throw BackupError.message("Masyadong malaki ang file (max 8 MB).")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw BackupError.message("Hindi mabasa ang JSON. Siguraduhing kumpleto ang file.")
        }
        guard (root["format"] as? String) == format else {
            throw BackupError.message("Hindi ito settings file ng RUSTECH (maling \"format\").")
        }
        let ver = (root["version"] as? NSNumber)?.intValue ?? 0
        guard ver >= 1 else { throw BackupError.message("Walang version o mali ang version ng file.") }
        guard ver <= version else {
            throw BackupError.message("Mas bago ang file (v\(ver)) kaysa sa app. I-update muna ang app.")
        }
        guard let sections = root["sections"] as? [String: Any] else {
            throw BackupError.message("Walang laman ang file (kulang ang \"sections\").")
        }

        var report = Report()
        report.created = root["created"] as? String ?? ""
        report.hadSecrets = root["secrets"] as? Bool ?? false

        if let app = sections["app"] as? [String: Any] {
            report.settings = applyApp(app, settings: settings)
        }
        if let cmdSection = sections["commands"] as? [String: Any],
           let raw = cmdSection["custom_commands_json"],
           let cmdJSON = value(raw) as? String,
           let list = parseCommands(cmdJSON) {
            commands.replaceAll(list)
            report.commands = list.count
        }

        guard report.settings > 0 || report.commands > 0 else {
            throw BackupError.message("Walang makikilalang settings sa file.")
        }
        return report
    }

    private static func applyApp(_ app: [String: Any], settings: SettingsStore) -> Int {
        var n = 0

        func string(_ keys: [String]) -> String? {
            for k in keys {
                if let v = value(app[k]) as? String, !v.isEmpty { return v }
            }
            return nil
        }
        func boolean(_ keys: [String]) -> Bool? {
            for k in keys {
                if let v = value(app[k]) as? Bool { return v }
            }
            return nil
        }
        func double(_ keys: [String]) -> Double? {
            for k in keys {
                if let v = value(app[k]), let d = number(v) { return d }
            }
            return nil
        }
        func integer(_ keys: [String]) -> Int? {
            for k in keys {
                if let v = value(app[k]), let d = number(v) { return Int(d) }
            }
            return nil
        }

        if let v = string(["esp32_ip", "esp32_host"]) {
            settings.esp32IP = cleanHost(v); n += 1
        }
        if let v = boolean(["esp32_autofind"]) { settings.esp32AutoFind = v; n += 1 }
        if let v = boolean(["display_roboeyes", "show_eyes"]) { settings.showEyes = v; n += 1 }
        if let v = string(["app_language", "language"]) {
            settings.language = (v == "en") ? "en" : "fil"; n += 1
        }

        if let v = boolean(["wake_enabled"]) { settings.wakeEnabled = v; n += 1 }
        if let v = string(["wake_aliases"]) { settings.wakeAliases = v; n += 1 }
        if let v = integer(["wake_window_sec"]) { settings.wakeWindowSec = v; n += 1 }

        if let v = string(["asr_provider", "mic_engine"]) {
            let normalized = (v == "gemini" || v == "groq" || v == "apple") ? v : "auto"
            settings.micEngine = normalized; n += 1
        }
        if let v = string(["groq_api_key"]) { settings.groqKey = v; n += 1 }
        if let v = boolean(["groq_accurate"]) { settings.groqAccurate = v; n += 1 }
        if let v = integer(["listen_speed"]) { settings.listenSpeed = v; n += 1 }

        if let v = boolean(["gemini_enabled"]) { settings.geminiEnabled = v; n += 1 }
        if let v = string(["gemini_api_key"]) { settings.geminiKey = v; n += 1 }
        if let v = string(["gemini_model"]) { settings.geminiModel = v; n += 1 }
        if let v = boolean(["gemini_search"]) { settings.geminiSearch = v; n += 1 }
        if let v = boolean(["gemini_broad_search"]) { settings.geminiBroadSearch = v; n += 1 }
        if let v = boolean(["gemini_mood_eyes"]) { settings.geminiMoodEyes = v; n += 1 }
        if let v = boolean(["gemini_memory"]) { settings.geminiMemory = v; n += 1 }
        if let v = integer(["gemini_daily_limit"]) { settings.geminiDailyLimit = v; n += 1 }

        if let v = boolean(["app_tts_enabled"]) { settings.ttsEnabled = v; n += 1 }
        if let v = double(["tts_rate"]) { settings.ttsRate = v; n += 1 }
        if let v = double(["tts_pitch"]) { settings.ttsPitch = v; n += 1 }
        if let v = string(["tts_voice_id"]) { settings.ttsVoiceId = v; n += 1 }

        if let v = double(["close_face_ratio"]) { settings.closeRatio = v; n += 1 }
        if let v = double(["far_face_ratio"]) { settings.farRatio = v; n += 1 }
        if let v = double(["too_far_face_ratio"]) { settings.tooFarRatio = v; n += 1 }

        if let v = boolean(["track_invert_turn"]) { settings.trackInvertTurn = v; n += 1 }
        if let v = boolean(["voice_invert_turn", "flip_lr"]) { settings.voiceInvertTurn = v; n += 1 }
        if let v = boolean(["servo_invert", "flip_servo"]) { settings.servoInvert = v; n += 1 }
        if let v = integer(["voice_move_ms"]) { settings.voiceMoveMs = v; n += 1 }

        if let v = integer(["sleep_idle_minutes"]) { settings.sleepIdleMinutes = v; n += 1 }
        if let v = boolean(["sleep_force_timer"]) { settings.sleepForceTimer = v; n += 1 }
        if let v = string(["sleep_phrases"]) { settings.sleepPhrases = v; n += 1 }
        if let v = string(["sleep_say_text"]) { settings.sleepSayText = v; n += 1 }
        if let v = string(["sleep_wake_text"]) { settings.sleepWakeText = v; n += 1 }

        if let v = boolean(["person_search_enabled"]) { settings.personSearchEnabled = v; n += 1 }
        if let v = boolean(["pit_enabled"]) { settings.pitEnabled = v; n += 1 }
        if let v = string(["pit_phrase"]) { settings.pitPhrase = v; n += 1 }
        if let v = boolean(["greetings_enabled"]) { settings.greetingsEnabled = v; n += 1 }

        return n
    }

    // MARK: - Export (Android-compatible)

    static func exportJSON(settings: SettingsStore = .shared,
                           commands: CommandStore = .shared,
                           includeSecrets: Bool) -> String {
        var app: [String: Any] = [:]
        app["esp32_ip"] = s(settings.esp32IP)
        app["esp32_host"] = s(settings.esp32IP)
        app["esp32_autofind"] = b(settings.esp32AutoFind)
        app["display_roboeyes"] = b(settings.showEyes)
        app["app_language"] = s(settings.language)

        app["wake_enabled"] = b(settings.wakeEnabled)
        app["wake_aliases"] = s(settings.wakeAliases)
        app["wake_window_sec"] = i(settings.wakeWindowSec)

        app["mic_engine"] = s(settings.micEngine)
        app["asr_provider"] = s(settings.effectiveMicEngine)
        app["cloud_asr"] = b(settings.effectiveMicEngine != "apple")
        app["groq_accurate"] = b(settings.groqAccurate)
        app["listen_speed"] = i(settings.listenSpeed)

        app["gemini_enabled"] = b(settings.geminiEnabled)
        app["gemini_model"] = s(settings.geminiModel)
        app["gemini_search"] = b(settings.geminiSearch)
        app["gemini_broad_search"] = b(settings.geminiBroadSearch)
        app["gemini_mood_eyes"] = b(settings.geminiMoodEyes)
        app["gemini_memory"] = b(settings.geminiMemory)
        app["gemini_daily_limit"] = i(settings.geminiDailyLimit)

        app["app_tts_enabled"] = b(settings.ttsEnabled)
        app["tts_rate"] = f(settings.ttsRate)
        app["tts_pitch"] = f(settings.ttsPitch)
        app["tts_voice_id"] = s(settings.ttsVoiceId)

        app["close_face_ratio"] = f(settings.closeRatio)
        app["far_face_ratio"] = f(settings.farRatio)
        app["too_far_face_ratio"] = f(settings.tooFarRatio)
        app["track_invert_turn"] = b(settings.trackInvertTurn)
        app["voice_invert_turn"] = b(settings.voiceInvertTurn)
        app["flip_lr"] = b(settings.voiceInvertTurn)
        app["servo_invert"] = b(settings.servoInvert)
        app["flip_servo"] = b(settings.servoInvert)
        app["voice_move_ms"] = i(settings.voiceMoveMs)

        app["sleep_idle_minutes"] = i(settings.sleepIdleMinutes)
        app["sleep_force_timer"] = b(settings.sleepForceTimer)
        app["sleep_phrases"] = s(settings.sleepPhrases)
        app["sleep_say_text"] = s(settings.sleepSayText)
        app["sleep_wake_text"] = s(settings.sleepWakeText)

        app["person_search_enabled"] = b(settings.personSearchEnabled)
        app["pit_enabled"] = b(settings.pitEnabled)
        app["pit_phrase"] = s(settings.pitPhrase)
        app["greetings_enabled"] = b(settings.greetingsEnabled)

        if includeSecrets {
            app["groq_api_key"] = s(settings.groqKey)
            app["gemini_api_key"] = s(settings.geminiKey)
        }

        let cmdArray: [[String: Any]] = commands.all().map { c in
            var item: [String: Any] = ["trigger": c.trigger, "reply": c.reply, "action": c.action]
            if !c.expression.isEmpty { item["expression"] = c.expression }
            return item
        }
        let cmdData = (try? JSONSerialization.data(withJSONObject: cmdArray)) ?? Data("[]".utf8)
        let cmdJSON = String(data: cmdData, encoding: .utf8) ?? "[]"

        let root: [String: Any] = [
            "format": format,
            "version": version,
            "created": ISO8601DateFormatter().string(from: Date()),
            "secrets": includeSecrets,
            "sections": [
                "app": app,
                "commands": [
                    "custom_commands_json": s(cmdJSON),
                    "defaults_seeded_v1": b(true)
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: - Commands

    private struct AndroidCommand: Decodable {
        let trigger: String
        let reply: String
        let action: String?
        let expression: String?
    }

    private static func parseCommands(_ json: String) -> [VoiceCommand]? {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([AndroidCommand].self, from: data) else { return nil }
        return list.map {
            VoiceCommand(
                trigger: $0.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                reply: $0.reply.trimmingCharacters(in: .whitespacesAndNewlines),
                action: ($0.action ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                expression: ($0.expression ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            )
        }.filter { !$0.trigger.isEmpty }
    }

    // MARK: - JSON helpers

    private static func value(_ raw: Any?) -> Any? {
        guard let obj = raw as? [String: Any] else { return nil }
        let type = obj["t"] as? String ?? ""
        let v = obj["v"]
        switch type {
        case "s": return v as? String
        case "i", "l": return number(v).map { Int($0) }
        case "f": return number(v)
        case "b": return v as? Bool
        case "ss": return v as? [String]
        default: return nil
        }
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let i = v as? Int { return Double(i) }
        if let d = v as? Double { return d }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func cleanHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "://") { s = String(s[range.upperBound...]) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func s(_ v: String) -> [String: Any] { ["t": "s", "v": v] }
    private static func b(_ v: Bool) -> [String: Any] { ["t": "b", "v": v] }
    private static func i(_ v: Int) -> [String: Any] { ["t": "i", "v": String(v)] }
    private static func f(_ v: Double) -> [String: Any] { ["t": "f", "v": String(v)] }
}

/// Dokumento para sa SwiftUI `fileExporter`.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        text = String(data: data, encoding: .utf8) ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

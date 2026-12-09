import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Export / Import ng settings na **kapareho ng Android app** (`RUSTECH_APP_ESP32`).
///
/// Parehong JSON format (`rustech-settings` v1) kaya ang file na gine-export sa
/// Android ay direktang mababasa dito, at ang gine-export dito ay mababasa rin
/// ng Android app.
///
/// ```json
/// {
///   "format": "rustech-settings", "version": 1, "created": "...", "secrets": true,
///   "sections": {
///     "app": { "esp32_ip": {"t":"s","v":"192.168.1.4"}, ... },
///     "commands": { "custom_commands_json": {"t":"s","v":"[...]"} }
///   }
/// }
/// ```
enum SettingsBackup {

    static let format = "rustech-settings"
    static let version = 1
    static let maxBytes = 8 * 1024 * 1024

    struct Report {
        var settingsApplied = 0
        var commandsApplied = 0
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

    // MARK: - Import (Android / iOS file)

    static func apply(json text: String, settings: Settings, commands: CommandStore) throws -> Report {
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
        guard ver >= 1 else {
            throw BackupError.message("Walang version o mali ang version ng file.")
        }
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
            report.settingsApplied = applyApp(app, settings: settings)
            // Kung walang key ang napiling engine pero may key ang isa, gamitin iyon.
            if settings.activeCloudProvider == nil {
                if !settings.groqKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    settings.asrProvider = "groq"
                } else if !settings.geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    settings.asrProvider = "gemini"
                }
            }
        }
        if let cmdSection = sections["commands"] as? [String: Any],
           let raw = cmdSection["custom_commands_json"],
           let cmdJSON = value(raw) as? String,
           let list = parseCommands(cmdJSON) {
            commands.replaceAll(list)
            report.commandsApplied = list.count
        }

        guard report.settingsApplied > 0 || report.commandsApplied > 0 else {
            throw BackupError.message("Walang makikilalang settings sa file.")
        }
        return report
    }

    // MARK: - Export (Android-compatible)

    static func exportJSON(settings: Settings,
                           commands: CommandStore,
                           includeSecrets: Bool) -> String {
        var app: [String: Any] = [:]
        app["esp32_ip"] = s(settings.hostOnly)
        app["esp32_host"] = s(settings.hostOnly)
        app["esp32_autofind"] = b(settings.esp32AutoFind)
        app["app_tts_enabled"] = b(settings.appTtsEnabled)
        app["elevenlabs_enabled"] = b(settings.elevenEnabled)
        app["elevenlabs_voice_id"] = s(settings.elevenVoiceId)
        if includeSecrets {
            app["elevenlabs_api_key"] = s(settings.elevenKey)
        }
        app["esp_voice"] = b(settings.robotVoice)
        app["robot_voice"] = b(settings.robotVoice)
        app["fast_partial_cmd"] = b(settings.fastTrigger)
        app["fast_trigger"] = b(settings.fastTrigger)
        app["free_tagalog_voice"] = b(settings.freeTagalogVoice)
        app["close_face_ratio"] = f(settings.closeRatio)
        app["far_face_ratio"] = f(settings.farRatio)
        app["too_far_face_ratio"] = f(settings.tooFarRatio)
        app["pit_enabled"] = b(settings.pitEnabled)
        app["pit_phrase"] = s(settings.pitPhrase)
        app["pit_track"] = i(settings.pitTrack)
        app["voice_invert_turn"] = b(settings.flipLeftRight)
        app["flip_lr"] = b(settings.flipLeftRight)
        app["flip_servo"] = b(settings.flipServo)
        app["show_camera"] = b(settings.showCamera)
        app["camera_mirrored"] = b(settings.cameraMirrored)
        app["cloud_asr"] = b(settings.cloudAsr)
        app["asr_provider"] = s(settings.asrProvider)
        app["groq_accurate"] = b(settings.groqAccurate)
        if includeSecrets {
            app["groq_api_key"] = s(settings.groqKey)
            app["gemini_api_key"] = s(settings.geminiKey)
        }

        let cmdArray: [[String: Any]] = commands.commands.map { cmd in
            ["trigger": cmd.trigger, "reply": cmd.reply, "action": cmd.action] as [String: Any]
        }
        let cmdData = (try? JSONSerialization.data(withJSONObject: cmdArray, options: [])) ?? Data("[]".utf8)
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

        guard let data = try? JSONSerialization.data(withJSONObject: root,
                                                     options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: - App settings mapping (Android -> iOS)

    private static func applyApp(_ app: [String: Any], settings: Settings) -> Int {
        var count = 0

        func string(_ keys: [String]) -> String? {
            for key in keys {
                if let v = value(app[key]) as? String, !v.isEmpty { return v }
            }
            return nil
        }
        func boolean(_ keys: [String]) -> Bool? {
            for key in keys {
                if let v = value(app[key]) as? Bool { return v }
            }
            return nil
        }
        func double(_ keys: [String]) -> Double? {
            for key in keys {
                if let v = value(app[key]), let d = number(v) { return d }
            }
            return nil
        }
        func intValue(_ keys: [String]) -> Int? {
            for key in keys {
                if let v = value(app[key]), let d = number(v) { return Int(d) }
            }
            return nil
        }

        if let v = string(["esp32_host", "esp32_ip"]) {
            settings.esp32Host = cleanHost(v)
            count += 1
        }
        if let v = boolean(["esp32_autofind"]) { settings.esp32AutoFind = v; count += 1 }
        if let v = boolean(["app_tts_enabled"]) { settings.appTtsEnabled = v; count += 1 }
        if let v = boolean(["elevenlabs_enabled"]) { settings.elevenEnabled = v; count += 1 }
        if let v = string(["elevenlabs_api_key"]) { settings.elevenKey = v; count += 1 }
        if let v = string(["elevenlabs_voice_id"]) { settings.elevenVoiceId = v; count += 1 }
        if let v = boolean(["robot_voice", "esp_voice"]) { settings.robotVoice = v; count += 1 }
        if let v = boolean(["fast_trigger", "fast_partial_cmd"]) { settings.fastTrigger = v; count += 1 }
        if let v = boolean(["free_tagalog_voice"]) { settings.freeTagalogVoice = v; count += 1 }
        if let v = double(["close_face_ratio"]) { settings.closeRatio = v; count += 1 }
        if let v = double(["far_face_ratio"]) { settings.farRatio = v; count += 1 }
        if let v = double(["too_far_face_ratio"]) { settings.tooFarRatio = v; count += 1 }
        if let v = boolean(["pit_enabled"]) { settings.pitEnabled = v; count += 1 }
        if let v = string(["pit_phrase"]) { settings.pitPhrase = v; count += 1 }
        if let v = intValue(["pit_track"]) { settings.pitTrack = v; count += 1 }
        if let v = boolean(["flip_lr", "voice_invert_turn"]) { settings.flipLeftRight = v; count += 1 }
        if let v = boolean(["flip_servo"]) { settings.flipServo = v; count += 1 }
        if let v = boolean(["show_camera"]) { settings.showCamera = v; count += 1 }
        if let v = boolean(["camera_mirrored"]) { settings.cameraMirrored = v; count += 1 }
        if let v = boolean(["cloud_asr"]) { settings.cloudAsr = v; count += 1 }
        if let v = string(["groq_api_key"]) { settings.groqKey = v; count += 1 }
        if let v = boolean(["groq_accurate"]) { settings.groqAccurate = v; count += 1 }
        if let v = string(["gemini_api_key"]) { settings.geminiKey = v; count += 1 }
        if let v = string(["asr_provider"]) { settings.asrProvider = v; count += 1 }

        return count
    }

    // MARK: - Commands

    private struct AndroidCommand: Decodable {
        let trigger: String
        let reply: String
        let action: String?
    }

    private static func parseCommands(_ json: String) -> [VoiceCommand]? {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([AndroidCommand].self, from: data) else {
            return nil
        }
        return list.map { item in
            VoiceCommand(
                trigger: item.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                reply: item.reply.trimmingCharacters(in: .whitespacesAndNewlines),
                action: (item.action ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            )
        }.filter { !$0.trigger.isEmpty }
    }

    // MARK: - JSON value helpers ({"t":"s","v":...})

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
        if let range = s.range(of: "://") {
            s = String(s[range.upperBound...])
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func s(_ v: String) -> [String: Any] { ["t": "s", "v": v] }
    private static func b(_ v: Bool) -> [String: Any] { ["t": "b", "v": v] }
    private static func i(_ v: Int) -> [String: Any] { ["t": "i", "v": String(v)] }
    private static func f(_ v: Double) -> [String: Any] { ["t": "f", "v": String(v)] }
}

/// Dokumento para sa SwiftUI `fileExporter` (nagse-save ng .json file).
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents {
            text = String(data: data, encoding: .utf8) ?? ""
        } else {
            text = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

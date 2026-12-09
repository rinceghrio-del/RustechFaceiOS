import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MenuView: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section("Robot") {
                    NavigationLink("🔌 ESP32 / WiFi") { Esp32Settings() }
                    NavigationLink("👤 Mga Mukha (Enroll)") { FacesView() }
                    NavigationLink("🗣️ Mga Utos") { CommandsView() }
                    NavigationLink("🎯 Tracking & Galaw") { TrackingSettings() }
                    NavigationLink("😴 Sleep Mode") { SleepSettings() }
                }
                Section("Boses at Utak") {
                    NavigationLink("🎤 Mic / Wake Word") { VoiceSettings() }
                    NavigationLink("🔊 Boses ng Robot") { TtsSettings() }
                    NavigationLink("🤖 Gemini AI") { GeminiSettings() }
                }
                Section("Display") {
                    Toggle("Ipakita ang Mata (off = camera)", isOn: $settings.showEyes)
                }
                Section("Iba pa") {
                    NavigationLink("📝 Voice Log") { VoiceLogView() }
                    NavigationLink("💾 Backup / Restore") { BackupView() }
                    NavigationLink("ℹ️ Diagnostics") { DiagnosticsView() }
                }
            }
            .navigationTitle("Rustech")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

// MARK: - ESP32

struct Esp32Settings: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared
    @State private var scanning = false
    @State private var found: [String] = []
    @State private var scanNote = ""

    var body: some View {
        Form {
            Section("Koneksyon") {
                HStack {
                    Circle().fill(robot.esp32Connected ? Color.green : Color.red).frame(width: 10, height: 10)
                    Text(robot.esp32Connected ? "Konektado (\(robot.espState))" : "Hindi konektado")
                }
                TextField("IP ng ESP32", text: $settings.esp32IP)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("Auto-hanap kapag nagbago ang IP", isOn: $settings.esp32AutoFind)
            }
            Section("Hanapin sa WiFi") {
                Button(scanning ? "Naghahanap..." : "🔎 Hanapin ang ESP32") {
                    scanning = true
                    scanNote = ""
                    robot.manualFindEsp32 { list in
                        scanning = false
                        found = list
                        scanNote = list.isEmpty ? "Walang nahanap. Pareho ba ang WiFi ng phone at ESP32? Naka-allow ba ang Local Network?" : ""
                    }
                }
                .disabled(scanning)
                ForEach(found, id: \.self) { ip in
                    Button("Gamitin: \(ip)") { settings.esp32IP = ip }
                }
                if !scanNote.isEmpty { Text(scanNote).font(.footnote).foregroundColor(.secondary) }
            }
            Section("Test") {
                Button("▶️ Test: Sayaw") { robot.sendCmd("DANCE") }
                Button("⏹ Test: Force Stop") { robot.sendForceStop() }
            }
        }
        .navigationTitle("ESP32")
    }
}

// MARK: - Faces

struct FacesView: View {
    @EnvironmentObject var robot: RobotController
    @State private var name = ""
    @State private var names: [String] = []
    @State private var note = ""

    var body: some View {
        Form {
            Section("Mag-enroll ng mukha") {
                Text(robot.canEnroll ? "May mukhang nakikita - pwede nang i-enroll." : "Humarap sa camera hanggang lumabas na may nakikitang mukha.")
                    .font(.footnote)
                TextField("Pangalan", text: $name)
                Button("➕ I-enroll") {
                    let n = name.trimmingCharacters(in: .whitespaces)
                    if n.isEmpty { note = "Maglagay ng pangalan"; return }
                    note = robot.enroll(name: n) ? "Na-enroll si \(n)!" : "Walang mukhang nakuha. Subukan ulit."
                    if note.hasPrefix("Na-enroll") { name = "" }
                    names = robot.faces.allNames()
                }
                if !note.isEmpty { Text(note).font(.footnote) }
                if !robot.embedder.isReady {
                    Text("⚠️ Face recognition OFF: \(robot.embedder.statusNote)").font(.footnote).foregroundColor(.orange)
                }
            }
            Section("Mga kilala") {
                if names.isEmpty { Text("Wala pa").foregroundColor(.secondary) }
                ForEach(names, id: \.self) { n in Text(n) }
                    .onDelete { idx in
                        for i in idx { robot.faces.remove(names[i]) }
                        names = robot.faces.allNames()
                    }
            }
        }
        .navigationTitle("Mga Mukha")
        .onAppear { names = robot.faces.allNames() }
    }
}

// MARK: - Commands

struct CommandsView: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var store: CommandStore
    @State private var editing: VoiceCommand? = nil
    @State private var adding = false

    init() {
        _store = ObservedObject(wrappedValue: CommandStore.shared)
    }

    var body: some View {
        List {
            ForEach(store.commands) { c in
                Button(action: { editing = c }) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.trigger).font(.headline)
                        Text(c.reply).font(.subheadline).foregroundColor(.secondary).lineLimit(2)
                        if !c.action.isEmpty || !c.expression.isEmpty {
                            Text("kilos: \(c.action)  mata: \(c.expression)").font(.caption).foregroundColor(.blue)
                        }
                    }
                }
            }
            .onDelete { idx in
                let list = store.commands
                for i in idx { store.remove(trigger: list[i].trigger) }
            }
        }
        .navigationTitle("Mga Utos")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("➕") { adding = true }
            }
        }
        .sheet(item: $editing) { c in
            CommandEditor(original: c, store: store)
        }
        .sheet(isPresented: $adding) {
            CommandEditor(original: nil, store: store)
        }
    }
}

struct CommandEditor: View {
    let original: VoiceCommand?
    let store: CommandStore
    @Environment(\.dismiss) private var dismiss
    @State private var trigger = ""
    @State private var reply = ""
    @State private var action = ""
    @State private var expression = ""

    private let actions = ["", "FORWARD", "BACKWARD", "LEFT", "RIGHT", "STOP", "DANCE", "SHAKING", "LASER_ON", "LASER_OFF"]

    var body: some View {
        NavigationView {
            Form {
                Section("Kapag sinabi (pwedeng marami, hatiin gamit ang ||)") {
                    TextField("hal. abante || sulong", text: $trigger)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("Sagot (pwedeng marami, hatiin gamit ang ||)") {
                    TextField("sagot ng robot", text: $reply)
                }
                Section("Kilos") {
                    Picker("Kilos", selection: $action) {
                        ForEach(actions, id: \.self) { a in Text(a.isEmpty ? "(wala)" : a).tag(a) }
                    }
                    TextField("o custom ESP command", text: $action)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("Expression ng mata") {
                    Picker("Mata", selection: $expression) {
                        Text("(default)").tag("")
                        Text("Walang pagbabago").tag("NONE")
                        ForEach(Mood.allCases, id: \.self) { m in Text(m.label).tag(m.rawValue) }
                    }
                }
            }
            .navigationTitle(original == nil ? "Bagong Utos" : "I-edit")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        let new = VoiceCommand(trigger: trigger.trimmingCharacters(in: .whitespaces).lowercased(),
                                               reply: reply, action: action, expression: expression)
                        if new.trigger.isEmpty { return }
                        if let o = original { store.replace(old: o, with: new) }
                        else { store.add(trigger: new.trigger, reply: new.reply, action: new.action, expression: new.expression) }
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let o = original {
                    trigger = o.trigger
                    reply = o.reply
                    action = o.action
                    expression = o.expression
                }
            }
        }
    }
}

// MARK: - Tracking

struct TrackingSettings: View {
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        Form {
            Section("Layo ng mukha (lapad ng mukha / lapad ng frame)") {
                sliderRow("Sobrang lapit (atras)", $settings.closeRatio, 0.25...0.70)
                sliderRow("Medyo malayo (abante)", $settings.farRatio, 0.10...0.40)
                sliderRow("Sobrang layo (hinto)", $settings.tooFarRatio, 0.05...0.25)
                Text("Iba ang sukat ng face box ng Apple Vision kumpara sa Android - i-tune dito kung masyadong lapit/layo ang tigil ng robot.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("Direksyon") {
                Toggle("Baliktarin ang kaliwa/kanan (face tracking)", isOn: $settings.trackInvertTurn)
                Toggle("Baliktarin ang kaliwa/kanan (voice)", isOn: $settings.voiceInvertTurn)
                Toggle("Baliktarin ang taas/baba ng servo", isOn: $settings.servoInvert)
            }
            Section("Galaw sa utos") {
                Stepper("Tagal: \(Double(settings.voiceMoveMs) / 1000.0, specifier: "%.1f") s", value: $settings.voiceMoveMs, in: 500...10000, step: 500)
                Toggle("Hanapin ang tao kapag tinawag (wake word)", isOn: $settings.personSearchEnabled)
                Toggle("Greeting kapag may nakita", isOn: $settings.greetingsEnabled)
            }
            Section("Bangin (pit sensor)") {
                Toggle("Reaksyon sa bangin", isOn: $settings.pitEnabled)
                TextField("Sasabihin", text: $settings.pitPhrase)
            }
        }
        .navigationTitle("Tracking")
    }

    private func sliderRow(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(Int(value.wrappedValue * 100))%")
            Slider(value: value, in: range)
        }
    }
}

// MARK: - Sleep

struct SleepSettings: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        Form {
            Section("Auto-sleep") {
                Stepper(settings.sleepIdleMinutes == 0 ? "Auto-sleep: OFF" : "Matulog pagkalipas ng \(settings.sleepIdleMinutes) minuto",
                        value: $settings.sleepIdleMinutes, in: 0...240, step: 1)
                Toggle("Fixed timer (matulog kahit may tao/ingay)", isOn: $settings.sleepForceTimer)
            }
            Section("Mga salitang pampatulog (isa bawat linya)") {
                TextEditor(text: $settings.sleepPhrases).frame(minHeight: 90)
            }
            Section("Sasabihin") {
                TextField("Pag natutulog", text: $settings.sleepSayText)
                TextField("Pag gising", text: $settings.sleepWakeText)
            }
            Section {
                Button("😴 Matulog na ngayon") { robot.enterSleep(source: "menu", auto: false) }
            }
        }
        .navigationTitle("Sleep Mode")
    }
}

// MARK: - Voice

struct VoiceSettings: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        Form {
            Section("Wake word") {
                Toggle("Kailangan ng wake word (\"Rustech\")", isOn: $settings.wakeEnabled)
                TextField("Mga katunog (hatiin ng kuwit)", text: $settings.wakeAliases)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Stepper("Gising nang \(settings.wakeWindowSec) segundo", value: $settings.wakeWindowSec, in: 5...120, step: 5)
            }
            Section("Mic engine") {
                Picker("Engine", selection: $settings.micEngine) {
                    Text("Auto").tag("auto")
                    Text("Cloud Whisper (Groq)").tag("groq")
                    Text("Gemini (libre)").tag("gemini")
                    Text("Apple Speech").tag("apple")
                }
                TextField("Groq API key", text: $settings.groqKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Gemini API key (AIza...)", text: $settings.geminiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Mas accurate (large-v3, mas mabagal)", isOn: $settings.groqAccurate)
                Picker("Bilis ng pakikinig", selection: $settings.listenSpeed) {
                    Text("Mabilis").tag(0)
                    Text("Normal").tag(1)
                    Text("Mabagal").tag(2)
                }
                Button("🔄 I-restart ang mic") { robot.mic.restart(reason: "manual") }
                Text("Para sa Tagalog/Taglish, gumamit ng Cloud Whisper (Groq) o Gemini - parehong libre ang key. Hindi ko na-verify kung may Filipino ang Apple Speech sa device mo - kung wala, English ang gagamitin nito.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("Test ng mic") {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.18))
                        Capsule()
                            .fill(robot.micLevel > 0.02 ? Color.green : Color.orange)
                            .frame(width: max(4, geo.size.width * CGFloat(min(1, max(0, robot.micLevel * 10)))))
                    }
                }
                .frame(height: 10)
                Text("Magsalita habang nakabukas ito. Dapat gumalaw ang bar; kapag flat, mic/permission/audio-mode ang problema. Kapag gumagalaw pero walang text, API key o internet ang problema.")
                    .font(.footnote).foregroundColor(.secondary)
                Text("Mode: \(robot.mic.micModeName)")
                    .font(.caption).foregroundColor(.secondary)
                if !robot.micInfo.isEmpty {
                    Text(robot.micInfo).font(.caption).foregroundColor(.secondary)
                }
            }
            Section("Wika") {
                Picker("Wika ng robot", selection: $settings.language) {
                    Text("Filipino / Taglish").tag("fil")
                    Text("English").tag("en")
                }
                .onChange(of: settings.language) { v in
                    GeminiBrain.language = v
                    robot.mic.restart(reason: "wika")
                }
            }
        }
        .navigationTitle("Mic / Wake Word")
    }
}

// MARK: - TTS

struct TtsSettings: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared
    private let voices = Speaker.availableVoices()

    var body: some View {
        Form {
            Section {
                Toggle("Magsalita ang robot", isOn: $settings.ttsEnabled)
                Picker("Boses", selection: $settings.ttsVoiceId) {
                    Text("Auto (Filipino kung meron)").tag("")
                    ForEach(voices) { v in Text("\(v.name) (\(v.language))").tag(v.id) }
                }
                VStack(alignment: .leading) {
                    Text("Bilis: \(settings.ttsRate, specifier: "%.2f")")
                    Slider(value: $settings.ttsRate, in: 0.2...0.7)
                }
                VStack(alignment: .leading) {
                    Text("Pitch: \(settings.ttsPitch, specifier: "%.2f")")
                    Slider(value: $settings.ttsPitch, in: 0.5...2.0)
                }
                Button("▶️ Test") { robot.speak("Kumusta! Ako si Rustech, ang robot mo.") }
                Text("Kung walang Filipino voice: Settings > Accessibility > Spoken Content > Voices > Filipino.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .navigationTitle("Boses")
    }
}

// MARK: - Gemini

struct GeminiSettings: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        Form {
            Section("Gemini") {
                Toggle("Gamitin ang Gemini", isOn: $settings.geminiEnabled)
                TextField("API key", text: $settings.geminiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Model", text: $settings.geminiModel)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Stepper("Daily limit: \(settings.geminiDailyLimit)", value: $settings.geminiDailyLimit, in: 10...5000, step: 50)
                Text("Nagamit ngayon: \(settings.geminiUsedToday())")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("Kakayahan") {
                Toggle("Google Search (balita, presyo, atbp.)", isOn: $settings.geminiSearch)
                Toggle("Mas malawak na search", isOn: $settings.geminiBroadSearch)
                Toggle("Mata ayon sa damdamin ng sagot", isOn: $settings.geminiMoodEyes)
                Toggle("Alaala tungkol sa kausap", isOn: $settings.geminiMemory)
                Button("🧹 Burahin ang alaala (\(robot.memory.count()))") { robot.memory.clearAll() }
                Button("🔁 Reset ng usapan") { robot.gemini.resetConversation() }
            }
        }
        .navigationTitle("Gemini AI")
    }
}

// MARK: - Voice log

struct VoiceLogView: View {
    @EnvironmentObject var robot: RobotController
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        List {
            if robot.voiceLog.isEmpty { Text("Wala pang laman").foregroundColor(.secondary) }
            ForEach(robot.voiceLog) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(fmt.string(from: e.time))  \(e.heard)").font(.subheadline)
                    Text("→ \(e.result)").font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("Voice Log")
    }
}

// MARK: - Backup

struct BackupView: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared
    @State private var text = ""
    @State private var note = ""
    @State private var includeSecrets = false
    @State private var doc = BackupDocument(text: "")
    @State private var showExporter = false
    @State private var showImporter = false

    var body: some View {
        Form {
            Section("Android-compatible (rustech-settings v1)") {
                Toggle("Isama ang secrets (Groq/Gemini API keys)", isOn: $includeSecrets)
                Button("📋 Kopyahin ang settings (JSON)") {
                    UIPasteboard.general.string = AndroidBackup.exportJSON(includeSecrets: includeSecrets)
                    note = "Na-copy sa clipboard. \(includeSecrets ? "Kasama ang API keys - ingat!" : "Walang API keys.")"
                }
                Button("📤 I-export sa file") {
                    doc = BackupDocument(text: AndroidBackup.exportJSON(includeSecrets: includeSecrets))
                    showExporter = true
                }
                Button("📥 I-import mula sa file") { showImporter = true }
            }
            Section("I-paste ang JSON para i-restore") {
                TextEditor(text: $text).frame(minHeight: 140)
                    .font(.system(size: 12, design: .monospaced))
                Button("♻️ I-restore") {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        note = "Walang naka-paste na JSON."
                    } else if (try? AndroidBackup.apply(json: text)) != nil {
                        note = "Na-restore ang Android backup (settings at mga utos)."
                        robotRestart()
                    } else if let n = settings.importJSON(text) {
                        note = "Na-import: \(n) na setting (lumang JSON format)."
                        robotRestart()
                    } else {
                        note = "Hindi valid ang JSON. Gamitin ang Android backup o lumang app export."
                    }
                }
            }
            Section("Lumang JSON format ng app") {
                Button("📋 Kopyahin ang lumang JSON") {
                    UIPasteboard.general.string = settings.exportJSON()
                    note = "Na-copy sa clipboard (kasama ang API keys - ingat sa pagbabahagi)."
                }
            }
            if !note.isEmpty { Text(note).font(.footnote) }
        }
        .navigationTitle("Backup")
        .fileExporter(isPresented: $showExporter, document: doc, contentType: .json,
                      defaultFilename: "rustech-settings") { result in
            switch result {
            case .success: note = "Na-save ang backup file."
            case .failure(let e): note = "Hindi na-save: \(e.localizedDescription)"
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url),
                      let body = String(data: data, encoding: .utf8) else {
                    note = "Hindi mabasa ang file."; return
                }
                if (try? AndroidBackup.apply(json: body)) != nil {
                    note = "Na-import ang Android backup."
                    robotRestart()
                } else if let n = settings.importJSON(body) {
                    note = "Na-import: \(n) na setting (lumang JSON format)."
                    robotRestart()
                } else {
                    note = "Hindi valid ang backup file."
                }
            case .failure(let e):
                note = "Hindi nabuksan: \(e.localizedDescription)"
            }
        }
    }

    private func robotRestart() {
        // Mababasa ng ESP32 client at mic ang bagong settings agad.
        GeminiBrain.language = settings.language
        robot.mic.restart(reason: "bagong settings")
    }
}

// MARK: - Diagnostics

struct DiagnosticsView: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        Form {
            Section("Estado") {
                row("ESP32", robot.esp32Connected ? "konektado (\(robot.espState))" : "hindi konektado")
                row("Face model", robot.embedder.isReady ? "OK" : robot.embedder.statusNote)
                row("Mic engine", robot.mic.activeEngine.isEmpty ? "-" : robot.mic.activeEngine)
                row("Mic mode", robot.mic.micModeName)
                row("Mic level", String(format: "%.3f", robot.micLevel))
                row("Mic info", robot.micInfo.isEmpty ? "-" : robot.micInfo)
                row("TTS voice", robot.speaker.voiceDescription())
                row("Mga mukha", "\(robot.faces.allNames().count)")
                row("Interface", "\(DeviceOrientation.currentInterface().rawValue)")
                row("iOS", UIDevice.current.systemVersion)
            }
            Section("Hindi pa kasama sa iOS version") {
                Text("Mga laro (gesture), chess, smart home (Tuya/Broadlink), alarm, observe mode, navigation depth, ElevenLabs/ESP voice.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .navigationTitle("Diagnostics")
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k)
            Spacer()
            Text(v).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

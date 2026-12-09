import SwiftUI
import AVFoundation
import Speech
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var robot: RobotController
    @EnvironmentObject var settings: Settings
    @Environment(\.presentationMode) var presentation

    @State private var pingResult = ""
    @State private var scanBusy = false
    @State private var found: [EspCandidate] = []
    @State private var voiceTestMsg = ""
    @State private var pcmTestMsg = ""
    @State private var toneTestMsg = ""
    @State private var sayTrack = "1"
    @State private var shakeMs = "100"
    @State private var servoAngle = "55"
    @State private var showImporter = false
    @State private var showPaste = false
    @State private var showExporter = false
    @State private var includeSecrets = false
    @State private var backupMsg = ""
    @State private var pasteText = ""
    @State private var exportDoc: BackupDocument?

    /// Inilalapat ang Android/iOS settings JSON at nagpapakita ng resulta.
    private func applyImport(_ text: String) {
        do {
            let report = try SettingsBackup.apply(json: text,
                                                  settings: settings,
                                                  commands: robot.commands)
            var message = "✅ Na-import: \(report.settingsApplied) settings"
            if report.commandsApplied > 0 {
                message += ", \(report.commandsApplied) utos"
            }
            if report.hadSecrets {
                message += " (may secrets)"
            }
            backupMsg = message
        } catch {
            backupMsg = "❌ \(error.localizedDescription)"
        }
    }

    /// Simpleng diagnostic: nakabukas ba ang mic at speech recognition?
    private var permissionSummary: String {
        let mic: String
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: mic = "Mic OK"
        case .denied: mic = "Mic DENIED"
        case .undetermined: mic = "Mic ?"
        @unknown default: mic = "Mic ?"
        }

        let speech: String
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speech = "Speech OK"
        case .denied: speech = "Speech DENIED"
        case .restricted: speech = "Speech restricted"
        case .notDetermined: speech = "Speech ?"
        @unknown default: speech = "Speech ?"
        }

        return "\(mic) · \(speech)"
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("ESP32 Robot")) {
                    HStack {
                        Text("IP")
                        TextField("192.168.4.1", text: $settings.esp32Host)
                            .keyboardType(.numbersAndPunctuation)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }

                    Button("Test Ping") {
                        pingResult = "Nagpi-ping..."
                        robot.pingNow { reply in
                            if let r = reply {
                                let state = EspStatus.parse(r)?.state ?? ""
                                pingResult = state.isEmpty ? "OK: \(r)" : "OK: \(r)  (\(state))"
                            } else {
                                pingResult = "Walang sagot. Check ang WiFi, IP, at Local Network permission."
                            }
                        }
                    }
                    if !pingResult.isEmpty {
                        Text(pingResult).font(.footnote).foregroundColor(.secondary)
                    }

                    HStack {
                        Text("Estado")
                        Spacer()
                        Text(robot.espState.isEmpty ? (robot.espOnline ? "online" : "offline") : robot.espState)
                            .foregroundColor(.secondary)
                    }

                    Toggle("Auto-hanapin kapag offline", isOn: $settings.esp32AutoFind)

                    Button(scanBusy ? "Hinahanap ang robot..." : "Hanapin ang robot sa WiFi") {
                        scanBusy = true
                        found = []
                        robot.findRobots { list in
                            scanBusy = false
                            found = list
                        }
                    }
                    .disabled(scanBusy)

                    ForEach(found) { candidate in
                        Button {
                            settings.esp32Host = candidate.ip
                            found = []
                            pingResult = "Na-set ang IP sa \(candidate.ip)"
                        } label: {
                            HStack {
                                Text(candidate.ip)
                                Spacer()
                                Text(candidate.state.isEmpty ? "PONG" : candidate.state)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    Toggle("Baliktad ang kaliwa/kanan", isOn: $settings.flipLeftRight)
                    Toggle("Baliktad ang taas/baba (servo)", isOn: $settings.flipServo)
                }

                Section(header: Text("Face tracking")) {
                    Toggle("Ipakita ang camera (imbes na mata)", isOn: $settings.showCamera)
                    Toggle("Baliktad ang camera (mirror)", isOn: $settings.cameraMirrored)
                    Text("Preview lang ito ng iPhone camera. Kung baliktad ang IKOT ng robot (kaliwa/kanan), gamitin ang \"Baliktad ang kaliwa/kanan\" sa itaas.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading) {
                        Text("Masyadong malapit (BACKWARD): \(String(format: "%.2f", settings.closeRatio))")
                        Slider(value: $settings.closeRatio, in: 0.20...0.80)
                    }
                    VStack(alignment: .leading) {
                        Text("Malayo na (FORWARD): \(String(format: "%.2f", settings.farRatio))")
                        Slider(value: $settings.farRatio, in: 0.05...0.60)
                    }
                    VStack(alignment: .leading) {
                        Text("Sobrang layo (STOP): \(String(format: "%.2f", settings.tooFarRatio))")
                        Slider(value: $settings.tooFarRatio, in: 0.02...0.40)
                    }
                }

                Section(header: Text("Pit Sensor")) {
                    Toggle("Pit sensor (butas/bangin)", isOn: $settings.pitEnabled)
                    TextField("Sasabihin kapag may butas", text: $settings.pitPhrase)
                    Stepper("DFPlayer track: \(settings.pitTrack)", value: $settings.pitTrack, in: 0...999)
                    Text("Tumutugon kapag may \"PIT=L/R\" sa /ping. Ang ESP32 pa rin ang preno; ang app lang ang nagre-react.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Boses")) {
                    HStack {
                        Text("Mic / Speech")
                        Spacer()
                        Text(permissionSummary)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Text("Ang speech recognition at ElevenLabs ay kailangan ng internet. Kung naka-connect sa WiFi ng ESP32 (walang internet), i-ON ang Cellular Data o kumonek sa WiFi na may internet.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    HStack {
                        Text("Mic status")
                        Spacer()
                        Text(robot.micStatus.isEmpty ? "—" : robot.micStatus)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("Naririnig")
                        Spacer()
                        Text(robot.heardText.isEmpty ? "—" : robot.heardText)
                            .font(.footnote)
                            .foregroundColor(.green)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack(spacing: 8) {
                        Text("Lakas ng mic")
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.2))
                                Capsule()
                                    .fill(robot.micLevel > 0.05 ? Color.green : Color.gray)
                                    .frame(width: max(4, geo.size.width * CGFloat(min(1, robot.micLevel))))
                            }
                        }
                        .frame(height: 8)
                        .frame(maxWidth: 160)
                    }
                    Toggle("Mag-salita ang app (TTS)", isOn: $settings.appTtsEnabled)
                    Toggle("Gamitin ang ElevenLabs", isOn: $settings.elevenEnabled)
                    SecureField("ElevenLabs API key", text: $settings.elevenKey)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("Voice ID", text: $settings.elevenVoiceId)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Toggle("Libreng Tagalog voice (Google)", isOn: $settings.freeTagalogVoice)
                    Text("Walang Filipino voice ang iPhone, kaya English ang bigkas ng lokal na TTS (parang foreigner). Kapag walang ElevenLabs key, itong libreng Google Tagalog voice ang gagamitin. Kailangan ng internet.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Toggle("Mabilis na tugon (agad kapag narinig ang utos)", isOn: $settings.fastTrigger)
                    Text("Kapag ON, ipinapadala agad ang aksyon (abante, sayaw, hinto, atbp.) habang nagsasalita ka pa - hindi hinihintay ang final na transcript. I-OFF kung may maling trigger. Hindi ito gumagana habang naka-ON ang cloud speech (mas tumpak pero hintayin muna ang buong pangungusap).")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Toggle("Tumpak na Tagalog (cloud speech)", isOn: $settings.cloudAsr)
                    Picker("Speech engine", selection: $settings.asrProvider) {
                        Text("Groq Whisper").tag("groq")
                        Text("Gemini").tag("gemini")
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    if settings.asrProvider == "gemini" {
                        SecureField("Gemini API key (AIza...)", text: $settings.geminiKey)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Text("Libreng key sa aistudio.google.com/apikey (walang credit card). Mas mabilis at madaling gamitin kaysa Groq, pero kailangan ng internet.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        SecureField("Groq API key (gsk_...)", text: $settings.groqKey)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Toggle("Whisper large-v3 (mas tumpak, mas mabagal)", isOn: $settings.groqAccurate)
                        Text("Libreng key sa console.groq.com (walang credit card).")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Text("Walang Filipino speech recognition ang iPhone, kaya mali-mali ang Tagalog kapag lokal lang. Kapag may key, ipapadala ang boses sa cloud (`tl`) para tumpak ang Tagalog/Taglish. Kailangan ng internet.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button("I-restart ang mic (pagkatapos maglagay ng key)") {
                        robot.restartListening()
                    }
                    Button("Test boses") {
                        robot.speak("Kumusta! Ako ang RUSTECH robot.")
                    }
                    if !robot.micStatus.isEmpty {
                        Text(robot.micStatus)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("Boses ng Robot (ESP32 speaker)")) {
                    Toggle("Ipadala ang boses sa robot (TCP 8765)", isOn: $settings.robotVoice)
                    Text("Kapag ON ito, sa speaker ng ESP32 lalabas ang boses - hindi sa phone. Kailangan magkaparehong WiFi ang iPhone at ESP32, at firmware na may robot_voice.h (V5.6.0). Kung bigo ang robot, babalik sa boses ng phone.")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    HStack {
                        Text("Voice module (VOX=1)")
                        Spacer()
                        Text(robot.espVoiceReady ? "May voice module" : "Wala / hindi nakita")
                            .foregroundColor(robot.espVoiceReady ? .green : .secondary)
                    }

                    Button("Test PCM sa robot") {
                        pcmTestMsg = "Ipinapadala sa robot..."
                        robot.testRobotVoice { msg in
                            pcmTestMsg = msg
                        }
                    }
                    if !pcmTestMsg.isEmpty {
                        Text(pcmTestMsg).font(.footnote).foregroundColor(.secondary)
                    }

                    Button("Test tone (app → robot)") {
                        toneTestMsg = "Ipinapadala ang test tone..."
                        robot.testRobotTone { msg in
                            toneTestMsg = msg
                        }
                    }
                    if !toneTestMsg.isEmpty {
                        Text(toneTestMsg).font(.footnote).foregroundColor(.secondary)
                    }

                    Button("Test tone (VOICE_TEST)") {
                        voiceTestMsg = "Sinusubukan..."
                        robot.voiceTest { reply in
                            if let r = reply, r.code == 200, r.body.hasPrefix("OK") {
                                voiceTestMsg = "Tumunog ba? (pindutin ulit para ulitin)"
                            } else {
                                voiceTestMsg = "Walang sagot - tingnan ang firmware at wiring ng MAX98357A."
                            }
                        }
                    }
                    if !voiceTestMsg.isEmpty {
                        Text(voiceTestMsg).font(.footnote).foregroundColor(.secondary)
                    }

                    Text("PCM (RVOX): kailangan ng firmware na may robot_voice.h (V5.6.0). Ang VOICE_TEST ay built-in test tone lang.")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    Text("Wiring ng MAX98357A: BCLK=GPIO13, LRC=GPIO12, DIN=GPIO0, VIN=5V, GND=GND. Ang GPIO13 ay dating STBY ng TB6612 - i-wire ang STBY sa 3V3. Kung tahimik din ang VOICE_TEST, wiring/amp ang problema, hindi ang app.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Mga test command")) {
                    HStack {
                        Text("SAY")
                        TextField("track", text: $sayTrack).keyboardType(.numberPad)
                        Spacer()
                        Button("Send") { robot.say(track: Int(sayTrack) ?? 1) }
                    }
                    HStack {
                        Text("SHAKE")
                        TextField("ms", text: $shakeMs).keyboardType(.numberPad)
                        Spacer()
                        Button("Send") { robot.shake(ms: Int(shakeMs) ?? 100) }
                    }
                    HStack {
                        Text("SERVO")
                        TextField("angle", text: $servoAngle).keyboardType(.numberPad)
                        Spacer()
                        Button("Send") { robot.servoOnly(Int(servoAngle) ?? 55) }
                    }
                    HStack {
                        Button("WAKE") { robot.wakeRobot() }
                        Spacer()
                        Button("SLEEP_ON") { robot.sleepRobot(true) }
                        Spacer()
                        Button("SLEEP_OFF") { robot.sleepRobot(false) }
                    }
                    HStack {
                        Button("NAV_LEFT") { robot.navHint("NAV_LEFT", servo: 55) }
                        Spacer()
                        Button("NAV_CLEAR") { robot.navHint("NAV_CLEAR", servo: 55) }
                        Spacer()
                        Button("NAV_RIGHT") { robot.navHint("NAV_RIGHT", servo: 55) }
                    }
                }

                Section(header: Text("Mga Utos at Log")) {
                    NavigationLink(destination: CommandsView().environmentObject(robot.commands)) {
                        Text("Mga Utos (\(robot.commands.commands.count))")
                    }
                    NavigationLink(destination: VoiceLogView().environmentObject(robot)) {
                        Text("Voice Log")
                    }
                }

                Section(header: Text("Backup ng Settings (Import / Export)")) {
                    Text("Puwedeng gamitin dito ang settings file na gine-export sa Android app (RUSTECH_APP_ESP32). Parehong format, kaya hindi mo na kailangang mag-type ulit.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button("I-import ang settings file (.json)") {
                        showImporter = true
                    }
                    Button("I-paste ang settings (JSON)") {
                        showPaste = true
                    }
                    Toggle("Isama ang secrets (API keys) sa export", isOn: $includeSecrets)
                    Button("I-export ang settings") {
                        exportDoc = BackupDocument(text: SettingsBackup.exportJSON(
                            settings: settings,
                            commands: robot.commands,
                            includeSecrets: includeSecrets
                        ))
                        showExporter = true
                    }
                    if !backupMsg.isEmpty {
                        Text(backupMsg)
                            .font(.footnote)
                            .foregroundColor(backupMsg.hasPrefix("✅") ? .green : .red)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarItems(trailing: Button("Sara") { presentation.wrappedValue.dismiss() })
            .onChange(of: settings.asrProvider) { _ in robot.restartListening() }
            .onChange(of: settings.cloudAsr) { _ in robot.restartListening() }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.json, .plainText, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        applyImport(String(decoding: data, as: UTF8.self))
                    } catch {
                        backupMsg = "❌ Hindi mabasa ang file: \(error.localizedDescription)"
                    }
                case .failure(let error):
                    backupMsg = "❌ \(error.localizedDescription)"
                }
            }
            .fileExporter(isPresented: $showExporter,
                          document: exportDoc,
                          contentType: .json,
                          defaultFilename: "rustech-settings-ios") { result in
                switch result {
                case .success(let url):
                    backupMsg = "✅ Na-save: \(url.lastPathComponent)"
                case .failure(let error):
                    backupMsg = "❌ \(error.localizedDescription)"
                }
            }
            .sheet(isPresented: $showPaste) {
                NavigationView {
                    VStack(spacing: 0) {
                        TextEditor(text: $pasteText)
                            .font(.system(.footnote, design: .monospaced))
                            .padding(4)
                        HStack {
                            Button("I-import") {
                                applyImport(pasteText)
                                if backupMsg.hasPrefix("✅") { showPaste = false }
                            }
                            .keyboardShortcut(.defaultAction)
                            Spacer()
                            Button("Isara") { showPaste = false }
                        }
                        .padding()
                    }
                    .navigationTitle("I-paste ang settings JSON")
                }
                .navigationViewStyle(StackNavigationViewStyle())
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

struct CommandsView: View {
    @EnvironmentObject var commands: CommandStore

    @State private var trigger = ""
    @State private var reply = ""
    @State private var action = ""

    var body: some View {
        Form {
            Section(header: Text("Magdagdag / magpalit ng utos")) {
                TextField("Trigger (|| para sa variants)", text: $trigger)
                    .autocapitalization(.none)
                TextField("Reply (|| para sa random variants)", text: $reply)
                TextField("Action (FORWARD, LEFT, DANCE, dfplayer play 25)", text: $action)
                    .autocapitalization(.none)
                Button("Idagdag") {
                    commands.add(trigger: trigger, reply: reply, action: action)
                    trigger = ""
                    reply = ""
                    action = ""
                }
                .disabled(trigger.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Section(header: Text("Mga utos (\(commands.commands.count))")) {
                ForEach(commands.commands) { cmd in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cmd.trigger).font(.headline)
                        Text(cmd.reply).font(.subheadline).foregroundColor(.secondary)
                        if !cmd.action.isEmpty {
                            Text("Action: \(cmd.action)").font(.caption).foregroundColor(.blue)
                        }
                    }
                }
                .onDelete { offsets in
                    let victims = offsets.map { commands.commands[$0].trigger }
                    for t in victims { commands.remove(trigger: t) }
                }
            }
        }
        .navigationTitle("Mga Utos")
    }
}

struct VoiceLogView: View {
    @EnvironmentObject var robot: RobotController

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        List {
            if robot.voiceLog.isEmpty {
                Text("Wala pang narinig.").foregroundColor(.secondary)
            }
            ForEach(robot.voiceLog) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Self.timeFormatter.string(from: entry.time))  \(entry.heard)")
                        .font(.subheadline)
                    Text(entry.result).font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("Voice Log")
        .navigationBarItems(trailing: Button("Clear") { robot.voiceLog.removeAll() })
    }
}

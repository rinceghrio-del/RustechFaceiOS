import Foundation
import AVFoundation
import Speech

struct LogEntry: Identifiable {
    let id = UUID()
    let time = Date()
    let heard: String
    let result: String
}

/// Utak ng app - kinokonekta ang camera, mata, ESP32, boses, at mga command.
/// Lahat ng trabaho dito ay nasa main thread.
final class RobotController: ObservableObject {

    let settings: Settings
    let commands: CommandStore
    let camera: CameraService
    let esp: Esp32Client
    let speaker: Speaker
    let listener: SpeechListener

    @Published var mood: EyeMood = .idle
    @Published var statusText: String = "Handa na"
    @Published var espOnline: Bool = false
    @Published var espState: String = ""
    @Published var espSleeping: Bool = false
    /// Galing sa `/ping` (`VOX=1`): may PCM voice module (robot_voice.h) ang firmware.
    @Published var espVoiceReady: Bool = false
    @Published var voiceLog: [LogEntry] = []
    /// Live na naririnig ng mic (partial) - para makita kung gumagana ang speech input.
    @Published var heardText: String = ""
    /// Huling status ng mic/speech recognition (hal. "Mic: nakikinig sa fil-PH").
    @Published var micStatus: String = ""
    /// Lakas ng tunog na pumapasok sa mic (0...1) - live sa Settings.
    @Published var micLevel: Float = 0
    /// Naipadala na ba ang aksyon habang nagsasalita pa (fast trigger)?
    private var partialTriggerFired = false

    private var started = false
    private var pingTimer: Timer?
    private var statusInFlight = false
    private var pingFailCount = 0
    private var pitTimer: Timer?
    private var pitInFlight = false

    // Auto-hanap ng IP kapag nawala ang ESP32 (port ng Esp32Finder.kt)
    private var autoFindBusy = false
    private var autoFindLast = Date.distantPast
    private var autoFindBackoff: TimeInterval = 60

    // Face tracking state
    private var lastPersonSeen = Date.distantPast
    private var faceTooClose = false
    private let personTimeout: TimeInterval = 4.0
    private var lastStopSent = Date.distantPast

    // Servo (step-and-settle, port ng computeServoAngle sa Android)
    private let servoMaxAngle: Float = 110
    private var outputServoAngle: Float = -1
    private var lastServoStep = Date.distantPast
    private let servoTargetRatio: Float = 0.5
    private let servoCameraFovDeg: Float = 45
    private let servoStepGain: Float = 0.65
    private let servoMaxStepDeg: Float = 10
    private let servoDeadbandRatio: Float = 0.06
    private let servoStepInterval: TimeInterval = 0.25

    // PIT sensor (parehong constants sa Android)
    private let pitPollInterval: TimeInterval = 0.4
    private let pitCooldown: TimeInterval = 6.0
    private let pitReactionMin: TimeInterval = 3.5
    private let pitLookDownAngle: Float = 15
    private var pitActiveLast = false
    private var lastPitReaction = Date.distantPast
    private var forcedMoodUntil = Date.distantPast

    // Voice-driven na galaw
    private var voiceOverrideActive = false
    private var timedTimer: Timer?
    private let voiceMovementDuration: TimeInterval = 3.0
    private let movementActions: Set<String> = ["FORWARD", "BACKWARD", "LEFT", "RIGHT"]

    init() {
        let s = Settings()
        settings = s
        commands = CommandStore()
        camera = CameraService()
        esp = Esp32Client(settings: s)
        speaker = Speaker(settings: s)
        listener = SpeechListener(settings: s)

        commands.seedDefaultsIfNeeded()

        camera.onFace = { [weak self] rect in self?.handleFace(rect) }
        speaker.onSpeakingChanged = { [weak self] speaking in self?.speakingChanged(speaking) }
        speaker.onLog = { [weak self] a, b in self?.addLog(a, b) }
        listener.onUtterance = { [weak self] text in self?.handleUtterance(text) }
        listener.onStatus = { [weak self] text in
            self?.setStatus(text)
            if text.hasPrefix("Speech:") || text.hasPrefix("Audio engine")
                || text.hasPrefix("Walang speech") || text.hasPrefix("Mic:") {
                self?.micStatus = text
                self?.addLog("mic/speech", text)
            }
        }
        listener.onPartial = { [weak self] text in
            self?.heardText = text
            self?.handlePartial(text)
        }
        listener.onUtteranceStart = { [weak self] in self?.partialTriggerFired = false }
        listener.onLevel = { [weak self] level in self?.micLevel = level }
        // Prompt para sa Whisper: mas tama ang "Rustech" at mga custom na trigger.
        listener.promptProvider = { [weak self] in self?.whisperPrompt() ?? "" }
    }

    // MARK: - Startup

    func start() {
        guard !started else { return }
        started = true

        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth])
        try? audio.setActive(true)

        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async {
                if granted {
                    self.camera.start()
                } else {
                    self.setStatus("Walang camera permission - i-on sa Settings > RUSTECH Face")
                }
            }
        }

        SFSpeechRecognizer.requestAuthorization { speechStatus in
            audio.requestRecordPermission { micOK in
                DispatchQueue.main.async {
                    if speechStatus == .authorized && micOK {
                        self.listener.start()
                    } else {
                        self.setStatus("Walang mic/speech permission - i-on sa Settings > RUSTECH Face")
                    }
                }
            }
        }

        pollStatus()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollStatus()
        }

        // Hiwalay at mas mabilis ang PIT (400ms), tulad ng Android, para hindi maghintay
        // ng buong segundo bago makita ang butas/bangin.
        pitTimer = Timer.scheduledTimer(withTimeInterval: pitPollInterval, repeats: true) { [weak self] _ in
            self?.pollPit()
        }
    }

    func pingNow(done: @escaping (String?) -> Void) {
        esp.pingRaw(done: done)
    }

    /// Manual na paghahanap ng robot sa WiFi (Settings > Hanapin ang robot).
    func findRobots(completion: @escaping ([EspCandidate]) -> Void) {
        EspFinder.shared.scan(currentIp: settings.hostOnly, completion: completion)
    }

    // MARK: - ESP32 state / heartbeat

    private func pollStatus() {
        guard !statusInFlight else { return }
        statusInFlight = true

        esp.status { [weak self] status in
            guard let self = self else { return }
            self.statusInFlight = false

            guard let status = status else {
                self.espOnline = false
                self.espState = ""
                self.espSleeping = false
                self.espVoiceReady = false
                self.pingFailCount += 1
                if self.pingFailCount >= 8 { self.maybeAutoFind() }
                return
            }

            self.pingFailCount = 0
            self.autoFindBackoff = 60
            self.espOnline = true

            let wasSleeping = self.espSleeping
            self.espState = status.state
            self.espSleeping = status.sleeping
            self.espVoiceReady = status.voiceReady

            // Edge-trigger lang (tulad ng Android): huwag ulit-ulitin habang tulog pa.
            if status.sleeping && !wasSleeping {
                self.setStatus("ESP32 natulog (pit/stuck)")
                self.addLog("ESP32", "natulog (\(status.state))")
            } else if !status.sleeping && wasSleeping {
                self.setStatus("Handa na")
                self.addLog("ESP32", "gising na")
            }
        }
    }

    // MARK: - PIT sensor polling (400ms)

    private func pollPit() {
        guard settings.pitEnabled else {
            pitActiveLast = false
            return
        }
        guard !pitInFlight else { return }
        pitInFlight = true

        esp.pitStatus { [weak self] status in
            guard let self = self else { return }
            self.pitInFlight = false
            guard let status = status else { return }
            self.handlePit(status.pit)
        }
    }

    private func maybeAutoFind() {
        guard settings.esp32AutoFind, !autoFindBusy else { return }
        if Date().timeIntervalSince(autoFindLast) < autoFindBackoff { return }

        autoFindLast = Date()
        autoFindBusy = true
        let current = settings.hostOnly

        EspFinder.shared.scan(currentIp: current) { [weak self] found in
            guard let self = self else { return }
            self.autoFindBusy = false

            if found.contains(where: { $0.ip == current }) {
                self.pingFailCount = 0
                return
            }

            let others = found.filter { $0.ip != current }
            if others.count == 1 {
                self.settings.esp32Host = others[0].ip
                self.pingFailCount = 0
                self.autoFindBackoff = 60
                self.setStatus("Nahanap ang robot sa \(others[0].ip) - na-update ang IP")
                self.addLog("auto-hanap ng ESP32", others[0].ip)
            } else if others.count > 1 {
                self.autoFindBackoff = min(self.autoFindBackoff * 2, 600)
                self.setStatus("May \(others.count) posibleng robot - piliin sa Settings")
            } else {
                self.autoFindBackoff = min(self.autoFindBackoff * 2, 600)
            }
        }
    }

    // MARK: - Helpers

    private func setStatus(_ text: String) {
        if statusText != text { statusText = text }
    }

    private func setMood(_ new: EyeMood) {
        if mood != new { mood = new }
    }

    func addLog(_ heard: String, _ result: String) {
        voiceLog.insert(LogEntry(heard: heard, result: result), at: 0)
        if voiceLog.count > 300 { voiceLog.removeLast(voiceLog.count - 300) }
    }

    func speak(_ text: String) {
        speaker.speak(text)
    }

    /// Hint para sa Whisper: pangalan ng robot at mga trigger ng Mga Utos.
    private func whisperPrompt() -> String {
        var parts: [String] = []
        var seen = Set<String>()
        for cmd in commands.commands {
            for variant in cmd.triggerVariants() {
                let t = variant.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && t.count <= 40 && seen.insert(t).inserted {
                    parts.append(t)
                }
            }
        }
        var prompt = "Rustech robot. Mga utos: " + parts.prefix(40).joined(separator: ", ")
        if prompt.count > 350 { prompt = String(prompt.prefix(350)) }
        return prompt
    }

    /// Kapag binago ang Groq key / cloud ASR sa Settings - agad na magpalit ng engine.
    func restartListening() {
        listener.restart()
    }

    private func speakingChanged(_ speaking: Bool) {
        if speaking { listener.pause() } else { listener.resume() }
    }

    // MARK: - PIT sensor

    private func handlePit(_ pit: String?) {
        let active = pit.map { !$0.isEmpty && $0 != "0" } ?? false
        let rising = active && !pitActiveLast
        pitActiveLast = active

        guard rising, settings.pitEnabled else { return }
        guard Date().timeIntervalSince(lastPitReaction) >= pitCooldown else { return }

        lastPitReaction = Date()
        reactToPit(pit ?? "")
    }

    private func reactToPit(_ side: String) {
        let previous = outputServoAngle >= 0 ? outputServoAngle : servoMaxAngle / 2
        outputServoAngle = pitLookDownAngle
        esp.servoOnly(angle: Int(pitLookDownAngle))

        forcedMoodUntil = Date().addingTimeInterval(9.0) // pangkaligtasan, tulad ng Android
        setMood(.alert)
        setStatus("May butas/bangin sa \(pitLabel(side))!")
        addLog("pit sensor", "na-trigger (\(side))")

        if settings.appTtsEnabled {
            let phrase = settings.pitPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
            speaker.speak(phrase.isEmpty ? Settings.defaultPitPhrase : phrase)
        } else if settings.pitTrack > 0 {
            esp.play(track: settings.pitTrack)
        }

        finishPitLater(previous: previous, started: Date())
    }

    private func finishPitLater(previous: Float, started: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }

            let elapsed = Date().timeIntervalSince(started)
            if elapsed < self.pitReactionMin || (self.speaker.isSpeaking && elapsed < 7.0) {
                self.finishPitLater(previous: previous, started: started)
                return
            }

            self.forcedMoodUntil = Date.distantPast
            self.outputServoAngle = previous
            self.esp.servoOnly(angle: Int(previous.rounded()))
            self.setStatus("Handa na")
        }
    }

    private func pitLabel(_ side: String) -> String {
        let clean = side.uppercased().replacingOccurrences(of: "TEST", with: "")
        let hasLeft = clean.contains("L")
        let hasRight = clean.contains("R")
        if hasLeft && hasRight { return "harap" }
        if hasLeft { return "kaliwa" }
        if hasRight { return "kanan" }
        return "harap"
    }

    // MARK: - Face tracking

    private func handleFace(_ rect: CGRect?) {
        // Tulog ang ESP32 mismo: walang tracking motor/servo (tulad ng Android).
        if espSleeping {
            setMood(.idle)
            return
        }

        guard let r = rect else {
            handleNoFace()
            return
        }

        lastPersonSeen = Date()

        // Habang nagre-react sa PIT, huwag makialam ang face tracking sa motor/servo.
        if Date() < forcedMoodUntil { return }

        let widthRatio = Float(r.width)
        let close = Float(settings.closeRatio)
        if !faceTooClose && widthRatio > close {
            faceTooClose = true
        } else if faceTooClose && widthRatio < close * 0.9 {
            faceTooClose = false
        }
        setMood(faceTooClose ? .angry : .alert)
        setStatus("May Tao")

        let command = computeCommand(r)
        let servo = computeServoAngle(r)
        if !voiceOverrideActive {
            esp.sendTracking(dir: command, servo: servo)
        }
    }

    private func handleNoFace() {
        if espSleeping { return }

        let now = Date()
        if now < forcedMoodUntil { return }

        if !voiceOverrideActive && now.timeIntervalSince(lastStopSent) > 1.5 {
            lastStopSent = now
            esp.sendTracking(dir: "STOP", servo: nil)
        }
        if now.timeIntervalSince(lastPersonSeen) > personTimeout {
            setMood(.idle)
            setStatus("Handa na")
        } else {
            setMood(.searching)
        }
    }

    private func computeCommand(_ r: CGRect) -> String {
        let w = Float(r.width)
        if w > Float(settings.closeRatio) { return "BACKWARD" }

        let cx = Float(r.midX)
        let dead: Float = 1.0 / 3.5 / 2.0
        let leftBoundary = 0.5 - dead
        let rightBoundary = 0.5 + dead

        var cmd: String
        if cx < leftBoundary {
            cmd = "RIGHT"
        } else if cx > rightBoundary {
            cmd = "LEFT"
        } else if w < Float(settings.tooFarRatio) {
            cmd = "STOP"
        } else if w < Float(settings.farRatio) {
            cmd = "FORWARD"
        } else {
            cmd = "STOP"
        }

        if settings.flipLeftRight {
            if cmd == "LEFT" { cmd = "RIGHT" } else if cmd == "RIGHT" { cmd = "LEFT" }
        }
        return cmd
    }

    private func computeServoAngle(_ r: CGRect) -> Int {
        let verticalRatio = Float(r.midY) // top-left origin na
        if outputServoAngle < 0 { outputServoAngle = servoMaxAngle / 2 }

        let now = Date()
        if now.timeIntervalSince(lastServoStep) >= servoStepInterval {
            lastServoStep = now
            let error = servoTargetRatio - verticalRatio
            if abs(error) > servoDeadbandRatio {
                let direction: Float = settings.flipServo ? -1 : 1
                let errorDeg = error * servoCameraFovDeg * direction
                let step = min(max(errorDeg * servoStepGain, -servoMaxStepDeg), servoMaxStepDeg)
                outputServoAngle = min(max(outputServoAngle + step, 0), servoMaxAngle)
            }
        }
        return Int(outputServoAngle.rounded())
    }

    // MARK: - Voice commands

    private func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        let allowed = lowered.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "'" }
        return allowed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleUtterance(_ raw: String) {
        heardText = ""
        let heard = normalize(raw)
        let alreadyFired = partialTriggerFired
        partialTriggerFired = false
        guard !heard.isEmpty else { return }

        // Hinto / stop / tigil -> FORCE_STOP agad
        if ["hinto", "stop", "tigil"].contains(where: { heard.contains($0) }) {
            timedTimer?.invalidate()
            voiceOverrideActive = false
            esp.send(dir: "FORCE_STOP")
            addLog(raw, "FORCE_STOP")
            return
        }

        if let cmd = commands.findMatch(heard) {
            addLog(raw, "tugma: \(cmd.trigger)" + (cmd.action.isEmpty ? "" : " -> \(cmd.action)"))
            // Kapag naipadala na ang aksyon habang nagsasalita pa (fast trigger), huwag nang ulitin.
            if !cmd.action.isEmpty && !alreadyFired { executeActions(cmd.action) }
            speak(cmd.randomReply())
        } else {
            addLog(raw, "walang tugma")
        }
    }

    /// Habang nagsasalita pa, kapag may buong utos nang narinig, agad ipadala ang aksyon
    /// (bago pa maghintay ng final result). Malaking bawas sa "delay" ng robot.
    private func handlePartial(_ raw: String) {
        guard settings.fastTrigger else { return }
        // Sa cloud (Whisper) mode, wala pang text hanggang matapos ang pangungusap,
        // kaya hindi applicable ang fast trigger - at hindi rin mapagkakatiwalaan
        // ang lokal na partial para sa Tagalog.
        guard !settings.cloudSpeechActive else { return }
        let heard = normalize(raw)
        if heard.isEmpty { return }
        guard !partialTriggerFired else { return }

        if ["hinto", "stop", "tigil"].contains(where: { heard.contains($0) }) {
            partialTriggerFired = true
            timedTimer?.invalidate()
            voiceOverrideActive = false
            esp.send(dir: "FORCE_STOP")
            addLog(raw, "mabilis: FORCE_STOP")
            return
        }

        guard let cmd = commands.findMatch(heard, minTriggerLength: 4),
              !cmd.action.isEmpty else { return }
        partialTriggerFired = true
        addLog(raw, "mabilis: \(cmd.trigger) -> \(cmd.action)")
        executeActions(cmd.action)
    }

    // MARK: - ESP32 actions ("||"-separated, may "dfplayer play N")

    private func dfPlayerTrack(_ part: String) -> Int? {
        guard let range = part.range(of: #"dfplayer\s+play\s+\d+"#, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let digits = String(part[range]).filter { $0.isNumber }
        return Int(digits)
    }

    func executeActions(_ field: String) {
        let parts = field.components(separatedBy: "||")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var tracks: [Int] = []
        var others: [String] = []
        for p in parts {
            if let t = dfPlayerTrack(p) { tracks.append(t) } else { others.append(p) }
        }

        if let first = tracks.first {
            // Hintayin munang sumagot ang ESP32 sa DFPlayer bago ang movement
            esp.play(track: first) { [weak self] reply in
                if reply == nil || reply!.code != 200 {
                    self?.addLog("DFPlayer track \(first)", reply == nil ? "HTTP FAILED" : "HTTP \(reply!.code)")
                }
                self?.runMovement(others)
            }
            for t in tracks.dropFirst() { esp.play(track: t) }
        } else {
            runMovement(others)
        }
    }

    private func runMovement(_ parts: [String]) {
        guard let first = parts.first else { return }
        let rest = Array(parts.dropFirst())
        let upper = first.uppercased()

        if movementActions.contains(upper) {
            sendTimed(upper, duration: voiceMovementDuration) { [weak self] in
                self?.runMovement(rest)
            }
        } else {
            esp.send(dir: upper == "STOP" ? "FORCE_STOP" : first)
            runMovement(rest)
        }
    }

    /// Uulit-ulitin ang movement command kada 300ms hanggang matapos ang duration, tapos STOP.
    /// Dito naka-apply ang "Baliktad ang kaliwa/kanan" para pareho ang voice at tracking.
    private func sendTimed(_ command: String, duration: TimeInterval, completion: @escaping () -> Void) {
        voiceOverrideActive = true
        timedTimer?.invalidate()
        let dir = physicalDirection(command)
        let end = Date().addingTimeInterval(duration)
        esp.send(dir: dir)
        timedTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if Date() < end {
                self.esp.send(dir: dir)
            } else {
                timer.invalidate()
                self.esp.send(dir: "STOP")
                self.voiceOverrideActive = false
                completion()
            }
        }
    }

    /// Isang daanan ng LAHAT ng voice movement (custom command LEFT/RIGHT kasama).
    /// HINDI apektado ang face tracking - may sarili itong flip sa computeCommand().
    private func physicalDirection(_ command: String) -> String {
        guard settings.flipLeftRight else { return command }
        switch command.uppercased() {
        case "LEFT": return "RIGHT"
        case "RIGHT": return "LEFT"
        default: return command
        }
    }

    // MARK: - Protocol helpers (Phase 2B)

    func say(track: Int) {
        esp.say(track: track)
    }

    func shake(ms: Int = 100) {
        esp.shake(ms: ms)
    }

    func servoOnly(_ angle: Int) {
        outputServoAngle = Float(min(max(angle, 0), 110))
        esp.servoOnly(angle: angle)
    }

    func wakeRobot() {
        esp.wake()
        addLog("WAKE", "ipinadala sa ESP32")
    }

    func sleepRobot(_ on: Bool) {
        esp.sleep(on: on)
        addLog(on ? "SLEEP_ON" : "SLEEP_OFF", "ipinadala sa ESP32")
    }

    func navHint(_ name: String, servo: Int) {
        esp.navHint(name, servo: servo)
    }

    func voiceTest(done: @escaping (EspReply?) -> Void) {
        esp.voiceTest(done: done)
    }

    func testRobotVoice(done: ((String) -> Void)? = nil) {
        speaker.testRobotVoice(done: done)
    }

    func testRobotTone(done: ((String) -> Void)? = nil) {
        speaker.testRobotTone(done: done)
    }

    /// Bumabalik ang app mula background / na-grant ang permission habang bukas.
    /// I-activate ulit ang audio at simulan ang mic kung kailangan.
    func sceneBecameActive() {
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playAndRecord, mode: .measurement,
                               options: [.defaultToSpeaker, .allowBluetooth])
        try? audio.setActive(true)

        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           audio.recordPermission == .granted {
            listener.start()
            if !speaker.isSpeaking { listener.resume() }
        } else {
            SFSpeechRecognizer.requestAuthorization { speechStatus in
                audio.requestRecordPermission { micOK in
                    DispatchQueue.main.async {
                        if speechStatus == .authorized && micOK {
                            self.listener.start()
                        } else {
                            self.setStatus("Walang mic/speech permission - i-on sa Settings > RUSTECH Face")
                        }
                    }
                }
            }
        }

        camera.start()
        pollStatus()
    }
}

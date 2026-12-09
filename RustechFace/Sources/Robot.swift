import Foundation
import SwiftUI
import AVFoundation
import UIKit
import Photos

struct VoiceLogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let heard: String
    let result: String
}

/// Ang "utak" ng app: pinag-uugnay ang camera, mata, mic, boses, Gemini at ESP32.
/// LAHAT ng state dito ay ina-access lang sa MAIN thread (maliban sa mga naka-tala).
final class RobotController: ObservableObject {

    // MARK: - UI state
    @Published var status: String = "Naghahanap ng tao..."
    @Published var esp32Connected = false
    @Published var espState = ""
    @Published var sleeping = false
    @Published var voiceLog: [VoiceLogEntry] = []
    @Published var canEnroll = false
    @Published var recognizedName: String? = nil
    @Published var photoPreview: UIImage? = nil
    @Published var micInfo = ""
    @Published var micLevel: Float = 0

    // MARK: - Mga bahagi
    let settings = SettingsStore.shared
    let eyes = EyesEngine()
    let camera = CameraService()
    let esp = Esp32Client()
    let speaker = Speaker()
    let mic = MicManager()
    let gemini = GeminiBrain()
    let faces = FaceStore()
    let commands = CommandStore.shared
    let memory = RobotMemory()
    let embedder = FaceEmbedder()

    // MARK: - Constants
    let movementActions: Set<String> = ["FORWARD", "BACKWARD", "LEFT", "RIGHT"]
    let stopStems = ["hinto", "huminto", "tigil", "tumigil", "stop"]
    let wakeFillers: Set<String> = ["hey", "hay", "hi", "uy", "oy", "hoy", "ok", "okay", "sige"]
    let wakeReplies = ["Po?", "Opo?", "Andito po.", "Ano po 'yun?"]
    let findPersonPhrases = ["hanapin mo ako", "hanapin mo ko", "hanap ka ng tao", "hanapin mo ang tao",
                             "humarap ka", "harap ka sa akin", "find me", "look for me"]
    let visionPhrases = ["ano ang nakikita mo", "ano nakikita mo", "ano makikita mo", "ano ang meron sa harap",
                         "anong meron sa harap", "ano meron sa harap mo", "ano ginagawa ko", "ano ang ginagawa ko",
                         "ano ba ginagawa ko", "ano yan", "ano 'yan", "ano ito", "ano 'to", "kilalanin mo",
                         "kilala mo ba ito", "kilala mo ba yan", "ano suot ko", "ano ang suot ko", "ano hawak ko",
                         "ano ang hawak ko", "tignan mo ako", "tingnan mo ako", "tignan mo ito", "tingnan mo ito"]
    let photoPhrases = ["kuha ng litrato", "kunan mo ako", "kunan mo ako ng litrato", "kunan mo ako ng picture",
                        "kuha ng picture", "magpicture", "take a picture", "take picture", "picture mo ako", "kunan ng picture"]
    let shortReplyWords: Set<String> = ["oo", "opo", "po", "hindi", "ayaw", "sige", "ok", "okay", "ayos", "bakit", "ano", "sino",
                                        "saan", "paano", "talaga", "weh", "ha", "yes", "no", "yep", "nope", "ayun", "wag", "huwag",
                                        "tama", "mali", "ulit"]
    let unknownGreetings = ["Kumusta, ano ginagawa mo ngayon.", "Hi kaibigan na tao! Gusto mo bang makipag laro sa akin.",
                            "Kumusta! Saan pala kayo papunta?", "Hello! Pwede mo ba akong Kausapin?", "Hi! kausapin mo ako",
                            "Ngayon ka lang ba naka kita ng laruan na kagaya ko", "Kumain na ba kayo", "tara laro tayo",
                            "Huwag mo ako kalimutan na e charge!"]
    let searchFoundLines = ["Ayan, nakita na kita!", "Aha! Nakita kita!", "Andyan ka pala!"]

    // MARK: - Tracking state
    var started = false
    var lastPersonSeen: Int64 = nowMs()
    var faceTooClose = false
    var lastSendTime: Int64 = 0
    let sendIntervalMs: Int64 = 300
    var outputServoAngle: Float = -1
    var lastServoStepTime: Int64 = 0
    let servoMax: Float = 160
    let servoStart: Float = 80
    var lastTrackTurnCmd: String? = nil
    var lastTrackTurnTime: Int64 = 0
    var voiceOverrideActive = false
    var timedToken = 0
    var lastMotionTime: Int64 = nowMs()
    let personTimeoutMs: Int64 = 4000

    // recognition (main)
    var recentMatches: [FaceStore.MatchResult?] = []
    var recentUnknown: [(Int64, [Float])] = []
    var lastUnknownEmbedding: [Float]? = nil
    var lastGreetedName = ""
    var lastGreetedTime: Int64 = 0
    var lastUnknownGreetTime: Int64 = 0
    let greetingCooldownMs: Int64 = 60_000

    // camera queue only
    var lastRecogTime: CFAbsoluteTime = 0
    /// Binabasa ng camera queue (benign race)
    var sleepFlag = false

    // MARK: - Voice / Gemini state
    var isSpeaking = false
    var awakeUntil: Int64 = 0
    var lastRobotReplyTime: Int64 = 0
    var geminiBusy = false
    var lastGeminiRequest: Int64 = 0
    var geminiCooldownUntil: Int64 = 0
    var lastGeminiErrorSpeak: Int64 = 0
    var queuedCandidates: [String]? = nil
    var queuedAt: Int64 = 0
    let geminiMinIntervalMs: Int64 = 4000
    var lastFastStop: Int64 = 0
    var micResumeWork: DispatchWorkItem? = nil

    // MARK: - Sleep
    var sleepAwakeSince: Int64 = nowMs()
    var sleepBusyEndedAt: Int64 = 0
    var sleepPrevServo: Float = -1
    let sleepServoAngle = 20
    var espSleepingLast = false

    // MARK: - Person search
    var searchActive = false
    var searchPhaseLocking = false
    var searchStart: Int64 = 0
    var searchLockStart: Int64 = 0
    var searchLastFace: Int64 = 0
    var searchCentered = 0
    var searchTurnCmd = "RIGHT"
    var searchTimer: Timer? = nil
    let searchMaxMs: Int64 = 25_000
    let searchLockWaitMs: Int64 = 4_500
    let searchFreshMs: Int64 = 2_500
    let searchTilts = [80, 105, 55]

    // MARK: - Pit
    var pitActiveLast = false
    var pitReactionUntil: Int64 = 0
    var lastPitReaction: Int64 = 0
    let pitCooldownMs: Int64 = 6000
    let pitReactionMinMs: Int64 = 3500
    let pitLookDownAngle = 15

    // MARK: - Head scan
    var headScanActive = false
    var lastHeadScanEnd: Int64 = 0
    var headScanTimer: Timer? = nil

    // MARK: - ESP link
    var pingInFlight = false
    var pingFailCount = 0
    var autoFindBusy = false
    var autoFindLast: Int64 = 0
    var autoFindBackoff: Int64 = 60_000

    // MARK: - Timers
    var pingTimer: Timer? = nil
    var tickTimer: Timer? = nil
    var tickCount = 0

    // MARK: - Start

    func start() {
        if started { return }
        started = true
        GeminiBrain.language = settings.language
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true

        wireCallbacks()
        MicManager.requestPermissions { [weak self] micOK, speechOK in
            guard let self = self else { return }
            if micOK {
                self.mic.start()
            } else {
                self.status = "❌ Walang mic permission (Settings > Rustech > Microphone)"
                self.micInfo = "mic OFF: pahintulutan ang Microphone sa Settings > Rustech"
            }
        }
        camera.start()
        if !embedder.isReady { addLog("face model", embedder.statusNote) }

        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.pingEsp32() }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func wireCallbacks() {
        camera.onFrame = { [weak self] pb in self?.handleCameraFrame(pb) }

        speaker.onStart = { [weak self] in
            onMain {
                guard let self = self else { return }
                self.isSpeaking = true
                self.micResumeWork?.cancel()
                self.mic.setPaused(true)
            }
        }
        speaker.onFinish = { [weak self] in
            onMain { self?.scheduleMicResume() }
        }

        mic.onCandidates = { [weak self] cands in
            onMain { self?.handleRecognized(cands) }
        }
        mic.onPartial = { [weak self] text in
            onMain { self?.handlePartial(text) }
        }
        mic.onInfo = { [weak self] msg in
            onMain {
                self?.micInfo = msg
                self?.addLog("Mic", msg)
            }
        }
        mic.onLevel = { [weak self] level in
            onMain { self?.micLevel = level }
        }
        mic.onSpeechStart = { [weak self] in
            onMain {
                guard let self = self, !self.isSpeaking, !self.sleeping else { return }
                self.eyes.flashMood(.listening, duration: 1.5)
            }
        }
        mic.whisperPrompt = { [weak self] in
            guard let self = self else { return "" }
            var seen: [String] = []
            for c in self.commands.all() {
                for v in c.triggerVariants() where v.count <= 40 && !seen.contains(v) { seen.append(v) }
            }
            return String(("Rustech robot. Mga utos: " + seen.prefix(40).joined(separator: ", ")).prefix(350))
        }
        mic.contextual = { [weak self] in
            guard let self = self else { return [] }
            var out = self.settings.wakeAliases.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for c in self.commands.all() { out.append(contentsOf: c.triggerVariants()) }
            return Array(out.prefix(100))
        }
    }

    private func scheduleMicResume() {
        micResumeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.isSpeaking = false
            self.mic.setPaused(false)
            if self.settings.wakeEnabled && self.awakeUntil > 0 {
                self.awakeUntil = max(self.awakeUntil, nowMs() + 8000)
            }
        }
        micResumeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
    }

    // MARK: - Log / speak

    func addLog(_ heard: String, _ result: String) {
        let e = VoiceLogEntry(time: Date(), heard: heard, result: result)
        voiceLog.insert(e, at: 0)
        if voiceLog.count > 120 { voiceLog.removeLast(voiceLog.count - 120) }
    }

    func speak(_ text: String) {
        if !settings.ttsEnabled { return }
        lastRobotReplyTime = nowMs()
        speaker.speak(text)
    }

    // MARK: - 1s tick

    func tick() {
        tickCount += 1
        camera.refreshOrientation()
        if tickCount % 10 == 0 { autoSleepCheck() }
        headScanWatcher()
        if sleeping && tickCount % 2 == 0 {
            eyes.setMood(.sleepy)
            esp.send("SLEEP_ON", fast: true)
        }
    }

    // MARK: - Camera frames (camera queue)

    private func handleCameraFrame(_ pb: CVPixelBuffer) {
        if sleepFlag { return }
        let obs = FaceDetector.detect(pb)
        var emb: [Float]? = nil
        let now = CFAbsoluteTimeGetCurrent()
        if let o = obs, embedder.isReady, now - lastRecogTime > 0.6 {
            lastRecogTime = now
            let wpx = Float(o.box.width) * Float(CVPixelBufferGetWidth(pb))
            if abs(o.yawDeg) < 25 && abs(o.rollDeg) < 30 && wpx >= 60 {
                if let input = FaceAligner.alignedInput(pb: pb, obs: o) { emb = embedder.embed(input) }
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onFrameResult(obs, emb)
        }
    }

    private func onFrameResult(_ obs: FaceObs?, _ emb: [Float]?) {
        if sleeping { return }
        if let o = obs {
            handleFaceFound(o, emb)
        } else {
            handleNoFace()
        }
    }

    private func handleFaceFound(_ o: FaceObs, _ emb: [Float]?) {
        let now = nowMs()
        lastPersonSeen = now
        let ratio = Float(o.box.width)
        let close = Float(settings.closeRatio)
        if !faceTooClose && ratio > close { faceTooClose = true }
        else if faceTooClose && ratio < close * 0.9 { faceTooClose = false }
        eyes.setMood(faceTooClose ? .angry : .alert)

        let command = computeCommand(o.box)
        if command == "LEFT" || command == "RIGHT" {
            lastTrackTurnCmd = command
            lastTrackTurnTime = now
        }
        if searchActive { searchOnFace(command) }
        let servo = computeServoAngle(Float(o.box.midY))
        if !voiceOverrideActive { sendThrottled(command, servo: servo) }

        if let e = emb { handleEmbedding(e) }
    }

    private func handleNoFace() {
        if !(searchActive && !searchPhaseLocking) && !voiceOverrideActive {
            sendThrottled("STOP", servo: nil)
        }
        if nowMs() - lastPersonSeen > personTimeoutMs {
            eyes.setMood(.idle)
            if recognizedName != nil { recognizedName = nil }
        } else {
            eyes.setMood(.searching)
        }
        if searchActive && searchPhaseLocking && nowMs() - max(searchLockStart, searchLastFace) > searchLockWaitMs {
            searchPhaseLocking = false   // maling detect / nawala - ituloy ang ikot
            searchCentered = 0
        }
    }

    // MARK: - Tracking math

    func computeCommand(_ box: CGRect) -> String {
        let ratio = Float(box.width)
        if ratio > Float(settings.closeRatio) { return "BACKWARD" }
        let cx = Float(box.midX)
        let dead: Float = 1.0 / 3.5 / 2.0
        if cx < 0.5 - dead { return "RIGHT" }
        if cx > 0.5 + dead { return "LEFT" }
        if ratio < Float(settings.tooFarRatio) { return "STOP" }
        if ratio < Float(settings.farRatio) { return "FORWARD" }
        return "STOP"
    }

    func computeServoAngle(_ verticalRatio: Float) -> Int {
        if outputServoAngle < 0 { outputServoAngle = servoStart }
        let now = nowMs()
        if now - lastServoStepTime >= 250 {
            lastServoStepTime = now
            let error = 0.5 - verticalRatio
            if abs(error) > 0.06 {
                let dir: Float = settings.servoInvert ? -1 : 1
                let errorDeg = error * 45 * dir
                let step = max(-10, min(10, errorDeg * 0.65))
                outputServoAngle = max(0, min(servoMax, outputServoAngle + step))
            }
        }
        return Int(outputServoAngle.rounded())
    }

    func trackDir(_ c: String) -> String {
        if !settings.trackInvertTurn { return c }
        if c == "LEFT" { return "RIGHT" }
        if c == "RIGHT" { return "LEFT" }
        return c
    }

    func sendThrottled(_ command: String, servo: Int?) {
        let now = nowMs()
        if sleeping || now < pitReactionUntil { return }
        if now - lastSendTime < sendIntervalMs { return }
        lastSendTime = now
        sendCmd(trackDir(command), servo: servo)
    }

    func sendCmd(_ cmd: String, servo: Int? = nil) {
        let u = cmd.uppercased()
        if movementActions.contains(u) || u == "DANCE" || u == "SHAKING" { lastMotionTime = nowMs() }
        esp.send(cmd, servo: servo)
    }

    /// Galaw na inuulit tuwing 300ms (kailangan ng ESP32 firmware) hanggang matapos ang tagal, tapos STOP.
    func sendTimed(_ command: String, ms: Int) {
        cancelPersonSearch()
        voiceOverrideActive = true
        timedToken += 1
        let token = timedToken
        var dir = command.uppercased()
        if settings.voiceInvertTurn {
            if dir == "LEFT" { dir = "RIGHT" } else if dir == "RIGHT" { dir = "LEFT" }
        }
        let end = nowMs() + Int64(ms)
        let d = dir
        func loop() {
            if token != self.timedToken { return }
            self.sendCmd(d)
            if nowMs() < end {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { loop() }
            } else {
                self.sendCmd("STOP")
                self.voiceOverrideActive = false
            }
        }
        loop()
    }

    func sendForceStop(attempt: Int = 0) {
        esp.send("FORCE_STOP", fast: true) { [weak self] body in
            if body == nil && attempt < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.sendForceStop(attempt: attempt + 1) }
            }
        }
    }

    // MARK: - Recognition handling

    private func voteMatch(_ m: FaceStore.MatchResult?) -> FaceStore.MatchResult? {
        recentMatches.append(m)
        while recentMatches.count > 3 { recentMatches.removeFirst() }
        var groups: [String: [Float]] = [:]
        for r in recentMatches { if let r = r { groups[r.name, default: []].append(r.similarity) } }
        guard let best = groups.max(by: { $0.value.count < $1.value.count }) else { return nil }
        if best.value.count < 2 { return nil }
        let avg = best.value.reduce(0, +) / Float(best.value.count)
        return FaceStore.MatchResult(name: best.key, similarity: avg)
    }

    private func handleEmbedding(_ e: [Float]) {
        let raw = faces.match(e)
        let voted = voteMatch(raw)
        if let v = voted {
            status = "Kilala: \(v.name) (\(Int(v.similarity * 100))%)"
            canEnroll = false
            lastUnknownEmbedding = nil
            recentUnknown.removeAll()
            recognizedName = v.name
            greetIfNeeded(v.name)
        } else if raw == nil {
            status = faces.isEmpty() ? "May tao pero wala pang naka-enroll na mukha" : "May Tao"
            lastUnknownEmbedding = e
            let now = nowMs()
            recentUnknown.removeAll { now - $0.0 > 8000 }
            recentUnknown.append((now, e))
            while recentUnknown.count > 8 { recentUnknown.removeFirst() }
            canEnroll = true
            recognizedName = nil
            greetUnknownIfNeeded()
        }
    }

    /// Ibinabalik ang True kung na-enroll.
    @discardableResult
    func enroll(name: String) -> Bool {
        guard let e = lastUnknownEmbedding else {
            status = "Wala pang mukha na nakuha, subukan ulit"
            return false
        }
        let now = nowMs()
        let snap = recentUnknown.filter { now - $0.0 <= 8000 }.map { $0.1 }
        let samples = FaceStore.filterConsistent(snap.isEmpty ? [e] : snap)
        faces.enroll(name, samples)
        recentUnknown.removeAll()
        lastUnknownEmbedding = nil
        canEnroll = false
        status = "Na-enroll: \(name)"
        return true
    }

    // MARK: - Greetings

    func greetIfNeeded(_ name: String) {
        if sleeping || !settings.greetingsEnabled || isSpeaking { return }
        let now = nowMs()
        if name == lastGreetedName && now - lastGreetedTime < greetingCooldownMs { return }
        lastGreetedName = name
        lastGreetedTime = now
        eyes.flashMood(.alert, duration: 2.5)
        sayDynamicOrFallback(cue: "May nakita kang kilalang kaibigan/kasama na si \(name) sa harap mo ngayon - batiin mo siya nang maikli at natural, parang kakakita mo lang talaga sa kanya.",
                             fallback: "Kumusta, \(name)!")
    }

    func greetUnknownIfNeeded() {
        if sleeping || !settings.greetingsEnabled || isSpeaking { return }
        let now = nowMs()
        if now - lastUnknownGreetTime < greetingCooldownMs { return }
        lastUnknownGreetTime = now
        eyes.flashMood(.alert, duration: 2.5)
        sayDynamicOrFallback(cue: "May nakita kang BAGONG tao sa harap mo na hindi mo pa kilala - batiin mo siya nang friendly, maikli, at natural.",
                             fallback: unknownGreetings.randomElement() ?? "Hello!")
    }

    func sayDynamicOrFallback(cue: String, fallback: String) {
        if canUseGemini() && !geminiBusy {
            settings.bumpGeminiCount()
            gemini.sayLine(apiKey: settings.geminiKey, model: settings.geminiModel, cue: cue) { [weak self] res in
                onMain {
                    guard let self = self else { return }
                    if case .ok(let r) = res, !r.text.isEmpty { self.speak(r.text) } else { self.speak(fallback) }
                }
            }
        } else {
            speak(fallback)
        }
    }

    func canUseGemini() -> Bool {
        return settings.geminiEnabled && !settings.geminiKey.isEmpty && nowMs() >= geminiCooldownUntil &&
            settings.geminiUsedToday() < settings.geminiDailyLimit
    }

    // MARK: - ESP32 link

    func pingEsp32() {
        if pingInFlight { return }
        pingInFlight = true
        esp.ping { [weak self] body in
            onMain {
                guard let self = self else { return }
                self.pingInFlight = false
                self.onPingResult(body)
            }
        }
    }

    private func onPingResult(_ body: String?) {
        guard let body = body else {
            pingFailCount += 1
            if pingFailCount >= 3 && esp32Connected { esp32Connected = false }
            if pingFailCount >= 8 { maybeAutoFindEsp32() }
            return
        }
        pingFailCount = 0
        autoFindBackoff = 60_000
        if !esp32Connected { esp32Connected = true }
        let state = Esp32Client.state(of: body)
        if espState != state { espState = state }

        let espSleeping = state == "SLEEPING_IR" || state == "SLEEP_ALERT" || state == "SLEEP_ULTRASONIC_OSC"
        if espSleeping && !espSleepingLast && !sleeping { enterSleep(source: "ESP32 natulog (pit/stuck)", auto: false) }
        espSleepingLast = espSleeping

        let pit = Esp32Client.field("PIT", in: body)
        let active = pit != nil && !(pit ?? "").isEmpty && pit != "0"
        if active && !pitActiveLast { onPitDetected(pit ?? "") }
        pitActiveLast = active
    }

    func maybeAutoFindEsp32() {
        if !settings.esp32AutoFind || autoFindBusy { return }
        let now = nowMs()
        if now - autoFindLast < autoFindBackoff { return }
        autoFindLast = now
        autoFindBusy = true
        let current = settings.esp32Host
        let started = Esp32Finder.scanAsync(currentIP: current) { [weak self] found in
            guard let self = self else { return }
            self.autoFindBusy = false
            let others = found.filter { $0 != current }
            if found.contains(current) {
                self.pingFailCount = 0
            } else if others.count == 1 {
                self.settings.esp32IP = others[0]
                self.pingFailCount = 0
                self.autoFindBackoff = 60_000
                self.status = "🔎 Nahanap ang robot sa \(others[0]) - na-update ang IP"
                self.addLog("auto-hanap ng ESP32", others[0])
            } else {
                self.autoFindBackoff = min(600_000, self.autoFindBackoff * 2)
                if others.count > 1 { self.status = "May \(others.count) posibleng robot sa WiFi - piliin sa Settings > ESP32" }
            }
        }
        if !started { autoFindBusy = false }
    }

    func manualFindEsp32(completion: @escaping ([String]) -> Void) {
        let started = Esp32Finder.scanAsync(currentIP: nil) { found in completion(found) }
        if !started { completion([]) }
    }

    // MARK: - Pit

    private func onPitDetected(_ side: String) {
        let now = nowMs()
        if !settings.pitEnabled || now - lastPitReaction < pitCooldownMs { return }
        lastPitReaction = now
        pitReactionUntil = now + 9000
        cancelPersonSearch()
        headScanActive = false
        let prev = outputServoAngle
        outputServoAngle = Float(pitLookDownAngle)
        esp.sendServoOnly(pitLookDownAngle)
        eyes.flashMood(.surprised, duration: Double(pitReactionMinMs + 1500) / 1000.0)
        let label = side.uppercased().contains("L") && !side.uppercased().contains("R") ? "kaliwa" :
            (side.uppercased().contains("R") && !side.uppercased().contains("L") ? "kanan" : "harap")
        status = "⚠️ May butas/bangin sa \(label)!"
        addLog("pit sensor", "na-trigger (\(side))")
        speak(settings.pitPhrase)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(pitReactionMinMs) / 1000.0) { [weak self] in
            self?.finishPitReaction(prev: prev, startedAt: now)
        }
    }

    private func finishPitReaction(prev: Float, startedAt: Int64) {
        let now = nowMs()
        if isSpeaking && now - startedAt < 7000 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.finishPitReaction(prev: prev, startedAt: startedAt) }
            return
        }
        pitReactionUntil = 0
        eyes.clearFlash()
        let restore = prev >= 0 ? prev : Float(searchTilts[0])
        outputServoAngle = restore
        esp.sendServoOnly(Int(restore))
    }

    // MARK: - Sleep

    func noteInteraction() {
        sleepAwakeSince = nowMs()
    }

    func enterSleep(source: String, auto: Bool) {
        if sleeping { return }
        cancelPersonSearch()
        headScanActive = false
        queuedCandidates = nil
        sleeping = true
        sleepFlag = true
        awakeUntil = 0
        sendCmd("STOP")
        esp.send("SLEEP_ON", fast: true)
        sleepPrevServo = outputServoAngle
        outputServoAngle = Float(sleepServoAngle)
        esp.sendServoOnly(sleepServoAngle)
        eyes.clearFlash()
        eyes.setMood(.sleepy)
        status = "😴 Natutulog... (sabihin ang wake word para gisingin)"
        addLog(source, auto ? "😴 natulog (timer)" : "😴 sleep mode")
        speak(settings.sleepSayText)
    }

    func wakeUp(heard: String) {
        if !sleeping { return }
        sleeping = false
        sleepFlag = false
        esp.send("SLEEP_OFF", fast: true)
        esp.send("WAKE", fast: true)
        eyes.clearFlash()
        eyes.setMood(.idle)
        sleepAwakeSince = nowMs()
        let restore = sleepPrevServo >= 0 ? sleepPrevServo : Float(searchTilts[0])
        outputServoAngle = restore
        esp.sendServoOnly(Int(restore))
        awakeUntil = nowMs() + Int64(settings.wakeWindowSec) * 1000
        eyes.flashMood(.alert, duration: 2.0)
        status = "🔔 Gising na!"
        addLog(heard, "🔔 gising mula sa tulog")
        speak(settings.sleepWakeText)
        if searchBlockedReason() == nil { startPersonSearch(source: heard) }
    }

    private func autoSleepCheck() {
        let minutes = settings.sleepIdleMinutes
        if minutes <= 0 || sleeping { return }
        let now = nowMs()
        let busy = isSpeaking || geminiBusy || now < pitReactionUntil
        if busy { sleepBusyEndedAt = now; return }
        if now - sleepBusyEndedAt < 20_000 { return }
        if settings.sleepForceTimer {
            if now - sleepAwakeSince >= Int64(minutes) * 60_000 { enterSleep(source: "auto", auto: true) }
        } else {
            if searchActive || headScanActive { return }
            let last = max(lastPersonSeen, lastMotionTime, sleepAwakeSince)
            if now - last >= Int64(minutes) * 60_000 { enterSleep(source: "auto", auto: true) }
        }
    }

    // MARK: - Person search ("hanapin mo ako")

    func searchBlockedReason() -> String? {
        if !settings.personSearchEnabled { return "naka-off sa settings" }
        if searchActive { return "naghahanap na" }
        if nowMs() - lastPersonSeen < searchFreshMs { return "may nakikita nang tao" }
        return nil
    }

    @discardableResult
    func startPersonSearch(source: String, flashSearchEyes: Bool = true) -> Bool {
        if let why = searchBlockedReason() {
            if why != "may nakikita nang tao" { addLog(source, "hanap-tao: hindi sinimulan (\(why))") }
            return false
        }
        let now = nowMs()
        searchActive = true
        searchPhaseLocking = false
        searchStart = now
        searchCentered = 0
        searchLastFace = 0
        headScanActive = false
        if let last = lastTrackTurnCmd, now - lastTrackTurnTime < 60_000 { searchTurnCmd = last } else { searchTurnCmd = "RIGHT" }
        let tilt = searchTilts[0]
        outputServoAngle = Float(tilt)
        sendCmd("STOP", servo: tilt)
        status = "🔍 Hinahanap ka..."
        if flashSearchEyes { eyes.flashMood(.searching, duration: 25) }
        addLog(source, "hanap-tao: nagsimula (ikot \(searchTurnCmd))")
        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.searchStep() }
        return true
    }

    private func searchStep() {
        if !searchActive { searchTimer?.invalidate(); searchTimer = nil; return }
        let now = nowMs()
        if now - searchStart > searchMaxMs {
            finishPersonSearch(found: now - searchLastFace < 1500, why: "timeout", line: nil)
            return
        }
        if searchPhaseLocking { return }
        let idx = Int((now - searchStart) / 9000) % searchTilts.count
        sendCmd(trackDir(searchTurnCmd), servo: searchTilts[idx])
    }

    private func searchOnFace(_ command: String) {
        searchLastFace = nowMs()
        if !searchPhaseLocking {
            searchPhaseLocking = true
            searchLockStart = nowMs()
            searchCentered = 0
            sendCmd("STOP")
            eyes.clearFlash()
            status = "🔍 May nakita! Nilo-lock ang mukha..."
        }
        if command == "LEFT" || command == "RIGHT" {
            searchCentered = 0
            return
        }
        searchCentered += 1
        if searchCentered >= 3 { finishPersonSearch(found: true, why: "naka-lock ang mukha", line: nil) }
    }

    func finishPersonSearch(found: Bool, why: String, line: String?) {
        if !searchActive { return }
        searchActive = false
        searchTimer?.invalidate()
        searchTimer = nil
        eyes.clearFlash()
        if found {
            eyes.flashMood(.alert, duration: 2.5)
            status = "✅ Nakita ka na at naka-lock ang mukha"
            if settings.wakeEnabled { awakeUntil = max(awakeUntil, nowMs() + Int64(settings.wakeWindowSec) * 1000) }
            speak(line ?? (searchFoundLines.randomElement() ?? "Nakita kita!"))
        } else {
            sendCmd("STOP")
            status = "🔍 Hindi kita nahanap"
            speak(line ?? "Hindi kita makita. Lumapit ka naman o humarap sa camera ko.")
        }
        addLog("hanap-tao", "\(why) (\(found ? "nakita" : "hindi nakita"))")
    }

    func cancelPersonSearch() {
        if !searchActive { return }
        searchActive = false
        searchTimer?.invalidate()
        searchTimer = nil
        eyes.clearFlash()
        addLog("hanap-tao", "kinansela")
    }

    // MARK: - Idle head scan (taas-baba ng ulo kapag 1 minutong walang tao)

    private func headScanWatcher() {
        let now = nowMs()
        let idleTooLong = now - lastPersonSeen > 60_000
        let mustStay = sleeping || now < pitReactionUntil
        if headScanActive && (!idleTooLong || mustStay) {
            headScanActive = false
            lastHeadScanEnd = now
            headScanTimer?.invalidate()
        }
        let cooled = now - lastHeadScanEnd > 60_000
        let eligible = idleTooLong && cooled && !searchActive && !mustStay && settings.showEyes
        if eligible && !headScanActive {
            headScanActive = true
            animateServo(to: 138, seconds: 3.0) { [weak self] in
                guard let self = self, self.headScanActive else { return }
                self.animateServo(to: 15, seconds: 3.0) {
                    self.headScanActive = false
                    self.lastHeadScanEnd = nowMs()
                }
            }
        }
    }

    private func animateServo(to target: Int, seconds: Double, done: @escaping () -> Void) {
        let start = outputServoAngle >= 0 ? outputServoAngle : servoStart
        let steps = max(1, Int(seconds / 0.05))
        var count = 0
        headScanTimer?.invalidate()
        headScanTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            guard let self = self, self.headScanActive else { t.invalidate(); return }
            count += 1
            let f = Float(count) / Float(steps)
            let angle = max(0, min(self.servoMax, start + (Float(target) - start) * f))
            self.outputServoAngle = angle
            self.sendCmd("STOP", servo: Int(angle.rounded()))
            if count >= steps {
                t.invalidate()
                done()
            }
        }
    }

    // MARK: - Photo

    func takePicture() {
        speak("Sige, smile!")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.camera.captureNextFrame { pb in
                let img = CameraService.uiImage(from: pb, mirrored: false)
                onMain {
                    guard let self = self, let img = img else { return }
                    self.photoPreview = img
                    self.savePhoto(img)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { self.photoPreview = nil }
                }
            }
        }
    }

    private func savePhoto(_ img: UIImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            if status == .authorized || status == .limited {
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: img)
                }, completionHandler: { ok, _ in
                    onMain { self.status = ok ? "📸 Na-save ang litrato" : "❌ Hindi na-save ang litrato" }
                })
            } else {
                onMain { self.status = "❌ Walang Photos permission" }
            }
        }
    }
}

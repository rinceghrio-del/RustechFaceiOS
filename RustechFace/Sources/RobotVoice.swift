import Foundation
import UIKit

extension RobotController {

    // MARK: - Pagpasok ng narinig

    func handleRecognized(_ rawList: [String]) {
        var cands: [String] = []
        for r in rawList {
            let n = TextUtil.normalizeHeard(r)
            if !n.isEmpty && !cands.contains(n) { cands.append(n) }
        }
        if cands.isEmpty { return }
        handleVoiceCommand(cands)
    }

    /// Partial result (Apple Speech lang): mabilis na STOP.
    func handlePartial(_ partial: String) {
        let n = TextUtil.normalizeHeard(partial)
        if n.isEmpty { return }
        if hasStopWord([n]) && nowMs() - lastFastStop > 3000 {
            lastFastStop = nowMs()
            addLog(n, doVoiceStop(speakIt: true))
        }
    }

    // MARK: - STOP

    func hasStopWord(_ cands: [String]) -> Bool {
        for c in cands {
            for s in stopStems where c.contains(s) { return true }
        }
        return false
    }

    @discardableResult
    func doVoiceStop(speakIt: Bool = true) -> String {
        timedToken += 1
        voiceOverrideActive = false
        sendForceStop()
        cancelPersonSearch()
        queuedCandidates = nil
        flashCommandEyes(nil)
        if speakIt && settings.ttsEnabled {
            speaker.stop()
            speak("Hihinto na po!")
        }
        return "FORCE_STOP"
    }

    // MARK: - Wake word

    func wakeAliasSet() -> Set<String> {
        var out = Set<String>()
        let parts = settings.wakeAliases.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        for p in parts {
            let n = TextUtil.normWake(p)
            if n.count >= 3 { out.insert(n) }
        }
        out.insert("rustech")
        return out
    }

    func isWakeToken(_ joined: String, _ aliases: Set<String>) -> Bool {
        if joined.count < 3 { return false }
        if aliases.contains(joined) { return true }
        if joined.count >= 5 && TextUtil.levenshtein(joined, "rustech") <= 2 { return true }
        for a in aliases where a.count >= 7 && TextUtil.levenshtein(joined, a) <= 1 { return true }
        return false
    }

    /// Ibinabalik ang natitirang teksto pagkatapos ng wake word ("" kung wake word lang), o nil kung wala.
    func stripWakeWord(_ text: String) -> String? {
        let toks = TextUtil.tokens(text)
        if toks.isEmpty { return nil }
        let aliases = wakeAliasSet()
        let maxStart = wakeFillers.contains(toks[0].lowercased()) ? 1 : 0
        for start in 0...maxStart {
            for n in [2, 1] {
                if start + n > toks.count { continue }
                let joined = TextUtil.normWake(toks[start..<(start + n)].joined())
                if isWakeToken(joined, aliases) {
                    return toks.dropFirst(start + n).joined(separator: " ")
                }
            }
        }
        return nil
    }

    func flashWakeEyes() {
        eyes.flashMood(.angry, duration: 2.0)
    }

    func performWakeAck(heard: String) {
        noteInteraction()
        if esp32Connected { esp.send("WAKE", fast: true) }
        status = "🔔 Gising - sabihin ang utos"
        flashWakeEyes()
        let canSearch = searchBlockedReason() == nil
        speak(canSearch ? "Po? Sandali, hahanapin kita." : (wakeReplies.randomElement() ?? "Po?"))
        if canSearch { startPersonSearch(source: heard, flashSearchEyes: false) }
        addLog(heard, "🔔 wake word")
    }

    func startSearchOnWakeWithCommand(heard: String, remainders: [String]) {
        if sleeping { return }
        let sleepList = sleepPhraseList()
        for t in remainders {
            if findPersonPhrases.contains(where: { t.contains($0) }) { return }
            if sleepList.contains(where: { t.contains($0) }) { return }
            if stopStems.contains(where: { t.contains($0) }) { return }
        }
        if searchBlockedReason() == nil { startPersonSearch(source: heard, flashSearchEyes: false) }
    }

    /// Ibinabalik ang mga alternative na ipoproseso, o nil kung wala nang gagawin.
    func applyWakeGate(_ raw: [String], heard: String) -> [String]? {
        if !settings.wakeEnabled {
            let rests = raw.map { stripWakeWord($0) }
            if rests.contains(where: { $0 != nil }) {
                let rem = rests.compactMap { $0 }.filter { !$0.isEmpty }
                if rem.isEmpty {
                    if searchBlockedReason() == nil {
                        performWakeAck(heard: heard)
                        return nil
                    }
                } else {
                    startSearchOnWakeWithCommand(heard: heard, remainders: rem)
                }
            }
            return raw
        }
        let now = nowMs()
        let windowMs = Int64(settings.wakeWindowSec) * 1000
        let rests = raw.map { stripWakeWord($0) }
        if rests.contains(where: { $0 != nil }) {
            awakeUntil = now + windowMs
            let rem = rests.compactMap { $0 }.filter { !$0.isEmpty }
            if rem.isEmpty {
                performWakeAck(heard: heard)
                return nil
            }
            startSearchOnWakeWithCommand(heard: heard, remainders: rem)
            return rem
        }
        if now < awakeUntil {
            awakeUntil = now + windowMs
            return raw
        }
        addLog(heard, "na-ignore (walang wake word)")
        return nil
    }

    // MARK: - Pangunahing daloy ng utos

    func sleepPhraseList() -> [String] {
        return settings.sleepPhrases.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    }

    func handleVoiceCommand(_ raw: [String]) {
        guard let rawHeard = raw.first else { return }
        var wokeWith: [String]? = nil

        // SLEEP: wake word lang ang papansinin
        if sleeping {
            let rests = raw.map { stripWakeWord($0) }
            if !rests.contains(where: { $0 != nil }) {
                addLog(rawHeard, "😴 natutulog (walang wake word)")
                return
            }
            wakeUp(heard: rawHeard)
            let rem = rests.compactMap { $0 }.filter { !$0.isEmpty }
            if rem.isEmpty { return }
            if hasStopWord(rem) {
                addLog(rawHeard, doVoiceStop())
                return
            }
            wokeWith = rem
        }

        // 0) STOP - palaging gumagana, walang wake word
        if hasStopWord(raw) {
            noteInteraction()
            if nowMs() - lastFastStop < 3000 {
                addLog(rawHeard, "FORCE_STOP (nasagot na agad)")
            } else {
                addLog(rawHeard, doVoiceStop())
            }
            if settings.wakeEnabled { awakeUntil = nowMs() + Int64(settings.wakeWindowSec) * 1000 }
            return
        }

        // 0b) wake gate
        var candidates: [String]
        if let w = wokeWith {
            candidates = w
        } else {
            guard let c = applyWakeGate(raw, heard: rawHeard) else { return }
            candidates = c
        }
        guard let heardText = candidates.first else { return }
        if settings.wakeEnabled || candidates.contains(where: { stripWakeWord($0) != nil }) { noteInteraction() }

        // lokal na mga utos
        if let r = tryFindPerson(candidates) { noteInteraction(); addLog(heardText, r); return }
        if let r = trySleepCommand(candidates) { noteInteraction(); addLog(heardText, r); return }
        if let r = tryDisplayCommand(candidates) { noteInteraction(); addLog(heardText, r); return }
        if let r = tryPhotoCommand(candidates) { noteInteraction(); addLog(heardText, r); return }

        if !canUseGemini() {
            var reason = ""
            if settings.geminiEnabled {
                if settings.geminiKey.isEmpty { reason = " (walang Gemini API key)" }
                else if settings.geminiUsedToday() >= settings.geminiDailyLimit { reason = " (naabot ang daily limit ng Gemini)" }
                else { reason = " (Gemini cooldown)" }
            }
            let local = processVoiceCommand(candidates)
            if local != "walang tumugma" { noteInteraction() }
            addLog(heardText, local + reason)
            return
        }

        // maiikling eksaktong utos - lokal at instant
        if let exact = findExactCustomCommand(candidates) {
            flashCommandEyes(exact)
            speak(exact.randomReply())
            if !exact.action.isEmpty { executeActions(exact.action) }
            noteInteraction()
            addLog(heardText, "custom: \"\(exact.trigger)\"")
            return
        }

        // vision question
        if candidates.contains(where: { t in visionPhrases.contains(where: { t.contains($0) }) }) {
            noteInteraction()
            askGeminiVision(question: heardText)
            addLog(heardText, "vision")
            return
        }

        if !isAcceptableShortReply(heardText) {
            addLog(heardText, "na-ignore (masyadong maikli)")
            return
        }
        if geminiBusy { queueGemini(candidates, why: "nag-iisip pa si Rustech"); return }
        if nowMs() - lastGeminiRequest < geminiMinIntervalMs { queueGemini(candidates, why: "masyadong mabilis"); return }
        askGemini(candidates)
    }

    func isAcceptableShortReply(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if t.count >= 4 { return true }
        let recently = nowMs() - lastRobotReplyTime < 12_000
        return recently && shortReplyWords.contains(t)
    }

    /// Custom command na halos eksaktong tumutugma (hanggang +1 salita lang ang sobra) - lokal at instant.
    func findExactCustomCommand(_ cands: [String]) -> VoiceCommand? {
        for t in cands {
            guard let c = commands.findMatch(t) else { continue }
            let words = t.split(whereSeparator: { $0.isWhitespace }).count
            var triggerWords = 0
            for v in c.triggerVariants() where t.contains(v) {
                triggerWords = max(triggerWords, v.split(whereSeparator: { $0.isWhitespace }).count)
            }
            if triggerWords == 0 { continue }
            if words <= triggerWords + 1 { return c }
        }
        return nil
    }

    // MARK: - Lokal na utos

    func tryFindPerson(_ cands: [String]) -> String? {
        if !cands.contains(where: { t in findPersonPhrases.contains(where: { t.contains($0) }) }) { return nil }
        flashCommandEyes(nil)
        let blocked = searchBlockedReason()
        if blocked == nil {
            startPersonSearch(source: "voice")
            speak("Sige, hahanapin kita.")
            return "hanap-tao"
        } else if blocked == "may nakikita nang tao" {
            speak("Nakikita na kita, andito ka lang pala!")
            return "hanap-tao: may tao na"
        }
        return "hanap-tao: hindi pwede ngayon (\(blocked ?? ""))"
    }

    func trySleepCommand(_ cands: [String]) -> String? {
        let phrases = sleepPhraseList()
        if phrases.isEmpty || !cands.contains(where: { t in phrases.contains(where: { t.contains($0) }) }) { return nil }
        enterSleep(source: "voice", auto: false)
        return "😴 sleep mode"
    }

    func tryDisplayCommand(_ cands: [String]) -> String? {
        let toCamera = ["ipakita mo ang camera", "ipakita ang camera", "show camera", "switch sa camera", "mag switch sa camera", "mag-switch sa camera"]
        let toEyes = ["balik sa mata", "ipakita ang mata", "ipakita mo ang mata", "show eyes", "back to eyes"]
        if cands.contains(where: { t in toCamera.contains(where: { t.contains($0) }) }) {
            settings.showEyes = false
            speak("Sige, camera na ang ipapakita ko.")
            return "display: camera"
        }
        if cands.contains(where: { t in toEyes.contains(where: { t.contains($0) }) }) {
            settings.showEyes = true
            speak("Sige, balik sa mata.")
            return "display: mata"
        }
        return nil
    }

    func tryPhotoCommand(_ cands: [String]) -> String? {
        if !cands.contains(where: { t in photoPhrases.contains(where: { t.contains($0) }) }) { return nil }
        takePicture()
        return "📸 litrato"
    }

    /// Lokal na pagtutugma (kapag walang Gemini).
    func processVoiceCommand(_ cands: [String]) -> String {
        if hasStopWord(cands) { return doVoiceStop() }
        if let r = tryDisplayCommand(cands) { return r }
        if let r = tryPhotoCommand(cands) { return r }
        for text in cands {
            if let custom = commands.findMatch(text) {
                flashCommandEyes(custom)
                speak(custom.randomReply())
                if !custom.action.isEmpty { executeActions(custom.action) }
                return "custom: \"\(custom.trigger)\""
            }
            if TextUtil.hasWord(text, ["kaliwa", "pakaliwa", "left"]) {
                flashCommandEyes(nil)
                speak("Liliko sa kaliwa.")
                sendTimed("LEFT", ms: settings.voiceMoveMs)
                return "LEFT"
            }
            if TextUtil.hasWord(text, ["kanan", "pakanan", "right"]) {
                flashCommandEyes(nil)
                speak("Liliko sa kanan.")
                sendTimed("RIGHT", ms: settings.voiceMoveMs)
                return "RIGHT"
            }
            if text.contains("sino ako") || text.contains("sino po ako") || text.contains("sino ba ako") {
                if let n = recognizedName { speak("Ikaw ay si \(n)!") }
                else if nowMs() - lastPersonSeen < 3000 { speak("Hindi pa kita kilala. Pwede mo akong i-enroll.") }
                else { speak("Wala akong nakikitang tao ngayon.") }
                return "sino ako"
            }
            if text.contains("sino ka") || text.contains("ano pangalan mo") || text.contains("ano ngalan mo") ||
                text.contains("ano name mo") || text.contains("pangalan mo") || text.contains("name mo") {
                let replies = ["Ako ay si Rustech.. Ang laruan mo na ROBOT!", "Ako ay si Rustech, ang kaibigan mo!",
                               "Ako si Rustech! Handang maglingkod at makipaglaro sa 'yo.",
                               "Rustech ang pangalan ko, ang paborito mong robot companion!",
                               "Ako si Rustech, ang AI robot na laging handang tumulong sa 'yo!"]
                speak(replies.randomElement() ?? replies[0])
                return "sino ka"
            }
        }
        return "walang tumugma"
    }

    // MARK: - Mata sa utos

    func flashCommandEyes(_ cmd: VoiceCommand?) {
        let key = cmd?.expression ?? ""
        if key == "NONE" { return }
        var mood: Mood = .angry
        if !key.isEmpty, let m = Mood.fromKey(key) { mood = m }
        eyes.flashMood(mood, duration: mood == .angry ? 2.0 : 3.0)
    }

    // MARK: - ESP32 actions

    func executeActions(_ field: String) {
        let parts = field.components(separatedBy: "||").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var rest: [String] = []
        var tracks: [String] = []
        for p in parts {
            if let l = TrackList.playList(inAction: p) {
                tracks.append(l)
            } else if p.uppercased().hasPrefix("HOME:") {
                addLog("HOME", "smart home - hindi pa supported sa iOS version")
            } else {
                rest.append(p)
            }
        }
        if !rest.isEmpty { cancelPersonSearch() }
        let dfAllowed = !settings.geminiEnabled && !settings.ttsEnabled
        if dfAllowed, let l = tracks.first {
            let t = TrackList.pick(l)
            if t > 0 { esp.send("PLAY&track=\(t)") }
        }
        for part in rest {
            let up = part.uppercased()
            if movementActions.contains(up) {
                sendTimed(up, ms: settings.voiceMoveMs)
            } else if up == "STOP" {
                _ = doVoiceStop(speakIt: false)
            } else {
                sendCmd(part)
            }
        }
    }

    // MARK: - Gemini

    func queueGemini(_ cands: [String], why: String) {
        queuedCandidates = cands
        queuedAt = nowMs()
        addLog(cands.first ?? "", "naka-pila (\(why))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.drainGeminiQueue() }
    }

    func drainGeminiQueue() {
        guard let c = queuedCandidates else { return }
        let now = nowMs()
        if now - queuedAt > 15_000 {
            queuedCandidates = nil
            addLog(c.first ?? "", "na-ignore (naluma sa pila)")
            return
        }
        if geminiBusy || isSpeaking || now - lastGeminiRequest < geminiMinIntervalMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.drainGeminiQueue() }
            return
        }
        queuedCandidates = nil
        if canUseGemini() { askGemini(c) } else { addLog(c.first ?? "", processVoiceCommand(c)) }
    }

    func buildSituation() -> GeminiBrain.Situation {
        let now = nowMs()
        let seenAgo = (now - lastPersonSeen) / 1000
        var parts: [String] = []
        if searchActive { parts.append("kasalukuyan kang umiikot at naghahanap ng tao gamit ang camera") }
        else if seenAgo < 3 { parts.append("may nakikita kang tao sa camera ngayon") }
        else if seenAgo < 600 { parts.append("walang nakikitang tao sa camera ngayon (huling nakita \(seenAgo) segundo na ang nakalipas)") }
        else { parts.append("matagal nang walang nakikitang tao sa camera") }

        var s = GeminiBrain.Situation()
        s.recognizedName = recognizedName
        s.customCommands = commands.all()
        s.extra = parts.joined(separator: "; ")
        s.knownPeople = faces.allNames()
        s.memory = settings.geminiMemory ? memory.facts(for: recognizedName) : []
        s.deviceInfo = deviceInfo()
        s.allowSearch = settings.geminiSearch
        s.broadSearch = settings.geminiBroadSearch
        return s
    }

    func deviceInfo() -> String {
        let d = UIDevice.current
        let level = d.batteryLevel
        if level < 0 { return "" }
        let pct = Int(level * 100)
        let charging = d.batteryState == .charging || d.batteryState == .full
        return "baterya mo ay \(pct)%" + (charging ? ", naka-charge" : "")
    }

    func askGemini(_ cands: [String]) {
        geminiBusy = true
        lastGeminiRequest = nowMs()
        settings.bumpGeminiCount()
        eyes.flashMood(.thinking, duration: 8)
        status = "🤔 Nag-iisip..."
        gemini.ask(apiKey: settings.geminiKey, model: settings.geminiModel, heard: cands, situation: buildSituation()) { [weak self] res in
            onMain {
                guard let self = self else { return }
                self.geminiBusy = false
                switch res {
                case .ok(let reply): self.onGeminiReply(heard: cands.first ?? "", reply: reply, allowAction: true)
                case .fail(let kind, let detail): self.onGeminiFail(cands, kind: kind, detail: detail)
                }
                if self.queuedCandidates != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.drainGeminiQueue() }
                }
            }
        }
    }

    func onGeminiReply(heard: String, reply: GeminiBrain.Reply, allowAction: Bool) {
        eyes.clearFlash()
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let action = allowAction ? reply.action.uppercased() : "NONE"

        if text.isEmpty && action == "NONE" {
            status = "[MIC] (hindi para sa akin) \(heard)"
            addLog(heard, "gemini: hindi pinansin")
            return
        }
        status = (reply.badge.isEmpty ? "" : reply.badge + " ") + "🤖 Rustech: " + text
        if allowAction && settings.geminiMemory && !reply.remember.isEmpty {
            if memory.add(recognizedName, reply.remember) { addLog("🧬 alaala", String(reply.remember.prefix(80))) }
        }
        if !text.isEmpty {
            if allowAction && settings.geminiMoodEyes && !reply.mood.isEmpty && reply.mood != "NORMAL", let m = Mood.fromKey(reply.mood) {
                eyes.flashMood(m, duration: min(8.0, 2.2 + Double(text.count) * 0.055))
            }
            speak(text)
            if !allowAction { gemini.noteExchange(user: "[tumingin ka sa camera] " + heard, model: text) }
        }
        if allowAction && action == "FIND_PERSON" { startPersonSearch(source: heard) }

        var espAction: String? = nil
        if action == "NONE" || action == "FIND_PERSON" { espAction = nil }
        else if action == "STOP" { espAction = "FORCE_STOP" }
        else if GeminiBrain.allowedActions.contains(action) { espAction = action }
        if let a = espAction {
            flashCommandEyes(nil)
            if a == "FORCE_STOP" { _ = doVoiceStop(speakIt: false) } else { executeActions(a) }
        }
        noteInteraction()
        addLog(heard, "gemini\(reply.badge.isEmpty ? "" : " " + reply.badge) → \"\(String(text.prefix(70)))\" [\(action)\(reply.mood.isEmpty ? "" : "/" + reply.mood)]")
    }

    func onGeminiFail(_ cands: [String], kind: GeminiBrain.FailKind, detail: String) {
        eyes.clearFlash()
        eyes.flashMood(.sad, duration: 2.5)
        let heard = cands.first ?? ""
        if kind == .rateLimit { geminiCooldownUntil = nowMs() + 20_000 }
        let local = processVoiceCommand(cands)
        let label = "gemini FAILED [\(kind)] \(detail)"
        addLog(heard, local == "walang tumugma" ? label : "\(label) → lokal: \(local)")

        if local == "walang tumugma" {
            let now = nowMs()
            if now - lastGeminiErrorSpeak > 15_000 {
                lastGeminiErrorSpeak = now
                switch kind {
                case .rateLimit: speak("Sandali lang, napagod ang utak ko. Mamaya ulit tayo mag-usap.")
                case .network: speak("Wala akong signal ngayon, hindi ako makapag-isip nang malalim.")
                case .badKey, .noKey: speak("Mukhang may mali sa API key ko. Pakitingnan sa menu.")
                case .blocked: speak("Hmm, hindi ko masagot yan. Iba na lang.")
                case .other: speak("May gumulo sa utak ko. Ulitin mo nga.")
                }
            }
        }
    }

    // MARK: - Paningin ni Gemini

    func askGeminiVision(question: String) {
        if !canUseGemini() {
            speak("Kailangan ko ng Gemini para makakita, pakiset ang API key.")
            return
        }
        geminiBusy = true
        eyes.flashMood(.thinking, duration: 10)
        status = "👀 Tinitingnan..."
        let situation = buildSituation()
        camera.captureNextFrame { [weak self] pb in
            let jpeg = CameraService.jpegData(from: pb)
            onMain {
                guard let self = self else { return }
                guard let data = jpeg else {
                    self.geminiBusy = false
                    self.eyes.clearFlash()
                    self.speak("Hindi ko makuha ang larawan ngayon.")
                    return
                }
                self.lastGeminiRequest = nowMs()
                self.settings.bumpGeminiCount()
                self.gemini.see(apiKey: self.settings.geminiKey, model: self.settings.geminiModel,
                                imageBase64: data.base64EncodedString(), question: question, situation: situation) { res in
                    onMain {
                        self.geminiBusy = false
                        switch res {
                        case .ok(let reply): self.onGeminiReply(heard: question, reply: reply, allowAction: false)
                        case .fail(let kind, let detail): self.onGeminiFail([question], kind: kind, detail: detail)
                        }
                    }
                }
            }
        }
    }
}

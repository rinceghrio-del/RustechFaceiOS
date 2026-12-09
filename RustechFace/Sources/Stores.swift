import Foundation

// MARK: - Custom voice commands

struct VoiceCommand: Codable, Equatable, Identifiable {
    var trigger: String
    var reply: String
    var action: String = ""
    var expression: String = ""

    var id: String { return trigger }

    func randomReply() -> String {
        let v = reply.components(separatedBy: "||").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if v.isEmpty { return reply }
        return v[Int.random(in: 0..<v.count)]
    }

    func triggerVariants() -> [String] {
        return trigger.components(separatedBy: "||").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

final class CommandStore: ObservableObject {
    static let shared = CommandStore()
    @Published private(set) var commands: [VoiceCommand] = []
    private let key = "custom_commands_json"
    private let seededKey = "defaults_seeded_v1"

    init() {
        load()
        seedDefaultsIfNeeded()
    }

    private func load() {
        guard let s = UserDefaults.standard.string(forKey: key), let d = s.data(using: .utf8),
              let arr = try? JSONDecoder().decode([VoiceCommand].self, from: d) else { return }
        commands = arr
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(commands), let s = String(data: d, encoding: .utf8) {
            UserDefaults.standard.set(s, forKey: key)
        }
    }

    func add(trigger: String, reply: String, action: String = "", expression: String = "") {
        let t = trigger.trimmingCharacters(in: .whitespaces).lowercased()
        if t.isEmpty { return }
        commands.removeAll { $0.trigger == t }
        commands.append(VoiceCommand(trigger: t, reply: reply.trimmingCharacters(in: .whitespaces),
                                     action: action.trimmingCharacters(in: .whitespaces).uppercased(),
                                     expression: expression.trimmingCharacters(in: .whitespaces).uppercased()))
        persist()
    }

    func replace(old: VoiceCommand, with new: VoiceCommand) {
        commands.removeAll { $0.trigger == old.trigger }
        add(trigger: new.trigger, reply: new.reply, action: new.action, expression: new.expression)
    }

    func remove(trigger: String) {
        commands.removeAll { $0.trigger == trigger }
        persist()
    }

    func all() -> [VoiceCommand] { return commands }

    /// Palitan lahat ng utos (gamit ng Android backup import).
    func replaceAll(_ list: [VoiceCommand]) {
        var seen = Set<String>()
        var clean: [VoiceCommand] = []
        for c in list {
            let t = c.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.isEmpty || seen.contains(t) { continue }
            seen.insert(t)
            clean.append(VoiceCommand(trigger: t,
                                      reply: c.reply.trimmingCharacters(in: .whitespacesAndNewlines),
                                      action: c.action.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                                      expression: c.expression.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()))
        }
        commands = clean
        UserDefaults.standard.set(true, forKey: seededKey)
        persist()
    }

    /// Pinakamahabang (pinaka-espesipikong) trigger variant na nakapaloob sa sinabi.
    func findMatch(_ spoken: String) -> VoiceCommand? {
        var best: (Int, VoiceCommand)? = nil
        for c in commands {
            for v in c.triggerVariants() where spoken.contains(v) {
                if best == nil || v.count > best!.0 { best = (v.count, c) }
            }
        }
        return best?.1
    }

    func seedDefaultsIfNeeded() {
        if UserDefaults.standard.bool(forKey: seededKey) { return }
        let d: [(String, String, String)] = [
            ("abante", "ok sige", "FORWARD"),
            ("saan ka papunta", "wala akong pupuntahan paikot ikot lang ako dito", "RIGHT"),
            ("sino ba si rasti", "si rusty yung magaling na developer! nagtatrabaho sa globe. at nakatira sa pagbilao", ""),
            ("sino si rasti", "si rusty yung magaling na developer! nagtatrabaho sa globe. at nakatira sa pagbilao", ""),
            ("ayaw ko nga", "sige kung ayaw mo eh diwag", ""),
            ("oo ang pangit", "ikaw pangit din", ""),
            ("nakaupo", "sige upo ka lang diyan", ""),
            ("mas pangit ka", "eh di wow", ""),
            ("ikaw saan papunta", "ikot ikot lang", "LEFT"),
            ("ayaw ko", "kung ayaw mo wag mo", ""),
            ("ok lang", "sige mabuti at ok lang", ""),
            ("ikaw anong gawa mo", "paikot ikot lang", "LEFT"),
            ("anong gawa mo", "ikot ikot lang", "LEFT"),
            ("oo ang ganda", "oo naman., pogi kasi ang gumawa sa akin", "FORWARD"),
            ("sayaw", "ok sige sasayaw ako.. wag ka tatawa ha!", "DANCE"),
            ("ilang taon kana", "wala akong edad pero kagagawa lang sa akin ni engineer rusty", ""),
            ("saan ka galing", "sa laboratoryo ni rusty", ""),
            ("saan ka nakatira", "nakatira ako sa laboratoryo ni rusty", ""),
            ("paano ka ginawa", "AKO AY BINUO SA LIKHANG ISIP NI RUSTY", ""),
            ("nakakain ka ba ng pagkain", "ayaw! ayaw! kuryente lang kinakain ko", "SHAKING"),
            ("ikaw ba kumain na", "hindi ako na kain", "SHAKING"),
            ("buksan ang laser", "sige, binubuksan ko na", "LASER_ON"),
            ("patayin ang laser", "sige pinapatay ko na", "LASER_OFF")
        ]
        for (t, r, a) in d { add(trigger: t, reply: r, action: a) }
        UserDefaults.standard.set(true, forKey: seededKey)
    }
}

// MARK: - Face store

final class FaceStore {

    static let matchThreshold: Float = 0.65
    static let ambiguityMargin: Float = 0.05
    static let maxSamplesPerPerson = 10

    struct KnownFace: Codable {
        var name: String
        var embedding: [Float]
    }

    struct MatchResult {
        var name: String
        var similarity: Float
    }

    private let key = "known_faces_v2"
    private var known: [KnownFace] = []
    private let lock = NSLock()

    init() { load() }

    private func load() {
        guard let s = UserDefaults.standard.string(forKey: key), let d = s.data(using: .utf8),
              let arr = try? JSONDecoder().decode([KnownFace].self, from: d) else { return }
        known = arr
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(known), let s = String(data: d, encoding: .utf8) {
            UserDefaults.standard.set(s, forKey: key)
        }
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        if a.count != b.count { return -1 }
        var d: Float = 0
        for i in 0..<a.count { d += a[i] * b[i] }
        return d
    }

    /// Itapon ang mga sample na malayo sa gitna ng grupo.
    static func filterConsistent(_ samples: [[Float]], minSim: Float = 0.6) -> [[Float]] {
        if samples.count < 3 { return samples }
        var c = [Float](repeating: 0, count: samples[0].count)
        for s in samples { for i in 0..<c.count where i < s.count { c[i] += s[i] } }
        var n: Float = 0
        for v in c { n += v * v }
        n = max(n.squareRoot(), 1e-6)
        for i in 0..<c.count { c[i] /= n }
        let kept = samples.filter { dot($0, c) >= minSim }
        return kept.isEmpty ? samples : kept
    }

    func enroll(_ name: String, _ embeddings: [[Float]]) {
        let clean = name.trimmingCharacters(in: .whitespaces)
        if clean.isEmpty { return }
        lock.lock()
        known.removeAll { $0.name.lowercased() == clean.lowercased() }
        for e in embeddings.suffix(FaceStore.maxSamplesPerPerson) { known.append(KnownFace(name: clean, embedding: e)) }
        persist()
        lock.unlock()
    }

    func remove(_ name: String) {
        lock.lock()
        known.removeAll { $0.name.lowercased() == name.lowercased() }
        persist()
        lock.unlock()
    }

    func allNames() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        for k in known where !out.contains(where: { $0.lowercased() == k.name.lowercased() }) { out.append(k.name) }
        return out
    }

    func isEmpty() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return known.isEmpty
    }

    /// Per-tao na score = average ng pinakamataas na 2 samples. Nil kung kulang o ambiguous.
    func match(_ e: [Float]) -> MatchResult? {
        lock.lock()
        let snapshot = known
        lock.unlock()
        if snapshot.isEmpty { return nil }

        var groups: [String: (String, [Float])] = [:]
        for f in snapshot {
            let k = f.name.lowercased()
            let sim = FaceStore.dot(e, f.embedding)
            var entry = groups[k] ?? (f.name, [])
            entry.1.append(sim)
            groups[k] = entry
        }
        var scores: [(String, Float)] = []
        for (_, v) in groups {
            let top = v.1.sorted(by: >).prefix(2)
            let avg = top.reduce(0, +) / Float(top.count)
            scores.append((v.0, avg))
        }
        scores.sort { $0.1 > $1.1 }
        guard let best = scores.first else { return nil }
        // 192-dim = MobileFaceNet (mas matalas); iba = Apple Vision feature print.
        let isMobileFace = e.count == FaceEmbedder.outputSize
        let threshold: Float = isMobileFace ? FaceStore.matchThreshold : 0.62
        let margin: Float = isMobileFace ? FaceStore.ambiguityMargin : 0.04
        if best.1 < threshold { return nil }
        if scores.count > 1 && best.1 - scores[1].1 < margin { return nil }
        return MatchResult(name: best.0, similarity: best.1)
    }
}

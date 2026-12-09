import Foundation
import UIKit

// MARK: - Threading / time

/// Patakbuhin sa main thread (agad kung nasa main na).
func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
        block()
    } else {
        DispatchQueue.main.async(execute: block)
    }
}

/// Mga milliseconds mula 1970 (katumbas ng System.currentTimeMillis() sa Android).
func nowMs() -> Int64 {
    return Int64(Date().timeIntervalSince1970 * 1000.0)
}

// MARK: - Text helpers

enum TextUtil {

    /// Levenshtein distance (para sa wake word na malapit sa "rustech").
    static func levenshtein(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let x = Array(a)
        let y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var dp = Array(0...y.count)
        for i in 1...x.count {
            var prev = dp[0]
            dp[0] = i
            for j in 1...y.count {
                let tmp = dp[j]
                let cost = (x[i - 1] == y[j - 1]) ? 0 : 1
                dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
                prev = tmp
            }
        }
        return dp[y.count]
    }

    /// Mga letra lang, lowercase.
    static func normWake(_ s: String) -> String {
        return String(s.lowercased().filter { $0.isLetter })
    }

    /// Linisin ang narinig mula sa mic: lowercase, walang bantas, isang espasyo lang.
    static func normalizeHeard(_ raw: String) -> String {
        let replaced = raw.replacingOccurrences(of: "\u{2019}", with: "'").lowercased()
        var out = ""
        for ch in replaced {
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "-" {
                out.append(ch)
            } else {
                out.append(" ")
            }
        }
        return out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func tokens(_ text: String) -> [String] {
        return text.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
    }

    /// Buong salita lang ang tugma ("kaliwa" hindi tutugma sa "kaliwang").
    static func hasWord(_ text: String, _ words: [String]) -> Bool {
        for w in words {
            let pattern = "(?<!\\p{L})" + NSRegularExpression.escapedPattern(for: w) + "(?!\\p{L})"
            if let re = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(text.startIndex..., in: text)
                if re.firstMatch(in: text, options: [], range: range) != nil { return true }
            }
        }
        return false
    }

    /// Tanggalin ang hindi dapat basahin ng TTS: emoji, markdown, URL.
    static func cleanForSpeech(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (v >= 0x1F000 && v <= 0x1FFFF) || (v >= 0x2600 && v <= 0x27BF) || v == 0xFE0F { continue }
            if scalar == "*" || scalar == "_" || scalar == "#" || scalar == "`" || scalar == "~" { continue }
            out.unicodeScalars.append(scalar)
        }
        if let re = try? NSRegularExpression(pattern: "https?://\\S+", options: []) {
            out = re.stringByReplacingMatches(in: out, options: [], range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        return out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

// MARK: - DFPlayer track list ("12" o "12,13,14" -> random)

enum TrackList {
    static func parse(_ raw: String) -> [Int] {
        let seps = CharacterSet(charactersIn: ",; \n\t")
        return raw.components(separatedBy: seps).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 > 0 }
    }

    static func pick(_ raw: String) -> Int {
        let list = parse(raw)
        if list.isEmpty { return 0 }
        return list[Int.random(in: 0..<list.count)]
    }

    /// "dfplayer play 12" / "dfplayer play 12,13,14" -> ang listahan ("12,13,14"), o nil.
    static func playList(inAction part: String) -> String? {
        let pattern = "dfplayer\\s*play\\s*(\\d+(?:\\s*[,;]\\s*\\d+)*)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(part.startIndex..., in: part)
        guard let m = re.firstMatch(in: part, options: [], range: range), m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: part) else { return nil }
        return String(part[r])
    }
}

// MARK: - Interface orientation

enum DeviceOrientation {
    static func currentInterface() -> UIInterfaceOrientation {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let o = scenes.first?.interfaceOrientation, o != .unknown {
            return o
        }
        return .landscapeRight
    }
}

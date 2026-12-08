import Foundation

/// Sagot ng ESP32 sa `/ping`:
///   "PONG"                     -> lumang firmware, walang state
///   "PONG|MOVING"              -> may state
///   "PONG|MOVING|PIT=L"        -> may PIT sensor (L / R / LR / 0)
struct EspStatus: Equatable {
    var state: String = ""
    var pit: String? = nil

    /// Tulog ba ang ESP32 mismo? (edge-trigger ang gamit nito sa app)
    var sleeping: Bool {
        state == "SLEEPING_IR" || state == "SLEEP_ALERT" || state == "SLEEP_ULTRASONIC_OSC"
    }

    /// Gumagalaw ba ang robot (para sa Camera Nav sa Phase 2D)?
    var moving: Bool {
        state == "MOVING" || state.hasPrefix("AVOIDING")
    }

    /// May nakikitang butas/bangin ang PIT sensor?
    var pitActive: Bool {
        guard let pit = pit, !pit.isEmpty else { return false }
        return pit != "0"
    }

    static func parse(_ body: String?) -> EspStatus? {
        guard let raw = body?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("PONG") else { return nil }

        let parts = raw.components(separatedBy: "|")
        var status = EspStatus()
        if parts.count > 1 {
            status.state = parts[1].trimmingCharacters(in: .whitespaces)
        }
        if let pitPart = parts.first(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("PIT=")
        }) {
            let clean = pitPart.trimmingCharacters(in: .whitespaces)
            status.pit = String(clean.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        return status
    }
}

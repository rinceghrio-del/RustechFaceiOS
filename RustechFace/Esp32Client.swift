import Foundation

struct EspReply {
    let code: Int
    let body: String
}

/// HTTP client papunta sa ESP32.
///
/// Buong protocol (port ng RUSTECH_APP_ESP32):
///   /command?dir=X[&servo=N][&track=N][&ms=N]
///   /ping  -> "PONG|<STATE>[|PIT=L]"
///
/// Hiwa-hiwalay ang URLSession para hindi maiipit sa isa't isa:
///   httpSession     - face tracking at normal na movement
///   criticalSession - ping, AUTO, FORCE_STOP, SERVO (mabilisang timeout, may retry)
///   trackSession    - PLAY / SAY / WAKE / SLEEP_ON / SLEEP_OFF / SHAKE / NAV_*
///
/// Lahat ng callback ay tinatawag sa main thread.
final class Esp32Client {
    private let settings: Settings

    private let httpSession: URLSession
    private let criticalSession: URLSession
    private let trackSession: URLSession
    private let pitSession: URLSession

    private var trackingInFlight = false
    private var lastTrackingSend = Date.distantPast
    private let trackingInterval: TimeInterval = 0.3

    init(settings: Settings) {
        self.settings = settings

        func makeSession(request: TimeInterval, resource: TimeInterval, maxPerHost: Int = 1) -> URLSession {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = request
            cfg.timeoutIntervalForResource = resource
            cfg.httpMaximumConnectionsPerHost = maxPerHost
            cfg.waitsForConnectivity = false
            return URLSession(configuration: cfg)
        }

        httpSession = makeSession(request: 3.0, resource: 5.0)
        // Iba-iba ang ping, PIT at FORCE_STOP dito: huwag pagpilahin sa isang slot
        // para hindi maantala ang preno.
        criticalSession = makeSession(request: 1.5, resource: 2.0, maxPerHost: 4)
        trackSession = makeSession(request: 2.5, resource: 4.0, maxPerHost: 2)
        pitSession = makeSession(request: 1.0, resource: 1.5, maxPerHost: 2)
    }

    // MARK: - Core

    private func get(_ path: String,
                     _ items: [URLQueryItem] = [],
                     session: URLSession,
                     done: ((EspReply?) -> Void)? = nil) {
        guard var comps = URLComponents(string: settings.baseURL + path) else { done?(nil); return }
        if !items.isEmpty { comps.queryItems = items }
        guard let url = comps.url else { done?(nil); return }

        session.dataTask(with: url) { data, response, error in
            var reply: EspReply? = nil
            if error == nil, let http = response as? HTTPURLResponse {
                let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
                reply = EspReply(code: http.statusCode, body: body)
            }
            DispatchQueue.main.async { done?(reply) }
        }.resume()
    }

    /// Normal na command. Ang FORCE_STOP ay dumadaan sa mabilisang session at inuulit
    /// hanggang 3 beses kapag hindi maabot ang ESP32 (hindi puwedeng mawala nang
    /// tahimik ang preno).
    func send(dir: String, servo: Int? = nil, done: ((EspReply?) -> Void)? = nil) {
        sendCommand(dir, servo: servo, attempt: 0, done: done)
    }

    private func sendCommand(_ dir: String, servo: Int?, attempt: Int, done: ((EspReply?) -> Void)?) {
        let cmd = dir.uppercased()
        var items = [URLQueryItem(name: "dir", value: cmd)]
        if let servo = servo {
            items.append(URLQueryItem(name: "servo", value: String(servo)))
        }

        // Tanging FORCE_STOP ang iniuulit (tulad ng Android); ang AUTO ay hindi.
        let isCritical = cmd.hasPrefix("FORCE_STOP")
        get("/command", items, session: isCritical ? criticalSession : httpSession) { [weak self] reply in
            if reply == nil && isCritical && attempt < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self?.sendCommand(cmd, servo: servo, attempt: attempt + 1, done: done)
                }
                return
            }
            done?(reply)
        }
    }

    // MARK: - Status

    func pingRaw(done: @escaping (String?) -> Void) {
        get("/ping", [], session: criticalSession) { reply in
            if let reply = reply, reply.code == 200 {
                done(reply.body.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                done(nil)
            }
        }
    }

    func ping(done: @escaping (String?) -> Void) {
        pingRaw(done: done)
    }

    func status(done: @escaping (EspStatus?) -> Void) {
        pingRaw { done(EspStatus.parse($0)) }
    }

    /// Mabilisang /ping para sa PIT sensor (400ms poll, hiwalay sa heartbeat).
    func pitStatus(done: @escaping (EspStatus?) -> Void) {
        get("/ping", [], session: pitSession) { reply in
            guard let reply = reply, reply.code == 200 else { done(nil); return }
            done(EspStatus.parse(reply.body))
        }
    }

    // MARK: - DFPlayer / voice

    func play(track: Int, done: ((EspReply?) -> Void)? = nil) {
        get("/command",
            [URLQueryItem(name: "dir", value: "PLAY"),
             URLQueryItem(name: "track", value: String(track))],
            session: trackSession, done: done)
    }

    /// `dir=SAY&track=N` - iparinig ang naka-record na boses sa DFPlayer.
    func say(track: Int, done: ((EspReply?) -> Void)? = nil) {
        get("/command",
            [URLQueryItem(name: "dir", value: "SAY"),
             URLQueryItem(name: "track", value: String(track))],
            session: trackSession, done: done)
    }

    /// `dir=SHAKE&ms=N` - maikling alog ng robot.
    func shake(ms: Int, done: ((EspReply?) -> Void)? = nil) {
        get("/command",
            [URLQueryItem(name: "dir", value: "SHAKE"),
             URLQueryItem(name: "ms", value: String(ms))],
            session: trackSession, done: done)
    }

    /// `dir=SERVO&servo=N` - camera tilt lang, walang galaw ng motor.
    func servoOnly(angle: Int, done: ((EspReply?) -> Void)? = nil) {
        let clamped = min(max(angle, 0), 110)
        get("/command",
            [URLQueryItem(name: "dir", value: "SERVO"),
             URLQueryItem(name: "servo", value: String(clamped))],
            session: trackSession, done: done)
    }

    func wake(done: ((EspReply?) -> Void)? = nil) {
        get("/command", [URLQueryItem(name: "dir", value: "WAKE")],
            session: trackSession, done: done)
    }

    func sleep(on: Bool, done: ((EspReply?) -> Void)? = nil) {
        get("/command", [URLQueryItem(name: "dir", value: on ? "SLEEP_ON" : "SLEEP_OFF")],
            session: trackSession, done: done)
    }

    /// `dir=NAV_LEFT|NAV_RIGHT|NAV_BACK|NAV_CLEAR&servo=N` - hint sa Camera Nav.
    func navHint(_ name: String, servo: Int, done: ((EspReply?) -> Void)? = nil) {
        let cmd = name.uppercased()
        get("/command",
            [URLQueryItem(name: "dir", value: cmd),
             URLQueryItem(name: "servo", value: String(min(max(servo, 0), 110)))],
            session: trackSession, done: done)
    }

    /// `dir=VOICE_TEST` - test tone ng MAX98357A sa robot.
    func voiceTest(done: ((EspReply?) -> Void)? = nil) {
        get("/command", [URLQueryItem(name: "dir", value: "VOICE_TEST")],
            session: trackSession, done: done)
    }

    // MARK: - Face tracking

    /// Para sa face tracking: throttled (300ms) at hindi nagpa-pile up kapag may hinihintay pang sagot.
    func sendTracking(dir: String, servo: Int?) {
        let now = Date()
        if trackingInFlight { return }
        if now.timeIntervalSince(lastTrackingSend) < trackingInterval { return }
        lastTrackingSend = now
        trackingInFlight = true
        sendCommand(dir.uppercased(), servo: servo, attempt: 0) { [weak self] _ in
            self?.trackingInFlight = false
        }
    }
}

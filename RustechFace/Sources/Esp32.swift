import Foundation
import Darwin

/// HTTP client papunta sa ESP32: /command?dir=X[&servo=N] at /ping.
final class Esp32Client {

    private let settings = SettingsStore.shared
    private let session: URLSession
    private let fastSession: URLSession

    init() {
        let c1 = URLSessionConfiguration.ephemeral
        c1.timeoutIntervalForRequest = 2.5
        c1.timeoutIntervalForResource = 4
        c1.httpMaximumConnectionsPerHost = 4
        c1.waitsForConnectivity = false
        c1.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: c1)

        let c2 = URLSessionConfiguration.ephemeral
        c2.timeoutIntervalForRequest = 1.0
        c2.timeoutIntervalForResource = 1.5
        c2.httpMaximumConnectionsPerHost = 2
        c2.waitsForConnectivity = false
        c2.requestCachePolicy = .reloadIgnoringLocalCacheData
        fastSession = URLSession(configuration: c2)
    }

    private func makeURL(_ path: String) -> URL? {
        let full = settings.esp32BaseURL + path
        if let u = URL(string: full) { return u }
        if let enc = full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { return URL(string: enc) }
        return nil
    }

    /// /command?dir=<dir>[&servo=<n>]. Ang `dir` ay pwedeng may dagdag na "&track=N".
    func send(_ dir: String, servo: Int? = nil, fast: Bool = false, completion: ((String?) -> Void)? = nil) {
        var path = "/command?dir=" + dir
        if let s = servo { path += "&servo=\(s)" }
        guard let url = makeURL(path) else { completion?(nil); return }
        let task = (fast ? fastSession : session).dataTask(with: url) { data, response, _ in
            var body: String? = nil
            if let d = data, let http = response as? HTTPURLResponse, http.statusCode == 200 {
                body = String(data: d, encoding: .utf8)
            }
            completion?(body)
        }
        task.resume()
    }

    func sendServoOnly(_ angle: Int) {
        send("SERVO", servo: angle, fast: true)
    }

    /// /ping -> "PONG|STATE|PIT=..|..." o nil
    func ping(completion: @escaping (String?) -> Void) {
        guard let url = makeURL("/ping") else { completion(nil); return }
        fastSession.dataTask(with: url) { data, response, _ in
            if let d = data, let http = response as? HTTPURLResponse, http.statusCode == 200,
               let s = String(data: d, encoding: .utf8), s.hasPrefix("PONG") {
                completion(s.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                completion(nil)
            }
        }.resume()
    }

    // MARK: - Parse ng PONG

    static func state(of pong: String) -> String {
        let parts = pong.components(separatedBy: "|")
        return parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
    }

    static func field(_ name: String, in pong: String) -> String? {
        for p in pong.components(separatedBy: "|") {
            let t = p.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(name + "=") { return String(t.dropFirst(name.count + 1)) }
        }
        return nil
    }
}

/// Hinahanap ang ESP32 sa WiFi kapag nagbago ang IP (sinusubukan ang /ping sa buong /24).
enum Esp32Finder {

    private static let lock = NSLock()
    private static var scanning = false

    /// "192.168.1." na prefix ng WiFi interface (en0) ng phone.
    static func localPrefixes() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let ifa = cur.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let len = socklen_t(addr.pointee.sa_len)
                    if getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        let p = ip.components(separatedBy: ".")
                        if p.count == 4 {
                            let prefix = p[0] + "." + p[1] + "." + p[2] + "."
                            if !out.contains(prefix) { out.append(prefix) }
                        }
                    }
                }
            }
            ptr = ifa.ifa_next
        }
        return Array(out.prefix(2))
    }

    private static func probe(_ ip: String, session: URLSession) -> String? {
        guard let url = URL(string: "http://\(ip)/ping") else { return nil }
        var result: String? = nil
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: url) { data, response, _ in
            if let d = data, let http = response as? HTTPURLResponse, http.statusCode == 200,
               let s = String(data: d.prefix(64), encoding: .utf8), s.hasPrefix("PONG") {
                result = ip
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 1.5)
        return result
    }

    /// Async scan. Ang `done` ay tinatawag sa main thread. False kung may tumatakbo na.
    @discardableResult
    static func scanAsync(currentIP: String?, done: @escaping ([String]) -> Void) -> Bool {
        lock.lock()
        if scanning { lock.unlock(); return false }
        scanning = true
        lock.unlock()

        DispatchQueue.global(qos: .utility).async {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 0.8
            cfg.timeoutIntervalForResource = 1.2
            cfg.httpMaximumConnectionsPerHost = 64
            let session = URLSession(configuration: cfg)

            var found: [String] = []
            let foundLock = NSLock()

            if let cur = currentIP, !cur.isEmpty, let hit = probe(cur, session: session) {
                found.append(hit)
            } else {
                var ips: [String] = []
                for prefix in localPrefixes() {
                    for h in 1...254 { ips.append(prefix + String(h)) }
                }
                let group = DispatchGroup()
                let sem = DispatchSemaphore(value: 40)
                let q = DispatchQueue.global(qos: .utility)
                for ip in ips {
                    sem.wait()
                    group.enter()
                    q.async {
                        if let hit = probe(ip, session: session) {
                            foundLock.lock()
                            found.append(hit)
                            foundLock.unlock()
                        }
                        sem.signal()
                        group.leave()
                    }
                }
                _ = group.wait(timeout: .now() + 25)
            }
            session.invalidateAndCancel()
            lock.lock()
            scanning = false
            lock.unlock()
            foundLock.lock()
            let result = found
            foundLock.unlock()
            DispatchQueue.main.async { done(result) }
        }
        return true
    }
}

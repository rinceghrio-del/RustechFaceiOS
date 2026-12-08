import Foundation
import Darwin

/// Isang robot na nakita sa WiFi. Ang `state` ay mula sa `/ping` (hal. "MOVING").
struct EspCandidate: Identifiable, Equatable {
    let ip: String
    let state: String
    var id: String { ip }
}

/// Port ng Esp32Finder.kt: hinahanap ang ESP32 sa local subnet kapag nagbago ang IP nito.
/// Tinatanggap lang ang sumasagot ng "PONG" sa `/ping` para hindi mapagkamalang robot ang router.
final class EspFinder {
    static let shared = EspFinder()

    private let lock = NSLock()
    private var scanning = false

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 2.0
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    // MARK: - Public

    /// Isang scan lang sa isang pagkakataon. Ang `completion` ay tinatawag sa MAIN thread.
    func scan(currentIp: String?, completion: @escaping ([EspCandidate]) -> Void) {
        lock.lock()
        if scanning {
            lock.unlock()
            DispatchQueue.main.async { completion([]) }
            return
        }
        scanning = true
        lock.unlock()

        let prefixes = Self.localPrefixes()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let found = self.scanBlocking(prefixes: prefixes, currentIp: currentIp)

            self.lock.lock()
            self.scanning = false
            self.lock.unlock()

            DispatchQueue.main.async { completion(found) }
        }
    }

    // MARK: - Network prefixes

    /// Mga "192.168.4." na prefix ng WiFi interface ng phone (hindi kasama ang cellular/tunnels).
    static func localPrefixes() -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        var list: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }

        let excluded = ["lo", "pdp_ip", "utun", "ipsec", "awdl", "llw", "ap", "bridge", "v4-", "clat", "dummy"]

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let item = ptr {
            defer { ptr = item.pointee.ifa_next }

            guard let addr = item.pointee.ifa_addr else { continue }
            guard addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let flags = item.pointee.ifa_flags
            if flags & UInt32(IFF_UP) == 0 { continue }
            if flags & UInt32(IFF_LOOPBACK) != 0 { continue }

            let name = String(cString: item.pointee.ifa_name).lowercased()
            if excluded.contains(where: { name.hasPrefix($0) }) { continue }

            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var address = sin.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }

            let ip = String(cString: buffer)
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4 else { continue }

            let isPrivate = octets[0] == 10
                || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 172 && (16...31).contains(octets[1]))
            guard isPrivate else { continue }

            let prefix = "\(octets[0]).\(octets[1]).\(octets[2])."
            if seen.insert(prefix).inserted { result.append(prefix) }
        }

        return Array(result.prefix(2))
    }

    // MARK: - Scanning

    private func scanBlocking(prefixes: [String], currentIp: String?) -> [EspCandidate] {
        let current = currentIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Kung sumasagot pa ang kasalukuyang IP, huwag nang mag-scan.
        if !current.isEmpty, let same = probeSync(current) {
            return [same]
        }

        var targets: [String] = []
        for prefix in prefixes {
            for host in 1...254 {
                let ip = prefix + String(host)
                if ip != current { targets.append(ip) }
            }
        }

        let resultsLock = NSLock()
        var found: [EspCandidate] = []

        let group = DispatchGroup()
        let semaphore = DispatchSemaphore(value: 48)

        for ip in targets {
            semaphore.wait()
            group.enter()
            probe(ip) { candidate in
                if let candidate = candidate {
                    resultsLock.lock()
                    found.append(candidate)
                    resultsLock.unlock()
                }
                semaphore.signal()
                group.leave()
            }
        }

        _ = group.wait(timeout: .now() + 20)

        resultsLock.lock()
        let snapshot = found
        resultsLock.unlock()

        return snapshot.sorted { Self.ipValue($0.ip) < Self.ipValue($1.ip) }
    }

    private func probeSync(_ ip: String) -> EspCandidate? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: EspCandidate? = nil
        probe(ip) { candidate in
            result = candidate
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
        return result
    }

    private func probe(_ ip: String, completion: @escaping (EspCandidate?) -> Void) {
        guard let url = URL(string: "http://\(ip)/ping") else { completion(nil); return }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.2

        session.dataTask(with: request) { data, response, error in
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let data = data else {
                completion(nil)
                return
            }

            // Unang 64 bytes lang - hindi natin hihintayin ang buong sagot ng ibang device.
            let body = String(data: data.prefix(64), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            guard body.hasPrefix("PONG") else { completion(nil); return }

            let state = body.hasPrefix("PONG|") ? String(body.dropFirst(5)) : ""
            completion(EspCandidate(ip: ip, state: state))
        }.resume()
    }

    private static func ipValue(_ ip: String) -> UInt64 {
        ip.split(separator: ".").reduce(UInt64(0)) { partial, part in
            partial * 256 + UInt64(Int(part) ?? 0)
        }
    }
}

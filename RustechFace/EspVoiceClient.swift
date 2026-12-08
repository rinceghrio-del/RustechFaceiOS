import Foundation
import Network

/// Nagpapadala ng boses (PCM) sa ESP32 para doon patugtugin (MAX98357A).
/// Port ng EspVoiceClient.kt (firmware: robot_voice.h).
///
/// PROTOCOL (TCP, port 8765), little-endian:
///   12-byte header: "RVOX" + version(1) + reserved(0) + rate(u16) + bytes(u32)
///   tapos PCM s16le mono
///   Sagot ng ESP32: 'K' = ok (ipadala na ang PCM), 'E' = mali ang header, 'D' = tapos ang tugtog.
///
/// Ang `cancel()` ay nagsasara ng socket = agad na titigil ang tunog sa ESP32.
final class EspVoiceClient {

    enum Outcome {
        /// Tapos na ang pagtugtog sa ESP32 (natanggap ang 'D').
        case done
        /// Hindi nagsimula. `connected == false` = hindi maabot ang ESP32; `true` = nakakonekta pero busy.
        case notStarted(reason: String, connected: Bool)
        /// Nagsimula pero naputol - huwag nang ulitin sa phone (maririnig nang dalawang beses).
        case interrupted(reason: String)
    }

    static let port: UInt16 = 8765

    private let queue = DispatchQueue(label: "rustech.espvoice")
    private var connection: NWConnection?
    private var generation = 0
    private var timeout: DispatchWorkItem?

    /// Isara ang kasalukuyang koneksyon (kung meron) - titigil ang tunog sa ESP32.
    func cancel() {
        queue.async { [weak self] in self?.cancelLocked() }
    }

    /// Ipadala ang `pcm` (s16le mono) na may `sampleRate`. Ang `completion` ay sa MAIN thread.
    func send(host: String, pcm: Data, sampleRate: Int, completion: @escaping (Outcome) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelLocked()
            self.start(host: host, pcm: pcm, sampleRate: sampleRate, completion: completion)
        }
    }

    // MARK: - Internals

    private func cancelLocked() {
        generation += 1
        timeout?.cancel()
        timeout = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private func start(host: String, pcm: Data, sampleRate: Int, completion: @escaping (Outcome) -> Void) {
        let gen = generation

        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !pcm.isEmpty, sampleRate > 0, sampleRate <= 48000, !cleanHost.isEmpty else {
            DispatchQueue.main.async { completion(.notStarted(reason: "walang audio/host", connected: false)) }
            return
        }

        guard let port = NWEndpoint.Port(rawValue: Self.port) else {
            DispatchQueue.main.async { completion(.notStarted(reason: "maling port", connected: false)) }
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        let conn = NWConnection(host: NWEndpoint.Host(cleanHost), port: port, using: params)
        connection = conn

        var finished = false
        var connected = false
        var started = false

        func finish(_ outcome: Outcome) {
            guard !finished else { return }
            finished = true
            timeout?.cancel()
            timeout = nil
            if connection === conn {
                connection = nil
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
            DispatchQueue.main.async { completion(outcome) }
        }

        func arm(_ seconds: Double, _ outcome: @escaping () -> Outcome) {
            timeout?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, gen == self.generation, !finished else { return }
                finish(outcome())
            }
            timeout = item
            queue.asyncAfter(deadline: .now() + seconds, execute: item)
        }

        var offset = 0
        var pump: (() -> Void)!

        pump = {
            if gen != self.generation {
                finish(.interrupted(reason: "nakansela"))
                return
            }

            if offset >= pcm.count {
                let playSeconds = Double(pcm.count) / (Double(sampleRate) * 2.0)
                arm(min(playSeconds + 6.0, 120.0)) { .interrupted(reason: "timeout") }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                    if let error = error {
                        finish(.interrupted(reason: error.localizedDescription))
                        return
                    }
                    if data?.first == 0x44 { // 'D'
                        finish(.done)
                    } else {
                        finish(.interrupted(reason: "walang 'D' mula sa ESP32"))
                    }
                }
                return
            }

            let chunkSize = 4096
            let end = min(offset + chunkSize, pcm.count)
            let slice = pcm.subdata(in: offset..<end)
            offset = end

            conn.send(content: slice, completion: .contentProcessed { error in
                if let error = error {
                    finish(.interrupted(reason: error.localizedDescription))
                    return
                }
                pump()
            })
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connected = true

                var header = Data("RVOX".utf8)
                header.append(1) // version
                header.append(0) // reserved
                let rate = UInt16(sampleRate)
                header.append(UInt8(rate & 0xFF))
                header.append(UInt8((rate >> 8) & 0xFF))
                let size = UInt32(pcm.count)
                header.append(UInt8(size & 0xFF))
                header.append(UInt8((size >> 8) & 0xFF))
                header.append(UInt8((size >> 16) & 0xFF))
                header.append(UInt8((size >> 24) & 0xFF))

                guard header.count == 12 else {
                    finish(.notStarted(reason: "maling header", connected: true))
                    return
                }

                arm(3.0) { .notStarted(reason: "timeout sa handshake", connected: true) }

                conn.send(content: header, completion: .contentProcessed { error in
                    if let error = error {
                        finish(.notStarted(reason: error.localizedDescription, connected: true))
                        return
                    }
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                        if let error = error {
                            finish(.notStarted(reason: error.localizedDescription, connected: true))
                            return
                        }
                        guard let byte = data?.first else {
                            finish(.notStarted(reason: "walang sagot", connected: true))
                            return
                        }
                        guard byte == 0x4B else { // 'K'
                            let why = byte == 0x45 ? "tinanggihan (E)" : "sagot \(Character(UnicodeScalar(byte)))"
                            finish(.notStarted(reason: why, connected: true))
                            return
                        }
                        started = true
                        // Walang SO_SNDTIMEO sa Android; dito bigyan ng sapat na palugit
                        // (haba ng audio + 10s) para hindi maputol ang mahabang linya.
                        let playSeconds = Double(pcm.count) / (Double(sampleRate) * 2.0)
                        arm(max(10.0, playSeconds + 10.0)) { .interrupted(reason: "timeout sa pagpapadala") }
                        pump()
                    }
                })

            case .failed(let error):
                finish(.notStarted(reason: error.localizedDescription, connected: connected))

            case .cancelled:
                if gen == self.generation && !finished {
                    if started {
                        finish(.interrupted(reason: "nakansela"))
                    } else {
                        finish(.notStarted(reason: "nakansela", connected: connected))
                    }
                }

            default:
                break
            }
        }

        arm(2.5) { .notStarted(reason: "timeout sa koneksyon", connected: connected) }
        conn.start(queue: queue)
    }
}

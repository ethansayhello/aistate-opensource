#if DEBUG && targetEnvironment(simulator)
import Foundation
import CryptoKit
import OSLog
import Darwin

/// Explicitly opt in on a simulator pair using scripts/test-watch-link.sh.
/// Only encrypted state and acknowledgements cross loopback. No pairing secrets.
@MainActor
final class SimulatorWatchLink {
    private let key: SymmetricKey
    private let fd: Int32
    private let reader: DispatchSourceRead
    private let log = Logger(subsystem: "com.aistate.sync", category: "SimulatorWatchLink")
    private var pending: Int64 = -1
    private var retry: Task<Void, Never>?
    var receive: ((Data, Int64) -> Bool)?

    private struct Packet: Codable {
        let generation: Int64
        let state: Data?
    }

    init?() {
        guard ProcessInfo.processInfo.environment["AISTATE_SIM_WATCH"] == "1" else { return nil }
        let path = URL.temporaryDirectory.appending(path: "aistate-wc-test.key")
        guard let data = try? Data(contentsOf: path), data.count == 32 else { return nil }
        try? FileManager.default.removeItem(at: path)
        key = SymmetricKey(data: data)
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { return nil }
        #if os(watchOS)
        let port: UInt16 = 48361
        #else
        let port: UInt16 = 48362
        #endif
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = inet_addr("127.0.0.1")
        local.sin_port = port.bigEndian
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { Darwin.close(socket); return nil }
        fd = socket
        reader = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        reader.setEventHandler { [weak self] in self?.read() }
        reader.setCancelHandler { Darwin.close(socket) }
        reader.resume()
        log.notice("Encrypted simulator link ready")
    }

    deinit { reader.cancel() }

    private func send(_ packet: Packet) {
        guard let data = try? SyncCodec.encode(packet),
              let bytes = try? AES.GCM.seal(data, using: key).combined, bytes.count <= 65507 else { return }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_addr.s_addr = inet_addr("127.0.0.1")
        destination.sin_port = UInt16(packet.state == nil ? 48362 : 48361).bigEndian
        withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                _ = bytes.withUnsafeBytes { Darwin.sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, addr,
                                                         socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
    }

    func publish(_ state: Data, generation: Int64) {
        pending = generation
        retry?.cancel()
        let packet = Packet(generation: generation, state: state)
        send(packet)
        retry = Task { [weak self] in
            for _ in 0..<5 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.send(packet)
            }
        }
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let size = Darwin.recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
        guard size > 0, let box = try? AES.GCM.SealedBox(combined: Data(bytes.prefix(size))),
              let data = try? AES.GCM.open(box, using: key),
              let packet = try? SyncCodec.decode(Packet.self, data) else { return }
        if let state = packet.state, receive?(state, packet.generation) == true {
            log.notice("Simulator applied snapshot \(packet.generation, privacy: .public)")
            send(Packet(generation: packet.generation, state: nil))
        } else if packet.state == nil && packet.generation == pending {
            retry?.cancel()
            log.notice("Simulator acknowledged snapshot \(packet.generation, privacy: .public)")
        }
    }
}
#endif

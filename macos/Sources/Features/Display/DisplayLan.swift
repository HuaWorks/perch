import Foundation
import Network

/// One TCP connection to the display over the local network, to the IP DisplayFinder found.
/// One JSON object per line.
@MainActor
final class DisplayLan {
    enum Event { case ready, closed, line(Data) }

    nonisolated static let port: NWEndpoint.Port = 7788
    private(set) var ready = false
    var connecting: Bool { connection != nil && !ready }
    private var connection: NWConnection?
    private var inbox = Data()
    private let onEvent: (Event) -> Void

    init(onEvent: @escaping (Event) -> Void) {
        self.onEvent = onEvent
    }

    /// The address the display answered from, or one the user typed: four dotted numbers.
    /// Only the dotted form: IPv4Address alone also takes "123456" (an old integer notation) for an address.
    nonisolated static func validIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
            && IPv4Address(ip) != nil
    }

    func connect(ip: String) {
        guard connection == nil, Self.validIP(ip), let address = IPv4Address(ip) else { return }
        let connection = NWConnection(host: .ipv4(address), port: Self.port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.update(connection, state) }
        }
        // The path to the display went away (this Mac left the network): do not wait for a timeout.
        connection.viabilityUpdateHandler = { [weak self] viable in
            MainActor.assumeIsolated { if !viable, self?.connection === connection { self?.close() } }
        }
        connection.start(queue: .main)
        // Give up quickly and look for the display again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.connection === connection, !self.ready else { return }
            self.close()
        }
    }

    func send(_ data: Data) {
        guard let connection, ready else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            MainActor.assumeIsolated { if self?.connection === connection { self?.close() } }
        })
    }

    func close() {
        guard let connection else { return }
        connection.stateUpdateHandler = nil
        connection.viabilityUpdateHandler = nil
        connection.cancel()
        self.connection = nil
        ready = false
        inbox.removeAll()
        onEvent(.closed)
    }

    private func update(_ connection: NWConnection, _ state: NWConnection.State) {
        guard connection === self.connection else { return }
        switch state {
        case .ready:
            ready = true
            receive(connection)
            onEvent(.ready)
        case .failed, .cancelled, .waiting:
            close()
        default:
            break
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, connection === self.connection else { return }
                if let data { self.inbox.append(data) }
                while let end = self.inbox.firstIndex(of: 0x0A) {
                    let line = Data(self.inbox[self.inbox.startIndex..<end])
                    self.inbox.removeSubrange(self.inbox.startIndex...end)
                    self.onEvent(.line(line))
                }
                guard connection === self.connection else { return }  // a line handler closed it
                if done || error != nil || self.inbox.count > 65536 {
                    self.close()
                } else {
                    self.receive(connection)
                }
            }
        }
    }
}

/// Finds the display on the local network without it announcing itself: a broadcast question on UDP 7788
/// that only the display knowing our key answers (or, while it shows a pairing code, a plain "pair?").
enum DisplayFinder {
    struct Question: Sendable {
        let data: Data
        let accepts: @Sendable ([String: Any]) -> Bool
    }

    /// For a paired display: {"q":"find","t":..,"nonce":..,"sig":HMAC(key,"find\n<t>\n<nonce>")}, answered with
    /// HMAC(key, "here\n<t>\n<nonce>") so we know the answer comes from that display.
    static func question(key: Data) -> Question {
        let t = Int64(Date().timeIntervalSince1970)
        let nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let sig = DisplayLink.hexMAC(key: key, text: "find\n\(t)\n\(nonce)")
        let expected = DisplayLink.hexMAC(key: key, text: "here\n\(t)\n\(nonce)")
        let data = DisplayLink.line(["q": "find", "t": t, "nonce": nonce, "sig": sig]) ?? Data()
        return Question(data: data) { answer in
            answer["a"] as? String == "here" && answer["nonce"] as? String == nonce
                && DisplayLink.sameText(answer["sig"] as? String ?? "", expected)
        }
    }

    /// For a display showing a pairing code.
    static let pairingQuestion = Question(data: Data(#"{"q":"pair"}"#.utf8)) { $0["a"] as? String == "pairing" }

    /// The IP of the display that answered, or nil after about `timeout` seconds. Asks a few times (broadcasts get
    /// lost on Wi-Fi), at the broadcast address and at `knownIP`, where the display was last time.
    static func find(_ question: Question, knownIP: String?, timeout: Double = 1.5) async -> String? {
        await Task.detached { ask(question, knownIP: knownIP, timeout: timeout) }.value
    }

    private static func ask(_ question: Question, knownIP: String?, timeout: Double) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let targets = (knownIP.map { [$0] } ?? []) + ["255.255.255.255"]
        let rounds = 3
        for _ in 0..<rounds {
            for target in targets {
                var to = sockaddr_in()
                to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                to.sin_family = sa_family_t(AF_INET)
                to.sin_port = DisplayLan.port.rawValue.bigEndian
                guard inet_pton(AF_INET, target, &to.sin_addr) == 1 else { continue }
                _ = question.data.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &to) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
            let deadline = Date().addingTimeInterval(timeout / Double(rounds))
            while Date() < deadline {
                var buffer = [UInt8](repeating: 0, count: 512)
                var from = sockaddr_in()
                var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength) }
                }
                guard count > 0,
                      let answer = try? JSONSerialization.jsonObject(with: Data(buffer[0..<count])) as? [String: Any],
                      question.accepts(answer) else { continue }
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
                return String(cString: text)
            }
        }
        return nil
    }
}

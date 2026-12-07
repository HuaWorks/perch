import Foundation
import Network

/// One TCP connection to the display over the local network, to the host name the display
/// reports over Bluetooth (qitai-xxxxxx, resolved through mDNS). Same JSON lines as Bluetooth.
@MainActor
final class DisplayLan {
    enum Event { case ready, closed, line(Data) }

    static let port: NWEndpoint.Port = 7788
    private(set) var ready = false
    var connecting: Bool { connection != nil && !ready }
    private var connection: NWConnection?
    private var inbox = Data()
    private let onEvent: (Event) -> Void

    init(onEvent: @escaping (Event) -> Void) {
        self.onEvent = onEvent
    }

    /// Host names are what the display sends: letters, digits and dashes.
    static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 32 && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func connect(host: String) {
        guard connection == nil, Self.validHost(host) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(host + ".local"), port: Self.port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.update(connection, state) }
        }
        // The path to the display went away (this Mac left the network): do not wait for a timeout.
        connection.viabilityUpdateHandler = { [weak self] viable in
            MainActor.assumeIsolated { if !viable, self?.connection === connection { self?.close() } }
        }
        connection.start(queue: .main)
        // Give up quickly: Bluetooth stays the way to the display until the network works.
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

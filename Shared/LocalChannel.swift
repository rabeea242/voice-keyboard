import Foundation
import Network

/// App ↔ keyboard communication over a localhost TCP socket.
///
/// Why not only the App Group? Under free (personal-team) re-signing the
/// App Group entitlement can be stripped, so the keyboard may never see
/// the shared UserDefaults the app writes. A loopback socket needs no
/// entitlement: the app listens on 127.0.0.1 only (never reachable from
/// the network), the keyboard (with Allow Full Access) connects to it.
/// Messages are newline-delimited JSON. Everything stays on-device.
enum LocalChannel {
    static let port: NWEndpoint.Port = 49321
    static var loopbackHost: NWEndpoint.Host {
        .ipv4(IPv4Address("127.0.0.1")!)
    }
}

struct ChannelMessage: Codable {
    var type: String            // command | state | partial | result | error | ack
    var command: String?        // start | stop | pause | resume | ping
    var state: String?          // SharedStore.State raw value
    var text: String?           // partial / result / error text
    var id: String?             // result id (dedup + ack)
    var removeFillers: Bool?    // enhance setting, sent in snapshots
    var level: Double?          // mic level 0...1 with partials (waveform)
    var version: String?        // sender marketing version (duplicate-install detection)
    var bundleID: String?       // sender bundle id (diagnostics)
    var enhanceMode: String?    // llm | rules | rules-fallback (enhanceResult)
    var seq: Int?               // webAudio chunk / partial sequence (ack+retry)
    var webCaptureEnabled: Bool? // app Settings toggle, sent in snapshots
    var keyboardHeightDelta: Double? // app-chosen keyboard height, sent in snapshots
    var keyClickSound: Bool? // app toggle, sent in snapshots

    func encodedLine() -> Data? {
        guard var data = try? JSONEncoder().encode(self) else { return nil }
        data.append(0x0A)
        return data
    }
}

/// Splits a byte stream into newline-delimited JSON messages.
final class LineBuffer {
    private var buffer = Data()
    func append(_ data: Data) -> [ChannelMessage] {
        buffer.append(data)
        var messages: [ChannelMessage] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if !line.isEmpty,
               let message = try? JSONDecoder().decode(ChannelMessage.self, from: Data(line)) {
                messages.append(message)
            }
        }
        return messages
    }
}

// MARK: - Server (main app)

final class LocalChannelServer {
    var onCommand: ((ChannelMessage) -> Void)?
    /// Called for every new client so the app can send a state snapshot.
    var onClientConnected: (() -> Void)?
    var onClientDisconnected: ((String) -> Void)?
    var onListenerState: ((String) -> Void)?
    private var listenerRetries = 0

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "com.rabee.voicekeyboard.channel.server")

    var isRunning: Bool { listener != nil }

    func start() {
        if let listener = listener {
            if case .failed = listener.state { stopLocked() } else { return }
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Bind loopback only: unreachable from Wi-Fi / cellular.
        params.requiredLocalEndpoint = .hostPort(host: LocalChannel.loopbackHost,
                                                  port: LocalChannel.port)
        guard let listener = try? NWListener(using: params) else { return }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.listenerRetries = 0
                self?.onListenerState?("Listener ready on 127.0.0.1:49321")
            case .failed(let error):
                // Port may be held briefly (e.g. an old duplicate install
                // still alive). Retry instead of dying silently.
                self?.onClientDisconnected?("Listener failed (port held by duplicate install?): \(error.localizedDescription)")
                self?.onListenerState?("Listener FAILED: \(error.localizedDescription)")
                self?.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self, self.listenerRetries < 60 else { return }
                    self.listenerRetries += 1
                    self.stopLocked()
                    self.start()
                }
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        queue.async { self.stopLocked() }
    }

    private func stopLocked() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        let lines = LineBuffer()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onClientConnected?()
            case .failed(let error):
                self?.onClientDisconnected?("Keyboard connection failed: \(error.localizedDescription)")
                self?.queue.async { self?.connections[key] = nil }
            case .cancelled:
                self?.queue.async { self?.connections[key] = nil }
            default:
                break
            }
        }
        receive(on: connection, lines: lines)
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection, lines: LineBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                for message in lines.append(data) {
                    self.onCommand?(message)
                }
            }
            if isComplete || error != nil {
                self.queue.async {
                    self.connections[ObjectIdentifier(connection)] = nil
                }
                connection.cancel()
                return
            }
            self.receive(on: connection, lines: lines)
        }
    }

    func broadcast(_ message: ChannelMessage) {
        guard let data = message.encodedLine() else { return }
        queue.async {
            for (key, connection) in self.connections {
                connection.send(content: data, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.queue.async { self?.connections[key] = nil }
                        connection.cancel()
                    }
                })
            }
        }
    }
}

// MARK: - Client (keyboard extension)

final class LocalChannelClient {
    var onMessage: ((ChannelMessage) -> Void)?
    var onConnectionChange: ((Bool) -> Void)?

    private(set) var isConnected = false
    /// Messages sent while disconnected (webArm/webStart/enhance were
    /// silently dropped when the socket was not ready yet — a live-box
    /// failure mode). Flushed in order on connect; ping/hello/diag are
    /// disposable and never queued.
    private var outbox: [ChannelMessage] = []
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.rabee.voicekeyboard.channel.client")

    func connect() {
        guard connection == nil else { return }
        let connection = NWConnection(host: LocalChannel.loopbackHost,
                                      port: LocalChannel.port,
                                      using: .tcp)
        self.connection = connection
        let lines = LineBuffer()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.setConnected(true)
                let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                self.send(ChannelMessage(type: "hello", version: v,
                                         bundleID: Bundle.main.bundleIdentifier))
                self.send(ChannelMessage(type: "command", command: "ping"))
                let queued = self.outbox; self.outbox = []
                for message in queued { self.send(message) }
            case .failed, .cancelled:
                self.queue.async {
                    if self.connection === connection { self.connection = nil }
                }
                self.setConnected(false)
            default:
                break
            }
        }
        receive(on: connection, lines: lines)
        connection.start(queue: queue)
        // A connection stuck in .waiting (app suspended/port dead)
        // must not block reconnect forever.
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self, self.connection === connection, !self.isConnected else { return }
            connection.cancel()
            self.connection = nil
            self.setConnected(false)
        }
    }

    func disconnect() {
        let old = connection
        connection = nil
        old?.cancel()
        setConnected(false)
    }

    func send(_ message: ChannelMessage) {
        guard let data = message.encodedLine() else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.isConnected, let connection = self.connection else {
                let disposable = message.type == "diag" || message.type == "activity"
                    || (message.type == "command" && message.command == "ping")
                if !disposable, self.outbox.count < 2000 {
                    self.outbox.append(message)
                }
                return
            }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                // Requeue once on send failure (socket died mid-send);
                // receivers dedup by seq/id, so a duplicate is harmless.
                if error != nil, message.type != "diag",
                   let self = self, self.outbox.count < 2000 {
                    self.outbox.append(message)
                }
            })
        }
    }

    private func setConnected(_ connected: Bool) {
        guard isConnected != connected else { return }
        isConnected = connected
        onConnectionChange?(connected)
    }

    private func receive(on connection: NWConnection, lines: LineBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                for message in lines.append(data) {
                    self.onMessage?(message)
                }
            }
            if isComplete || error != nil {
                self.queue.async {
                    if self.connection === connection { self.connection = nil }
                }
                self.setConnected(false)
                connection.cancel()
                return
            }
            self.receive(on: connection, lines: lines)
        }
    }
}

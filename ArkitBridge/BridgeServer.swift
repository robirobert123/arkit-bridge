import Foundation
import Network

/// WebSocket server bound to the loopback interface only.
/// It is reachable from a computer over USB (usbmuxd / `iproxy`), never from Wi-Fi.
final class BridgeServer {
    let port: UInt16
    var onConnect: (() -> Void)?
    var onClientChange: ((Bool) -> Void)?
    /// Text messages from the computer (JSON commands, e.g. {"type":"mode","mode":"lidar"}).
    var onMessage: ((Data) -> Void)?

    private let queue = DispatchQueue(label: "bridge.server")
    private var listener: NWListener?
    private var connection: NWConnection?
    private let lock = NSLock()
    private var _hasClient = false

    init(port: UInt16) { self.port = port }

    var hasClient: Bool {
        lock.lock(); defer { lock.unlock() }
        return _hasClient
    }

    func start() throws {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        // If the listener dies (iOS can fail it after suspension or many rapid connections), start a new one.
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            if case .failed = state { l.cancel(); self.queue.asyncAfter(deadline: .now() + 0.5) { try? self.start() } }
        }
        l.start(queue: queue)
        listener = l
    }

    /// Drops the current client (it reconnects on its own). Used by the stall watchdog.
    func dropClient() {
        queue.async { self.connection?.cancel() }
    }

    private func setClient(_ v: Bool) {
        lock.lock(); _hasClient = v; lock.unlock()
        onClientChange?(v)
    }

    private func accept(_ c: NWConnection) {
        // One client at a time: a new one replaces the old one.
        connection?.cancel()
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready:
                self.setClient(true)
                self.onConnect?()
            case .failed, .cancelled:
                if self.connection === c { self.connection = nil; self.setClient(false) }
            default:
                break
            }
        }
        c.start(queue: queue)
        receive(c)
    }

    /// Incoming messages are commands; the loop also notices when the computer goes away.
    /// A close frame, an error or an empty completed read means the peer is gone: cancel the connection, so the
    /// state handler clears the client (a dead connection kept as "current" swallowed every frame after it).
    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, ctx, isComplete, error in
            let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || meta?.opcode == .close || (data == nil && isComplete && meta == nil) {
                c.cancel()
                return
            }
            if let data, !data.isEmpty, data.count < 4096 { self?.onMessage?(data) }
            self?.receive(c)
        }
    }

    func send(_ data: Data, text: Bool, completion: @escaping () -> Void) {
        queue.async {
            guard let c = self.connection else { completion(); return }
            let meta = NWProtocolWebSocket.Metadata(opcode: text ? .text : .binary)
            let ctx = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
            c.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in completion() })
        }
    }
}

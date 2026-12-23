import Foundation
import Network

/// Local-only loopback bridge (127.0.0.1:8765) for Python brains and MCP clients.
/// Supports both legacy text commands (`move X Y`, `click X Y`, `show`, `hide`, `stop`, `resume`, `status`)
/// and JSON commands (`ping`, `observe`, `act`, `goal`, `steer`, `stop`, `resume`, `selftest`).
final class ControlServer {
    private var listener: NWListener?
    private let onLine: (String, @escaping (String) -> Void) -> Void

    init(onLine: @escaping (String, @escaping (String) -> Void) -> Void) {
        self.onLine = onLine
    }

    func start(port: UInt16 = 8765) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) else {
            print("ControlServer: could not listen on \(port)"); return
        }
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        l.start(queue: .global())
        listener = l
        print("ControlServer: 127.0.0.1:\(port)")
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        var buffer = Data()
        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
                if let data = data { buffer.append(data) }
                while let nl = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[..<nl], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    buffer.removeSubrange(...nl)
                    guard !line.isEmpty else {
                        conn.send(content: Data("ok\n".utf8), completion: .idempotent)
                        continue
                    }
                    self?.onLine(line) { reply in
                        conn.send(content: Data((reply + "\n").utf8), completion: .idempotent)
                    }
                }
                if done || err != nil { conn.cancel() } else { receive() }
            }
        }
        receive()
    }
}

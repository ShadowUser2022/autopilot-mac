import Foundation
import Network
import Security

/// Local-only loopback bridge (127.0.0.1:8765) for Python brains and MCP clients.
/// Every line must carry the per-launch token from `control.token` (file mode 0600):
/// text commands as `<token> move X Y`, JSON commands as a `"token"` field.
/// Legacy text commands: `move X Y`, `click X Y`, `show`, `hide`, `stop`, `status`.
/// JSON commands: `ping`, `observe`, `act`, `goal`, `steer`, `stop`, `selftest`, ...
/// A line without the token (an HTTP request from a web page, junk) closes the connection.
final class ControlServer {
    private var listener: NWListener?
    private let onLine: (String, @escaping (String) -> Void) -> Void
    private let onListening: (Bool) -> Void
    private var token = ""
    private let queue = DispatchQueue(label: "autopilot.control")   // serial: owns everything below
    private var clients: [Client] = []                              // oldest first
    private var retryDelay = 1.0
    private static let maxLineBytes = 1 << 20
    private static let maxClients = 16
    private static let authorizeSeconds = 5.0    // to send a first line with the token
    private static let partialLineSeconds = 10.0

    private final class Client {
        let conn: NWConnection
        var buffer = Data()
        var authorized = false
        var ended = false        // the client has finished sending
        var waiting = 0          // commands whose reply is not sent yet
        var lines = 0
        var timedLine = -1       // the line a partial-line timer is running for
        init(_ conn: NWConnection) { self.conn = conn }
    }

    static var tokenURL: URL { SharedConfig.url.deletingLastPathComponent().appendingPathComponent("control.token") }

    init(onListening: @escaping (Bool) -> Void = { _ in },
         onLine: @escaping (String, @escaping (String) -> Void) -> Void) {
        self.onListening = onListening
        self.onLine = onLine
    }

    func start(port: UInt16 = 8765) {
        guard let fresh = Self.makeToken() else {
            print("ControlServer: no random token, not listening"); return
        }
        token = fresh
        queue.async { self.listen(port) }
    }

    private func listen(_ port: UInt16) {
        let params = NWParameters.tcp
        // Bind to 127.0.0.1 itself: limiting only the interface still opens a wildcard (*) socket.
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.requiredInterfaceType = .loopback
        guard let l = try? NWListener(using: params) else {
            return retry(port, "could not create the listener")
        }
        // The file is written only once we own the port, so a second copy cannot overwrite the running one's token.
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.retryDelay = 1
                if !Self.writeToken(self.token, to: Self.tokenURL) { print("ControlServer: could not write the token file") }
                print("ControlServer: 127.0.0.1:\(port)")
                self.onListening(true)
            case .failed(let error), .waiting(let error):
                l?.stateUpdateHandler = nil
                l?.cancel()
                self.retry(port, "\(error)")
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener = l
        l.start(queue: queue)   // serial: .ready runs before the first connection
    }

    private func retry(_ port: UInt16, _ reason: String) {
        print("ControlServer: not listening on \(port) (\(reason)), retrying in \(Int(retryDelay)) s")
        onListening(false)
        queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.listen(port) }
        retryDelay = min(retryDelay * 2, 30)
    }

    static func makeToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Creates a new 0600 file and renames it over the old one, so the token is never readable by others.
    static func writeToken(_ token: String, to url: URL) -> Bool {
        let tmp = url.path + "." + UUID().uuidString
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(token.utf8)
        let written = fchmod(fd, 0o600) == 0 && write(fd, bytes, bytes.count) == bytes.count
        close(fd)
        if written && rename(tmp, url.path) == 0 { return true }
        unlink(tmp)
        return false
    }

    /// Constant-time for equal lengths (the length of the token is not secret).
    static func matches(_ given: String, _ token: String) -> Bool {
        let a = Array(given.utf8), b = Array(token.utf8)
        guard !b.isEmpty, a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// The command carried by one line, or nil when the line does not prove knowledge of the token.
    static func authorize(_ line: String, token: String) -> String? {
        if line.hasPrefix("{") {
            guard let dict = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let given = dict["token"] as? String, matches(given, token) else { return nil }
            return line
        }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, matches(parts[0], token) else { return nil }
        return parts[1]
    }

    /// Which connection gives way when all slots are taken: the oldest that never showed the token, else the
    /// oldest that only waits for its reply, else the oldest. Silent connections cannot lock out a real client.
    static func victim(_ clients: [(authorized: Bool, ended: Bool)]) -> Int {
        clients.firstIndex { !$0.authorized } ?? clients.firstIndex { $0.ended } ?? 0
    }

    private func accept(_ conn: NWConnection) {
        if clients.count >= Self.maxClients {
            drop(clients[Self.victim(clients.map { ($0.authorized, $0.ended) })])
        }
        let client = Client(conn)
        clients.append(client)
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.authorizeSeconds) { [weak self, weak client] in
            if let client = client, !client.authorized { self?.drop(client) }
        }
        receive(client)
    }

    private func drop(_ client: Client) {
        guard let i = clients.firstIndex(where: { $0 === client }) else { return }
        clients.remove(at: i)
        client.conn.cancel()
    }

    /// A client may stop sending (half-close) and still wait for its reply.
    private func closeIfFinished(_ client: Client) {
        if client.ended && client.waiting <= 0 { drop(client) }
    }

    private func receive(_ client: Client) {
        client.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self = self else { client.conn.cancel(); return }
            guard self.clients.contains(where: { $0 === client }) else { return }
            if let data = data { client.buffer.append(data) }
            while let nl = client.buffer.firstIndex(of: 10) {
                if nl - client.buffer.startIndex > Self.maxLineBytes { return self.refuseTooLarge(client) }
                let line = String(decoding: client.buffer[..<nl], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                client.buffer.removeSubrange(...nl)
                guard let command = Self.authorize(line, token: self.token) else {
                    // Nothing after a bad line is read: an HTTP request line ends here, before its body.
                    if line.hasPrefix("{") {
                        client.conn.send(content: Data("{\"ok\":false,\"error\":\"Unauthorized\"}\n".utf8),
                                         completion: .contentProcessed { [weak self] _ in self?.drop(client) })
                    } else {
                        self.drop(client)
                    }
                    return
                }
                client.authorized = true
                client.lines += 1
                client.waiting += 1
                self.onLine(command) { [weak self] reply in
                    client.conn.send(content: Data((reply + "\n").utf8), completion: .contentProcessed { [weak self] _ in
                        client.waiting -= 1   // runs on `queue`
                        self?.closeIfFinished(client)
                    })
                }
            }
            if err != nil { return self.drop(client) }
            if client.buffer.count > Self.maxLineBytes { return self.refuseTooLarge(client) }
            if done {
                client.ended = true
                return self.closeIfFinished(client)
            }
            self.timePartialLine(client)
            self.receive(client)
        }
    }

    private func timePartialLine(_ client: Client) {
        guard !client.buffer.isEmpty, client.timedLine != client.lines else { return }
        let line = client.lines
        client.timedLine = line
        queue.asyncAfter(deadline: .now() + Self.partialLineSeconds) { [weak self, weak client] in
            if let client = client, client.lines == line, !client.buffer.isEmpty { self?.drop(client) }
        }
    }

    /// Says why, then reads and drops the rest for a moment: closing with unread data would reset the
    /// connection before the client could read the reply.
    private func refuseTooLarge(_ client: Client) {
        client.buffer = Data()
        client.conn.send(content: Data("{\"ok\":false,\"error\":\"Request too large\"}\n".utf8), completion: .idempotent)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.drop(client) }
        func drain() {
            client.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, done, err in
                if done || err != nil { self?.drop(client) } else { drain() }
            }
        }
        drain()
    }
}

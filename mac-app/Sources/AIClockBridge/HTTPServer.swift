import Foundation
import Network

// Tiny HTTP/1.1 server on 0.0.0.0:<port> using Network.framework so we pull in
// no third-party web-server dependency. Serves the GET routes it was given
// (JSON bodies produced per request); everything else is 404. Requests are a
// single small GET, so we just read until the end of headers and reply.
final class HTTPServer {
    private let port: NWEndpoint.Port
    private let routes: [String: () -> Data]
    private let binaryRoutes: [String: () -> Data]
    private let postRoutes: [String: (Data) -> Data]
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "aiclock.http")
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let maxHeaderBytes = 16 * 1024
    private static let maxBodyBytes = 1_000_000

    /// Called (on the server queue) with (path, remoteIP) for every request.
    /// The ESP8266 polls /status constantly, so this is how the app learns
    /// the device's LAN address without any scanning.
    var onRequest: ((String, String) -> Void)?

    init(port: UInt16, routes: [String: () -> Data], binaryRoutes: [String: () -> Data] = [:],
         postRoutes: [String: (Data) -> Data] = [:]) {
        self.port = NWEndpoint.Port(rawValue: port)!
        self.routes = routes
        self.binaryRoutes = binaryRoutes
        self.postRoutes = postRoutes
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: port)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ conn: NWConnection) {
        let deadline = DispatchWorkItem { [weak conn] in conn?.cancel() }
        conn.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed: deadline.cancel()
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 10, execute: deadline)
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let range = buf.range(of: Self.headerEnd) {
                guard range.upperBound <= Self.maxHeaderBytes else { conn.cancel(); return }
                let header = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                // NB: "\r\n" is a single grapheme cluster in Swift, so a
                // Character-equality split on "\r"/"\n" never fires — use
                // isNewline, which is true for the CRLF cluster.
                let headerLines = header.split(whereSeparator: { $0.isNewline })
                let firstLine = headerLines.first ?? ""
                let parts = firstLine.split(separator: " ")
                let method = parts.count >= 1 ? String(parts[0]).uppercased() : "GET"
                let path = parts.count >= 2 ? String(parts[1]) : "/"

                // POST bodies: wait until Content-Length bytes have arrived.
                var declaredLength: Int?
                for line in headerLines {
                    let lower = line.lowercased()
                    if lower.hasPrefix("content-length:") {
                        let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                              let length = Int(value), length <= Self.maxBodyBytes,
                              declaredLength == nil || declaredLength == length else { conn.cancel(); return }
                        declaredLength = length
                    }
                }
                let contentLength = method == "POST" ? (declaredLength ?? 0) : 0
                let bodyAvailable = buf.count - range.upperBound
                if bodyAvailable < contentLength {
                    if isComplete || error != nil { conn.cancel() } else { self.receive(conn, buffer: buf) }
                    return
                }
                let bodyEnd = min(buf.count, range.upperBound + contentLength)
                let requestBody = buf.subdata(in: range.upperBound..<bodyEnd)
                self.respond(conn, method: method, path: path, requestBody: requestBody)
            } else if buf.count >= Self.maxHeaderBytes || isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, method: String, path: String, requestBody: Data) {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        if case let .hostPort(host, _) = conn.endpoint {
            // "192.168.1.4%en0" -> "192.168.1.4"
            let ip = String(host.debugDescription.split(separator: "%").first ?? "")
            if !ip.isEmpty { onRequest?(clean, ip) }
        }
        let body: Data
        let statusLine: String
        let contentType: String
        if method == "POST", let handler = postRoutes[clean] {
            body = handler(requestBody)
            statusLine = "200 OK"
            contentType = "application/json"
        } else if method == "GET", let provider = routes[clean] {
            body = provider()
            statusLine = "200 OK"
            contentType = "application/json"
        } else if method == "GET", let provider = binaryRoutes[clean] {
            body = provider()
            statusLine = body.isEmpty ? "404 Not Found" : "200 OK"
            contentType = "application/octet-stream"
        } else {
            body = Data("not found".utf8)
            statusLine = "404 Not Found"
            contentType = "text/plain"
        }
        // The clock reads the account directly. Keep its financial data out
        // of browser caches and cross-origin responses.
        let responsePolicy = clean == "/portfolio"
            ? "Cache-Control: no-store\r\n" : "Access-Control-Allow-Origin: *\r\n"
        let header = "HTTP/1.1 \(statusLine)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + responsePolicy
            + "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }
}

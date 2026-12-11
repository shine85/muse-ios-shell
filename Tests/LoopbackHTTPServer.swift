import Foundation
import Darwin

/// A real HTTP transport fixture. It never binds a non-loopback interface.
final class LoopbackHTTPServer {
    typealias Handler = (URLRequest) throws -> (Int, [String: String], Data)
    let url: URL
    private let state: State

    private final class State {
        let descriptor: Int32
        let lock = NSLock()
        let handlerQueue = DispatchQueue(label: "LoopbackHTTPServer.handler")
        var stopped = false
        var requests: [URLRequest] = []
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        func isStopped() -> Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    var received: [URLRequest] {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.requests
    }

    init(handler: @escaping Handler) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else {
            Darwin.close(descriptor); throw POSIXError(.EADDRINUSE)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { Darwin.close(descriptor); throw POSIXError(.EIO) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/")!
        state = State(descriptor)
        let state = self.state, baseURL = url
        DispatchQueue(label: "AuthClient.loopback.\(address.sin_port)").async {
            while !state.isStopped() {
                let connection = accept(descriptor, nil, nil)
                if connection < 0 { break }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { Darwin.close(connection) }
                    var enabled: Int32 = 1
                    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                    var timeout = timeval(tv_sec: 5, tv_usec: 0)
                    setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    do {
                        let request = try Self.readRequest(connection, baseURL: baseURL)
                        let (status, headers, body) = try state.handlerQueue.sync {
                            state.lock.lock(); state.requests.append(request); state.lock.unlock()
                            return try handler(request)
                        }
                        Self.respond(connection, status: status, headers: headers, body: body)
                    } catch {
                        Self.respond(connection, status: 500, headers: [:], body: Data("Local fixture rejected request".utf8))
                        FileHandle.standardError.write(Data("Loopback HTTP fixture failure: \(error.localizedDescription)\n".utf8))
                    }
                }
            }
        }
    }

    deinit { stop() }

    func stop() {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard !state.stopped else { return }
        state.stopped = true
        shutdown(state.descriptor, SHUT_RDWR)
        Darwin.close(state.descriptor)
    }

    private static func readRequest(_ descriptor: Int32, baseURL: URL) throws -> URLRequest {
        let delimiter = Data("\r\n\r\n".utf8)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        var headerEnd: Int?
        while headerEnd == nil {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0, data.count < 1_048_576 else { throw URLError(.badServerResponse) }
            data.append(contentsOf: buffer.prefix(count))
            headerEnd = data.range(of: delimiter)?.upperBound
        }
        let end = headerEnd!
        let lines = String(decoding: data.prefix(end), as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { throw URLError(.badURL) }
        let requestTarget = String(first[1])
        let target: URL?
        if requestTarget.hasPrefix("/") {
            target = URL(string: String(baseURL.absoluteString.dropLast()) + requestTarget)
        } else {
            // URLSession may use absolute-form when the CI host has a proxy.
            target = URL(string: requestTarget)
        }
        guard let target, target.host == "127.0.0.1", target.port == baseURL.port else {
            FileHandle.standardError.write(Data("Unexpected loopback request target: \(requestTarget)\n".utf8))
            throw URLError(.badURL)
        }
        var request = URLRequest(url: target)
        request.httpMethod = String(first[0])
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw URLError(.badServerResponse) }
            request.setValue(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces),
                             forHTTPHeaderField: String(line[..<colon]))
        }
        guard request.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
              let size = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "0"),
              size >= 0, size <= 1_048_576 else { throw URLError(.badServerResponse) }
        while data.count - end < size {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0 else { throw URLError(.badServerResponse) }
            data.append(contentsOf: buffer.prefix(count))
        }
        request.httpBody = Data(data[end..<(end + size)])
        return request
    }

    private static func respond(_ descriptor: Int32, status: Int, headers: [String: String], body: Data) {
        var head = status == 101 ? "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" : "HTTP/1.1 \(status) Fixture\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in headers where !["content-length", "connection"].contains(name.lowercased()) {
            head += "\(name): \(value)\r\n"
        }
        let bytes = Data((head + "\r\n").utf8) + body
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let count = send(descriptor, base.advanced(by: sent), raw.count - sent, 0)
                if count <= 0 { return }
                sent += count
            }
        }
    }
}

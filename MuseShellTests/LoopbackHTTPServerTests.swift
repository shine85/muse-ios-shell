import XCTest
import Darwin
@testable import MuseShell

final class LoopbackHTTPServerTests: XCTestCase {
    func testIdleConnectionDoesNotBlockAnotherRequest() async throws {
        let server = try LoopbackHTTPServer { _ in (200, ["Content-Type": "text/plain"], Data("ready".utf8)) }
        defer { server.stop() }
        let idle = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(idle, 0)
        defer { Darwin.close(idle) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = UInt16(try XCTUnwrap(server.url.port)).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(idle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        var request = URLRequest(url: server.url)
        request.timeoutInterval = 2
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, Data("ready".utf8))
    }
}

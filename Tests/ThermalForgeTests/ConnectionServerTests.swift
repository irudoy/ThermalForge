//
//  ConnectionServerTests.swift
//  ThermalForge
//
//  Phase 4 flood case: 8 connect-and-hang sockets fill the bounded pool; a real
//  request must still be served within ~1s, freed by the header deadline. Runs against
//  a plain bound AF_UNIX socket (ConnectionServer is decoupled from the daemon's init).
//

import Darwin
import Foundation
import Testing

@testable import ThermalForgeCore

extension SocketSuites {
    @Suite("Connection server (Phase 4)")
    struct ConnectionServerTests {

        private func setPath(_ addr: inout sockaddr_un, _ path: String) {
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strlcpy($0, path, 104) }
            }
        }

        private func bindListener(_ path: String) -> Int32 {
            unlink(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); setPath(&addr, path)
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
            }
            #expect(r == 0)
            #expect(listen(fd, 16) == 0)
            return fd
        }

        private func connectClient(_ path: String) -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); setPath(&addr, path)
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
            }
            #expect(r == 0)
            return fd
        }

        @Test("8 connect-and-hang sockets don't starve a real request — served within ~1s")
        func floodThenRealRequest() throws {
            let path = "/tmp/tf-conn-test.sock"
            let listenFD = bindListener(path)

            let server = ConnectionServer(listenFD: listenFD, authorizer: FakeAuthorizer.allowAll(),
                                          maxConnections: 8,
                                          headerDeadline: 1.0, requestDeadline: 5.0) { _ in
                .versionResponse("served")   // prove the request was actually processed
            }
            server.start()
            defer { server.stop(); unlink(path) }

            // Fill the pool: 8 sockets that connect and send NOTHING.
            var hangs: [Int32] = []
            for _ in 0..<8 { hangs.append(connectClient(path)) }
            defer { hangs.forEach { close($0) } }
            Thread.sleep(forTimeInterval: 0.2)   // let the acceptor take all 8

            // A real request behind the flood.
            let client = connectClient(path)
            defer { close(client) }
            let frame = try DaemonProtocol.encodeFrame(DaemonRequest(verb: .version),
                                                       max: DaemonProtocol.maxRequestBytes)
            _ = frame.withUnsafeBytes { write(client, $0.baseAddress, frame.count) }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let t0 = Date()
            let body = try DaemonProtocol.readFrame(client, max: DaemonProtocol.maxResponseBytes)
            let elapsed = Date().timeIntervalSince(t0)
            let resp = try DaemonProtocol.decode(DaemonResponse.self, from: body)

            print(String(format: "FLOOD: real request served in %.3fs behind 8 connect-and-hang sockets", elapsed))
            #expect(resp.ok)
            #expect(resp.version == "served")
            #expect(elapsed < 1.3)   // freed by the ~1s header deadline, not the 5s full deadline
        }

        @Test("Burst of 50 rapid requests cleanly releases slots and deadline timers")
        func rapidBurstReleasesSlots() throws {
            let path = "/tmp/tf-conn-burst-test.sock"
            let listenFD = bindListener(path)

            let server = ConnectionServer(listenFD: listenFD, authorizer: FakeAuthorizer.allowAll(),
                                          maxConnections: 4,
                                          headerDeadline: 1.0, requestDeadline: 5.0) { _ in
                .ok()
            }
            server.start()
            defer { server.stop(); unlink(path) }

            let client = DaemonClient(socketPath: path)
            for _ in 0..<50 {
                let resp = try client.request(DaemonRequest(verb: .heartbeat), timeout: 2.0)
                #expect(resp.ok)
            }
        }

        @Test("stop() cleanly cancels a suspended accept source and closes listenFD")
        func stopWhileSuspendedAtCapacity() throws {
            let path = "/tmp/tf-conn-stop-suspended-\(getpid()).sock"
            let listenFD = bindListener(path)

            let server = ConnectionServer(listenFD: listenFD, authorizer: FakeAuthorizer.allowAll(),
                                          maxConnections: 1,
                                          headerDeadline: 10.0, requestDeadline: 10.0) { _ in
                .ok()
            }
            server.start()
            defer { unlink(path) }

            // Occupy the single slot so the accept source enters suspended state.
            let hang = connectClient(path)
            defer { close(hang) }
            Thread.sleep(forTimeInterval: 0.1)

            // stop() must resume+cancel the suspended source, run cancelHandler (closing listenFD),
            // and be safe to call twice without crashing or hanging.
            server.stop()
            server.stop()

            // Verify listenFD was closed by stop()'s cancel handler.
            #expect(fcntl(listenFD, F_GETFD) == -1)
            #expect(errno == EBADF)
        }
    }
}

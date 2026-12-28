//
//  ConnectionServer.swift
//  ThermalForge
//
//  Phase 4 connection layer: concurrent, bounded accept + one framed request/response
//  per connection over DispatchIO, with a ~1s header deadline and a ~5s full-request
//  deadline (replacing Phase 0's SO_RCVTIMEO). Decoupled from DaemonServer so it can be
//  tested against a plain bound AF_UNIX socket — the daemon's request processing is
//  injected as `handle`. Framing-level replies (legacy peer, oversized) live here; the
//  verb dispatch does not. Every accepted fd passes the injected peer check before
//  anything else happens to it.
//

import Darwin
import Foundation

final class ConnectionServer: @unchecked Sendable {
    private let listenFD: Int32
    private let maxConnections: Int
    /// Accepts per accept event before returning, so one burst of connects can't hold
    /// the accept queue in a single handler call. The read source is level-triggered:
    /// anything still pending fires it again.
    private let maxAcceptsPerEvent: Int
    private let authorizer: any PeerAuthorizing
    private let headerDeadline: TimeInterval
    private let requestDeadline: TimeInterval
    /// Processes a decoded request body → response. DaemonServer wraps its call in
    /// smcLock, so it's safe under the concurrent handlers here.
    private let handle: (Data) -> DaemonResponse

    private let acceptQueue = DispatchQueue(label: "com.thermalforge.accept", autoreleaseFrequency: .workItem)
    private var acceptSource: DispatchSourceRead?
    private var activeConnections = 0   // acceptQueue-confined
    private var accepting = true        // acceptQueue-confined
    private var stopped = false         // acceptQueue-confined
    private var listenFDClosed = false  // acceptQueue-confined
    private var cancelDone: DispatchGroup?  // acceptQueue-confined
    private var rejectionLog: RejectionLogLimiter   // acceptQueue-confined
    private var summaryScheduled = false            // acceptQueue-confined
    private let summaryDelay: TimeInterval
    private let log: (String) -> Void

    /// `authorizer` is required, with no allow-all default, so no caller can build an
    /// unauthenticated server by omission.
    init(listenFD: Int32,
         authorizer: any PeerAuthorizing,
         maxConnections: Int = 8,
         maxAcceptsPerEvent: Int = 64,
         headerDeadline: TimeInterval = 1.0,
         requestDeadline: TimeInterval = 5.0,
         summaryDelay: TimeInterval = 60,
         log: @escaping (String) -> Void = { DaemonLog.notice($0) },
         handle: @escaping (Data) -> DaemonResponse) {
        self.listenFD = listenFD
        self.authorizer = authorizer
        self.maxConnections = maxConnections
        self.maxAcceptsPerEvent = maxAcceptsPerEvent
        self.rejectionLog = RejectionLogLimiter(now: Date())
        self.summaryDelay = summaryDelay
        self.log = log
        self.headerDeadline = headerDeadline
        self.requestDeadline = requestDeadline
        self.handle = handle
    }

    /// Accept via a DispatchSource on the (non-blocking) listen fd, bounded to
    /// maxConnections concurrent handlers. At capacity we suspend accepting; a finishing
    /// connection resumes it — pending connects wait in the listen backlog (queueing).
    ///
    /// The peer check runs right after accept, before the fd is counted, made
    /// non-blocking, or wrapped in DispatchIO. A rejected fd is closed inline: no byte
    /// is read from it or written to it, it never holds a slot, and connectionFinished
    /// never runs for it.
    func start() {
        // Set SO_NOSIGPIPE on listenFD so connections accepted from it inherit the
        // flag from birth. On macOS, calling setsockopt(SO_NOSIGPIPE) after accept()
        // fails with EINVAL if the peer already closed while queued in the backlog.
        var noSigPipe: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL, 0) | O_NONBLOCK)
        let fd = listenFD
        let group = DispatchGroup()
        group.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            var accepted = 0
            while activeConnections < maxConnections, accepted < maxAcceptsPerEvent {
                let clientFD = accept(listenFD, nil, nil)
                if clientFD < 0 { break }   // EAGAIN (no more pending) or error
                accepted += 1
                let decision = authorizer.decide(fd: clientFD)
                guard case .allow = decision else {
                    close(clientFD)
                    logRejection(decision)
                    continue
                }
                guard Self.ensureNoSigPipe(clientFD) else {
                    close(clientFD)
                    continue
                }
                activeConnections += 1
                handleConnection(clientFD)
            }
            if activeConnections >= maxConnections, accepting {
                accepting = false
                source.suspend()
            }
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            self?.listenFDClosed = true
            self?.acceptSource = nil
            group.leave()
        }
        // Assign BEFORE resume(): resume can fire the handler on acceptQueue immediately,
        // which may accept 8 and suspend; if a connection then finishes before this
        // assignment, connectionFinished() would read acceptSource as nil and never
        // resume — a permanent, timing-dependent accept stall. Assigning first also
        // establishes the happens-before so the acceptQueue reads see it.
        cancelDone = group
        acceptSource = source
        source.resume()
    }

    /// Stop accepting new connections and wait for the read source's cancel handler
    /// to close `listenFD` safely under libdispatch's fd-lifetime contract (including
    /// when the source is currently suspended at `maxConnections`). Idempotent.
    func stop() {
        var groupToWait: DispatchGroup?
        acceptQueue.sync {
            guard !stopped else {
                groupToWait = cancelDone
                return
            }
            stopped = true
            if let source = acceptSource {
                if !accepting {
                    accepting = true
                    source.resume()
                }
                groupToWait = cancelDone
                source.cancel()
            } else if !listenFDClosed {
                close(listenFD)
                listenFDClosed = true
            }
        }
        groupToWait?.wait()
    }

    /// Rate-limited (see RejectionLogLimiter). The first suppressed rejection arms a
    /// one-shot summary so a flood that stops still gets its count logged.
    private func logRejection(_ decision: PeerDecision) {
        let message: String
        switch decision {
        case .reject(let peer):
            message = "ThermalForge daemon: rejected peer euid \(peer.uid) egid \(peer.gid) (allowed: \(authorizer.allowedDescription))"
        case .unavailable(let err):
            message = "ThermalForge daemon: rejected peer, credentials unavailable: errno \(err) (allowed: \(authorizer.allowedDescription))"
        case .allow:
            return
        }
        if let line = rejectionLog.record(message, now: Date()) {
            log(line)
        } else if !summaryScheduled {
            summaryScheduled = true
            acceptQueue.asyncAfter(deadline: .now() + summaryDelay) { [weak self] in
                guard let self, !self.stopped else { return }
                self.summaryScheduled = false
                if let summary = self.rejectionLog.flush() { self.log(summary) }
            }
        }
    }

    private func connectionFinished() {
        activeConnections -= 1
        if !stopped, !accepting, activeConnections < maxConnections {
            accepting = true
            acceptSource?.resume()
        }
    }

    /// Ensures `SO_NOSIGPIPE` is active on an accepted socket.
    /// On macOS AF_UNIX sockets, `setsockopt(SO_NOSIGPIPE)` fails with `EINVAL` if
    /// the peer already closed before `accept()`, so we fall back to checking whether
    /// `fd` inherited `SO_NOSIGPIPE` from `listenFD`. Returning false tells the accept
    /// loop to close the socket rather than risk a fatal SIGPIPE when writing a reply.
    private static func ensureNoSigPipe(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        if setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size) == 0 {
            return true
        }
        var current: Int32 = 0
        var len = size
        return getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &current, &len) == 0 && current != 0
    }

    /// One request/response per connection. A per-connection SERIAL queue serializes this
    /// connection's reads/writes/timers (they never race); different connections run
    /// concurrently. The header deadline closes a connect-and-hang fast (freeing its slot
    /// so a queued request isn't starved); the full deadline bounds a slow/partial body.
    private func handleConnection(_ fd: Int32) {
        // SO_NOSIGPIPE is already guaranteed by ensureNoSigPipe() in the accept loop.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        let q = DispatchQueue(label: "com.thermalforge.conn", autoreleaseFrequency: .workItem)
        let io = DispatchIO(type: .stream, fileDescriptor: fd, queue: q) { [weak self] _ in
            close(fd)
            self?.acceptQueue.async { self?.connectionFinished() }
        }

        // DispatchSourceTimer cancels and releases immediately when the request completes,
        // unlike asyncAfter(DispatchWorkItem) which retains the queue + DispatchIO until deadline.
        let headerTimeout = makeDeadlineTimer(queue: q, after: headerDeadline) { io.close(flags: .stop) }

        readExactly(io, length: 4, queue: q) { [weak self] header in
            headerTimeout.cancel()
            guard let self, let header else { io.close(flags: .stop); return }

            // The full-request deadline bounds everything from here THROUGH the final
            // write. It is cancelled only in `finish`, AFTER the write completes — so a
            // client that sends a header then never reads its reply can't hang the
            // connection (and leak its slot): the deadline force-closes it. Every
            // terminal path routes through `finish`, so io is closed exactly once and
            // the DispatchIO cleanup handler runs connectionFinished exactly once.
            let fullTimeout = makeDeadlineTimer(queue: q, after: requestDeadline) { io.close(flags: .stop) }
            let finish = { fullTimeout.cancel(); io.close(flags: .stop) }

            switch DaemonProtocol.classifyHeader(header, max: DaemonProtocol.maxRequestBytes) {
            case .legacyPeer:
                // Reply in the pre-Phase-2 client's own "error:" format (raw, not a frame)
                // so its hasPrefix("error:") surfaces guidance instead of misreading a frame.
                log("ThermalForge daemon: legacy (pre-Phase-2) client; advising reinstall")
                writeRaw(io, "error: daemon protocol updated; reinstall the CLI: sudo thermalforge install\n",
                         queue: q, completion: finish)
            case .oversized:
                log("ThermalForge daemon: rejected oversized request frame")
                writeResponse(io, .failure(.usage, "request exceeds \(DaemonProtocol.maxRequestBytes) bytes"),
                              queue: q, completion: finish)
            case .length(let len):
                readExactly(io, length: len, queue: q) { [weak self] body in
                    guard let self, let body else { finish(); return }
                    autoreleasepool {   // v0.1.10 hygiene, now per request
                        let response = self.handle(Data(body))
                        self.writeResponse(io, response, queue: q, completion: finish)
                    }
                }
            }
        }
    }

    private func makeDeadlineTimer(queue: DispatchQueue, after seconds: TimeInterval,
                                   handler: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: .never)
        timer.setEventHandler {
            timer.cancel()
            handler()
        }
        timer.resume()
        return timer
    }

    /// Read exactly `length` bytes via DispatchIO; nil on EOF/error/short read.
    private func readExactly(_ io: DispatchIO, length: Int, queue: DispatchQueue,
                             completion: @escaping ([UInt8]?) -> Void) {
        if length == 0 { completion([]); return }
        var acc = [UInt8](); acc.reserveCapacity(length)
        io.read(offset: 0, length: length, queue: queue) { done, data, error in
            if let data, !data.isEmpty { acc.append(contentsOf: data) }
            if done { completion(error == 0 && acc.count == length ? acc : nil) }
        }
    }

    private func writeResponse(_ io: DispatchIO, _ response: DaemonResponse, queue: DispatchQueue,
                               completion: @escaping () -> Void) {
        guard let frame = try? DaemonProtocol.encodeFrame(response, max: DaemonProtocol.maxResponseBytes) else {
            log("ThermalForge daemon: response exceeds frame cap; dropping connection")
            completion(); return
        }
        writeBytes(io, frame, queue: queue, completion: completion)
    }

    private func writeRaw(_ io: DispatchIO, _ string: String, queue: DispatchQueue,
                          completion: @escaping () -> Void) {
        writeBytes(io, Array(string.utf8), queue: queue, completion: completion)
    }

    private func writeBytes(_ io: DispatchIO, _ bytes: [UInt8], queue: DispatchQueue,
                            completion: @escaping () -> Void) {
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: data, queue: queue) { done, _, _ in
            if done { completion() }
        }
    }
}

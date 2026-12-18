import Darwin
import Foundation
import os

enum UnixSocketError: Error, LocalizedError, Equatable {
    case connectFailed(String)
    case unsafeSocket(String)
    case peerRejected(String)
    case timeout(String)
    case frameTooLarge(Int)
    case malformedFrame(String)
    case disconnectedAfterSend(String)
    case bindFailed(String)

    var errorDescription: String? {
        switch self {
        case .connectFailed(let msg),
             .unsafeSocket(let msg),
             .peerRejected(let msg),
             .timeout(let msg),
             .malformedFrame(let msg),
             .disconnectedAfterSend(let msg),
             .bindFailed(let msg):
            return msg
        case .frameTooLarge(let bytes):
            return "IPC frame exceeds maximum allowed size (\(bytes) bytes)."
        }
    }
}

enum UnixSocketFraming {
    static let maxFrameBytes = 1_048_576

    static func encodeFrame(_ payload: Data) throws -> Data {
        guard !payload.isEmpty else {
            throw UnixSocketError.malformedFrame("Cannot encode an empty IPC frame.")
        }
        guard payload.count <= maxFrameBytes else {
            throw UnixSocketError.frameTooLarge(payload.count)
        }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        return frame
    }

    static func decodeLengthPrefix(_ header: Data) throws -> Int {
        guard header.count == 4 else {
            throw UnixSocketError.malformedFrame("Incomplete IPC length header.")
        }
        let length = header.withUnsafeBytes { ptr in
            UInt32(bigEndian: ptr.loadUnaligned(as: UInt32.self))
        }
        let size = Int(length)
        guard size > 0 else {
            throw UnixSocketError.malformedFrame("Empty IPC frame.")
        }
        guard size <= maxFrameBytes else {
            throw UnixSocketError.frameTooLarge(size)
        }
        return size
    }
}

enum UnixSocketPeerValidator {
    typealias PeerUIDReader = @Sendable (Int32) -> uid_t?

    static let systemPeerUIDReader: PeerUIDReader = { fd in
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    static func verify(
        fd: Int32,
        expectedUID: uid_t = geteuid(),
        reader: PeerUIDReader = systemPeerUIDReader
    ) throws {
        guard let peerUID = reader(fd) else {
            throw UnixSocketError.peerRejected("Could not verify IPC peer identity.")
        }
        guard peerUID == expectedUID else {
            throw UnixSocketError.peerRejected("IPC peer UID \(peerUID) does not match current user UID \(expectedUID).")
        }
    }
}

final class UnixSocketServer: @unchecked Sendable {
    typealias RequestHandler = @Sendable (Data) async -> Data

    let socketURL: URL
    private let handler: RequestHandler
    private let peerUIDReader: UnixSocketPeerValidator.PeerUIDReader
    private let maxConcurrentConnections: Int
    private let acceptQueue = DispatchQueue(label: "local.toki.ipc.accept", qos: .userInitiated)
    private let connectionQueue = DispatchQueue(label: "local.toki.ipc.conn", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var listenFD: Int32 = -1
        var stopped = false
        var activeConnections = 0
    }

    init(
        socketURL: URL,
        maxConcurrentConnections: Int = 16,
        peerUIDReader: @escaping UnixSocketPeerValidator.PeerUIDReader = UnixSocketPeerValidator.systemPeerUIDReader,
        handler: @escaping RequestHandler
    ) {
        self.socketURL = socketURL
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.peerUIDReader = peerUIDReader
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        let existed: Bool
        do {
            existed = try RuntimeDirectory.validateExistingSocket(at: socketURL)
        } catch let error as RuntimeDirectoryError {
            throw UnixSocketError.unsafeSocket(error.localizedDescription)
        }
        if existed {
            if Self.isListenerAlive(at: socketURL) {
                throw UnixSocketError.bindFailed("Another Toki IPC server is already listening at \(socketURL.path).")
            }
            guard unlink(socketURL.path) == 0 || errno == ENOENT else {
                throw UnixSocketError.bindFailed("Could not remove stale socket at \(socketURL.path): \(String(cString: strerror(errno)))")
            }
        }

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            throw UnixSocketError.bindFailed("socket() failed: \(String(cString: strerror(errno)))")
        }
        Self.configureSocketFlags(listenFD)

        var addr = try Self.makeAddress(path: socketURL.path)
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let savedUmask = umask(0o177)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(listenFD, sockPtr, addrLen)
            }
        }
        _ = umask(savedUmask)
        guard bindResult == 0 else {
            let err = errno
            _ = close(listenFD)
            throw UnixSocketError.bindFailed("bind(\(socketURL.path)) failed: \(String(cString: strerror(err)))")
        }
        _ = chmod(socketURL.path, 0o600)

        guard listen(listenFD, 32) == 0 else {
            let err = errno
            _ = close(listenFD)
            _ = unlink(socketURL.path)
            throw UnixSocketError.bindFailed("listen() failed: \(String(cString: strerror(err)))")
        }

        stateLock.withLock {
            $0.listenFD = listenFD
            $0.stopped = false
        }

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: listenFD)
        }
    }

    func stop() {
        let fdToClose = stateLock.withLock { state -> Int32 in
            state.stopped = true
            let fd = state.listenFD
            state.listenFD = -1
            return fd
        }
        if fdToClose >= 0 {
            _ = shutdown(fdToClose, SHUT_RDWR)
            _ = close(fdToClose)
            if (try? RuntimeDirectory.validateExistingSocket(at: socketURL)) == true {
                _ = unlink(socketURL.path)
            }
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            let stopped = stateLock.withLock { $0.stopped }
            if stopped { return }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                let isStopped = stateLock.withLock { $0.stopped }
                if isStopped || errno == EBADF || errno == EINVAL { return }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }

            let admitted = stateLock.withLock { state -> Bool in
                guard !state.stopped, state.activeConnections < maxConcurrentConnections else {
                    return false
                }
                state.activeConnections += 1
                return true
            }
            guard admitted else {
                _ = close(clientFD)
                continue
            }

            connectionQueue.async { [weak self] in
                guard let self else {
                    _ = close(clientFD)
                    return
                }
                self.handleConnection(clientFD)
            }
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        let semaphore = DispatchSemaphore(value: 0)
        defer {
            _ = close(clientFD)
            stateLock.withLock { $0.activeConnections = max(0, $0.activeConnections - 1) }
        }

        Self.configureSocketFlags(clientFD)
        Self.setTimeouts(clientFD, seconds: 5)

        do {
            try UnixSocketPeerValidator.verify(fd: clientFD, reader: peerUIDReader)
            let payload = try Self.readFrame(from: clientFD, phase: .request)
            let box = DataResultBox()
            Task.detached(priority: .userInitiated) { [handler] in
                let reply = await handler(payload)
                box.set(reply)
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 60)
            if let reply = box.get(), let frame = try? UnixSocketFraming.encodeFrame(reply) {
                Self.setTimeouts(clientFD, seconds: 5)
                try? Self.writeAll(frame, to: clientFD)
            }
        } catch {
            // Peer rejected, malformed frame, or timeout: drop connection cleanly.
        }
    }

    fileprivate static func isListenerAlive(at url: URL) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        configureSocketFlags(fd)
        setTimeouts(fd, seconds: 0.5)
        guard var addr = try? makeAddress(path: url.path) else { return false }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }

    fileprivate static func makeAddress(path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard bytes.count <= RuntimeDirectory.maxUnixSocketPathBytes else {
            throw UnixSocketError.bindFailed("Socket path exceeds maximum length: \(path)")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() {
                rawBuf[index] = byte
            }
        }
        return addr
    }

    fileprivate static func configureSocketFlags(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    fileprivate static func setTimeouts(_ fd: Int32, seconds: TimeInterval) {
        let clamped = max(0.05, seconds)
        let whole = Int(clamped)
        let micros = Int32((clamped - Double(whole)) * 1_000_000)
        var tv = timeval(tv_sec: whole, tv_usec: micros)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    fileprivate enum ReadPhase {
        case request
        case response
    }

    fileprivate static func readExact(_ count: Int, from fd: Int32, phase: ReadPhase) throws -> Data {
        var buffer = Data(count: count)
        var offset = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < count {
                let n = read(fd, base.advanced(by: offset), count - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n == 0 {
                    switch phase {
                    case .request:
                        throw UnixSocketError.malformedFrame("Client closed connection before completing frame.")
                    case .response:
                        throw UnixSocketError.disconnectedAfterSend("Toki closed the IPC connection before replying.")
                    }
                }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw UnixSocketError.timeout("IPC read timed out.")
                }
                let msg = String(cString: strerror(errno))
                switch phase {
                case .request:
                    throw UnixSocketError.malformedFrame("IPC read failed: \(msg)")
                case .response:
                    throw UnixSocketError.disconnectedAfterSend("IPC response read failed: \(msg)")
                }
            }
        }
        return buffer
    }

    fileprivate static func readFrame(from fd: Int32, phase: ReadPhase) throws -> Data {
        let header = try readExact(4, from: fd, phase: phase)
        let length = try UnixSocketFraming.decodeLengthPrefix(header)
        return try readExact(length, from: fd, phase: phase)
    }

    fileprivate static func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < total {
                let n = write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    throw UnixSocketError.timeout("IPC write timed out.")
                }
                let msg = String(cString: strerror(errno))
                throw UnixSocketError.disconnectedAfterSend("IPC write failed: \(msg)")
            }
        }
    }
}

private final class DataResultBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Data?>(initialState: nil)
    func set(_ value: Data) { lock.withLock { $0 = value } }
    func get() -> Data? { lock.withLock { $0 } }
}

enum UnixSocketClient {
    static func send(
        payload: Data,
        to socketURL: URL,
        timeout: TimeInterval,
        peerUIDReader: UnixSocketPeerValidator.PeerUIDReader = UnixSocketPeerValidator.systemPeerUIDReader
    ) throws -> Data {
        do {
            let exists = try RuntimeDirectory.validateExistingSocket(at: socketURL)
            guard exists else {
                throw UnixSocketError.connectFailed("Toki IPC socket not found at \(socketURL.path).")
            }
        } catch let error as RuntimeDirectoryError {
            throw UnixSocketError.unsafeSocket(error.localizedDescription)
        }

        let frame = try UnixSocketFraming.encodeFrame(payload)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.connectFailed("socket() failed: \(String(cString: strerror(errno)))")
        }
        defer { _ = close(fd) }

        UnixSocketServer.configureSocketFlags(fd)
        UnixSocketServer.setTimeouts(fd, seconds: timeout)

        var addr = try UnixSocketServer.makeAddress(path: socketURL.path)
        let connectStatus = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectStatus == 0 else {
            let err = errno
            if err == ETIMEDOUT {
                throw UnixSocketError.timeout("Timed out connecting to Toki IPC socket.")
            }
            throw UnixSocketError.connectFailed("Could not connect to Toki IPC socket: \(String(cString: strerror(err)))")
        }

        try UnixSocketPeerValidator.verify(fd: fd, reader: peerUIDReader)
        try UnixSocketServer.writeAll(frame, to: fd)
        return try UnixSocketServer.readFrame(from: fd, phase: .response)
    }
}

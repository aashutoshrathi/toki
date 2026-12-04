import Darwin
import Foundation

final class InstanceLock: @unchecked Sendable {
    private var fd: Int32
    let url: URL

    private init(fd: Int32, url: URL) {
        self.fd = fd
        self.url = url
    }

    deinit {
        release()
    }

    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        _ = close(fd)
        fd = -1
    }

    enum AcquisitionResult {
        case acquired(InstanceLock)
        case alreadyLocked(ownerPID: Int32?)
    }

    static func tryAcquire(at url: URL) throws -> AcquisitionResult {
        let fd = try openLockFile(at: url)
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            writeCurrentPID(to: fd)
            return .acquired(InstanceLock(fd: fd, url: url))
        }
        let lockErrno = errno
        let pid = readOwnerPID(from: fd)
        _ = close(fd)
        if lockErrno == EWOULDBLOCK || lockErrno == EAGAIN {
            return .alreadyLocked(ownerPID: pid)
        }
        throw RuntimeDirectoryError.ioFailed("Failed to lock \(url.path): \(String(cString: strerror(lockErrno)))")
    }

    static func acquire(at url: URL, timeout: TimeInterval) throws -> InstanceLock? {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            switch try tryAcquire(at: url) {
            case .acquired(let lock):
                return lock
            case .alreadyLocked:
                if Date() >= deadline {
                    return nil
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    static func probeOwnerPID(at url: URL) throws -> Int32? {
        switch try tryAcquire(at: url) {
        case .acquired(let lock):
            lock.release()
            return nil
        case .alreadyLocked(let pid):
            return pid ?? -1
        }
    }

    private static func openLockFile(at url: URL) throws -> Int32 {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let fileType = info.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw RuntimeDirectoryError.unsafePath("Lock file cannot be a symlink: \(url.path)")
            }
            if fileType != S_IFREG {
                throw RuntimeDirectoryError.unsafePath("Lock path is not a regular file: \(url.path)")
            }
            if info.st_uid != geteuid() {
                throw RuntimeDirectoryError.unsafePath("Lock file is not owned by the current user: \(url.path)")
            }
        }

        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw RuntimeDirectoryError.ioFailed("Cannot open lock file \(url.path): \(String(cString: strerror(errno)))")
        }
        var openedInfo = stat()
        guard fstat(fd, &openedInfo) == 0,
              (openedInfo.st_mode & S_IFMT) == S_IFREG,
              openedInfo.st_uid == geteuid() else {
            _ = close(fd)
            throw RuntimeDirectoryError.unsafePath("Lock file failed ownership verification: \(url.path)")
        }
        _ = fchmod(fd, 0o600)
        return fd
    }

    private static func writeCurrentPID(to fd: Int32) {
        let text = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        _ = text.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
    }

    private static func readOwnerPID(from fd: Int32) -> Int32? {
        var buffer = [UInt8](repeating: 0, count: 32)
        _ = lseek(fd, 0, SEEK_SET)
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return nil }
        let raw = String(decoding: buffer.prefix(count), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(raw), pid > 0 else { return nil }
        return pid
    }
}

enum GUIInstanceHandoffResult {
    case acquired(InstanceLock)
    case handedOff
    case failed(String)
}

enum GUIInstanceHandoff {
    static func acquireOrHandoff(
        paths: RuntimePaths,
        background: Bool,
        timeout: TimeInterval = 5,
        retryInterval: TimeInterval = 0.05
    ) -> GUIInstanceHandoffResult {
        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        var lastError: String?

        while true {
            do {
                switch try InstanceLock.tryAcquire(at: paths.lockURL) {
                case .acquired(let lock):
                    return .acquired(lock)
                case .alreadyLocked:
                    break
                }
            } catch {
                return .failed(error.localizedDescription)
            }

            let method = background ? "handshake" : "ui.open"
            let remaining = max(0.2, min(2.0, deadline.timeIntervalSinceNow))
            do {
                let payload = try JSONEncoder().encode(IPCRequest(method: method))
                let replyData = try UnixSocketClient.send(payload: payload, to: paths.socketURL, timeout: remaining)
                let response = try JSONDecoder().decode(IPCResponse.self, from: replyData)
                if response.ok {
                    if background || response.data?["opened"]?.boolValue == true {
                        return .handedOff
                    }
                    lastError = "Running Toki instance could not open the menu-bar UI (`opened=false`)."
                } else {
                    lastError = response.error?.message ?? "Running Toki instance rejected `\(method)`."
                }
            } catch {
                lastError = error.localizedDescription
            }

            if Date() >= deadline {
                return .failed("Another Toki instance is running, but IPC handoff (`\(method)`) could not be confirmed: \(lastError ?? "timeout").")
            }
            Thread.sleep(forTimeInterval: retryInterval)
        }
    }
}

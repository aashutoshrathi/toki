import Darwin
import Foundation
import CryptoKit

enum RuntimeDirectoryError: Error, LocalizedError, Equatable {
    case unsafePath(String)
    case socketPathTooLong(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsafePath(let message), .socketPathTooLong(let message), .ioFailed(let message):
            return message
        }
    }
}

struct RuntimePaths: Sendable, Equatable {
    let directory: URL
    let socketURL: URL
    let lockURL: URL
    let operationsURL: URL
}

enum RuntimeDirectory {
    static let defaultDirectoryPath = "~/.toki/run"
    static let maxUnixSocketPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallbackTempRoot: URL = FileManager.default.temporaryDirectory
    ) throws -> RuntimePaths {
        let basePath: String
        if let override = environment["TOKI_RUNTIME_DIR"], !override.isEmpty {
            basePath = expandedPath(override)
        } else {
            basePath = expandedPath(defaultDirectoryPath)
        }
        let baseURL = URL(fileURLWithPath: basePath, isDirectory: true)
        try ensureSecureDirectory(at: baseURL)

        let lockURL = baseURL.appendingPathComponent("toki.lock")
        let operationsURL = baseURL.appendingPathComponent("update-ops.json")
        let preferredSocket = baseURL.appendingPathComponent("toki.sock")

        if preferredSocket.path.utf8.count <= maxUnixSocketPathBytes {
            return RuntimePaths(
                directory: baseURL,
                socketURL: preferredSocket,
                lockURL: lockURL,
                operationsURL: operationsURL
            )
        }

        let digest = SHA256.hash(data: Data(baseURL.path.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        let fallbackDir = fallbackTempRoot
            .appendingPathComponent("toki-\(geteuid())-\(digest)", isDirectory: true)
        try ensureSecureDirectory(at: fallbackDir)
        let fallbackSocket = fallbackDir.appendingPathComponent("toki.sock")
        guard fallbackSocket.path.utf8.count <= maxUnixSocketPathBytes else {
            throw RuntimeDirectoryError.socketPathTooLong(
                "Unix socket path exceeds macOS limit (\(maxUnixSocketPathBytes) bytes): \(fallbackSocket.path)"
            )
        }
        return RuntimePaths(
            directory: baseURL,
            socketURL: fallbackSocket,
            lockURL: lockURL,
            operationsURL: operationsURL
        )
    }

    static func ensureSecureDirectory(at url: URL) throws {
        let fm = FileManager.default
        let expectedUID = geteuid()
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno != ENOENT {
                throw RuntimeDirectoryError.ioFailed("Cannot inspect runtime directory \(url.path): \(String(cString: strerror(errno)))")
            }
            let parent = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
                throw RuntimeDirectoryError.ioFailed("Cannot create runtime directory \(url.path): \(String(cString: strerror(errno)))")
            }
            guard lstat(url.path, &info) == 0 else {
                throw RuntimeDirectoryError.ioFailed("Cannot stat runtime directory \(url.path)")
            }
        }

        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw RuntimeDirectoryError.unsafePath("Runtime directory cannot be a symlink: \(url.path)")
        }
        guard fileType == S_IFDIR else {
            throw RuntimeDirectoryError.unsafePath("Runtime path is not a directory: \(url.path)")
        }
        guard info.st_uid == expectedUID else {
            throw RuntimeDirectoryError.unsafePath("Runtime directory is not owned by the current user: \(url.path)")
        }
        if (info.st_mode & 0o077) != 0 {
            guard chmod(url.path, 0o700) == 0 else {
                throw RuntimeDirectoryError.unsafePath("Runtime directory has unsafe permissions and could not be tightened: \(url.path)")
            }
        }
    }

    static func validateExistingSocket(at url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw RuntimeDirectoryError.ioFailed("Cannot inspect socket \(url.path): \(String(cString: strerror(errno)))")
        }
        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw RuntimeDirectoryError.unsafePath("IPC socket path cannot be a symlink: \(url.path)")
        }
        guard fileType == S_IFSOCK else {
            throw RuntimeDirectoryError.unsafePath("IPC socket path is not a Unix socket: \(url.path)")
        }
        guard info.st_uid == geteuid() else {
            throw RuntimeDirectoryError.unsafePath("IPC socket is not owned by the current user: \(url.path)")
        }
        return true
    }
}

import Darwin
import Foundation
import XCTest
@testable import Toki

final class IPCTransportTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("toki-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func testFramingRoundTripAndBounds() throws {
        let payload = Data(#"{"hello":"world"}"#.utf8)
        let frame = try UnixSocketFraming.encodeFrame(payload)
        XCTAssertEqual(frame.count, 4 + payload.count)
        let len = try UnixSocketFraming.decodeLengthPrefix(frame.prefix(4))
        XCTAssertEqual(len, payload.count)

        XCTAssertThrowsError(try UnixSocketFraming.encodeFrame(Data()))
        let oversized = Data(repeating: 0x41, count: UnixSocketFraming.maxFrameBytes + 1)
        XCTAssertThrowsError(try UnixSocketFraming.encodeFrame(oversized))
    }

    func testPeerValidatorRejectsWrongUID() {
        XCTAssertNoThrow(try UnixSocketPeerValidator.verify(fd: 0, expectedUID: 501, reader: { _ in 501 }))
        XCTAssertThrowsError(try UnixSocketPeerValidator.verify(fd: 0, expectedUID: 501, reader: { _ in 502 }))
        XCTAssertThrowsError(try UnixSocketPeerValidator.verify(fd: 0, expectedUID: 501, reader: { _ in nil }))
    }

    func testUnixSocketServerClientRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("toki.sock")

        let server = UnixSocketServer(socketURL: sockURL) { requestData in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: requestData) else {
                return Data()
            }
            let reply = IPCResponse.success(requestID: req.requestID, data: .object(["echo": .string(req.method)]))
            return (try? JSONEncoder().encode(reply)) ?? Data()
        }
        try server.start()
        defer { server.stop() }

        let req = IPCRequest(method: "handshake")
        let reqData = try JSONEncoder().encode(req)
        let respData = try UnixSocketClient.send(payload: reqData, to: sockURL, timeout: 3)
        let resp = try JSONDecoder().decode(IPCResponse.self, from: respData)
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.requestID, req.requestID)
        XCTAssertEqual(resp.data?["echo"], .string("handshake"))
    }

    func testUnixSocketRefusesSymlinkAtSocketPath() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("real")
        FileManager.default.createFile(atPath: target.path, contents: Data())
        let sockURL = dir.appendingPathComponent("toki.sock")
        try FileManager.default.createSymbolicLink(at: sockURL, withDestinationURL: target)

        let server = UnixSocketServer(socketURL: sockURL) { $0 }
        XCTAssertThrowsError(try server.start()) { error in
            guard case UnixSocketError.unsafeSocket = error else {
                return XCTFail("Expected unsafeSocket error, got \(error)")
            }
        }
    }

    func testInstanceLockSingleOwnerAndRelease() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lockURL = dir.appendingPathComponent("toki.lock")

        let first = try InstanceLock.tryAcquire(at: lockURL)
        guard case .acquired(let lock) = first else {
            return XCTFail("Expected first acquisition to succeed")
        }
        let second = try InstanceLock.tryAcquire(at: lockURL)
        guard case .alreadyLocked(let pid) = second else {
            return XCTFail("Expected second acquisition to fail while locked")
        }
        XCTAssertEqual(pid, ProcessInfo.processInfo.processIdentifier)

        lock.release()
        let third = try InstanceLock.tryAcquire(at: lockURL)
        guard case .acquired(let lock3) = third else {
            return XCTFail("Expected acquisition after release to succeed")
        }
        lock3.release()
    }

    func testMutationCacheIdempotencyAndEviction() {
        var cache = IPCMutationCache(capacity: 2)
        let r1 = IPCResponse.success(requestID: "1", data: .object(["v": .int(1)]))
        let r2 = IPCResponse.success(requestID: "2", data: .object(["v": .int(2)]))
        let r3 = IPCResponse.success(requestID: "3", data: .object(["v": .int(3)]))
        cache.store(r1, for: "1")
        cache.store(r2, for: "2")
        XCTAssertEqual(cache.cachedResponse(for: "1"), r1)
        cache.store(r3, for: "3")
        XCTAssertNil(cache.cachedResponse(for: "1"))
        XCTAssertEqual(cache.cachedResponse(for: "2"), r2)
        XCTAssertEqual(cache.cachedResponse(for: "3"), r3)
    }

    @MainActor
    func testAppCommandRouterHandshakeAndProtocolMismatch() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStore(startsAutomatically: false)
        let defaults = UserDefaults(suiteName: "toki.test.\(UUID().uuidString)")!
        let checker = UpdateChecker(defaults: defaults)
        let router = AppCommandRouter(
            store: store,
            updateChecker: checker,
            remoteServer: RemoteControlServer(tailscaleStatusReader: { _ in
                RemoteControlServer.TailscaleStatusSnapshot(name: nil, diagnostic: nil, cliAvailable: false, serveState: .notServing, serveHost: nil)
            }),
            uiController: nil,
            operationsURL: dir.appendingPathComponent("ops.json")
        )

        let okResp = await router.handle(IPCRequest(method: "handshake"))
        XCTAssertTrue(okResp.ok)
        XCTAssertEqual(okResp.data?["protocol_version"], .int(IPCProtocol.currentMajorVersion))

        let badVersion = await router.handle(IPCRequest(protocolVersion: 99, method: "handshake"))
        XCTAssertFalse(badVersion.ok)
        XCTAssertEqual(badVersion.error?.code, "protocol_mismatch")
        XCTAssertEqual(badVersion.error?.exitCode, Int(CLIExitCode.unavailable.rawValue))

        let unknown = await router.handle(IPCRequest(method: "does.not.exist"))
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual(unknown.error?.code, "unsupported_method")
    }
}

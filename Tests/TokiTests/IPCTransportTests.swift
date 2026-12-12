import Darwin
import Foundation
import os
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

    func testGUIHandoffRetriesUntilSocketReadyAndFailsIfUnresponsive() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = RuntimePaths(
            directory: dir,
            socketURL: dir.appendingPathComponent("toki.sock"),
            lockURL: dir.appendingPathComponent("toki.lock"),
            operationsURL: dir.appendingPathComponent("ops.json")
        )

        guard case .acquired(let ownerLock) = try InstanceLock.tryAcquire(at: paths.lockURL) else {
            return XCTFail("Owner lock failed")
        }
        defer { ownerLock.release() }

        // With lock held and no socket bound, handoff must fail rather than silently exiting 0.
        let failed = GUIInstanceHandoff.acquireOrHandoff(paths: paths, background: false, timeout: 0.25, retryInterval: 0.05)
        guard case .failed = failed else {
            return XCTFail("Expected handoff failure when no socket responds")
        }

        // Start socket slightly delayed; handoff should retry and confirm ui.open delivery.
        let server = UnixSocketServer(socketURL: paths.socketURL) { data in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else { return Data() }
            let resp = IPCResponse.success(requestID: req.requestID, data: .object(["opened": .bool(true)]))
            return (try? JSONEncoder().encode(resp)) ?? Data()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            try? server.start()
        }
        defer { server.stop() }

        let succeeded = GUIInstanceHandoff.acquireOrHandoff(paths: paths, background: false, timeout: 2.0, retryInterval: 0.03)
        guard case .handedOff = succeeded else {
            return XCTFail("Expected confirmed handoff after socket became ready")
        }
    }

    func testTOKIStateMismatchAgainstRunningAppReturnsPreconditionError() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("toki.sock")
        let appStatePath = dir.appendingPathComponent("app-state.json").path
        let customStatePath = dir.appendingPathComponent("custom-state.json").path

        let server = UnixSocketServer(socketURL: sockURL) { data in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else { return Data() }
            let resp = IPCResponse.success(requestID: req.requestID, data: .object([
                "protocol_version": .int(1),
                "config_path": .string(ConfigLoader.path),
                "state_path": .string(appStatePath)
            ]))
            return (try? JSONEncoder().encode(resp)) ?? Data()
        }
        try server.start()
        defer { server.stop() }

        setenv("TOKI_RUNTIME_DIR", dir.path, 1)
        setenv("TOKI_STATE", customStatePath, 1)
        defer {
            unsetenv("TOKI_RUNTIME_DIR")
            unsetenv("TOKI_STATE")
        }

        let req = try CLICommandParser.parse(arguments: ["events", "clear", "--yes", "--json"]).get()
        let result = await CLIRunner.execute(req)
        guard case .failure(let failure) = result else {
            return XCTFail("Expected state_path_mismatch failure")
        }
        XCTAssertEqual(failure.code, "state_path_mismatch")
        XCTAssertEqual(failure.exitCode, .preconditionFailed)
    }

    @MainActor
    func testRemoteStartFailureWhenServerNeverBecomesReady() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStore(startsAutomatically: false)
        let defaults = UserDefaults(suiteName: "toki.test.remote.\(UUID().uuidString)")!
        let checker = UpdateChecker(defaults: defaults)
        let remote = RemoteControlServer(
            tailscaleStatusReader: { _ in
                RemoteControlServer.TailscaleStatusSnapshot(name: nil, diagnostic: nil, cliAvailable: false, serveState: .notServing, serveHost: nil)
            },
            companionProcessFactory: { _, _, _ in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/false")
                return proc
            }
        )
        let router = AppCommandRouter(
            store: store,
            updateChecker: checker,
            remoteServer: remote,
            uiController: nil,
            operationsURL: dir.appendingPathComponent("ops.json")
        )
        let resp = await router.handle(IPCRequest(method: "remote.start"))
        XCTAssertFalse(resp.ok)
    }

    func testGUIHandoffRejectsOpenedFalse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = RuntimePaths(
            directory: dir,
            socketURL: dir.appendingPathComponent("toki.sock"),
            lockURL: dir.appendingPathComponent("toki.lock"),
            operationsURL: dir.appendingPathComponent("ops.json")
        )
        guard case .acquired(let ownerLock) = try InstanceLock.tryAcquire(at: paths.lockURL) else {
            return XCTFail("Owner lock failed")
        }
        defer { ownerLock.release() }

        let server = UnixSocketServer(socketURL: paths.socketURL) { data in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else { return Data() }
            let resp = IPCResponse.success(requestID: req.requestID, data: .object(["opened": .bool(false)]))
            return (try? JSONEncoder().encode(resp)) ?? Data()
        }
        try server.start()
        defer { server.stop() }

        let res = GUIInstanceHandoff.acquireOrHandoff(paths: paths, background: false, timeout: 0.25, retryInterval: 0.05)
        guard case .failed = res else {
            return XCTFail("Expected handoff failure when ui.open reports opened=false")
        }
    }

    func testMissingStatePathInHandshakeFailsWhenTOKENBARStateSet() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("toki.sock")
        let customStatePath = dir.appendingPathComponent("legacy-state.json").path

        let server = UnixSocketServer(socketURL: sockURL) { data in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else { return Data() }
            let resp = IPCResponse.success(requestID: req.requestID, data: .object([
                "protocol_version": .int(1),
                "config_path": .string(ConfigLoader.path)
            ]))
            return (try? JSONEncoder().encode(resp)) ?? Data()
        }
        try server.start()
        defer { server.stop() }

        setenv("TOKI_RUNTIME_DIR", dir.path, 1)
        setenv("TOKENBAR_STATE", customStatePath, 1)
        defer {
            unsetenv("TOKI_RUNTIME_DIR")
            unsetenv("TOKENBAR_STATE")
        }

        let req = try CLICommandParser.parse(arguments: ["events", "clear", "--yes", "--json"]).get()
        let result = await CLIRunner.execute(req)
        guard case .failure(let failure) = result else {
            return XCTFail("Expected state_path_mismatch when handshake omits state_path")
        }
        XCTAssertEqual(failure.code, "state_path_mismatch")
        XCTAssertEqual(failure.exitCode, .preconditionFailed)
    }

    func testResetRulesSetDoesNotFabricateConfirmedWithoutYes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("toki.sock")

        let receivedConfirmed = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let server = UnixSocketServer(socketURL: sockURL) { data in
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else { return Data() }
            switch req.method {
            case "handshake":
                let resp = IPCResponse.success(requestID: req.requestID, data: .object([
                    "protocol_version": .int(1),
                    "config_path": .string(ConfigLoader.path),
                    "state_path": .string(StateLoader.path)
                ]))
                return (try? JSONEncoder().encode(resp)) ?? Data()
            case "resets.rules.get":
                // Preflight sees floor = 6h, so setting 12h looks like tightening.
                let resp = IPCResponse.success(requestID: req.requestID, data: .object([
                    "enabled": .bool(true),
                    "weekly_percent_left": .int(10),
                    "weekly_min_hours_remaining": .int(6),
                    "expiry_within_minutes": .null
                ]))
                return (try? JSONEncoder().encode(resp)) ?? Data()
            case "resets.rules.set":
                let confirmedVal = req.params["confirmed"]?.boolValue
                receivedConfirmed.withLock { $0 = confirmedVal }
                // Simulate preferences moving to 24h before dispatch: router rejects unconfirmed expansion.
                if confirmedVal != true {
                    let resp = IPCResponse.failure(
                        requestID: req.requestID,
                        code: "confirmation_required",
                        message: "Broadening requires --yes",
                        exitCode: Int(CLIExitCode.permissionOrConfirmation.rawValue)
                    )
                    return (try? JSONEncoder().encode(resp)) ?? Data()
                }
                let resp = IPCResponse.success(requestID: req.requestID, data: .object(["enabled": .bool(true)]))
                return (try? JSONEncoder().encode(resp)) ?? Data()
            default:
                return Data()
            }
        }
        try server.start()
        defer { server.stop() }

        setenv("TOKI_RUNTIME_DIR", dir.path, 1)
        defer { unsetenv("TOKI_RUNTIME_DIR") }

        let req = try CLICommandParser.parse(arguments: [
            "resets", "rules", "set", "--weekly-min-hours", "12", "--json"
        ]).get()
        let result = await CLIRunner.execute(req)
        XCTAssertEqual(receivedConfirmed.withLock { $0 }, false)
        guard case .failure(let failure) = result else {
            return XCTFail("Expected confirmation_required when router sees expansion and --yes was omitted")
        }
        XCTAssertEqual(failure.code, "confirmation_required")
    }

    @MainActor
    func testRemoteColdRestartSucceedsAndUnreadyLiveChildFails() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let readyServer = RemoteControlServer(
            tailscaleStatusReader: { _ in
                RemoteControlServer.TailscaleStatusSnapshot(name: nil, diagnostic: nil, cliAvailable: false, serveState: .notServing, serveHost: nil)
            },
            companionProcessFactory: { _, _, _ in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = [
                    "-c",
                    "echo 'listening=127.0.0.1:8765'; echo 'token=tok_test'; echo 'pairing_code=123456'; sleep 10"
                ]
                return proc
            }
        )
        defer { readyServer.stop() }
        let coldRestarted = await readyServer.restartAndWait(timeout: 3)
        XCTAssertTrue(coldRestarted)

        let stuckServer = RemoteControlServer(
            tailscaleStatusReader: { _ in
                RemoteControlServer.TailscaleStatusSnapshot(name: nil, diagnostic: nil, cliAvailable: false, serveState: .notServing, serveHost: nil)
            },
            companionProcessFactory: { _, _, _ in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
                proc.arguments = ["5"]
                return proc
            }
        )
        defer { stuckServer.stop() }
        let stuckReady = await stuckServer.startAndWait(timeout: 0.6)
        XCTAssertFalse(stuckReady)
    }
}

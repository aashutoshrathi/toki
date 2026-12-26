import Foundation
import IOKit.pwr_mgt

enum ResetWakeStatus: Equatable {
    case setupRequired
    case ready
    case scheduled(Date)
    case failed
}

@MainActor
final class ResetPowerController {
    private nonisolated static let helperPath = "/Library/PrivilegedHelperTools/local.toki.reset-wake-\(getuid())"
    private var assertion: IOPMAssertionID = 0
    private var assertionDeadline: Date?
    private var wakeTarget: Date?
    private var appliedWake: Date?
    private var didSyncWake = false
    private var stopping = false
    private var wakeTask: Task<Void, Never>?
    private var reportStatus: ((ResetWakeStatus) -> Void)?

    var needsWakeCleanup: Bool { wakeTask != nil || appliedWake != nil }

    func holdIdleSleep(until deadline: Date?) {
        guard !stopping, deadline != assertionDeadline else { return }
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        assertionDeadline = nil
        guard let deadline, deadline.timeIntervalSinceNow > 0 else { return }
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            "Toki expiring reset credit" as CFString,
            nil, nil, nil, max(1, deadline.timeIntervalSinceNow),
            kIOPMAssertionTimeoutActionRelease as CFString, &assertion
        )
        if result == kIOReturnSuccess { assertionDeadline = deadline }
    }

    func updateWake(to date: Date?, report: @escaping (ResetWakeStatus) -> Void) {
        guard !stopping else { return }
        wakeTarget = date
        reportStatus = report
        guard wakeTask == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else {
            didSyncWake = false
            report(.setupRequired)
            return
        }
        if didSyncWake, date == appliedWake {
            report(date.map(ResetWakeStatus.scheduled) ?? .ready)
            return
        }
        wakeTask = Task {
            await syncWake()
            wakeTask = nil
        }
    }

    private func syncWake() async {
        while true {
            let date = wakeTarget
            let success = await Self.applyWake(date)
            didSyncWake = success
            if success { appliedWake = date }
            guard date == wakeTarget else { continue }
            reportStatus?(success ? (date.map(ResetWakeStatus.scheduled) ?? .ready) : .failed)
            return
        }
    }

    func stop() async {
        holdIdleSleep(until: nil)
        stopping = true
        wakeTarget = nil
        if let wakeTask {
            await wakeTask.value
        } else if appliedWake != nil {
            await syncWake()
        }
    }

    private nonisolated static func applyWake(_ date: Date?) async -> Bool {
        let target = date.map { String(Int64($0.timeIntervalSince1970.rounded(.up))) } ?? "cancel"
        return (try? await CLIJSONProcess.run { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-n", "-k", "--", helperPath, target]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }) ?? false
    }
}

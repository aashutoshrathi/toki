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
    private nonisolated static let wakeOwner = "local.toki.reset-wake-\(getuid())"
    private nonisolated static let helperPath = "/Library/PrivilegedHelperTools/\(wakeOwner)"
    private var assertion: IOPMAssertionID = 0
    private var assertionDeadline: Date?
    private var wakeTarget: Date?
    private var appliedWake: Date?
    private var didSyncWake = false
    private var attemptedDisabledCleanup = false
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

    func updateWake(to date: Date?, schedulingEnabled: Bool, report: @escaping (ResetWakeStatus) -> Void) {
        guard !stopping else { return }
        guard schedulingEnabled || !attemptedDisabledCleanup else { return }
        attemptedDisabledCleanup = !schedulingEnabled
        wakeTarget = date
        reportStatus = report
        guard wakeTask == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else {
            didSyncWake = false
            report(.setupRequired)
            return
        }
        if didSyncWake, date == nil, appliedWake == nil {
            report(.ready)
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
            // Leave an imminent event in place. The local timer will replan once it is due.
            if let date, !Self.canScheduleWake(at: date, now: Date()) { return }
            let success = await Self.applyWake(date, verifyExisting: didSyncWake && date == appliedWake)
            didSyncWake = success
            if success { appliedWake = date }
            guard date == wakeTarget else { continue }
            reportStatus?(success ? (date.map(ResetWakeStatus.scheduled) ?? .ready) : .failed)
            return
        }
    }

    nonisolated static func canScheduleWake(at date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now) > 5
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

    private nonisolated static func applyWake(_ date: Date?, verifyExisting: Bool) async -> Bool {
        return (try? await CLIJSONProcess.run { _ in
            let seconds = date.flatMap { Int64(exactly: $0.timeIntervalSince1970.rounded(.up)) }
            if date != nil, seconds == nil { return false }
            if verifyExisting, let seconds {
                // The OS queue can change independently of Toki, including during a helper reinstall.
                let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] ?? []
                let expectedDate = Date(timeIntervalSince1970: TimeInterval(seconds))
                if events.contains(where: { event in
                    (event[kIOPMPowerEventAppNameKey] as? String) == wakeOwner
                        && (event[kIOPMPowerEventTypeKey] as? String) == kIOPMAutoWake
                        && (event[kIOPMPowerEventTimeKey] as? Date) == expectedDate
                }) {
                    return true
                }
            }
            let arguments = ["-n", "-k", "--", helperPath, seconds.map { String($0) } ?? "cancel"]
            return Shell.output("/usr/bin/sudo", arguments, timeout: 10) != nil
        }) ?? false
    }
}

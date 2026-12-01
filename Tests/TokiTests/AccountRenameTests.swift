import XCTest
@testable import Toki

@MainActor
final class AccountRenameTests: XCTestCase {
    nonisolated(unsafe) private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("toki-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        setenv("TOKI_CONFIG", directory.appendingPathComponent("config.json").path, 1)
        setenv("TOKI_STATE", directory.appendingPathComponent("state.json").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("TOKI_CONFIG")
        unsetenv("TOKI_STATE")
        try? FileManager.default.removeItem(at: directory)
    }

    private func snapshot(
        id: String,
        name: String,
        provider: Provider,
        email: String? = nil,
        organization: String? = nil,
        organizationUUID: String? = nil
    ) -> AccountSnapshot {
        var info: [MetricLine] = []
        if let email { info.append(MetricLine(label: "Email", value: email)) }
        if let organization { info.append(MetricLine(label: "Org", value: organization)) }
        return AccountSnapshot(
            id: id,
            name: name,
            provider: provider,
            primary: "",
            subtitle: email ?? "",
            remainingRatio: nil,
            metrics: [],
            accountInfo: info,
            organizationUUID: organizationUUID
        )
    }

    private func store(
        accounts: [AccountConfig],
        labels: [AccountLabelConfig]? = nil,
        snapshots: [AccountSnapshot]
    ) throws -> UsageStore {
        let config = AppConfig(
            refreshMinutes: nil,
            accountLabels: labels,
            accounts: accounts,
            aiInstructions: nil
        )
        try ConfigLoader.save(config)
        let store = UsageStore()
        store.config = config
        store.snapshots = snapshots
        return store
    }

    func testRenamingAnAutoDetectedProviderDoesNotPersistIt() throws {
        let sarvam = snapshot(id: "sarvam-code-auto", name: "Sarvam Code", provider: .sarvamCode)
        let store = try store(
            accounts: [AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)],
            snapshots: [sarvam]
        )

        store.renameAccount(snapshot: sarvam, alias: "Sarvam")

        let saved = try ConfigLoader.load()
        XCTAssertNil(saved.accounts.first { $0.provider == .sarvamCode })
        XCTAssertEqual(store.snapshots.first?.name, "Sarvam Code")
        XCTAssertNil(store.configError)
    }

    func testRenamingAConfiguredAccountTwiceUpdatesInPlace() throws {
        let sarvam = snapshot(id: "sarvam-code-auto", name: "Sarvam Code", provider: .sarvamCode)
        let store = try store(
            accounts: [AccountConfig(id: "sarvam-code-auto", name: "Sarvam Code", provider: .sarvamCode)],
            snapshots: [sarvam]
        )

        store.renameAccount(snapshot: sarvam, alias: "Sarvam")
        store.renameAccount(snapshot: store.snapshots[0], alias: "Sarvam AI")

        let saved = try ConfigLoader.load()
        XCTAssertEqual(saved.accounts.filter { $0.provider == .sarvamCode }.count, 1)
        XCTAssertEqual(saved.accounts.first { $0.provider == .sarvamCode }?.name, "Sarvam AI")
    }

    func testRenamingSameEmailDifferentOrgsUpdatesTheRightLabel() throws {
        let labels = [
            AccountLabelConfig(
                email: "a@b.com", organizationUuid: "org-1", organizationName: "One",
                nickname: "Personal", emoji: nil, color: nil
            ),
            AccountLabelConfig(
                email: "a@b.com", organizationUuid: "org-2", organizationName: "Two",
                nickname: "Work", emoji: nil, color: nil
            ),
        ]
        let claude = snapshot(
            id: "claude-2-a@b.com",
            name: "Claude - a@b.com",
            provider: .claudeCode,
            email: "a@b.com",
            organization: "Two",
            organizationUUID: "org-2"
        )
        let store = try store(
            accounts: [AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)],
            labels: labels,
            snapshots: [claude]
        )

        store.renameAccount(snapshot: claude, alias: "Day job")

        let saved = try ConfigLoader.load()
        let byOrg = Dictionary(uniqueKeysWithValues: (saved.accountLabels ?? []).map { ($0.organizationUuid ?? "", $0) })
        XCTAssertEqual(byOrg["org-1"]?.nickname, "Personal")
        XCTAssertEqual(byOrg["org-2"]?.nickname, "Day job")
    }

    func testRenamingSameEmailWithoutOrgDoesNotClobberAnotherWorkspace() throws {
        let labels = [
            AccountLabelConfig(
                email: "a@b.com", organizationUuid: nil, organizationName: nil,
                nickname: "One", emoji: nil, color: nil
            ),
            AccountLabelConfig(
                email: "a@b.com", organizationUuid: nil, organizationName: nil,
                nickname: "Two", emoji: nil, color: nil
            ),
        ]
        let claude = snapshot(
            id: "claude-1-a@b.com",
            name: "Claude - a@b.com",
            provider: .claudeCode,
            email: "a@b.com"
        )
        let store = try store(
            accounts: [AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)],
            labels: labels,
            snapshots: [claude]
        )

        store.renameAccount(snapshot: claude, alias: "Renamed")

        let saved = try ConfigLoader.load()
        XCTAssertEqual(saved.accountLabels?.map(\.nickname), ["One", "Two"])
    }

    func testRenamingAClaudeAccountAppendsAnOrgScopedLabel() throws {
        let claude = snapshot(
            id: "claude-1-a@b.com",
            name: "Claude - a@b.com",
            provider: .claudeCode,
            email: "a@b.com",
            organization: "Workspace",
            organizationUUID: "org-9"
        )
        let store = try store(
            accounts: [AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)],
            snapshots: [claude]
        )

        store.renameAccount(snapshot: claude, alias: "Personal")

        let saved = try ConfigLoader.load()
        let label = saved.accountLabels?.first
        XCTAssertEqual(label?.email, "a@b.com")
        XCTAssertEqual(label?.organizationUuid, "org-9")
        XCTAssertEqual(label?.organizationName, "Workspace")
        XCTAssertEqual(label?.nickname, "Personal")
    }

    func testAClaudeSnapshotWithoutAnEmailDoesNotAppendAStrayAccount() throws {
        let claude = snapshot(id: "claude-1-unknown", name: "Claude", provider: .claudeCode)
        let store = try store(
            accounts: [AccountConfig(id: "claude-code", name: "Claude Code", provider: .claudeCode)],
            snapshots: [claude]
        )

        store.renameAccount(snapshot: claude, alias: "Personal")

        let saved = try ConfigLoader.load()
        XCTAssertEqual(saved.accounts.count, 1)
        XCTAssertEqual(saved.accounts[0].id, "claude-code")
    }
}

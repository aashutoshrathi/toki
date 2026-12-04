import Foundation

enum ClaudeCodeAccountDiscovery {
    private static let backupDir = "~/.claude-swap-backup"

    static func discover(
        config: AccountConfig,
        labels: [AccountLabelConfig],
        allowsKeychain: Bool = true,
        allowsKeyCommands: Bool = true
    ) -> [ClaudeCodeAccountRecord] {
        discover(
            customCredentialFilePath: ClaudeCodeCredentialReader.customCredentialFilePath,
            swapRecords: {
                readSequence().map {
                    records(
                        from: $0,
                        labels: labels,
                        allowsKeychain: allowsKeychain,
                        allowsKeyCommands: allowsKeyCommands
                    )
                }
            },
            fallbackRecord: { fallbackRecord(config: config, labels: labels, allowsKeychain: allowsKeychain, allowsKeyCommands: allowsKeyCommands) }
        )
    }

    static func discover(
        customCredentialFilePath: String?,
        swapRecords: () -> [ClaudeCodeAccountRecord]?,
        fallbackRecord: () -> ClaudeCodeAccountRecord
    ) -> [ClaudeCodeAccountRecord] {
        // The default swap registry cannot identify credentials in a separate config directory.
        if customCredentialFilePath == nil, let records = swapRecords() {
            return records
        }
        return [fallbackRecord()]
    }

    static func fallbackRecord(
        config: AccountConfig,
        labels: [AccountLabelConfig],
        allowsKeychain: Bool = true,
        allowsKeyCommands: Bool = true
    ) -> ClaudeCodeAccountRecord {
        do {
            let bundle = try ClaudeCodeCredentialReader.readCredentials(
                account: config,
                allowsKeychain: allowsKeychain,
                allowsKeyCommands: allowsKeyCommands
            )
            let email = ClaudeCodeCredentialReader.emailIdentifier(from: bundle.credentials)
            let orgName = ClaudeCodeCredentialReader.organizationName(from: bundle.credentials)
            let orgUUID = ClaudeCodeCredentialReader.organizationUUID(from: bundle.credentials)
            return ClaudeCodeAccountRecord(
                id: config.id,
                name: config.name,
                email: email,
                organizationName: orgName,
                organizationUUID: orgUUID,
                accountNumber: nil,
                isActive: true,
                source: bundle.source,
                credentials: bundle.credentials,
                loadError: nil,
                label: resolveLabel(email: email, organizationName: orgName, organizationUUID: orgUUID, labels: labels)
            )
        } catch {
            DiagnosticLogger.shared.record(.error, component: "claude_discovery", code: "fallback_credentials_failed", detail: diagnosticErrorDetail(error))
            return ClaudeCodeAccountRecord(
                id: config.id,
                name: config.name,
                email: nil,
                organizationName: nil,
                organizationUUID: nil,
                accountNumber: nil,
                isActive: true,
                source: "Claude Code sign-in",
                credentials: nil,
                loadError: error.localizedDescription,
                label: nil
            )
        }
    }

    private static func records(
        from sequence: ClaudeSwapSequence,
        labels: [AccountLabelConfig],
        allowsKeychain: Bool,
        allowsKeyCommands: Bool
    ) -> [ClaudeCodeAccountRecord] {
        let orderedNumbers = sequence.sequence ?? sequence.accounts.keys.compactMap(Int.init).sorted()
        return orderedNumbers.compactMap { number in
            guard let metadata = sequence.accounts["\(number)"] else { return nil }
            let active = sequence.activeAccountNumber == number
            let credentialResult = credentials(
                for: number,
                metadata: metadata,
                active: active,
                allowsKeychain: allowsKeychain,
                allowsKeyCommands: allowsKeyCommands
            )
            return ClaudeCodeAccountRecord(
                id: "claude-\(number)-\(metadata.email)",
                name: metadata.email,
                email: metadata.email,
                organizationName: metadata.organizationName,
                organizationUUID: metadata.organizationUuid,
                accountNumber: number,
                isActive: active,
                source: credentialResult.source,
                credentials: credentialResult.credentials,
                loadError: credentialResult.error,
                label: resolveLabel(
                    email: metadata.email,
                    organizationName: metadata.organizationName,
                    organizationUUID: metadata.organizationUuid,
                    labels: labels
                ),
                isSwapRecord: true
            )
        }
    }

    static func resolveLabel(
        email: String?,
        organizationName: String?,
        organizationUUID: String?,
        labels: [AccountLabelConfig]
    ) -> AccountPresentation? {
        guard let email,
              let index = claudeLabelPresentationIndex(
                  email: email,
                  organizationName: organizationName,
                  organizationUUID: organizationUUID,
                  labels: labels
              ) else {
            return nil
        }
        let match = labels[index]
        return AccountPresentation(nickname: match.nickname, emoji: match.emoji, color: match.color)
    }

    private static func credentials(
        for number: Int,
        metadata: ClaudeSwapAccount,
        active: Bool,
        allowsKeychain: Bool,
        allowsKeyCommands: Bool
    ) -> (credentials: String?, source: String, error: String?) {
        if active {
            do {
                let activeBundle = try ClaudeCodeCredentialReader.readSignedInCredentials(
                    allowsKeychain: allowsKeychain,
                    includeShellEnvironment: allowsKeyCommands
                )
                return (activeBundle.credentials, "\(activeBundle.source) active", nil)
            } catch {
                DiagnosticLogger.shared.record(.error, component: "claude_discovery", code: "active_credentials_failed", detail: diagnosticErrorDetail(error))
                return (nil, "Claude Code sign-in", error.localizedDescription)
            }
        }

        guard allowsKeychain else {
            return (nil, "claude-swap \(number)", "Keychain reads are not approved yet")
        }
        let keychainAccount = "account-\(number)-\(metadata.email)"
        do {
            let credentials = try ClaudeCodeCredentialReader.readKeychain(service: "claude-swap", account: keychainAccount)
            return (credentials, "claude-swap \(number)", nil)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "claude_discovery", code: "stored_credentials_failed", detail: diagnosticErrorDetail(error))
            return (nil, "claude-swap \(number)", error.localizedDescription)
        }
    }

    private static func readSequence() -> ClaudeSwapSequence? {
        let path = expandedPath("\(backupDir)/sequence.json")
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }
        return try? JSONDecoder.toki.decode(ClaudeSwapSequence.self, from: data)
    }
}

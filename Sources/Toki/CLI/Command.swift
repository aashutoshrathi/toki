import Foundation

enum CLIExitCode: Int32, Sendable {
    case ok = 0
    case invalidArguments = 2
    case notFound = 3
    case unavailable = 4
    case permissionOrConfirmation = 5
    case preconditionFailed = 6
    case operationFailed = 7
    case timeoutOrUnknown = 8
    case interrupted = 130
}

enum CLICommandRoute: String, Sendable {
    case appOrStandalone
    case appOnly
    case uiAction
    case localOnly
}

struct CLIGlobalOptions: Equatable, Sendable {
    var json = false
    var quiet = false
    var noColor = false
    var appOnly = false
    var standalone = false
    var timeout: TimeInterval = 30
    var showHelp = false
    var showVersion = false
}

struct ParsedCLIRequest: Equatable, Sendable {
    let commandPath: [String]
    let positionals: [String]
    let flags: [String: [String]]
    let boolFlags: Set<String>
    let globals: CLIGlobalOptions

    var commandName: String {
        commandPath.joined(separator: " ")
    }

    func flagValue(_ name: String) -> String? {
        flags[name]?.last
    }

    func hasFlag(_ name: String) -> Bool {
        boolFlags.contains(name) || flags[name] != nil
    }
}

struct CLICommandSpec: Sendable {
    let path: [String]
    let summary: String
    let usage: String
    let route: CLICommandRoute
    let isMutation: Bool
    let valueFlags: Set<String>
    let boolFlags: Set<String>
    let minPositionals: Int
    let maxPositionals: Int?
}

struct CLIParseError: Error, Equatable, Sendable {
    let code: String
    let message: String
    let exitCode: CLIExitCode
    let helpPath: [String]
}

enum CLIProviderSlug {
    static func slug(for provider: Provider) -> String {
        switch provider {
        case .openai: return "openai"
        case .codex: return "codex"
        case .anthropic: return "anthropic"
        case .chatgpt: return "chatgpt"
        case .claude: return "claude"
        case .claudeCode: return "claude-code"
        case .copilot: return "copilot"
        case .openCode: return "opencode"
        case .grok: return "grok"
        case .pi: return "pi"
        case .antigravity: return "antigravity"
        case .fx: return "fx"
        case .sarvamCode: return "sarvam-code"
        case .zed: return "zed"
        case .manual: return "manual"
        }
    }

    static func parse(_ raw: String) -> Provider? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "openai": return .openai
        case "codex": return .codex
        case "anthropic": return .anthropic
        case "chatgpt": return .chatgpt
        case "claude": return .claude
        case "claude-code", "claudecode", "claude_code": return .claudeCode
        case "copilot": return .copilot
        case "opencode", "open-code", "open_code": return .openCode
        case "grok", "grok-build", "grokbuild": return .grok
        case "pi": return .pi
        case "antigravity", "agy": return .antigravity
        case "fx": return .fx
        case "sarvam-code", "sarvamcode", "sarvam_code", "sarvam": return .sarvamCode
        case "zed": return .zed
        case "manual": return .manual
        default: return nil
        }
    }

    static let allProviders: [Provider] = [
        .claudeCode, .codex, .grok, .antigravity, .openCode, .pi, .sarvamCode,
        .fx, .zed, .copilot, .openai, .anthropic, .chatgpt, .claude, .manual
    ]
}

enum CLICommandRegistry {
    static let commands: [CLICommandSpec] = [
        CLICommandSpec(
            path: ["status"],
            summary: "Compact overview of Toki, Remote Control, quota, and waiting agents",
            usage: "toki [status]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["providers", "list"],
            summary: "List supported providers and capabilities",
            usage: "toki providers list",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["accounts", "list"],
            summary: "List configured and detected accounts with stable IDs",
            usage: "toki accounts list [--provider P]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["provider"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["accounts", "rename"],
            summary: "Rename an account label",
            usage: "toki accounts rename <id> --label <label>",
            route: .appOnly,
            isMutation: true,
            valueFlags: ["label"],
            boolFlags: ["dry-run"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["accounts", "adjust"],
            summary: "Adjust usage on a manually tracked consumer account",
            usage: "toki accounts adjust <id> --by <number>",
            route: .appOnly,
            isMutation: true,
            valueFlags: ["by"],
            boolFlags: ["dry-run"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["accounts", "reset-tracking"],
            summary: "Reset tracked usage counter on a consumer account",
            usage: "toki accounts reset-tracking <id> [--yes] [--dry-run]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["yes", "dry-run"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["accounts", "switch"],
            summary: "Switch active Claude account using configured swap command",
            usage: "toki accounts switch <id> [--yes] [--dry-run]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["yes", "dry-run"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["usage"],
            summary: "Show current quota windows, reset times, and pace deviation",
            usage: "toki usage [--provider P] [--account ID] [--window ID] [--refresh|--cached] [--allow-keychain] [--allow-key-commands]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["provider", "account", "window"],
            boolFlags: ["refresh", "cached", "allow-keychain", "allow-key-commands"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["usage", "daily"],
            summary: "Show daily token and cost aggregates from local session stores",
            usage: "toki usage daily [--days N] [--provider P]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["days", "provider"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["usage", "history"],
            summary: "Query historical quota samples within retention",
            usage: "toki usage history [--since DATE] [--until DATE] [--account ID] [--provider P] [--limit N] [--cursor TOKEN]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["since", "until", "account", "provider", "limit", "cursor"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["usage", "spend"],
            summary: "Show spend breakdown by currency and period",
            usage: "toki usage spend [--period today|week|month|all-time] [--provider P]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["period", "provider"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["resets", "list"],
            summary: "List banked reset credits, expiry, eligibility, and cleared windows",
            usage: "toki resets list [--account ID] [--provider P] [--refresh|--cached] [--allow-keychain] [--allow-key-commands]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["account", "provider"],
            boolFlags: ["refresh", "cached", "allow-keychain", "allow-key-commands"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["resets", "redeem"],
            summary: "Redeem a banked reset credit for an account",
            usage: "toki resets redeem --account ID (--grant ID | --next) [--dry-run] [--yes] [--launch]",
            route: .appOnly,
            isMutation: true,
            valueFlags: ["account", "grant"],
            boolFlags: ["next", "dry-run", "yes", "launch"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["resets", "rules", "get"],
            summary: "Show auto-reset rules",
            usage: "toki resets rules get",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["resets", "rules", "set"],
            summary: "Configure auto-reset rules",
            usage: "toki resets rules set [--enabled on|off] [--weekly-left PCT|off] [--weekly-min-hours N] [--expiry-within-minutes N|off] [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: ["enabled", "weekly-left", "weekly-min-hours", "expiry-within-minutes"],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["agents", "list"],
            summary: "List running AI coding agents",
            usage: "toki agents list [--provider P] [--refresh]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["provider"],
            boolFlags: ["refresh"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["agents", "attention"],
            summary: "List agents currently waiting for user input or permission",
            usage: "toki agents attention [--provider P] [--refresh]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["provider"],
            boolFlags: ["refresh"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["agents", "open"],
            summary: "Focus the terminal or editor hosting an active agent",
            usage: "toki agents open <id> [--launch]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["launch"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["agents", "terminate"],
            summary: "Send SIGTERM to a running agent process",
            usage: "toki agents terminate <id> [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["remote", "status"],
            summary: "Show Remote Control server status and route readiness",
            usage: "toki remote status",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "start"],
            summary: "Start the Remote Control companion server",
            usage: "toki remote start [--launch]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["launch"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "stop"],
            summary: "Stop the Remote Control companion server",
            usage: "toki remote stop [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "restart"],
            summary: "Restart the Remote Control companion server",
            usage: "toki remote restart [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "config", "get"],
            summary: "Show effective Remote Control settings",
            usage: "toki remote config get",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "config", "set"],
            summary: "Update Remote Control host, companion, port, or session lifetime settings",
            usage: "toki remote config set [--host localhost|local-network|tailscale|tunnel|custom] [--custom-host HOST] [--companion same-host|localhost|local-network|hosted] [--session-lifetime 1h|12h|1d|2d] [--tailscale-port N] [--tailscale-host HOST] [--restart] [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: ["host", "custom-host", "companion", "session-lifetime", "tailscale-port", "tailscale-host"],
            boolFlags: ["restart", "dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "tailscale", "status"],
            summary: "Show Tailscale and tailscale serve readiness",
            usage: "toki remote tailscale status",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "tailscale", "enable-serve"],
            summary: "Enable tailscale serve HTTPS forwarding for Remote Control",
            usage: "toki remote tailscale enable-serve [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "url"],
            summary: "Show Remote Control connect URL (redacted unless --show-secret)",
            usage: "toki remote url [--show-secret]",
            route: .appOnly,
            isMutation: false,
            valueFlags: [],
            boolFlags: ["show-secret"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "pairing-code"],
            summary: "Show current rotating pairing code (requires --show-secret)",
            usage: "toki remote pairing-code --show-secret",
            route: .appOnly,
            isMutation: false,
            valueFlags: [],
            boolFlags: ["show-secret"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "devices", "list"],
            summary: "List paired Remote Control devices",
            usage: "toki remote devices list [--show-sensitive]",
            route: .appOnly,
            isMutation: false,
            valueFlags: [],
            boolFlags: ["show-sensitive"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["remote", "devices", "revoke"],
            summary: "Revoke a paired Remote Control device",
            usage: "toki remote devices revoke <id> [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["open"],
            summary: "Open or focus the Toki menu-bar popover or setup window",
            usage: "toki open [accounts|agents|analytics|events|settings|setup|changelog] [--section remote|resets|updates]",
            route: .uiAction,
            isMutation: true,
            valueFlags: ["section"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["toggle"],
            summary: "Toggle the Toki menu-bar popover",
            usage: "toki toggle",
            route: .uiAction,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["close"],
            summary: "Close the Toki menu-bar popover if open",
            usage: "toki close",
            route: .uiAction,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["highlight"],
            summary: "Briefly highlight Toki in the menu bar",
            usage: "toki highlight",
            route: .uiAction,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["quit"],
            summary: "Quit the running Toki menu-bar app",
            usage: "toki quit [--yes]",
            route: .uiAction,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["sessions", "status"],
            summary: "Show active Toki quota-tracking session and burn summary",
            usage: "toki sessions status",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["sessions", "start"],
            summary: "Start a Toki quota-tracking session",
            usage: "toki sessions start [--launch]",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["launch"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["sessions", "stop"],
            summary: "Stop the active Toki quota-tracking session",
            usage: "toki sessions stop",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["events", "list"],
            summary: "List recorded Toki events",
            usage: "toki events list [--kind KIND] [--since DATE] [--limit N] [--cursor TOKEN]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["kind", "since", "limit", "cursor"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["events", "clear"],
            summary: "Clear recorded Toki events",
            usage: "toki events clear [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["service", "status"],
            summary: "Check provider service health status pages",
            usage: "toki service status [--provider P] [--refresh]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["provider"],
            boolFlags: ["refresh"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "path"],
            summary: "Print the active Toki config.json path",
            usage: "toki config path",
            route: .localOnly,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "show"],
            summary: "Print config.json with secrets redacted and revision hash",
            usage: "toki config show",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "get"],
            summary: "Read a value from config.json by RFC 6901 JSON Pointer",
            usage: "toki config get <pointer>",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["config", "validate"],
            summary: "Validate config.json or a candidate file/stdin document",
            usage: "toki config validate [--file PATH | --stdin]",
            route: .localOnly,
            isMutation: false,
            valueFlags: ["file"],
            boolFlags: ["stdin"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "set"],
            summary: "Set a config.json value by RFC 6901 JSON Pointer",
            usage: "toki config set <pointer> (--value-json JSON | --value-file PATH | --value-stdin) [--if-revision REV] [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: ["value-json", "value-file", "if-revision"],
            boolFlags: ["value-stdin", "dry-run", "yes"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["config", "unset"],
            summary: "Remove a config.json property by RFC 6901 JSON Pointer",
            usage: "toki config unset <pointer> [--if-revision REV] [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: ["if-revision"],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["config", "apply"],
            summary: "Replace config.json from a validated file or stdin",
            usage: "toki config apply (--file PATH | --stdin) [--if-revision REV] [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: ["file", "if-revision"],
            boolFlags: ["stdin", "dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "edit"],
            summary: "Edit config.json in $EDITOR and validate before saving",
            usage: "toki config edit",
            route: .localOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["config", "reload"],
            summary: "Ask the running Toki app to reload config.json",
            usage: "toki config reload",
            route: .appOnly,
            isMutation: true,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["prefs", "list"],
            summary: "List Toki application preferences",
            usage: "toki prefs list",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["prefs", "get"],
            summary: "Read a Toki preference key",
            usage: "toki prefs get <key>",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["prefs", "set"],
            summary: "Update a Toki preference key",
            usage: "toki prefs set <key> <value> [--dry-run]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run"],
            minPositionals: 2,
            maxPositionals: 2
        ),
        CLICommandSpec(
            path: ["update", "status"],
            summary: "Show installed version, channel, auto-update setting, and available update",
            usage: "toki update status",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["update", "check"],
            summary: "Observational check for newer Toki releases (never auto-installs)",
            usage: "toki update check [--channel stable|beta]",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: ["channel"],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["update", "channel", "get"],
            summary: "Show current update channel",
            usage: "toki update channel get",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["update", "channel", "set"],
            summary: "Switch update channel between stable and beta",
            usage: "toki update channel set <stable|beta> [--dry-run] [--yes] [--launch]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes", "launch"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["update", "automatic", "get"],
            summary: "Show whether automatic update installation is enabled",
            usage: "toki update automatic get",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["update", "automatic", "set"],
            summary: "Enable or disable automatic update installation",
            usage: "toki update automatic set <on|off> [--dry-run] [--yes]",
            route: .appOrStandalone,
            isMutation: true,
            valueFlags: [],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["update", "install"],
            summary: "Install an available Toki update",
            usage: "toki update install [--version VERSION] [--launch] [--dry-run] [--yes]",
            route: .appOnly,
            isMutation: true,
            valueFlags: ["version"],
            boolFlags: ["launch", "dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["update", "operation"],
            summary: "Inspect status of an async update or cask-switch operation",
            usage: "toki update operation <id>",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 1,
            maxPositionals: 1
        ),
        CLICommandSpec(
            path: ["cli", "install"],
            summary: "Install or repair the toki CLI symlink",
            usage: "toki cli install [--bin-dir DIR] [--dry-run]",
            route: .localOnly,
            isMutation: true,
            valueFlags: ["bin-dir"],
            boolFlags: ["dry-run"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["cli", "uninstall"],
            summary: "Remove a Toki-managed CLI symlink",
            usage: "toki cli uninstall [--bin-dir DIR] [--dry-run] [--yes]",
            route: .localOnly,
            isMutation: true,
            valueFlags: ["bin-dir"],
            boolFlags: ["dry-run", "yes"],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["cli", "doctor"],
            summary: "Diagnose CLI symlink, PATH shadowing, and Homebrew ownership",
            usage: "toki cli doctor",
            route: .localOnly,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["doctor"],
            summary: "Check Toki app IPC, CLI link, config validity, and macOS permissions",
            usage: "toki doctor",
            route: .appOrStandalone,
            isMutation: false,
            valueFlags: [],
            boolFlags: [],
            minPositionals: 0,
            maxPositionals: 0
        ),
        CLICommandSpec(
            path: ["logs"],
            summary: "Show recent diagnostic log lines or the log path",
            usage: "toki logs [--tail N] [--path]",
            route: .localOnly,
            isMutation: false,
            valueFlags: ["tail"],
            boolFlags: ["path"],
            minPositionals: 0,
            maxPositionals: 0
        )
    ]

    static func spec(for path: [String]) -> CLICommandSpec? {
        commands.first { $0.path == path }
    }

    static func matchingPrefix(_ prefix: [String]) -> [CLICommandSpec] {
        commands.filter { $0.path.count >= prefix.count && Array($0.path.prefix(prefix.count)) == prefix }
    }
}

enum CLICommandParser {
    static func parse(arguments: [String]) -> Result<ParsedCLIRequest, CLIParseError> {
        var globals = CLIGlobalOptions()
        var remaining: [String] = []
        var afterDoubleDash: [String] = []
        var sawDoubleDash = false

        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if sawDoubleDash {
                afterDoubleDash.append(token)
                index += 1
                continue
            }
            if token == "--" {
                sawDoubleDash = true
                index += 1
                continue
            }
            switch token {
            case "--json":
                globals.json = true
                index += 1
            case "--quiet", "-q":
                globals.quiet = true
                index += 1
            case "--no-color":
                globals.noColor = true
                index += 1
            case "--app-only":
                globals.appOnly = true
                index += 1
            case "--standalone":
                globals.standalone = true
                index += 1
            case "--help", "-h":
                globals.showHelp = true
                index += 1
            case "--version", "-V":
                globals.showVersion = true
                index += 1
            case "--timeout":
                guard index + 1 < arguments.count, let value = Double(arguments[index + 1]), value > 0 else {
                    return .failure(CLIParseError(
                        code: "invalid_arguments",
                        message: "--timeout requires a positive number of seconds.",
                        exitCode: .invalidArguments,
                        helpPath: []
                    ))
                }
                globals.timeout = value
                index += 2
            default:
                if token.hasPrefix("--timeout=") {
                    let raw = String(token.dropFirst("--timeout=".count))
                    guard let value = Double(raw), value > 0 else {
                        return .failure(CLIParseError(
                            code: "invalid_arguments",
                            message: "--timeout requires a positive number of seconds.",
                            exitCode: .invalidArguments,
                            helpPath: []
                        ))
                    }
                    globals.timeout = value
                    index += 1
                } else {
                    remaining.append(token)
                    index += 1
                }
            }
        }

        if globals.appOnly && globals.standalone {
            return .failure(CLIParseError(
                code: "invalid_arguments",
                message: "--app-only and --standalone cannot be used together.",
                exitCode: .invalidArguments,
                helpPath: []
            ))
        }

        if globals.showVersion {
            return .success(ParsedCLIRequest(
                commandPath: ["version"],
                positionals: [],
                flags: [:],
                boolFlags: [],
                globals: globals
            ))
        }

        if remaining.first == "help" {
            globals.showHelp = true
            remaining.removeFirst()
        }

        if globals.showHelp {
            let prefix = remaining.prefix { !$0.hasPrefix("-") }
            return .success(ParsedCLIRequest(
                commandPath: Array(prefix),
                positionals: [],
                flags: [:],
                boolFlags: [],
                globals: globals
            ))
        }

        if remaining.isEmpty && afterDoubleDash.isEmpty {
            return .success(ParsedCLIRequest(
                commandPath: ["status"],
                positionals: [],
                flags: [:],
                boolFlags: [],
                globals: globals
            ))
        }

        var matchedSpec: CLICommandSpec?
        var consumedPrefixCount = 0
        for length in stride(from: min(3, remaining.count), through: 1, by: -1) {
            let candidate = Array(remaining.prefix(length))
            if candidate.contains(where: { $0.hasPrefix("-") }) { continue }
            if let spec = CLICommandRegistry.spec(for: candidate) {
                matchedSpec = spec
                consumedPrefixCount = length
                break
            }
        }

        guard let spec = matchedSpec else {
            let prefix = Array(remaining.prefix { !$0.hasPrefix("-") })
            let subcommands = CLICommandRegistry.matchingPrefix(prefix)
            if !prefix.isEmpty && !subcommands.isEmpty {
                return .failure(CLIParseError(
                    code: "invalid_arguments",
                    message: "Missing subcommand for `toki \(prefix.joined(separator: " "))`. Run `toki \(prefix.joined(separator: " ")) --help`.",
                    exitCode: .invalidArguments,
                    helpPath: prefix
                ))
            }
            let unknown = remaining.first ?? ""
            return .failure(CLIParseError(
                code: "invalid_arguments",
                message: "Unknown command `\(unknown)`. Run `toki --help` for available commands.",
                exitCode: .invalidArguments,
                helpPath: []
            ))
        }

        let cmdTokens = Array(remaining.dropFirst(consumedPrefixCount))
        var flags: [String: [String]] = [:]
        var boolFlags: Set<String> = []
        var positionals: [String] = []

        var i = 0
        while i < cmdTokens.count {
            let token = cmdTokens[i]
            if token.hasPrefix("--") && token.count > 2 {
                let raw = String(token.dropFirst(2))
                if let eq = raw.firstIndex(of: "=") {
                    let key = String(raw[..<eq])
                    let val = String(raw[raw.index(after: eq)...])
                    guard spec.valueFlags.contains(key) else {
                        return .failure(CLIParseError(
                            code: "invalid_arguments",
                            message: "Unknown or non-value flag `--\(key)` for `toki \(spec.path.joined(separator: " "))`.",
                            exitCode: .invalidArguments,
                            helpPath: spec.path
                        ))
                    }
                    flags[key, default: []].append(val)
                    i += 1
                } else if spec.boolFlags.contains(raw) {
                    boolFlags.insert(raw)
                    i += 1
                } else if spec.valueFlags.contains(raw) {
                    guard i + 1 < cmdTokens.count else {
                        return .failure(CLIParseError(
                            code: "invalid_arguments",
                            message: "Flag `--\(raw)` requires a value.",
                            exitCode: .invalidArguments,
                            helpPath: spec.path
                        ))
                    }
                    flags[raw, default: []].append(cmdTokens[i + 1])
                    i += 2
                } else {
                    return .failure(CLIParseError(
                        code: "invalid_arguments",
                        message: "Unknown flag `--\(raw)` for `toki \(spec.path.joined(separator: " "))`.",
                        exitCode: .invalidArguments,
                        helpPath: spec.path
                    ))
                }
            } else if token.hasPrefix("-") && token.count > 1 && Double(token) == nil {
                return .failure(CLIParseError(
                    code: "invalid_arguments",
                    message: "Unknown flag `\(token)` for `toki \(spec.path.joined(separator: " "))`.",
                    exitCode: .invalidArguments,
                    helpPath: spec.path
                ))
            } else {
                positionals.append(token)
                i += 1
            }
        }
        positionals.append(contentsOf: afterDoubleDash)

        if positionals.count < spec.minPositionals {
            return .failure(CLIParseError(
                code: "invalid_arguments",
                message: "Not enough arguments for `toki \(spec.path.joined(separator: " "))`. Usage: \(spec.usage)",
                exitCode: .invalidArguments,
                helpPath: spec.path
            ))
        }
        if let maxPos = spec.maxPositionals, positionals.count > maxPos {
            return .failure(CLIParseError(
                code: "invalid_arguments",
                message: "Too many arguments for `toki \(spec.path.joined(separator: " "))`. Usage: \(spec.usage)",
                exitCode: .invalidArguments,
                helpPath: spec.path
            ))
        }

        return .success(ParsedCLIRequest(
            commandPath: spec.path,
            positionals: positionals,
            flags: flags,
            boolFlags: boolFlags,
            globals: globals
        ))
    }

    static func renderHelp(for prefix: [String]) -> String {
        if prefix.isEmpty {
            let lines: [String] = [
                "Toki CLI (v\(UpdateChecker.installedVersion))",
                "",
                "Usage:",
                "  toki [command] [flags]",
                "  toki                   Show compact read-only status",
                "  toki open [tab]        Open or focus the menu-bar app",
                "",
                "Command Groups:",
                "  status                 Compact overview of app, quota, Remote Control, and agents",
                "  usage                  Current quotas, daily totals, history, and spend",
                "  resets                 List or redeem banked reset credits and auto-reset rules",
                "  agents                 List active agents, attention queue, focus, or terminate",
                "  remote                 Start, stop, configure, and inspect Remote Control",
                "  open|toggle|close      Control the Toki menu-bar UI (plus highlight, quit)",
                "  accounts               List, rename, switch, or adjust tracked accounts",
                "  sessions               Start, stop, or inspect quota-tracking sessions",
                "  events                 List or clear recorded Toki events",
                "  service status         Check provider status pages",
                "  config                 Inspect, validate, edit, or patch ~/.toki/config.json",
                "  prefs                  List, get, or set Toki preferences",
                "  update                 Check, configure, or install Toki updates and channels",
                "  cli                    Install, uninstall, or diagnose the toki CLI symlink",
                "  doctor                 Check app IPC, CLI link, config, and permissions",
                "  logs                   Show recent diagnostic log entries",
                "",
                "Global Flags:",
                "  --json                 Emit one structured JSON object (stdout ok, stderr error)",
                "  --quiet, -q            Suppress non-essential text output",
                "  --no-color             Disable ANSI styling",
                "  --app-only             Require running Toki.app IPC; do not fall back",
                "  --standalone           Bypass Toki.app IPC; run locally without launching GUI",
                "  --timeout SECONDS      Command deadline in seconds (default: 30)",
                "  --version, -V          Show CLI/app version (supports --json)",
                "  --help, -h             Show help for a command or group",
                "",
                "Run `toki <group> --help` for subcommands and flags."
            ]
            return lines.joined(separator: "\n")
        }

        let matches = CLICommandRegistry.matchingPrefix(prefix)
        if matches.count == 1, let single = matches.first, single.path == prefix {
            var lines = [
                "\(single.summary)",
                "",
                "Usage:",
                "  \(single.usage)",
                ""
            ]
            if !single.valueFlags.isEmpty || !single.boolFlags.isEmpty {
                lines.append("Command Flags:")
                for flag in single.valueFlags.sorted() {
                    lines.append("  --\(flag) <value>")
                }
                for flag in single.boolFlags.sorted() {
                    lines.append("  --\(flag)")
                }
                lines.append("")
            }
            lines.append("Global Flags: --json, --quiet, --no-color, --app-only, --standalone, --timeout, --help")
            return lines.joined(separator: "\n")
        }

        if !matches.isEmpty {
            var lines = [
                "Subcommands for `toki \(prefix.joined(separator: " "))`:",
                ""
            ]
            for spec in matches {
                let padded = spec.usage.padding(toLength: 48, withPad: " ", startingAt: 0)
                lines.append("  \(padded) \(spec.summary)")
            }
            lines.append("")
            lines.append("Run `toki <command> --help` for details.")
            return lines.joined(separator: "\n")
        }

        return "No help available for `\(prefix.joined(separator: " "))`. Run `toki --help`."
    }
}

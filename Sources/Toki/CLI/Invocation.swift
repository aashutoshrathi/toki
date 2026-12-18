import Foundation

enum LaunchMode: Equatable, Sendable {
    case cli(CLIInvocation)
    case gui(background: Bool)
}

struct CLIInvocation: Equatable, Sendable {
    let executableName: String
    let arguments: [String]
}

enum CLIInvocationClassifier {
    static let backgroundGUIFlag = "--toki-background"

    static let publicTopLevelTokens: Set<String> = [
        "status",
        "providers",
        "accounts",
        "usage",
        "resets",
        "agents",
        "remote",
        "open",
        "toggle",
        "close",
        "highlight",
        "quit",
        "sessions",
        "events",
        "service",
        "config",
        "prefs",
        "update",
        "cli",
        "doctor",
        "logs",
        "help",
        "-h",
        "--help",
        "-V",
        "--version",
        "--json",
        "--quiet",
        "-q",
        "--no-color",
        "--app-only",
        "--standalone",
        "--timeout"
    ]

    static func classify(arguments: [String]) -> LaunchMode {
        let rawArg0 = arguments.first ?? "Toki"
        let basename = URL(fileURLWithPath: rawArg0).lastPathComponent
        let tail = Array(arguments.dropFirst())

        if basename == "toki" {
            return .cli(CLIInvocation(executableName: basename, arguments: tail))
        }

        if tail.isEmpty {
            return .gui(background: false)
        }

        if tail.allSatisfy(isMacOSLaunchArgument) {
            let background = tail.contains(backgroundGUIFlag)
            return .gui(background: background)
        }

        if let first = tail.first, publicTopLevelTokens.contains(first) {
            return .cli(CLIInvocation(executableName: "toki", arguments: tail))
        }

        if tail.contains(backgroundGUIFlag) && tail.allSatisfy({ $0 == backgroundGUIFlag || isMacOSLaunchArgument($0) }) {
            return .gui(background: true)
        }

        return .cli(CLIInvocation(executableName: "toki", arguments: tail))
    }

    private static func isMacOSLaunchArgument(_ arg: String) -> Bool {
        arg == backgroundGUIFlag
            || arg.hasPrefix("-psn_")
            || arg == "-NSDocumentRevisionsDebugMode"
            || arg == "-ApplePersistenceIgnoreState"
    }
}

import Combine
import Foundation

enum TokiTab: String, CaseIterable, Identifiable, Sendable {
    case accounts = "Accounts"
    case agents = "Agents"
    case analytics = "Analytics"
    case events = "Events"

    var id: String { rawValue }

    var cliName: String {
        switch self {
        case .accounts: return "accounts"
        case .agents: return "agents"
        case .analytics: return "analytics"
        case .events: return "events"
        }
    }

    var systemImage: String {
        switch self {
        case .accounts: return "person.crop.circle"
        case .events: return "bell.badge"
        case .agents: return "terminal"
        case .analytics: return "chart.bar.xaxis"
        }
    }

    static func fromCLI(_ raw: String) -> TokiTab? {
        switch raw.lowercased() {
        case "accounts": return .accounts
        case "agents": return .agents
        case "analytics": return .analytics
        case "events": return .events
        default: return nil
        }
    }
}

enum SettingsFocusSection: String, Sendable, Equatable {
    case remote
    case resets
    case updates
}

enum MenuDestination: Equatable, Sendable {
    case tab(TokiTab)
    case settings(SettingsFocusSection?)
    case changelog
    case setup
}

@MainActor
final class MenuNavigation: ObservableObject {
    @Published var selectedTab: TokiTab = .accounts
    @Published var showConfig = false
    @Published var focusSettingsSection: SettingsFocusSection?
    @Published var settingsFocusToken = UUID()
    @Published var showChangelog = false

    var currentDestinationName: String {
        if showConfig {
            if let section = focusSettingsSection {
                return "settings.\(section.rawValue)"
            }
            return "settings"
        }
        if showChangelog {
            return "changelog"
        }
        return selectedTab.cliName
    }

    func navigate(to destination: MenuDestination) {
        switch destination {
        case .tab(let tab):
            showConfig = false
            showChangelog = false
            focusSettingsSection = nil
            selectedTab = tab
        case .settings(let section):
            showChangelog = false
            focusSettingsSection = section
            showConfig = true
            settingsFocusToken = UUID()
        case .changelog:
            showConfig = false
            focusSettingsSection = nil
            showChangelog = true
        case .setup:
            break
        }
    }
}

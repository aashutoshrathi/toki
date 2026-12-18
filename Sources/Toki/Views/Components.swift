import AppKit
import SwiftUI

// MARK: - Provider accent

// A soft, brand-tinted colour per provider, used where a readout wants a provider's identity
// without the saturated green/orange/red of a quota alarm. Deliberately muted so it reads as a
// subtle accent rather than a status colour.
func providerAccent(_ provider: Provider) -> Color {
    switch provider {
    case .codex, .openai, .chatgpt: return Color(red: 0.48, green: 0.61, blue: 1)
    case .claude, .claudeCode, .anthropic: return Color(red: 0.85, green: 0.47, blue: 0.34)
    case .openCode: return Color(red: 0.20, green: 0.72, blue: 0.48)
    case .copilot: return Color(red: 0.55, green: 0.45, blue: 0.95)
    case .pi: return Color(red: 0.52, green: 0.42, blue: 0.90)
    case .grok: return Color(red: 0.55, green: 0.55, blue: 0.58)
    default: return .secondary
    }
}

// MARK: - UpdateAvailableBanner

// Shared with Settings' "Check now" button so both places offer the same install/dismiss
// affordance instead of Settings only reporting a status string.
struct UpdateAvailableBanner: View {
    var update: AvailableUpdate
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 1) {
                    Text(update.isPrerelease ? "Toki \(update.version) (beta) is available" : "Toki \(update.version) is available")
                        .font(.system(size: 11, weight: .semibold))
                    Text(updateChecker.isInstalling
                        ? "Downloading and verifying update…"
                        : update.whyUpdate ?? (update.isPrerelease ? "Install the latest pre-release from GitHub." : "Install the latest GitHub release."))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(update.whyUpdate ?? "")
                }

                Spacer()

                Button {
                    updateChecker.openRelease()
                } label: {
                    Text("What's New")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Open this release's notes on GitHub")
                .accessibilityLabel("What's new in Toki \(update.version)")

                Button {
                    updateChecker.installUpdate()
                } label: {
                    ZStack {
                        Text("Update")
                            .opacity(updateChecker.isInstalling ? 0 : 1)
                        if updateChecker.isInstalling {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Installing update")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(updateChecker.isInstalling || updateChecker.isSwitchingCask || updateChecker.isChecking)

                // A menu rather than a bare close button. Closing used to mean "skip this
                // version for good", which is a heavier commitment than an X implies - anyone
                // who wanted the update just not right now had to either leave the banner up or
                // silently opt out of the release.
                Menu {
                    Button("Remind me in 6 hours") { updateChecker.snooze() }
                    Button("Skip \(update.version)") { updateChecker.dismiss() }
                } label: {
                    Image(systemName: "xmark")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .disabled(updateChecker.isInstalling || updateChecker.isSwitchingCask || updateChecker.isChecking)
                .help("Snooze for 6 hours, or skip this version")
                .accessibilityLabel("Snooze or skip update")
            }

            if let error = updateChecker.installError {
                Text(error)
                    .font(.system(size: 9))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .contentSurface(stroke: .blue)
    }
}

struct UpdateStatusBanners: View {
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        Group {
            UpdateCompletedBanner(updateChecker: updateChecker)
            if let update = updateChecker.availableUpdate {
                if updateChecker.automaticUpdatesEnabled, updateChecker.isInstalling, updateChecker.installError == nil {
                    AutomaticUpdateBanner(update: update, updateChecker: updateChecker)
                } else {
                    UpdateAvailableBanner(update: update, updateChecker: updateChecker)
                }
            } else if let error = updateChecker.installError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("UpdateStatusBanners")
    }
}

struct AutomaticUpdateBanner: View {
    var update: AvailableUpdate
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.blue)

            Text("Installing Toki \(update.version)…")
                .font(.system(size: 11, weight: .semibold))

            Spacer()

            if updateChecker.isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Installing update")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .contentSurface(stroke: .blue)
        .accessibilityIdentifier("AutomaticUpdateBanner")
    }
}

struct UpdateCompletedBanner: View {
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        if let version = updateChecker.completedUpdateVersion {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.green)

                Text("Updated to Toki \(version)")
                    .font(.system(size: 11, weight: .semibold))

                Spacer()

                Button("Dismiss") {
                    updateChecker.dismissCompletedUpdate()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .contentSurface(stroke: .green)
            .accessibilityIdentifier("UpdateCompletedBanner")
        }
    }
}

// MARK: - StatBlock

struct StatBlockAction {
    var systemImage: String
    var help: String
    var perform: () -> Void
}

struct StatBlock: View {
    var title: String
    var value: String
    var systemImage: String
    var action: StatBlockAction?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Spacer(minLength: 0)
            if let action {
                Button(action: action.perform) {
                    Image(systemName: action.systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(action.help)
                .accessibilityLabel(action.help)
                .pointerOnHover()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .contentSurface()
    }
}

// MARK: - SessionRecordingCard

// Thin banner shown while a tracking session is active, with a live-ticking stopwatch.
struct SessionRecordingCard: View {
    var startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            HStack(spacing: 7) {
                Image(systemName: "record.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.red)
                Text("Recording token usage for this session")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text(formatDuration(seconds: context.date.timeIntervalSince(startedAt)))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.red.opacity(0.2), lineWidth: 1)
            )
        }
    }
}

// MARK: - AIInsightCard

// The compact overview. Shows a one-line summary (AI-generated when available, else the
// deterministic recommendation) and reveals suggestions on tap. An optional switch action
// carries over the one-click "switch to best account" that used to live in the stat cards.
struct AIInsightCard: View {
    var summary: String
    var suggestions: [UsageSuggestion]
    var isAI: Bool
    var isUpdating: Bool = false
    var switchAction: StatBlockAction?

    @State private var expanded = false

    private var canExpand: Bool { !suggestions.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: expanded ? 6 : 0) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    if canExpand { expanded.toggle() }
                } label: {
                    HStack(alignment: .center, spacing: 6) {
                        Group {
                            if isUpdating {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: isAI ? "sparkles" : "lightbulb")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(isAI ? .purple : .secondary)
                            }
                        }
                        .frame(width: 11, height: 11)
                        Group {
                            if canExpand {
                                Text(summary)
                                    .font(.system(size: 11))
                                    .foregroundColor(.primary)
                                + Text(" ")
                                + Text(Image(systemName: expanded ? "chevron.up" : "chevron.down"))
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                            } else {
                                Text(summary)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.primary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .pointerOnHover()

                if let switchAction {
                    Button(action: switchAction.perform) {
                        Image(systemName: switchAction.systemImage)
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(switchAction.help)
                    .pointerOnHover()
                }
            }

            if expanded {
                ForEach(suggestions) { suggestion in
                    HStack(alignment: .top, spacing: 6) {
                        Circle()
                            .fill(color(for: suggestion.severity))
                            .frame(width: 5, height: 5)
                            .padding(.top, 5)
                        Text(suggestion.text)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .contentSurface()
    }

    private func color(for severity: RecommendationSeverity) -> Color {
        switch severity {
        case .good: return .green
        case .warning: return .orange
        case .critical: return .red
        case .neutral: return .secondary
        }
    }
}

// MARK: - ErrorBanner

struct ErrorBanner: View {
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }
}

// MARK: - HideCardButton

/// The small eye toggle on an account card's header: eye.slash folds the card under the
/// Hidden chevron at the bottom of the Accounts list, eye brings it back. Sized and styled
/// like the alias pencil beside it so it reads as card chrome, not a call to action.
struct HideCardButton: View {
    var isHidden: Bool
    var subject: String
    /// Faint until the card is hovered, so headers that also carry a switch or
    /// reset control do not read as a row of buttons. Always full strength on a
    /// hidden card, where it is the way back.
    var isHovered: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isHidden ? "eye" : "eye.slash")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isHidden || isHovered ? 1 : 0.35)
        .help(isHidden ? "Show \(subject) again" : "Hide \(subject). It moves under Hidden at the bottom")
        .accessibilityLabel(isHidden ? "Show \(subject)" : "Hide \(subject)")
        .pointerOnHover()
    }
}

// MARK: - StatusBadge

struct StatusBadge: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.red)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.red.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(Color.red.opacity(0.22), lineWidth: 1))
            .fixedSize()
    }
}

// MARK: - ResetCreditBadge

struct ResetCreditBadge: View {
    var count: Int
    var expiry: Date?
    var title: String? = nil
    var showsHelp: Bool = true

    var body: some View {
        let text: String = {
            if let title {
                return "\(title): \(count)"
            }
            return "\(count)"
        }()
        let badge = HStack(spacing: 3) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 8.5, weight: .bold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityLabel(accessibilityText)

        if showsHelp {
            badge.help(badgeHelp)
        } else {
            badge
        }
    }

    private var accessibilityText: String {
        let prefix = title.map { "\($0): " } ?? ""
        let base = count > 1 ? "\(count) resets available" : "1 reset available"
        return "\(prefix)\(base)"
    }

    private var badgeHelp: String {
        let base: String = {
            if let title {
                return "\(title) rate-limit reset: \(count) available"
            }
            return count > 1
                ? "\(count) rate-limit resets are banked and ready to redeem"
                : "A rate-limit reset is banked and ready to redeem"
        }()
        if let expiry {
            return "\(base). Expires \(resetDescription(for: expiry))."
        }
        return base
    }
}

// MARK: - ProviderPill

struct ProviderPill: View {
    var provider: Provider

    var body: some View {
        HStack(spacing: 5) {
            ProviderLogo(provider: provider, size: 11)
            Text(provider.displayName)
                .font(.system(size: 10, weight: .semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .foregroundStyle(.secondary)
    }
}

// MARK: - MetricRow

struct MetricRow: View {
    var metric: MetricLine
    @State private var copied = false

    var body: some View {
        Button {
            copyToPasteboard(metric.value)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(metric.label)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                    .lineLimit(1)
                Text(copied ? "Copied" : metric.value)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .buttonStyle(.plain)
        .help("Copy \(metric.label)")
        .pointerOnHover()
    }
}

// MARK: - QuotaSummaryLine

struct QuotaSummaryLine: View {
    @Environment(\.colorScheme) private var colorScheme
    var label: String
    var value: String
    var resetHint: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                valueView
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let compactReset = compactResetDescription(resetHint) {
                Text(compactReset)
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .help(resetHint ?? compactReset)
            }
        }
    }

    @ViewBuilder
    private var valueView: some View {
        if let availability = availabilityPercent {
            HStack(spacing: 3) {
                Text("\(availability)%")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(availabilityColor(for: availability, colorScheme: colorScheme))
                Text("left")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
        }
    }

    private var availabilityPercent: Int? {
        guard value.hasSuffix(" left"),
              let percentIndex = value.firstIndex(of: "%"),
              let percent = Int(value[..<percentIndex]) else {
            return nil
        }
        return percent
    }
}

// MARK: - AccountBadge

struct AccountBadge: View {
    var snapshot: AccountSnapshot
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let emoji = snapshot.emoji, !emoji.isEmpty {
                Text(emoji)
                    .font(.system(size: size * 0.9))
            } else {
                ZStack {
                    if let color = colorFromHex(snapshot.colorHex) {
                        Circle()
                            .fill(color.opacity(0.18))
                            .overlay(Circle().stroke(color.opacity(0.55), lineWidth: 1))
                    }
                    ProviderLogo(provider: snapshot.provider, size: size * 0.72)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Service status

extension ServiceStatusLevel {
    var tint: Color {
        switch self {
        case .operational: return .green
        case .maintenance: return .blue
        // The app's severity palette is green/orange/red, with no yellow anywhere else: orange
        // reads as slow, red as down, and the wording carries the rest.
        case .degraded: return .orange
        case .partialOutage: return .red
        case .majorOutage: return .red
        }
    }
}

/// The dot that rides on an account's logo while its provider reports trouble.
///
/// Drawn with a ring in the card's own background colour so it stays legible against the logo
/// it overlaps, the way a badge does.
struct ServiceStatusDot: View {
    var level: ServiceStatusLevel
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(level.tint)
            .frame(width: size, height: size)
            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
    }
}

/// The expanded card's line about the provider being down, with a way to go read the detail.
struct ServiceStatusRow: View {
    var status: ServiceStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ServiceStatusDot(level: status.level, size: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            VStack(alignment: .leading, spacing: 1) {
                Text(status.headline)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(status.level.tint)
                Text(status.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button {
                NSWorkspace.shared.open(status.pageURL)
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open \(status.pageURL.host ?? "the provider status page")")
            .accessibilityLabel("Open the provider status page")
            .pointerOnHover()
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 7)
        .background(status.level.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

// MARK: - EmptyPanel

struct EmptyPanel: View {
    var systemImage: String
    var title: String
    var detail: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .contentSurface()
    }
}

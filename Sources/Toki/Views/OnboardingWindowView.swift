import SwiftUI

/// The content of the standalone setup window. It reuses the same account connect rows and
/// permission checklist the popover shows, so the two cannot drift apart.
struct OnboardingWindowView: View {
    @ObservedObject var store: UsageStore
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            hero
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    accountSection
                    permissionsSection
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .frame(width: 560, height: 680)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var hero: some View {
        VStack(spacing: 10) {
            TokiLogoMark(size: 64)
            Text("Welcome to Toki")
                .font(.system(size: 24, weight: .bold))
            Text("Usage, agents, and Remote Control, from your menu bar.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
        .padding(.bottom, 20)
        .background(
            LinearGradient(
                colors: [Color.accentColor.opacity(0.16), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(
                "Account",
                detail: "Toki reads usage from the agents already signed in on this Mac."
            )

            if let configError = store.configError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.orange)
                    Text(configError)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .contentSurface(stroke: .orange)
            } else if store.needsOnboarding {
                OnboardingView(
                    store: store,
                    openConfigEditor: {},
                    showsSetupChecklist: false,
                    showsManualConfigLink: false
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Connected")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Toki is tracking usage from this Mac.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .contentSurface()
            }
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(
                "Permissions",
                detail: "Nothing is requested until you press a button. You can change these later in Settings."
            )

            SetupChecklistView(
                store: store,
                mode: .firstRun,
                showsHeader: false,
                scrollsList: false
            )
            .padding(10)
            .contentSurface()
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("Toki lives in your menu bar.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Continue") {
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .pointerOnHover()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private func sectionHeader(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

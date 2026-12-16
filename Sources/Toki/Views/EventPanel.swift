import SwiftUI

struct EventPanel: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    store.setDND(!store.preferences.dndEnabled)
                } label: {
                    ZStack {
                        Label("DND Off", systemImage: "moon.zzz.fill")
                            .hidden()
                        Label(store.preferences.dndEnabled ? "DND On" : "DND Off", systemImage: store.preferences.dndEnabled ? "moon.zzz.fill" : "bell")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Toggle do not disturb")
                .pointerOnHover()

                Spacer()

                Button {
                    store.clearEvents()
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 25, height: 25)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Clear event history")
                .accessibilityLabel("Clear event history")
                .pointerOnHover()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if store.events.isEmpty {
                        EmptyPanel(systemImage: "bell.badge", title: "No events yet", detail: "Low quota, session, waiting-agent, and notification events appear here.")
                    } else {
                        ForEach(store.events) { event in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: icon(for: event))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(color(for: event))
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(event.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .lineLimit(1)
                                        if event.deliveredNotification {
                                            Image(systemName: "bell.fill")
                                                .font(.system(size: 9))
                                                .foregroundStyle(.blue)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    Text(event.detail)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    Text(event.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                            .padding(8)
                            .contentSurface()
                        }
                    }
                }
                .padding(.trailing, 2)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func icon(for event: TokiEvent) -> String {
        switch event.kind {
        case .lowQuota: return "exclamationmark.triangle.fill"
        case .recovered: return "checkmark.circle.fill"
        case .switchAccount: return "arrow.triangle.2.circlepath"
        case .session: return "timer"
        case .notification: return event.deliveredNotification ? "bell.fill" : "bell.slash"
        case .refresh: return "arrow.clockwise"
        case .reset: return "arrow.counterclockwise"
        case .serviceStatus: return "bolt.horizontal.circle.fill"
        case .agentAttention: return "hand.raised.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private func color(for event: TokiEvent) -> Color {
        switch event.kind {
        case .lowQuota: return .orange
        case .recovered: return .green
        case .switchAccount: return .blue
        case .session: return .purple
        case .notification: return event.deliveredNotification ? .blue : .secondary
        case .refresh: return .secondary
        case .reset: return .teal
        case .serviceStatus: return .orange
        // The same red as the waiting dot on the agent row, so the event reads as that state.
        case .agentAttention: return .red
        case .unknown: return .secondary
        }
    }
}
